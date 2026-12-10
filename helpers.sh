#!/usr/bin/env bash
#
# Shared helpers, sourced by install.sh, doctor.sh, snapshot-private.sh and
# tests/run.sh. The sourcing script owns `set -euo pipefail` and IFS and must
# set SCRIPT_DIR to the dotfiles clone. Written for macOS bash 3.2 and Linux.

ALREADY_INSTALLED_MSG="is already installed"

# ------------- Logging -------------
log(){ printf "\033[1;34m[dotfiles]\033[0m %s\n" "$*"; }
warn(){ printf "\033[1;33m[warn]\033[0m %s\n" "$*"; }
err(){ printf "\033[1;31m[err]\033[0m %s\n" "$*" >&2; }
section(){ printf "\n\033[1;32m== %s ==\033[0m\n" "$*"; }

# ------------- What gets deployed -------------
# "<path in repo>:<path in $HOME>": shared, read-only config, symlinked.
# The global ignore file is deployed as ~/.gitignore (core.excludesfile) so the
# repo's own .gitignore can stay repo-local.
# shellcheck disable=SC2034  # Read by install.sh and doctor.sh, which source this file.
LINKED_DOTFILES=(
  ".gitmessage:.gitmessage"
  ".gitignore_global:.gitignore"
  ".tmux.conf:.tmux.conf"
  ".spaceship.zsh:.spaceship.zsh"
)
# "<name>:<kind>": regular, untracked files in $HOME that load the shared file
# from the repo. Tool installers that append to ~/.zshrc or run
# `git config --global` write to these local files, never to the tracked ones.
# shellcheck disable=SC2034  # Read by install.sh and doctor.sh, which source this file.
WRAPPED_DOTFILES=(".zshrc:zsh" ".gitconfig:git")

# ------------- Platform and permissions -------------
is_macos(){ [[ "$(uname -s)" == Darwin ]]; }

# Put an installed Homebrew on PATH. A fresh shell may not have it yet.
init_homebrew(){
  command -v brew >/dev/null 2>&1 && return 0
  local candidate
  for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
    if [[ -x "$candidate" ]]; then
      eval "$("$candidate" shellenv)"
      return 0
    fi
  done
  return 1
}

require_homebrew(){
  init_homebrew && return 0
  err "Homebrew is required. Install it from https://brew.sh, then re-run:"
  # shellcheck disable=SC2016  # Printed for the user to run, not expanded here.
  err '  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
  return 1
}

# Octal mode of a file, on BSD (macOS) and GNU (Linux) stat.
file_mode(){ stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# secure_file <path> [mode]: tighten a credential-bearing file. Symlinks are left alone
# so the permissions of an unexpected target are never changed.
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

# ------------- Linking -------------
# safe_link <source> <target>: symlink target -> source without destroying anything.
#   missing or dangling target: link it
#   already linked: nothing
#   symlink elsewhere (for example another clone): leave it unless DOTFILES_FORCE=1
#   regular file or directory: back it up to <target>.bak.<timestamp> first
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
    backup="${target_path}.bak.$(date +%Y%m%d%H%M%S)"
    mv "$target_path" "$backup" || { err "Could not back up $target_path; leaving it"; return 1; }
    log "Backed up $target_path -> $backup"
  fi
  mkdir -p "$(dirname "$target_path")"
  ln -sfn "$source_path" "$target_path"
  log "Linked $target_path -> $source_path"
}

# ------------- Local wrapper files (~/.zshrc, ~/.gitconfig) -------------
WRAPPER_BEGIN="# >>> dotfiles (managed) >>>"
WRAPPER_END="# <<< dotfiles (managed) <<<"

# wrapper_ref <kind> <absolute path>: how a wrapper refers to a repo file. Paths under
# $HOME stay relative to it so the wrapper survives a different home directory.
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
      # Quoted so a '#' or ';' in the clone path is not read as the start of a comment.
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

# managed_block_target <kind> <file>: the shared file that the managed block in <file> loads,
# with $HOME and ~ expanded. Prints nothing when the block or its path cannot be read.
managed_block_target(){
  local kind="$1" file="$2" lead ref
  # shellcheck disable=SC2016,SC2088  # The block stores a literal $HOME or ~, which is what is matched.
  local home_var='$HOME/' tilde='~/'
  case "$kind" in
    zsh) lead='if [[ -r "' ;;
    git) lead='path = "' ;;
    *)   return 0 ;;
  esac
  ref="$(LEAD="$lead" awk -v begin="$WRAPPER_BEGIN" -v end="$WRAPPER_END" '
    $0 == begin { inside = 1; next }
    $0 == end   { inside = 0 }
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

# replace_managed_block <file> <block>: swap the block, keep everything else. Prints
# "unchanged" without touching the file when the block is already current (so a read-only file
# is fine); otherwise it keeps a timestamped backup first and prints "refreshed". The new
# content is built in a temporary file, given the original's mode, and renamed over the original
# only when complete, so a failing mktemp, awk, cp or chmod, or a full disk, leaves the file
# exactly as it was. Callers run this in a command substitution, where errexit does not apply:
# every step is checked here.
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
  backup="${file}.bak.$(date +%Y%m%d%H%M%S)"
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

