#!/usr/bin/env bash
#
# scan-secrets.sh - keep credentials and machine-specific data out of a public repo.
#
# Usage:
#   scan-secrets.sh [--tracked]                tracked files in the working tree (make secrets, CI)
#   scan-secrets.sh --staged                   the index (pre-commit hook)
#   scan-secrets.sh --history [rev-list args]  every commit's snapshot, default --all (pre-push hook)
#   scan-secrets.sh --path <file>...           arbitrary files, credential rules only (snapshot-private.sh)
#
# Output is "location [rule]" only. Matched values are never printed.
# Exit status: 0 clean, 1 findings, 2 the scan itself failed (fails closed).
# A deliberate match can carry the marker "scan-secrets:allow" on its line.
#
# Patterns for private data (internal hostnames, tenant ids) must not live in a public
# repo. Put one extended regex per line in ${SCAN_SECRETS_DENYLIST:-~/.config/dotfiles/denylist};
# it is applied to --tracked, --staged and --history. This list is a backstop, not proof of
# safety: it cannot recognise every secret.

set -euo pipefail
IFS=$'\n\t'
# Byte-wise matching, so binary or invalid UTF-8 content cannot break cut or grep.
export LC_ALL=C

# The user's git settings must not change the output parsed below.
git(){ command git -c color.ui=never -c color.grep=never -c grep.column=false -c log.showRoot=true "$@"; }

ALLOW_MARKER="scan-secrets:allow"
FINDINGS=0
SEEN=$'\n'
MODE=""
PATH_FILE=""
NAMES=""

