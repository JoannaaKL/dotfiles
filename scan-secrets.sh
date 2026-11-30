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
# Byte-wise matching: binary or invalid UTF-8 content must not break cut or grep.
export LC_ALL=C

# The user's git settings (color.ui=always, grep.column, log.showRoot=false, ...) must not change
# the output this script parses, so every git call below gets plain-output overrides.
git(){ command git -c color.ui=never -c color.grep=never -c grep.column=false -c log.showRoot=true "$@"; }

ALLOW_MARKER="scan-secrets:allow"
FINDINGS=0
SEEN=$'\n'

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

# Machine-specific content that is wrong in tracked dotfiles. Not applied to --history
# (old commits legitimately contain it) or --path (private files do too).
read -r -d '' HYGIENE_RULES <<'EOF' || true
hardcoded-home-path@@/Users/[A-Za-z0-9._-]+/
EOF

# A netrc entry may put machine, login and password on separate lines, which no single-line
# rule above can see. A file that has all three tokens is reported at each password token;
# values containing placeholder characters (<token>, $VAR, %s, {{ }}) are not.
NETRC_MACHINE='(^|[[:space:]])machine[[:space:]]+[^[:space:]]+'
NETRC_LOGIN='(^|[[:space:]])login[[:space:]]+[^[:space:]]+'
NETRC_PASSWORD="(^|[[:space:]])password[[:space:]]+[^<>\$%{}[:space:]\"'\`]+"

usage(){ awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"; }

fail_scan(){ printf 'scan-secrets: %s\n' "$*" >&2; exit 2; }

# report <location> <label>: print a finding once per location and rule.
report(){
  local key="$1 [$2]"
  if [[ "$SEEN" == *$'\n'"$key"$'\n'* ]]; then return 0; fi
  SEEN="$SEEN$key"$'\n'
  printf '  %s\n' "$key"
  FINDINGS=$((FINDINGS + 1))
}

# hit_location <git grep hit> <cut fields>: "file:line", or "<short sha> file:line" for a commit.
hit_location(){
  local location
  location="$(printf '%s' "$1" | cut -d: -f"$2")"
  if [[ "$2" == 1-3 ]]; then location="${location:0:8} ${location#*:}"; fi
  printf '%s' "$location"
}

# scan_rule <label> <regex> <cut fields> [git grep args...]: report file:line for every
# match that lacks the allow marker. git grep status 1 means no match; above 1 is an error.
# Binary files are searched as text (-a) so a credential cannot hide in one; tr drops the NUL
# bytes that bash would otherwise warn about, and only the location is ever printed.
scan_rule(){
  local label="$1" regex="$2" fields="$3" flags="-naE" out hit rc=0
  shift 3
  case "$label" in i:*) flags="-naEi"; label="${label#i:}" ;; esac
  out="$(git grep "$flags" -e "$regex" "$@" 2>/dev/null | tr -d '\0')" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "git grep failed for rule '$label' (invalid pattern or git error)" ;;
  esac
  while IFS= read -r hit; do
    if [[ "$hit" == *"$ALLOW_MARKER"* ]]; then continue; fi
    report "$(hit_location "$hit" "$fields")" "$label"
  done <<< "$out"
}

