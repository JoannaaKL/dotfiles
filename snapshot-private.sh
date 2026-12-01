#!/usr/bin/env bash
#
# snapshot-private.sh - copy this Mac's non-secret local files into a private overlay.
#
# The overlay (default ~/.dotfiles-private, override with DOTFILES_PRIVATE) is a PRIVATE git
# repo you create. On a new Mac, install.sh restores its home/ tree into $HOME without
# overwriting anything, and runs its Brewfile. Nothing is committed or pushed for you.
#
# Usage:
#   ./snapshot-private.sh [--dry-run] [--with-skills]
#
#   --dry-run      show what would be copied
#   --with-skills  also copy ~/.copilot/skills directories this repo does not track
#
# Only files that pass the credential rules of scan-secrets.sh are copied. Symlinks are skipped,
# and nothing is written through a symlink inside the overlay. Keys, tokens and password
# stores never belong here: keep them in a password manager (for example 1Password), including
# the SSH keys behind ~/.ssh/config.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
# shellcheck source=helpers.sh
source "$SCRIPT_DIR/helpers.sh"

DRY_RUN=0
WITH_SKILLS=0
COPIED=0
SKIPPED=0
COPIED_RELS=()

# Paths relative to $HOME. Add your own here if you need more. The denylist holds private
# patterns (internal hostnames) that scan-secrets.sh checks for, so it is carried along: a new
# Mac without it would silently stop checking for them.
SNAPSHOT_FILES=(
  .zshrc
  .zshrc.local
  .zshenv
  .zprofile
  .gitconfig
  .npmrc
  .ssh/config
  .config/gh/config.yml
  .config/atuin/config.toml
  .config/dotfiles/denylist
)

