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
i:credential-assignment@@(pass(word|wd)|secret|token|api[_-]?key)["']?[[:space:]]*[:=][[:space:]]*["'][^"'$[:space:]]{12,}["']
i:credential-unquoted@@(pass(word|wd)|secret|token|api[_-]?key)["']?[[:space:]]*[:=][[:space:]]*[A-Za-z_.+/=-]*[0-9][A-Za-z0-9+/=_.-]{14,}
jwt@@eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}
i:bearer-token@@bearer[[:space:]]+[A-Za-z0-9._~+/=-]{20,}
i:azure-id-assignment@@(tenant|subscription|client)[_-]?id["']?[[:space:]]*[:=][[:space:]]*["']?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}
EOF

# Machine-specific content that is wrong in tracked dotfiles. Not applied to --history
# (old commits legitimately contain it) or --path (private files do too).
read -r -d '' HYGIENE_RULES <<'EOF' || true
hardcoded-home-path@@/Users/[A-Za-z0-9._-]+/
EOF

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

# scan_rule <label> <regex> <cut fields> [git grep args...]: report file:line for every
# match that lacks the allow marker. git grep status 1 means no match; above 1 is an error.
scan_rule(){
  local label="$1" regex="$2" fields="$3" flags="-nIE" out hit location rc=0
  shift 3
  case "$label" in i:*) flags="-nIEi"; label="${label#i:}" ;; esac
  out="$(git grep "$flags" -e "$regex" "$@" 2>/dev/null)" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) fail_scan "git grep failed for rule '$label' (invalid pattern or git error)" ;;
  esac
  while IFS= read -r hit; do
    if [[ "$hit" == *"$ALLOW_MARKER"* ]]; then continue; fi
    location="$(printf '%s' "$hit" | cut -d: -f"$fields")"
    if [[ "$fields" == 1-3 ]]; then location="${location:0:8} ${location#*:}"; fi
    report "$location" "$label"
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
    .netrc|.npmrc|.pypirc|.env|.env.*) return 0 ;;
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
  apply_rules "$HYGIENE_RULES" 1,2
  apply_rules "$(denylist_rules)" 1,2
  check_paths_from git ls-files -z
}

# The whole index is scanned, which is what a commit will contain. Git points GIT_INDEX_FILE
# at the right index for partial commits, so it is left untouched.
scan_staged(){
  apply_rules "$SECRET_RULES" 1,2 --cached
  apply_rules "$HYGIENE_RULES" 1,2 --cached
  apply_rules "$(denylist_rules)" 1,2 --cached
  check_paths_from git diff --cached --name-only --diff-filter=ACMR -z
}

# Snapshots, not diffs: merges and renames are covered, and each commit is searched in full.
scan_commit_chunk(){
  apply_rules "$SECRET_RULES" 1-3 "$@"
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
  check_paths_from git log --name-only --format= -z "${revs[@]}"
}

scan_paths(){
  local file line label regex flags out hit rc
  for file in "$@"; do
    [[ -f "$file" ]] || continue
    while IFS= read -r line; do
      label="${line%%@@*}"
      regex="${line#*@@}"
      flags="-nIE"
      case "$label" in i:*) flags="-nIEi"; label="${label#i:}" ;; esac
      rc=0
      out="$(grep "$flags" -e "$regex" -- "$file" 2>/dev/null)" || rc=$?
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