# scan_netrc_split <cut fields> [git grep args...]: --all-match keeps only files that have a
# machine, a login and a password token, and prints every such line, so only the password
# lines are reported.
scan_netrc_split(){
  local fields="$1" out hit content rc=0
  shift
  out="$(git grep -naE --all-match -e "$NETRC_MACHINE" -e "$NETRC_LOGIN" -e "$NETRC_PASSWORD" "$@" 2>/dev/null | tr -d '\0')" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "git grep failed for rule 'netrc-password' (invalid pattern or git error)" ;;
  esac
  while IFS= read -r hit; do
    if [[ "$hit" == *"$ALLOW_MARKER"* ]]; then continue; fi
    content="$(printf '%s' "$hit" | cut -d: -f"$(( ${fields##*[,-]} + 1 ))-")"
    if grep -qE -e "$NETRC_PASSWORD" <<< "$content"; then
      report "$(hit_location "$hit" "$fields")" netrc-password
    fi
  done <<< "$out"
}

# apply_rules <rules> <cut fields> [git grep args...]
apply_rules(){
  local rules="$1" fields="$2" line
  shift 2
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then continue; fi
    scan_rule "${line%%@@*}" "${line#*@@}" "$fields" "$@"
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

# check_paths: read NUL-separated paths on stdin and report files that should never be committed.
check_paths(){
  local path
  while IFS= read -r -d '' path; do
    if [[ -n "$path" ]] && is_forbidden_path "$path"; then report "$path" "forbidden-filename"; fi
  done
}

# check_paths_from <command...>: the command prints NUL-separated paths. A failing command
# fails the scan; a process substitution would swallow its exit status and pass.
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

scan_tracked(){
  apply_rules "$SECRET_RULES" 1,2
  scan_netrc_split 1,2
  apply_rules "$HYGIENE_RULES" 1,2
  apply_rules "$(denylist_rules)" 1,2
  check_paths_from git ls-files -z
}

# The whole index is scanned, content and file names, which is what a commit will contain: a
# forbidden file committed earlier with the hooks bypassed stays in every later snapshot. Git
# points GIT_INDEX_FILE at the right index for partial commits, so it is left untouched.
scan_staged(){
  apply_rules "$SECRET_RULES" 1,2 --cached
  scan_netrc_split 1,2 --cached
  apply_rules "$HYGIENE_RULES" 1,2 --cached
  apply_rules "$(denylist_rules)" 1,2 --cached
  check_paths_from git ls-files -z
}

# Snapshots, not diffs: merges and renames are covered, and each commit is searched in full.
scan_commit_chunk(){
  apply_rules "$SECRET_RULES" 1-3 "$@"
  scan_netrc_split 1-3 "$@"
  apply_rules "$(denylist_rules)" 1-3 "$@"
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
  # -m lists a merge's own changes too, so a file added while resolving a merge is checked.
  check_paths_from git log -m --name-only --format= -z "${revs[@]}"
}

# file_matches <regex> <file>: succeeds when a line matches and fails when none does; any
# other grep status fails the scan.
file_matches(){
  local rc=0
  grep -qaE -e "$1" -- "$2" 2>/dev/null || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) fail_scan "grep failed on $2" ;;
  esac
}

# scan_netrc_split_file <file>: the --path counterpart of scan_netrc_split.
scan_netrc_split_file(){
  local file="$1" out hit rc=0
  if ! file_matches "$NETRC_MACHINE" "$file" || ! file_matches "$NETRC_LOGIN" "$file"; then return 0; fi
  out="$(grep -naE -e "$NETRC_PASSWORD" -- "$file" 2>/dev/null | tr -d '\0')" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "grep failed for rule 'netrc-password' on $file" ;;
  esac
  while IFS= read -r hit; do
    if [[ "$hit" == *"$ALLOW_MARKER"* ]]; then continue; fi
    report "$file:${hit%%:*}" netrc-password
  done <<< "$out"
}

scan_paths(){
  local file line label regex flags out hit rc
  for file in "$@"; do
    [[ -f "$file" ]] || continue
    while IFS= read -r line; do
      label="${line%%@@*}"
      regex="${line#*@@}"
      flags="-naE"
      case "$label" in i:*) flags="-naEi"; label="${label#i:}" ;; esac
      rc=0
      out="$(grep "$flags" -e "$regex" -- "$file" 2>/dev/null | tr -d '\0')" || rc=$?
      case "$rc" in
        0) ;;
        1) continue ;;
        *) fail_scan "grep failed for rule '$label' on $file" ;;
      esac
      while IFS= read -r hit; do
        if [[ "$hit" == *"$ALLOW_MARKER"* ]]; then continue; fi
        report "$file:${hit%%:*}" "$label"
      done <<< "$out"
    done <<< "$SECRET_RULES"
    scan_netrc_split_file "$file"
  done
}

main(){
  local mode="${1:---tracked}" top denylist
  if (( $# > 0 )); then shift; fi
  case "$mode" in
    -h|--help) usage; exit 0 ;;
    --path)
      (( $# > 0 )) || fail_scan "--path needs at least one file"
      scan_paths "$@"
      ;;
    --tracked|--staged|--history)
      top="$(git rev-parse --show-toplevel 2>/dev/null)" || fail_scan "not inside a git repository"
      denylist="${SCAN_SECRETS_DENYLIST:-$HOME/.config/dotfiles/denylist}"
      # A missing default file is normal. A path the caller named explicitly that does not
      # exist is a typo, and carrying on would silently skip the private-pattern check.
      if [[ -n "${SCAN_SECRETS_DENYLIST:-}" && ! -e "$denylist" ]]; then fail_scan "SCAN_SECRETS_DENYLIST points at $denylist, which does not exist"; fi
      if [[ -e "$denylist" && ! -r "$denylist" ]]; then fail_scan "cannot read the denylist $denylist"; fi
      cd "$top"
      "scan_${mode#--}" "$@"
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