usage(){ awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"; }

# inside_repo <path> <repository>: true when the path is the repository or below it. Directories
# are compared with -ef (same device and inode), because on a case-insensitive volume, the macOS
# default, a differently cased spelling of the same path is not the same string.
inside_repo(){
  local candidate="$1" repository="$2"
  while :; do
    if [[ -e "$candidate" && "$candidate" -ef "$repository" ]]; then return 0; fi
    if [[ "$candidate" == / || "$candidate" == . ]]; then return 1; fi
    candidate="$(dirname "$candidate")"
  done
}

# copy_if_clean <source file> <destination file>
copy_if_clean(){
  local source_file="$1" dest_file="$2" findings link
  if [[ -L "$source_file" ]]; then
    warn "Skipping $source_file: it is a symlink (run install.sh to convert it first)"
    SKIPPED=$((SKIPPED + 1))
    return 0
  fi
  # cp follows a symlink at the destination or in its parents, which could write this
  # machine's files into a public checkout or over an unrelated file.
  if link="$(symlink_below "$DEST" "${dest_file#"$DEST"/}")"; then
    warn "Skipping $source_file: $link is a symlink, so the copy could land outside the overlay"
    SKIPPED=$((SKIPPED + 1))
    return 0
  fi
  if findings="$("$SCRIPT_DIR/scan-secrets.sh" --path "$source_file" 2>&1)"; then
    :
  else
    warn "Skipping $source_file: it looks like it holds a credential"
    printf '%s\n' "$findings" | sed -n '/^  /p'
    SKIPPED=$((SKIPPED + 1))
    return 0
  fi
  if (( DRY_RUN )); then
    log "Would copy $source_file"
  else
    mkdir -p "$(dirname "$dest_file")"
    cp -p "$source_file" "$dest_file"
    log "Copied $source_file"
  fi
  COPIED_RELS+=("${dest_file#"$DEST"/}")
  COPIED=$((COPIED + 1))
}

# unignore_copied: a global ignore file (the one this repo ships lists .zshrc.local) would make
# a plain "git add -A" in the overlay skip files that were just copied, and a wiped Mac would
# lose them. An exception per file in the overlay's own .gitignore outranks core.excludesFile
# and travels with the repository. A symlinked .gitignore is never written through.
unignore_copied(){
  local rel rc ignore_file="$DEST/.gitignore"
  (( ${#COPIED_RELS[@]} > 0 )) || return 0
  for rel in "${COPIED_RELS[@]}"; do
    rc=0
    git -C "$DEST" check-ignore -q -- "$rel" || rc=$?
    case "$rc" in
      1) continue ;;
      0) ;;
      *) warn "Could not check whether $rel is ignored in $DEST"; continue ;;
    esac
    if [[ -L "$ignore_file" ]]; then
      warn "$rel is ignored in $DEST and $ignore_file is a symlink, so no exception was written; add the file with: git -C '$DEST' add -f '$rel'"
      continue
    fi
    if [[ ! -f "$ignore_file" ]]; then
      printf '# Written by snapshot-private.sh: a global ignore file must not hide files this overlay carries.\n' > "$ignore_file"
    fi
    if ! grep -qxF "!/$rel" "$ignore_file"; then
      # An existing file may not end in a newline; appending would glue the exception onto its last rule.
      if [[ -s "$ignore_file" && -n "$(tail -c 1 "$ignore_file")" ]]; then printf '\n' >> "$ignore_file"; fi
      printf '!/%s\n' "$rel" >> "$ignore_file"
    fi
    rc=0
    git -C "$DEST" check-ignore -q -- "$rel" || rc=$?
    if (( rc == 0 )); then
      warn "$rel is still ignored in $DEST (a parent directory is excluded); add it with: git -C '$DEST' add -f '$rel'"
    else
      log "Un-ignored $rel in the overlay (a global ignore file lists it)"
    fi
  done
}

# refreshed <path relative to the overlay>: this run copied it, or with --dry-run would have.
refreshed(){
  local want="$1" rel
  (( ${#COPIED_RELS[@]} > 0 )) || return 1
  for rel in "${COPIED_RELS[@]}"; do
    if [[ "$rel" == "$want" ]]; then return 0; fi
  done
  return 1
}

# report_stale: the snapshot only adds and updates files, so an overlay file whose source is
# gone, became a symlink or was skipped above would be restored onto the next Mac as it was.
# It is listed and never deleted, because the overlay may hold the only other copy.
report_stale(){
  local rel file
  for rel in "${SNAPSHOT_FILES[@]}"; do
    [[ -e "$DEST/home/$rel" || -L "$DEST/home/$rel" ]] || continue
    if ! refreshed "home/$rel"; then
      warn "Not refreshed: $DEST/home/$rel is in the overlay but this run did not copy it (its source is missing or was skipped above). If it is obsolete, delete it from the overlay and commit the removal."
    fi
  done
  if (( WITH_SKILLS )) && [[ -d "$DEST/home/.copilot/skills" ]]; then
    while IFS= read -r -d '' file; do
      if ! refreshed "${file#"$DEST"/}"; then
        warn "Not refreshed: $file is in the overlay but this run did not copy it (the skill file is gone here or was skipped above). If it is obsolete, delete it from the overlay and commit the removal."
      fi
    done < <(find "$DEST/home/.copilot/skills" -type f -print0)
  fi
}

snapshot_files(){
  local rel
  for rel in "${SNAPSHOT_FILES[@]}"; do
    [[ -f "$HOME/$rel" || -L "$HOME/$rel" ]] || continue
    copy_if_clean "$HOME/$rel" "$DEST/home/$rel"
  done
}

snapshot_skills(){
  local skills_dir="$HOME/.copilot/skills" skill name file
  [[ -d "$skills_dir" ]] || return 0
  for skill in "$skills_dir"/*/; do
    [[ -d "$skill" ]] || continue
    name="$(basename "$skill")"
    if [[ -d "$SCRIPT_DIR/.copilot/skills/$name" ]]; then continue; fi
    while IFS= read -r -d '' file; do
      copy_if_clean "$file" "$DEST/home/.copilot/skills/${file#"$skills_dir"/}"
    done < <(find "$skill" -type f -print0)
  done
}

snapshot_brewfile(){
  command -v brew >/dev/null 2>&1 || return 0
  if [[ -L "$DEST/Brewfile" ]]; then
    warn "Skipping the Brewfile: $DEST/Brewfile is a symlink, so the dump could overwrite its target"
    return 0
  fi
  if (( DRY_RUN )); then
    log "Would write $DEST/Brewfile with brew bundle dump"
    return 0
  fi
  brew bundle dump --force --describe --file="$DEST/Brewfile" >/dev/null
  log "Wrote $DEST/Brewfile (taps, formulae and casks installed here)"
}

main(){
  local arg repo_physical link
  for arg in "$@"; do
    case "$arg" in
      --dry-run)     DRY_RUN=1 ;;
      --with-skills) WITH_SKILLS=1 ;;
      -h|--help)     usage; exit 0 ;;
      *)             usage >&2; exit 2 ;;
    esac
  done
  init_homebrew || true
  repo_physical="$(cd "$SCRIPT_DIR" && pwd -P)"
  DEST="$(physical_path "$(private_overlay_dir)")" || exit 1
  if inside_repo "$DEST" "$repo_physical"; then
    err "$DEST is inside the public dotfiles repo ($repo_physical); choose a separate private location"
    exit 1
  fi
  if link="$(symlink_below "$DEST" home)"; then
    err "$link is a symlink; the overlay's home/ must be a real directory inside $DEST"
    exit 1
  fi
  section "Snapshot into $DEST"
  if (( ! DRY_RUN )); then
    mkdir -p "$DEST/home"
    if [[ ! -d "$DEST/.git" ]]; then git -C "$DEST" init -q && log "Initialised a git repo in $DEST (keep it PRIVATE)"; fi
  fi
  snapshot_files
  if (( WITH_SKILLS )); then snapshot_skills; fi
  snapshot_brewfile
  if (( ! DRY_RUN )); then unignore_copied; fi
  report_stale
  log "$COPIED file(s) copied, $SKIPPED skipped"
  if (( ! DRY_RUN )); then
    log "Review: git -C '$DEST' status && git -C '$DEST' diff"
    log "Then commit and push to a PRIVATE repository, for example: gh repo create dotfiles-private --private --source '$DEST' --push"
  fi
}

main "$@"