# A tracked file counts as clean only when git can prove it. Unknown means not clean.
repo_file_is_clean(){
  local name="$1" changes
  git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1 || return 1
  changes="$(git --no-optional-locks -C "$SCRIPT_DIR" status --porcelain --untracked-files=no -- "$name")" || return 1
  [[ -z "$changes" ]]
}

# wrap_local_file <name> <kind>: make ~/<name> a regular local file that loads $SCRIPT_DIR/<name>.
#   missing or dangling symlink: create it
#   managed block present: refresh the block, keep everything else
#   legacy symlink into this clone: convert it, unless the clone has local edits to that file
#   symlink anywhere else (for example another clone): leave it alone
#   other regular file: zsh is backed up and replaced, git keeps its content below the block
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
      # A clone that was moved or deleted is followed. A second clone that still exists is not:
      # repointing to a worktree that is deleted later would drop the whole configuration.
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
    backup="${target}.bak.$(date +%Y%m%d%H%M%S)"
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

# seed_local_file <template> <target>: create a private (mode 600) local file from a template, once.
seed_local_file(){
  local template="$1" target="$2"
  [[ -f "$template" ]] || return 0
  if [[ -e "$target" || -L "$target" ]]; then return 0; fi
  install -m 600 "$template" "$target"
  log "Created $target from $(basename "$template")"
}

# ------------- Credentials -------------
# Host comes from GOPROXY_NETRC_HOST (set in ~/.zshrc.local); no-op when unset.
# An existing valid entry is never replaced: the proxy needs a personal access token,
# which a different $GITHUB_TOKEN (for example a gh OAuth token) would break.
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
  # secure_file leaves a symlink's target alone, so appending a token through it could put it
  # in a file with looser permissions, or in a repository.
  if [[ -L "$netrc_path" ]]; then
    warn "$netrc_path is a symlink; not adding the goproxy entry (add it to the link target yourself)"
    return 0
  fi
  (
    umask 077
    if [[ -s "$netrc_path" && -n "$(tail -c 1 "$netrc_path")" ]]; then printf '\n' >> "$netrc_path"; fi
    printf 'machine %s login nobody password %s\n' "$proxy_host" "$GITHUB_TOKEN" >> "$netrc_path"
  )
  secure_file "$netrc_path" 600 || return 1
  log "goproxy netrc entry configured"
}

# ------------- Dependencies -------------
# "<command>:<apt package>:<required|optional>": the tools these dotfiles use. install.sh
# installs the missing ones with apt on Linux and doctor.sh checks them everywhere; on macOS
# the Brewfile installs them. An empty apt package means apt has none: it is reported, not
# installed. Package names are fixed here and never come from the environment.
# shellcheck disable=SC2034  # Read by install.sh and doctor.sh, which source this file.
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
  "copilot::optional"
)

# has_command <command>: Debian and Ubuntu name the bat binary batcat.
has_command(){
  command -v "$1" >/dev/null 2>&1 && return 0
  [[ "$1" == bat ]] && command -v batcat >/dev/null 2>&1
}

# missing_dependencies [required]: "<command>:<apt package>" for each missing tool, one per line;
# only the required ones when asked.
missing_dependencies(){
  local scope="${1:-}" entry cmd pkg need
  for entry in "${DEPENDENCIES[@]}"; do
    IFS=: read -r cmd pkg need <<< "$entry"
    if [[ -n "$scope" && "$need" != "$scope" ]]; then continue; fi
    if has_command "$cmd"; then continue; fi
    printf '%s:%s\n' "$cmd" "$pkg"
  done
}