# label@@extended regex. A label starting with "i:" matches case-insensitively.
read -r -d '' SECRET_RULES <<'EOF' || true
github-token@@(gh[pousr]|github_pat)_[A-Za-z0-9_]{20,}
aws-access-key@@(AKIA|ASIA)[0-9A-Z]{16}
slack-token@@(xox[baprs]|xapp)-[A-Za-z0-9-]{10,}
private-key@@-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----
netrc-password@@machine[[:space:]]+[^[:space:]]+[[:space:]]+login[[:space:]]+[^[:space:]]+[[:space:]]+password[[:space:]]+[^$%[:space:]"'}]+
npm-auth-token@@_(auth(Token)?|password)[[:space:]]*=[[:space:]]*[^$[:space:]]{8,}
entra-tenant-id@@(login\.microsoftonline\.com|login\.windows\.net|sts\.windows\.net)/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}
i:credential-assignment@@(pass(word|wd)|mysql_pwd|secret[_-]?key|secret|token|api[_-]?key)["']?[[:space:]]*[:=][[:space:]]*["'][^"'$<{%[:space:]][^"'$[:space:]]{7,}["']
i:credential-unquoted@@(pass(word|wd)|mysql_pwd|secret[_-]?key|secret|token|api[_-]?key)["']?[[:space:]]*[:=][[:space:]]*[A-Za-z_.+/=@!#^*-]*[0-9][A-Za-z0-9+/=_.@!#^*-]{7,}
jwt@@eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}
i:bearer-token@@bearer[[:space:]]+[A-Za-z0-9._~+/=-]{20,}
i:basic-auth@@authorization["']?[[:space:]]*[:=][[:space:]]*["']?basic[[:space:]]+[A-Za-z0-9+/]{8,}
i:aws-secret-key@@secret[_-]?access[_-]?key["']?[[:space:]]*[:=][[:space:]]*["']?[A-Za-z0-9/+=]{40}
i:azure-storage-key@@(accountkey|sharedaccesskey)=[A-Za-z0-9+/]{20,}
url-credentials@@://[^/@[:space:]:$<>{}%]*:[^/@[:space:]$<>{}%"'][^/@[:space:]$<>{}"']{2,}@
i:azure-id-assignment@@(tenant|subscription|client)[_-]?id["']?[[:space:]]*[:=][[:space:]]*["']?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}
EOF

# Machine-specific content that is wrong in tracked files; not applied to --history or --path.
read -r -d '' HYGIENE_RULES <<'EOF' || true
hardcoded-home-path@@/Users/[A-Za-z0-9._-]+/
EOF

# A netrc entry split across lines: a file with all three tokens is reported at each password
# token whose value is not a placeholder (<token>, $VAR, %s, {{ }}).
NETRC_MACHINE='(^|[[:space:]])machine[[:space:]]+[^[:space:]]+'
NETRC_LOGIN='(^|[[:space:]])login[[:space:]]+[^[:space:]]+'
NETRC_PASSWORD="(^|[[:space:]])password[[:space:]]+[^<>\$%{}[:space:]\"'\`]+"

# Standalone on purpose: the hooks and tests copy this file alone.
usage(){ awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"; }

fail_scan(){ printf 'scan-secrets: %s\n' "$*" >&2; exit 2; }

report(){
  local key="$1 [$2]"
  if [[ "$SEEN" == *$'\n'"$key"$'\n'* ]]; then return 0; fi
  SEEN="$SEEN$key"$'\n'
  printf '  %s\n' "$key"
  FINDINGS=$((FINDINGS + 1))
}

# report_lines <location> <label> <command...>: the command prints "line:text" with no file name,
# so a name containing ':' or the allow marker never mixes with the text. Status 1 is no match.
# Binary files are searched as text (-a) so a credential cannot hide in one; tr drops NUL bytes.
report_lines(){
  local location="$1" label="$2" out hit rc=0
  shift 2
  out="$("$@" 2>/dev/null | tr -d '\0')" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "search failed for rule '$label' (invalid pattern, unreadable file or git error)" ;;
  esac
  while IFS= read -r hit; do
    if [[ "${hit#*:}" == *"$ALLOW_MARKER"* ]]; then continue; fi
    report "$location:${hit%%:*}" "$label"
  done <<< "$out"
}

# report_files <label> <line flags> <line regex> <git grep args...>: git grep -lz names the
# matching files ("<rev>:<path>" in history), then each file's lines are searched on their own.
report_files(){
  local label="$1" flags="$2" regex="$3" name scope location rc=0
  shift 3
  git grep -lz "$@" > "$NAMES" 2>/dev/null || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "git grep failed for rule '$label' (invalid pattern or git error)" ;;
  esac
  while IFS= read -r -d '' name; do
    case "$MODE" in
      history) scope="${name%%:*}"; name="${name#*:}"; location="${scope:0:8} $name" ;;
      staged)  scope=--cached; location="$name" ;;
      *)       scope=""; location="$name" ;;
    esac
    report_lines "$location" "$label" git grep -hn "$flags" -e "$regex" ${scope:+"$scope"} -- ":(literal)$name"
  done < "$NAMES"
}

# scan_rule <label> <regex> [git grep args...]
scan_rule(){
  local label="$1" regex="$2" flags="-aE"
  shift 2
  case "$label" in i:*) flags="-aEi"; label="${label#i:}" ;; esac
  if [[ "$MODE" == path ]]; then
    report_lines "$PATH_FILE" "$label" grep -n "$flags" -e "$regex" -- "$PATH_FILE"
  else
    report_files "$label" "$flags" "$regex" "$flags" -e "$regex" "$@"
  fi
}

# scan_netrc_split [git grep args...]: only files with all three tokens.
scan_netrc_split(){
  if [[ "$MODE" != path ]]; then
    report_files netrc-password -aE "$NETRC_PASSWORD" -aE --all-match -e "$NETRC_MACHINE" -e "$NETRC_LOGIN" -e "$NETRC_PASSWORD" "$@"
  elif file_matches "$NETRC_MACHINE" "$PATH_FILE" && file_matches "$NETRC_LOGIN" "$PATH_FILE"; then
    report_lines "$PATH_FILE" netrc-password grep -naE -e "$NETRC_PASSWORD" -- "$PATH_FILE"
  fi
}

# apply_rules <rules> [git grep args...]
apply_rules(){
  local rules="$1" line
  shift
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then continue; fi
    scan_rule "${line%%@@*}" "${line#*@@}" "$@"
  done <<< "$rules"
}

denylist_rules(){
  local file="${SCAN_SECRETS_DENYLIST:-$HOME/.config/dotfiles/denylist}" line
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -z "$line" || "$line" == \#* ]]; then continue; fi
    printf 'denylist@@%s\n' "$line"
  done < "$file"
}

is_forbidden_path(){
  case "${1##*/}" in
    *.example|*.sample|*.template|*.pub) return 1 ;;
    .netrc|.npmrc|.pypirc|.env|.env.*|.git-credentials|.pgpass|.vault-token|.htpasswd) return 0 ;;
    id_rsa|id_rsa.*|id_dsa|id_dsa.*|id_ecdsa|id_ecdsa.*|id_ed25519|id_ed25519.*) return 0 ;;
    *.pem|*.p12|*.pfx|*.key|*.keystore|*.jks) return 0 ;;
  esac
  return 1
}

