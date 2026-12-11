#!/usr/bin/env bash
#
# Shared helpers for install.sh, install-themes.sh, doctor.sh, snapshot-private.sh and the tests.
# The caller sets `set -euo pipefail`, IFS and SCRIPT_DIR (the dotfiles clone). Runs on macOS
# bash 3.2 and Linux.

ALREADY_INSTALLED_MSG="is already installed"

log(){ printf "\033[1;34m[dotfiles]\033[0m %s\n" "$*"; }
warn(){ printf "\033[1;33m[warn]\033[0m %s\n" "$*"; }
err(){ printf "\033[1;31m[err]\033[0m %s\n" "$*" >&2; }
section(){ printf "\n\033[1;32m== %s ==\033[0m\n" "$*"; }
words(){ local IFS=' '; printf '%s' "$*"; }
print_usage(){ awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$0"; }

# "<path in repo>:<path in $HOME>". The global ignore file is ~/.gitignore (core.excludesfile).
# shellcheck disable=SC2034  # Read by the scripts that source this file.
LINKED_DOTFILES=(
  ".gitmessage:.gitmessage"
  ".gitignore_global:.gitignore"
  ".tmux.conf:.tmux.conf"
  ".spaceship.zsh:.spaceship.zsh"
)
# "<name>:<kind>": local files in $HOME that load the shared file, so tools write locally.
# shellcheck disable=SC2034
WRAPPED_DOTFILES=(".zshrc:zsh" ".gitconfig:git")
# "<path in repo>:<path in $HOME>" links made by older versions, removed if they point into this clone.
# shellcheck disable=SC2034
RETIRED_LINKS=(
  ".gitignore:.gitignore"
  "sparse-checkout.sh:bin/sparse-checkout.sh"
  ".local/bin/catchup:.local/bin/catchup"
  ".local/bin/pr-review:.local/bin/pr-review"
  ".local/bin/pr-address-feedback:.local/bin/pr-address-feedback"
  ".local/bin/pr-review-loop:.local/bin/pr-review-loop"
  ".local/lib/pr-review-lib.sh:.local/lib/pr-review-lib.sh"
  ".copilot/skills/catchup/SKILL.md:.copilot/skills/catchup/SKILL.md"
  ".copilot/skills/multi-model-pr-loop/SKILL.md:.copilot/skills/multi-model-pr-loop/SKILL.md"
  ".copilot/skills/pr-review-loop/SKILL.md:.copilot/skills/pr-review-loop/SKILL.md"
)
# "<command>:<package>:<required|optional>", installed with Homebrew on macOS and apt on Linux.
# shellcheck disable=SC2034
DEPENDENCIES=(
  "git:git:required"
  "curl:curl:required"
  "zsh:zsh:required"
  "jq:jq:required"
  "gh:gh:optional"
  "tmux:tmux:optional"
  "nvim:neovim:optional"
  "fzf:fzf:optional"
  "bat:bat:optional"
  "rg:ripgrep:optional"
  "shellcheck:shellcheck:optional"
  "unzip:unzip:optional"
)

# ------------- Platform -------------
is_macos(){ [[ "$(uname -s)" == Darwin ]]; }

# Debian and Ubuntu name the bat binary batcat.
has_command(){
  command -v "$1" >/dev/null 2>&1 && return 0
  [[ "$1" == bat ]] && command -v batcat >/dev/null 2>&1
}

# A fresh shell may not have Homebrew on PATH yet.
init_homebrew(){
  has_command brew && return 0
  local prefix
  for prefix in /opt/homebrew /usr/local /home/linuxbrew/.linuxbrew; do
    if [[ -f "$prefix/bin/brew" && -x "$prefix/bin/brew" ]]; then
      export PATH="$prefix/bin:$prefix/sbin:$PATH"
      return 0
    fi
  done
  return 1
}

require_homebrew(){
  init_homebrew && return 0
  err "Homebrew is required but brew was not found. See https://brew.sh for installation and PATH setup."
  return 1
}

# require_tools <command...>: exit when one is missing.
require_tools(){
  local c
  for c in "$@"; do
    has_command "$c" && continue
    err "Missing required tool: $c"
    if is_macos; then err "  Install the Xcode Command Line Tools: xcode-select --install"; fi
    exit 1
  done
}

has_git_email(){ git config --global --includes --get user.email >/dev/null 2>&1; }

# Through a legacy ~/.gitconfig symlink, git config --global would write into the public clone.
git_email_hint(){
  local cmd='git config --global user.email "you@example.com"'
  if [[ -L "$HOME/.gitconfig" ]]; then
    printf 'once ~/.gitconfig is a local file (run install.sh), set it with: %s' "$cmd"
  else
    printf 'set it locally with: %s' "$cmd"
  fi
}

has_nerd_font(){
  local dir dirs=("$HOME/.local/share/fonts")
  if is_macos; then dirs=("$HOME/Library/Fonts" /Library/Fonts); fi
  for dir in "${dirs[@]}"; do
    if [[ -n "$(find -L "$dir" -type f -iname '*Meslo*Nerd*Font*.[ot]tf' -print -quit 2>/dev/null)" ]]; then return 0; fi
  done
  return 1
}

# ------------- Files -------------
file_mode(){ stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# aside_path <path> <tag>: <path>.<tag>.<timestamp>, for backups and moved-aside directories.
aside_path(){ printf '%s.%s.%s' "$1" "$2" "$(date +%Y%m%d%H%M%S)"; }

ensure_trailing_newline(){
  if [[ -s "$1" && -n "$(tail -c 1 "$1")" ]]; then printf '\n' >> "$1"; fi
}

# git_file_changes <dir> <file>: porcelain status of a tracked file; fails when git cannot tell.
git_file_changes(){
  git -C "$1" rev-parse --git-dir >/dev/null 2>&1 || return 1
  git --no-optional-locks -C "$1" status --porcelain --untracked-files=no -- "$2"
}

# secure_file <path> [mode]: symlinks are left alone so an unexpected target is never changed.
secure_file(){
  local path="$1" mode="${2:-600}"
  [[ -e "$path" || -L "$path" ]] || return 0
  if [[ -L "$path" ]]; then
    warn "$path is a symlink; not changing permissions (check that its target is mode $mode)"
    return 0
  fi
  [[ "$(file_mode "$path")" == "$mode" ]] && return 0
  chmod "$mode" "$path" || { err "Could not chmod $mode $path"; return 1; }
  log "Set $path to mode $mode"
}

# safe_link <source> <target>: link target -> source. A regular file is backed up first; a link
# to somewhere else is left alone unless DOTFILES_FORCE=1.
safe_link(){
  local source_path="$1" target_path="$2" current backup
  [[ -e "$source_path" ]] || { warn "Skipping missing $source_path"; return 0; }
  if [[ -L "$target_path" ]]; then
    current="$(readlink "$target_path")"
    if [[ "$current" == "$source_path" ]]; then
      log "$(basename "$target_path") already linked"
      return 0
    fi
    if [[ -e "$target_path" && "${DOTFILES_FORCE:-}" != 1 ]]; then
      warn "$target_path already links to $current; leaving it (DOTFILES_FORCE=1 to repoint)"
      return 0
    fi
  elif [[ -e "$target_path" ]]; then
    backup="$(aside_path "$target_path" bak)"
    mv "$target_path" "$backup" || { err "Could not back up $target_path; leaving it"; return 1; }
    log "Backed up $target_path -> $backup"
  fi
  mkdir -p "$(dirname "$target_path")"
  ln -sfn "$source_path" "$target_path"
  log "Linked $target_path -> $source_path"
}

remove_retired_links(){
  local pair link
  for pair in "${RETIRED_LINKS[@]}"; do
    link="$HOME/${pair#*:}"
    if [[ ! -L "$link" || "$(readlink "$link")" != "$SCRIPT_DIR/${pair%%:*}" ]]; then continue; fi
    rm -f "$link"
    log "Removed retired link $link"
    if [[ "$link" == */SKILL.md ]]; then rmdir "$(dirname "$link")" 2>/dev/null || true; fi
  done
}

# ------------- Local wrapper files (~/.zshrc, ~/.gitconfig) -------------
WRAPPER_BEGIN="# >>> dotfiles (managed) >>>"
WRAPPER_END="# <<< dotfiles (managed) <<<"

# wrapper_ref <kind> <absolute path>: paths under $HOME stay relative to it, so the wrapper
# survives a different home directory.
wrapper_ref(){
  local kind="$1" path="$2"
  case "$path" in
    *\"*|*\$*|*\`*|*\\*) err "Unsupported character in path: $path"; return 1 ;;
  esac
  if [[ "$path" == "$HOME"/* ]]; then
    if [[ "$kind" == zsh ]]; then
      # shellcheck disable=SC2016  # $HOME must reach ~/.zshrc literally.
      printf '$HOME/%s' "${path#"$HOME"/}"
    else
      # shellcheck disable=SC2088  # git expands the literal ~ in include paths.
      printf '~/%s' "${path#"$HOME"/}"
    fi
  else
    printf '%s' "$path"
  fi
}

# managed_block <kind> <absolute path of the shared file>
managed_block(){
  local kind="$1" ref
  ref="$(wrapper_ref "$kind" "$2")" || return 1
  printf '%s\n' "$WRAPPER_BEGIN"
  case "$kind" in
    zsh)
      printf '# Shared config lives in the dotfiles repo; edit it there, not here.\n'
      printf 'if [[ -r "%s" ]]; then source "%s"; else print -u2 "dotfiles: %s not found; run install.sh from your clone"; fi\n' "$ref" "$ref" "$ref"
      ;;
    git)
      # Quoted so a '#' or ';' in the clone path does not start a comment.
      printf '[include]\n\tpath = "%s"\n' "$ref"
      ;;
  esac
  printf '%s\n' "$WRAPPER_END"
}

# True when the file has exactly one BEGIN and one END marker, in that order.
has_managed_block(){
  local begin_line end_line
  [[ "$(grep -cxF "$WRAPPER_BEGIN" "$1" || true)" == 1 && "$(grep -cxF "$WRAPPER_END" "$1" || true)" == 1 ]] || return 1
  begin_line="$(grep -nxF "$WRAPPER_BEGIN" "$1" | cut -d: -f1)"
  end_line="$(grep -nxF "$WRAPPER_END" "$1" | cut -d: -f1)"
  (( begin_line < end_line ))
}

# managed_block_target <kind> <file>: the shared file the block loads, with $HOME and ~
# expanded, or nothing when it cannot be read or is commented out.
managed_block_target(){
  local kind="$1" file="$2" lead ref
  # shellcheck disable=SC2016,SC2088  # The block stores a literal $HOME or ~.
  local home_var='$HOME/' tilde='~/'
  case "$kind" in
    zsh) lead='if [[ -r "' ;;
    git) lead='path = "' ;;
    *)   return 0 ;;
  esac
  ref="$(LEAD="$lead" awk -v begin="$WRAPPER_BEGIN" -v end="$WRAPPER_END" '
    $0 == begin { inside = 1; next }
    $0 == end   { inside = 0 }
    inside && /^[[:space:]]*[#;]/ { next }
    inside && (i = index($0, ENVIRON["LEAD"])) {
      rest = substr($0, i + length(ENVIRON["LEAD"]))
      j = index(rest, "\"")
      if (j > 0) { print substr(rest, 1, j - 1); exit }
    }
  ' "$file")" || return 0
  case "$ref" in
    "$home_var"*) ref="$HOME/${ref#"$home_var"}" ;;
    "$tilde"*)    ref="$HOME/${ref#"$tilde"}" ;;
  esac
  printf '%s' "$ref"
}

# replace_managed_block <file> <block>: prints "unchanged" without writing when the block is
# current, else backs the file up, renames a complete copy over it and prints "refreshed".
# Callers use a command substitution, where errexit does not apply, so every step is checked.
replace_managed_block(){
  local file="$1" block="$2" tmp backup mode
  tmp="$(mktemp "${file}.XXXXXX")" || { err "Could not create a temporary file next to $file; leaving it unchanged"; return 1; }
  if ! BLOCK="$block" awk -v begin="$WRAPPER_BEGIN" -v end="$WRAPPER_END" '
    $0 == begin { print ENVIRON["BLOCK"]; skipping = 1; next }
    $0 == end   { skipping = 0; next }
    !skipping   { print }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    err "Could not build the updated $file; leaving it unchanged"
    return 1
  fi
  if cmp -s "$tmp" "$file"; then
    rm -f "$tmp"
    printf 'unchanged'
    return 0
  fi
  if ! mode="$(file_mode "$file")" || ! chmod "$mode" "$tmp"; then
    rm -f "$tmp"
    err "Could not copy the mode of $file to its update; leaving it unchanged"
    return 1
  fi
  backup="$(aside_path "$file" bak)"
  if ! cp -p "$file" "$backup"; then
    rm -f "$tmp"
    err "Could not back up $file; leaving it unchanged"
    return 1
  fi
  if ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    err "Could not replace $file (the backup is $backup)"
    return 1
  fi
  printf 'refreshed'
}

write_wrapper(){
  local target="$1" kind="$2" block="$3"
  {
    printf '%s\n' "$block"
    if [[ "$kind" == zsh ]]; then
      printf '\n# Machine-local config. Tool installers may append below; this file is not tracked.\n'
    fi
  } > "$target"
}

# Unknown counts as not clean.
repo_file_is_clean(){
  local changes
  changes="$(git_file_changes "$SCRIPT_DIR" "$1")" && [[ -z "$changes" ]]
}

# wrap_local_file <name> <kind>: make ~/<name> a regular local file that loads $SCRIPT_DIR/<name>.
# Links elsewhere and links into a clone with local edits to <name> are left alone.
wrap_local_file(){
  local name="$1" kind="$2" target="$HOME/$1" shared="$SCRIPT_DIR/$1" block current backup result loaded
  [[ -f "$shared" ]] || { warn "Skipping missing $shared"; return 0; }
  block="$(managed_block "$kind" "$shared")" || return 1

  if [[ -L "$target" && ! -e "$target" ]]; then
    rm -f "$target"
    write_wrapper "$target" "$kind" "$block" || { err "Could not write $target"; return 1; }
    log "Replaced the dangling symlink $target with a local file"
    return 0
  fi

  if [[ -L "$target" ]]; then
    current="$(readlink "$target")"
    if [[ "$current" != "$shared" ]]; then
      warn "$target links to $current, not this clone; leaving it"
      return 0
    fi
    if ! repo_file_is_clean "$name"; then
      warn "$target links into this clone, which has local edits to $name."
      warn "  Move those edits to the local layer first, then: git -C '$SCRIPT_DIR' checkout -- $name && ./install.sh"
      return 0
    fi
    rm -f "$target"
    write_wrapper "$target" "$kind" "$block" || { err "Could not write $target"; return 1; }
    log "Converted $target from a symlink into a local file"
    return 0
  fi

  if [[ -e "$target" && ! -f "$target" ]]; then
    warn "$target is not a regular file; leaving it"
    return 0
  fi

  if [[ -f "$target" ]]; then
    if has_managed_block "$target"; then
      # A moved or deleted clone is followed; a second clone that still exists (maybe a worktree
      # that is deleted later) is not.
      loaded="$(managed_block_target "$kind" "$target")" || loaded=""
      if [[ -n "$loaded" && -f "$loaded" && ! "$loaded" -ef "$shared" && "${DOTFILES_FORCE:-}" != 1 ]]; then
        warn "$target loads $loaded, another clone that still exists; leaving it (DOTFILES_FORCE=1 ./install.sh loads $shared instead)"
        return 0
      fi
      result="$(replace_managed_block "$target" "$block")" || return 1
      log "Managed block in $target is $result"
      return 0
    fi
    if grep -qxF "$WRAPPER_BEGIN" "$target" || grep -qxF "$WRAPPER_END" "$target"; then
      warn "$target has malformed managed-block markers; leaving it. Fix or remove them, then re-run install.sh"
      return 0
    fi
    backup="$(aside_path "$target" bak)"
    cp -p "$target" "$backup" || { err "Could not back up $target; leaving it unchanged"; return 1; }
    if [[ "$kind" == git ]]; then
      { printf '%s\n' "$block"; cat "$backup"; } > "$target" || { err "Could not write $target (the original is kept at $backup)"; return 1; }
      log "Added the managed block to $target (original kept at $backup)"
    else
      write_wrapper "$target" "$kind" "$block" || { err "Could not write $target (the original is kept at $backup)"; return 1; }
      warn "Replaced $target (original kept at $backup); move anything you still need to ~/.zshrc.local"
    fi
    return 0
  fi

  write_wrapper "$target" "$kind" "$block" || { err "Could not write $target"; return 1; }
  log "Created $target"
}

# seed_local_file <template> <target>: create a mode 600 local file from a template, once.
seed_local_file(){
  local template="$1" target="$2"
  [[ -f "$template" ]] || return 0
  if [[ -e "$target" || -L "$target" ]]; then return 0; fi
  install -m 600 "$template" "$target"
  log "Created $target from $(basename "$template")"
}

# ------------- Credentials -------------
# Adds GOPROXY_NETRC_HOST (from ~/.zshrc.local) to ~/.netrc with $GITHUB_TOKEN. An existing
# entry is kept: the proxy needs a personal access token, not any token.
ensure_goproxy_netrc(){
  local netrc_path="${HOME}/.netrc" proxy_host="${GOPROXY_NETRC_HOST:-}"
  secure_file "$netrc_path" 600 || return 1
  if [[ -z "$proxy_host" ]]; then
    log "GOPROXY_NETRC_HOST not set; skipping goproxy netrc entry"
    return 0
  fi
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    log "GITHUB_TOKEN not set; skipping goproxy netrc entry"
    return 0
  fi
  if [[ -f "$netrc_path" ]] && grep -qF "$proxy_host" "$netrc_path"; then
    log "goproxy netrc entry detected; skipping update"
    return 0
  fi
  # secure_file skips symlinks, so a token appended through one could land in a looser file.
  if [[ -L "$netrc_path" ]]; then
    warn "$netrc_path is a symlink; not adding the goproxy entry (add it to the link target yourself)"
    return 0
  fi
  (
    umask 077
    ensure_trailing_newline "$netrc_path"
    printf 'machine %s login nobody password %s\n' "$proxy_host" "$GITHUB_TOKEN" >> "$netrc_path"
  )
  secure_file "$netrc_path" 600 || return 1
  log "goproxy netrc entry configured"
}

# ------------- Packages -------------
missing_packages(){
  local entry cmd pkg
  for entry in "${DEPENDENCIES[@]}"; do
    IFS=: read -r cmd pkg _ <<< "$entry"
    has_command "$cmd" || printf '%s\n' "$pkg"
  done
}

# install_missing <command...>: run the command with the packages whose command is missing.
install_missing(){
  local missing=() pkg
  while IFS= read -r pkg; do missing+=("$pkg"); done < <(missing_packages)
  if (( ${#missing[@]} == 0 )); then
    log "All base packages are installed"
    return 0
  fi
  "$@" "${missing[@]}"
}

# install_packages <installer> <package...>: one call for all, then one per package if that fails.
install_packages(){
  local installer="$1" pkg
  shift
  log "Installing $(words "$@")"
  "$installer" "$@" && return 0
  if (( $# == 1 )); then
    warn "Could not install $1; install it yourself"
    return 0
  fi
  warn "Installing them together failed; retrying one package at a time"
  for pkg in "$@"; do
    "$installer" "$pkg" || warn "Could not install $pkg; install it yourself"
  done
}

brew_install(){ brew install "$@"; }
apt_get_install(){ as_root apt-get install -y "$@"; }

ROOT_ACCESS=""
has_root_access(){
  if [[ -z "$ROOT_ACCESS" ]]; then
    ROOT_ACCESS=no
    if [[ "${EUID:-}" == 0 ]] || { has_command sudo && sudo -v; }; then
      ROOT_ACCESS=yes
    fi
  fi
  [[ "$ROOT_ACCESS" == yes ]]
}

as_root(){
  if [[ "${EUID:-}" == 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

APT_UPDATED=""
apt_install(){
  (( $# > 0 )) || return 0
  if ! has_command apt-get; then
    warn "apt-get not found; install $(words "$@") yourself"
    return 0
  fi
  if ! has_root_access; then
    err "Installing $(words "$@") needs root or sudo access; install them yourself or re-run as a user with sudo"
    return 0
  fi
  if [[ -z "$APT_UPDATED" ]]; then
    as_root apt-get update -y || warn "apt-get update failed; trying the install anyway"
    APT_UPDATED=1
  fi
  install_packages apt_get_install "$@"
}

macos_setup(){
  require_homebrew || return 1
  install_missing install_packages brew_install
  has_command copilot || brew install --cask copilot-cli \
    || warn "Could not install the Copilot CLI cask; install it yourself"
}

link_batcat(){
  local link="$HOME/.local/bin/bat"
  if command -v bat >/dev/null 2>&1 || ! has_command batcat || [[ -e "$link" || -L "$link" ]]; then return 0; fi
  mkdir -p "$HOME/.local/bin"
  ln -s "$(command -v batcat)" "$link"
}

apt_setup(){
  install_missing apt_install
  has_command gh || warn "gh is missing; install it from https://cli.github.com (the shared .gitconfig uses it as the git credential helper)"
  link_batcat
}

setup(){
  section "Packages"
  ensure_goproxy_netrc
  case "$(uname -s)" in
    Darwin) macos_setup ;;
    Linux)  apt_setup ;;
    *)      warn "Unsupported OS $(uname -s); skipping package installation" ;;
  esac
}

# ------------- Private overlay -------------
# A private repo (default ~/.dotfiles-private, made by snapshot-private.sh) whose home/ tree
# mirrors $HOME and whose Brewfile lists extra packages.
private_overlay_dir(){ printf '%s' "${DOTFILES_PRIVATE:-$HOME/.dotfiles-private}"; }

# physical_path <path>: absolute path with symlinks resolved, even when the tail does not exist
# yet. Paths with a ".." component are refused.
physical_path(){
  local path="$1" tail="" dir
  case "$path" in
    /*) ;;
    *)  path="$PWD/$path" ;;
  esac
  case "/$path/" in
    */../*) err "Refusing a path with a '..' component: $1"; return 1 ;;
  esac
  while [[ "$path" != / && "$path" == */ ]]; do path="${path%/}"; done
  while [[ ! -d "$path" ]]; do
    tail="/${path##*/}$tail"
    path="${path%/*}"
    if [[ -z "$path" ]]; then path=/; fi
  done
  dir="$(cd "$path" && pwd -P)"
  tail="${dir%/}$tail"
  printf '%s' "${tail:-/}"
}

# symlink_below <base> <relative path>: prints the first component of base/relative that is a
# symlink, or fails when there is none. Copying through one could write outside the tree.
symlink_below(){
  local current="$1" rest="$2" part
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    if [[ -z "$part" ]]; then continue; fi
    current="$current/$part"
    if [[ -L "$current" ]]; then printf '%s' "$current"; return 0; fi
  done
  return 1
}

# Copies overlay files into $HOME where nothing exists yet, owner-only, never through a symlink.
restore_private_overlay(){
  local overlay rel dest link count=0
  overlay="$(private_overlay_dir)"
  if [[ ! -d "$overlay/home" ]]; then
    log "No private overlay at $overlay (optional, see README)"
    return 0
  fi
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    dest="$HOME/$rel"
    if [[ -e "$dest" || -L "$dest" ]]; then
      log "Keeping existing $dest"
      continue
    fi
    if link="$(symlink_below "$HOME" "$rel")"; then
      warn "Skipping $dest: $link is a symlink"
      continue
    fi
    mkdir -p "$(dirname "$dest")"
    cp -p "$overlay/home/$rel" "$dest"
    if [[ -x "$overlay/home/$rel" ]]; then chmod 700 "$dest"; else chmod 600 "$dest"; fi
    count=$((count + 1))
    log "Restored $dest"
  done < <(cd "$overlay/home" && find . -type f -print0)
  if [[ -d "$HOME/.ssh" ]]; then secure_file "$HOME/.ssh" 700; fi
  log "Restored $count file(s) from $overlay"
}

# A long overlay Brewfile may hold a stale entry, so a failure only warns.
install_overlay_packages(){
  local file
  file="$(private_overlay_dir)/Brewfile"
  [[ -f "$file" ]] || return 0
  section "Installing packages from the private overlay"
  require_homebrew || return 0
  if brew bundle check --no-upgrade --file="$file" >/dev/null 2>&1; then
    log "Everything in $file $ALREADY_INSTALLED_MSG"
    return 0
  fi
  brew bundle --no-upgrade --file="$file" \
    || warn "The overlay Brewfile reported failures; re-run: brew bundle --no-upgrade --file='$file'"
}

# ------------- Git hooks -------------
# Never overrides an existing core.hooksPath or hides custom hooks in .git/hooks.
enable_git_hooks(){
  [[ -d "$SCRIPT_DIR/.githooks" ]] || return 0
  git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1 || return 0
  local current hooks_dir hook
  current="$(git -C "$SCRIPT_DIR" config --get core.hooksPath || true)"
  if [[ "$current" == .githooks ]]; then
    log "Git hooks already enabled"
    return 0
  fi
  if [[ -n "$current" ]]; then
    warn "core.hooksPath is already $current; not enabling .githooks"
    return 0
  fi
  hooks_dir="$(git -C "$SCRIPT_DIR" rev-parse --path-format=absolute --git-path hooks 2>/dev/null || true)"
  if [[ -n "$hooks_dir" ]]; then
    for hook in "$hooks_dir"/*; do
      if [[ -f "$hook" && "$hook" != *.sample ]]; then
        warn "Custom git hook $(basename "$hook") exists; not enabling .githooks (it would be bypassed)"
        return 0
      fi
    done
  fi
  git -C "$SCRIPT_DIR" config --local core.hooksPath .githooks
  log "Enabled git hooks from .githooks"
}

install_neovim(){
  section "Configuring Neovim"
  if ! has_command nvim; then
    warn "Neovim is not installed (see the package step above); skipping its config. Re-run install.sh after installing it."
    return 0
  fi
  # A symlinked config directory belongs to the user; writing into it could change another repo.
  if [[ -L "$HOME/.config/nvim" ]]; then
    log "$HOME/.config/nvim is a symlink; leaving the Neovim config alone"
    return 0
  fi
  if [[ ! -f "$HOME/.config/nvim/init.lua" && ! -f "$HOME/.config/nvim/init.vim" ]]; then
    mkdir -p "$HOME/.config/nvim"
    cat > "$HOME/.config/nvim/init.lua" <<'LUA'
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.termguicolors = true
LUA
  fi
  log "Neovim configured"
}