# as_root <command...>: run a command as root, directly or through sudo. Arguments are passed
# as they are, never through a shell, so a package name cannot inject a command.
as_root(){
  if [[ "${EUID:-}" == 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    err "sudo not found; cannot run as root: $*"
    return 1
  fi
}

# apt_install <package...>: install packages from the distribution's signed apt repositories.
# The index is refreshed once per run. When the batch fails (gh, for one, is not in every
# release), each package is retried alone so one unavailable package cannot block the rest.
# Failures only warn: a package problem must not stop the links, wrappers and hooks.
APT_UPDATED=""
apt_install(){
  local pkg names
  (( $# > 0 )) || return 0
  names="$(IFS=' '; echo "$*")"
  if ! command -v apt-get >/dev/null 2>&1; then
    warn "apt-get not found; install $names yourself"
    return 0
  fi
  log "Installing $names"
  if [[ -z "$APT_UPDATED" ]]; then
    as_root apt-get update -y || warn "apt-get update failed; trying the install anyway"
    APT_UPDATED=1
  fi
  as_root apt-get install -y "$@" && return 0
  warn "apt-get install failed; retrying one package at a time"
  for pkg in "$@"; do
    as_root apt-get install -y "$pkg" || warn "Could not install $pkg from apt; install it yourself"
  done
}

# ------------- Packages -------------
# brew_bundle <Brewfile> <label>: install what the Brewfile lists, only when something is
# missing. --no-upgrade keeps tools that are already present at their version. A failure only
# warns, so a stale entry cannot stop the links and wrappers.
brew_bundle(){
  local file="$1" label="$2"
  if brew bundle check --no-upgrade --file="$file" >/dev/null 2>&1; then
    log "Everything in $file $ALREADY_INSTALLED_MSG"
    return 0
  fi
  brew bundle --no-upgrade --file="$file" \
    || warn "$label reported failures; re-run: brew bundle --no-upgrade --file='$file'"
}

macos_setup(){
  log "*** macOS setup ***"
  require_homebrew || return 1
  brew_bundle "$SCRIPT_DIR/Brewfile" "brew bundle"
  has_command copilot || brew install --cask copilot-cli \
    || warn "Could not install the Copilot CLI cask; install it yourself"
  log "*** macOS setup done ***"
}

# Debian and Ubuntu name the bat binary batcat; expose it as bat.
link_batcat(){
  command -v bat >/dev/null 2>&1 && return 0
  command -v batcat >/dev/null 2>&1 || return 0
  mkdir -p "$HOME/.local/bin"
  [[ -e "$HOME/.local/bin/bat" || -L "$HOME/.local/bin/bat" ]] || ln -s "$(command -v batcat)" "$HOME/.local/bin/bat"
}

apt_setup(){
  log "*** Linux (apt) setup ***"
  local missing=() entry cmd pkg
  while IFS= read -r entry; do
    cmd="${entry%%:*}"
    pkg="${entry#*:}"
    if [[ -n "$pkg" ]]; then
      missing+=("$pkg")
    else
      warn "$cmd is not installed and apt has no package for it; install it yourself"
    fi
  done < <(missing_dependencies)
  if (( ${#missing[@]} > 0 )); then
    apt_install "${missing[@]}"
  else
    log "Base packages $ALREADY_INSTALLED_MSG"
  fi
  link_batcat
  log "*** Linux setup done ***"
}

# Credential file permissions are tightened first, on every platform.
setup(){
  ensure_goproxy_netrc
  case "$(uname -s)" in
    Darwin) macos_setup ;;
    Linux)  apt_setup ;;
    *)      warn "Unsupported OS $(uname -s); skipping package installation" ;;
  esac
}

# ------------- Private overlay -------------
# A private repo (default ~/.dotfiles-private) holds the non-secret local files that
# must not be public: its home/ tree mirrors $HOME and its Brewfile lists extra packages.
# Create it with snapshot-private.sh. Keys and tokens belong in a password manager.
private_overlay_dir(){ printf '%s' "${DOTFILES_PRIVATE:-$HOME/.dotfiles-private}"; }

# physical_path <path>: absolute path with symlinks resolved, even when the tail does not exist
# yet, so a destination can be compared with a repository by where it really is. Paths with a
# ".." component are refused instead of guessed at.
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
# symlink (the last one included) and succeeds, or fails when there is none. Copying through a
# symlink would write outside the tree the caller means to write to.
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

# restore_private_overlay: copy files from the overlay's home/ tree into $HOME where the
# target does not exist yet, owner-only (600, or 700 for files that are executable in the
# overlay). Nothing is overwritten or symlinked, and a path behind a symlinked directory is
# skipped so a file cannot land somewhere the overlay did not intend.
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

# install_overlay_packages: the overlay's Brewfile can be long and may hold a stale entry, so a
# failure only warns and never stops the installer.
install_overlay_packages(){
  local overlay
  overlay="$(private_overlay_dir)"
  [[ -f "$overlay/Brewfile" ]] || return 0
  section "Installing packages from the private overlay"
  require_homebrew || return 0
  brew_bundle "$overlay/Brewfile" "The overlay Brewfile"
}

# ------------- Git hooks -------------
# enable_git_hooks: point this clone at the tracked .githooks. It never overrides an
# existing core.hooksPath or hides custom hooks, because core.hooksPath replaces .git/hooks.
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
  if ! command -v nvim >/dev/null 2>&1; then
    warn "Neovim is not installed (see the package step above); skipping its config. Re-run install.sh after installing it."
    return 0
  fi
  # A symlinked config directory is the user's own arrangement; writing into it could change
  # another repository, and mkdir -p fails on a dangling link.
  if [[ -L "$HOME/.config/nvim" ]]; then
    log "$HOME/.config/nvim is a symlink; leaving the Neovim config alone"
    return 0
  fi
  if [[ ! -f "$HOME/.config/nvim/init.lua" && ! -f "$HOME/.config/nvim/init.vim" ]]; then
    mkdir -p "$HOME/.config/nvim"
    cat > "$HOME/.config/nvim/init.lua" <<'EOF'
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.termguicolors = true
EOF
  fi
  log "Neovim configured"
}
