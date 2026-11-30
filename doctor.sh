#!/usr/bin/env bash
#
# doctor.sh - check this machine against the dotfiles. Read-only unless --fix is given.
#
# Usage:
#   ./doctor.sh          report problems; exit 1 when a check fails
#   ./doctor.sh --fix    also tighten permissions of credential files (chmod only)
#   ./doctor.sh --time   also time interactive zsh startup (opt-in: it runs your shell config)
#
# Run it after install.sh, and on a new Mac to confirm the setup is complete.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
# shellcheck source=helpers.sh
source "$SCRIPT_DIR/helpers.sh"

FIX=0
TIME=0
PASSED=0
WARNED=0
FAILED=0

pass(){ printf '  \033[32m✓\033[0m %s\n' "$*"; PASSED=$((PASSED + 1)); }
caution(){ printf '  \033[33m!\033[0m %s\n' "$*"; WARNED=$((WARNED + 1)); }
problem(){ printf '  \033[31m✗\033[0m %s\n' "$*"; FAILED=$((FAILED + 1)); }

usage(){ awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"; }

check_tools(){
  section "Tools"
  local bin
  for bin in git curl zsh jq; do
    if command -v "$bin" >/dev/null 2>&1; then pass "$bin"; else problem "$bin is required but missing"; fi
  done
  for bin in tmux nvim fzf rg shellcheck gh copilot; do
    if command -v "$bin" >/dev/null 2>&1; then pass "$bin"; else caution "$bin not found"; fi
  done
  if command -v bat >/dev/null 2>&1 || command -v batcat >/dev/null 2>&1; then pass bat; else caution "bat not found"; fi
}

# True when the file a symlink points to sits in a git clone and has uncommitted edits.
symlink_target_is_dirty(){
  local link_target dir changes
  link_target="$(readlink "$1")"
  dir="$(dirname "$link_target")"
  git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || return 1
  changes="$(git --no-optional-locks -C "$dir" status --porcelain --untracked-files=no -- "$(basename "$link_target")")" || return 1
  [[ -n "$changes" ]]
}

check_links(){
  section "Deployed files"
  local pair src dst current entry name kind target expected actual loaded
  for pair in "${LINKED_DOTFILES[@]}"; do
    src="$SCRIPT_DIR/${pair%%:*}"
    dst="$HOME/${pair#*:}"
    if [[ -L "$dst" ]]; then
      current="$(readlink "$dst")"
      if [[ "$current" == "$src" ]]; then pass "$dst links to this clone"; else caution "$dst links to $current, not this clone"; fi
    elif [[ -e "$dst" ]]; then
      caution "$dst is a regular file, not a link (install.sh backs it up and links it)"
    else
      caution "$dst is missing (run install.sh)"
    fi
  done
  for entry in "${WRAPPED_DOTFILES[@]}"; do
    name="${entry%%:*}"
    kind="${entry#*:}"
    target="$HOME/$name"
    if [[ -L "$target" && ! -e "$target" ]]; then
      caution "$target is a dangling symlink; run install.sh to replace it with a local file"
    elif [[ -L "$target" ]]; then
      if symlink_target_is_dirty "$target"; then
        problem "$target links into a clone with uncommitted edits: a tool wrote through the symlink, and a commit could publish them. Move the lines to the local layer (~/.zshrc.local, or ~/.gitconfig after conversion), then git checkout -- $name in that clone"
      else
        caution "$target is a symlink into the repo; run install.sh to turn it into a local file"
      fi
    elif [[ -f "$target" ]]; then
      expected="$(managed_block "$kind" "$SCRIPT_DIR/$name")"
      actual="$(awk -v b="$WRAPPER_BEGIN" -v e="$WRAPPER_END" '$0 == b { p = 1 } p { print } $0 == e { p = 0 }' "$target")"
      if [[ -z "$actual" ]]; then
        caution "$target has no managed block (run install.sh)"
      elif [[ "$actual" == "$expected" ]]; then
        pass "$target loads $name from this clone"
      else
        loaded="$(managed_block_target "$kind" "$target")" || loaded=""
        if [[ -n "$loaded" && -f "$loaded" ]]; then
          caution "$target loads $name from another clone that still exists ($loaded); DOTFILES_FORCE=1 ./install.sh loads this one instead"
        else
          caution "$target loads $name from a clone that is gone (run install.sh to refresh)"
        fi
      fi
    else
      caution "$target is missing (run install.sh)"
    fi
  done
  if [[ -f "$HOME/.zshrc.local" ]]; then pass ".zshrc.local present"; else caution ".zshrc.local missing (install.sh creates it from .zshrc.local.example)"; fi
}

check_repo(){
  section "Repository safety"
  local hooks denylist scan_status=0
  (cd "$SCRIPT_DIR" && ./scan-secrets.sh --tracked >/dev/null 2>&1) || scan_status=$?
  case "$scan_status" in
    0) pass "no credentials or machine-specific paths in tracked files" ;;
    1) problem "scan-secrets.sh --tracked reports findings; run it to see where" ;;
    *) problem "scan-secrets.sh could not run (exit $scan_status)" ;;
  esac
  hooks="$(git -C "$SCRIPT_DIR" config --local --get core.hooksPath 2>/dev/null || true)"
  if [[ "$hooks" == .githooks ]]; then pass "git hooks enabled"; else caution "git hooks not enabled (make hooks)"; fi
  denylist="${SCAN_SECRETS_DENYLIST:-$HOME/.config/dotfiles/denylist}"
  if [[ -f "$denylist" ]]; then
    pass "private-pattern denylist present"
  else
    caution "no private-pattern denylist at $denylist: internal hostnames and similar are not checked (restore it from the private overlay, or see README, Safety)"
  fi
}