# check_paths: NUL-separated paths on stdin.
check_paths(){
  local path
  while IFS= read -r -d '' path; do
    if [[ -n "$path" ]] && is_forbidden_path "$path"; then report "$path" "forbidden-filename"; fi
  done
}

# check_paths_from <command...>: not a process substitution, which would hide a failing command.
check_paths_from(){
  local list
  list="$(mktemp)"
  if ! "$@" > "$list"; then
    rm -f "$list"
    fail_scan "git failed while listing file names"
  fi
  check_paths < "$list"
  rm -f "$list"
}

# scan_tree [--cached]: the working tree, or the whole index (what a commit will contain).
scan_tree(){
  apply_rules "$SECRET_RULES" "$@"
  scan_netrc_split "$@"
  apply_rules "$HYGIENE_RULES" "$@"
  apply_rules "$(denylist_rules)" "$@"
  check_paths_from git ls-files -z
}
scan_tracked(){ scan_tree; }
scan_staged(){ scan_tree --cached; }

# Snapshots, not diffs, so merges and renames are covered.
scan_commit_chunk(){
  apply_rules "$SECRET_RULES" "$@"
  scan_netrc_split "$@"
  apply_rules "$(denylist_rules)" "$@"
}

scan_history(){
  local revs=("$@") commits commit chunk=()
  if (( ${#revs[@]} == 0 )); then revs=(--all); fi
  commits="$(git rev-list "${revs[@]}" 2>/dev/null)" || fail_scan "git rev-list failed for the requested revisions"
  while IFS= read -r commit; do
    if [[ -z "$commit" ]]; then continue; fi
    chunk+=("$commit")
    if (( ${#chunk[@]} == 100 )); then scan_commit_chunk "${chunk[@]}"; chunk=(); fi
  done <<< "$commits"
  if (( ${#chunk[@]} > 0 )); then scan_commit_chunk "${chunk[@]}"; fi
  # -m includes files added while resolving a merge.
  check_paths_from git log -m --name-only --format= -z "${revs[@]}"
}

# file_matches <regex> <file>: any grep status other than match or no match fails the scan.
file_matches(){
  local rc=0
  grep -qaE -e "$1" -- "$2" 2>/dev/null || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) fail_scan "grep failed on $2" ;;
  esac
}

scan_paths(){
  for PATH_FILE in "$@"; do
    [[ -f "$PATH_FILE" ]] || continue
    apply_rules "$SECRET_RULES"
    scan_netrc_split
  done
}

main(){
  local mode="${1:---tracked}" top denylist
  if (( $# > 0 )); then shift; fi
  MODE="${mode#--}"
  case "$mode" in
    -h|--help) usage; exit 0 ;;
    --path)
      (( $# > 0 )) || fail_scan "--path needs at least one file"
      scan_paths "$@"
      ;;
    --tracked|--staged|--history)
      top="$(git rev-parse --show-toplevel 2>/dev/null)" || fail_scan "not inside a git repository"
      denylist="${SCAN_SECRETS_DENYLIST:-$HOME/.config/dotfiles/denylist}"
      # A missing default denylist is normal; a missing explicit one is a typo.
      if [[ -n "${SCAN_SECRETS_DENYLIST:-}" && ! -e "$denylist" ]]; then fail_scan "SCAN_SECRETS_DENYLIST points at $denylist, which does not exist"; fi
      if [[ -e "$denylist" && ! -r "$denylist" ]]; then fail_scan "cannot read the denylist $denylist"; fi
      cd "$top"
      NAMES="$(mktemp)" || fail_scan "could not create a temporary file"
      trap 'rm -f "$NAMES"' EXIT
      "scan_$MODE" "$@"
      ;;
    *) usage >&2; exit 2 ;;
  esac
  if (( FINDINGS > 0 )); then
    printf 'scan-secrets: %d finding(s). Move secrets out of the repo (see README, "Safety"); a deliberate match can carry "%s".\n' \
      "$FINDINGS" "$ALLOW_MARKER" >&2
    exit 1
  fi
  return 0
}

main "$@"