# check_mode <path> <description> <preferred mode> [other accepted modes...]
# Failures are reported with MODE_REPORT (default: problem).
check_mode(){
  local path="$1" description="$2" preferred="$3" mode accepted report="${MODE_REPORT:-problem}"
  shift 2
  [[ -e "$path" || -L "$path" ]] || return 0
  if [[ -L "$path" ]]; then
    caution "$description is a symlink; verify its target is mode $preferred"
    return 0
  fi
  mode="$(file_mode "$path")"
  for accepted in "$@"; do
    if [[ "$mode" == "$accepted" ]]; then pass "$description ($mode)"; return 0; fi
  done
  if (( FIX )) && secure_file "$path" "$preferred" >/dev/null; then
    pass "$description fixed to $preferred (was $mode)"
    return 0
  fi
  "$report" "$description is mode $mode, expected $preferred: chmod $preferred $path"
}

check_ssh_identities(){
  local config="$HOME/.ssh/config" line path
  [[ -f "$config" ]] || return 0
  while IFS= read -r line; do
    path="$(printf '%s' "$line" | sed -nE 's/^[[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+"?([^"[:space:]]+)"?.*/\1/p')"
    [[ -n "$path" ]] || continue
    case "$path" in *%*) continue ;; esac
    path="${path/#\~/$HOME}"
    if [[ -e "$path" ]]; then
      pass "ssh IdentityFile $path exists"
    else
      caution "ssh config IdentityFile $path does not exist (ssh quietly falls back to default keys)"
    fi
  done < "$config"
}

check_credentials(){
  section "Credential files"
  local key
  check_mode "$HOME/.netrc" ".netrc" 600 600 400
  if [[ -f "$HOME/.npmrc" ]] && grep -q '_auth' "$HOME/.npmrc"; then check_mode "$HOME/.npmrc" ".npmrc (holds an auth token)" 600 600 400; fi
  check_mode "$HOME/.ssh" ".ssh" 700 700
  for key in "$HOME"/.ssh/*; do
    [[ -f "$key" && ! -L "$key" ]] || continue
    case "$key" in *.pub|*/known_hosts*|*/config*|*/authorized_keys*) continue ;; esac
    if head -c 11 "$key" 2>/dev/null | grep -q -- '-----BEGIN'; then
      check_mode "$key" "private key $(basename "$key")" 600 600 400
    fi
  done
  MODE_REPORT=caution check_mode "$HOME/.zshrc.local" ".zshrc.local" 600 600 400
  check_mode "$HOME/.copilot/mcp-config.json" ".copilot/mcp-config.json" 600 600 400
  check_ssh_identities
}

check_shell(){
  section "Shell"
  if [[ -f "$HOME/.oh-my-zsh/oh-my-zsh.sh" ]]; then pass "Oh My Zsh installed"; else problem "Oh My Zsh missing (run install.sh)"; fi
  if [[ -e "$HOME/.oh-my-zsh/custom/themes/spaceship.zsh-theme" ]]; then pass "Spaceship theme installed"; else caution "Spaceship theme missing (run install.sh)"; fi
  if (( TIME )); then measure_startup; fi
}

measure_startup(){
  local t median_ms times=()
  TIMEFORMAT=%R
  for _ in 1 2 3 4 5; do
    t="$( { time zsh -i -c exit >/dev/null 2>&1; } 2>&1 )"
    times+=("$t")
  done
  median_ms="$(printf '%s\n' "${times[@]}" | sort -n | sed -n 3p | awk '{ printf "%.0f", $1 * 1000 }')"
  if (( median_ms > 300 )); then
    caution "interactive zsh startup takes about ${median_ms} ms (median of 5); profile with zprof"
  else
    pass "interactive zsh startup takes about ${median_ms} ms (median of 5)"
  fi
}

main(){
  local arg
  for arg in "$@"; do
    case "$arg" in
      --fix)  FIX=1 ;;
      --time) TIME=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; exit 2 ;;
    esac
  done
  init_homebrew || true
  check_tools
  check_links
  check_repo
  check_credentials
  check_shell
  printf '\n%d passed, %d to review, %d problem(s)\n' "$PASSED" "$WARNED" "$FAILED"
  (( FAILED == 0 ))
}

main "$@"
