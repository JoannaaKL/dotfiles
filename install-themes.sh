#!/usr/bin/env bash
#
# Installs the shell and Terminal themes without the rest of install.sh: Oh My Zsh with its
# bundled themes, the Spaceship prompt, the zsh themes in themes/, and on macOS the Terminal
# profiles in themes/. Rerunning it leaves what is already installed alone.
set -euo pipefail
IFS=$'\n\t'

# install.sh provides the Oh My Zsh and Spaceship steps and the helpers; sourcing it does not
# run its main.
# shellcheck source=install.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh"

# Becomes the default and startup profile when it is first imported.
TERMINAL_DEFAULT_PROFILE="Solarized Light"
TERMINAL_IMPORT_TIMEOUT="${TERMINAL_IMPORT_TIMEOUT:-20}"

install_zsh_themes(){
  section "Linking custom zsh themes"
  local themes_dir="$HOME/.oh-my-zsh/custom/themes" theme
  if [[ ! -f "$HOME/.oh-my-zsh/oh-my-zsh.sh" ]]; then
    warn "Oh My Zsh is not installed, so the custom zsh themes are skipped"
    return 0
  fi
  for theme in "$SCRIPT_DIR"/themes/*.zsh-theme; do
    if [[ -f "$theme" ]]; then safe_link "$theme" "$themes_dir/${theme##*/}"; fi
  done
}

# plutil splits key paths on dots, so profile names must not contain one.
terminal_has_profile(){
  defaults export com.apple.Terminal - 2>/dev/null \
    | plutil -extract "Window Settings.$1" xml1 -o /dev/null - >/dev/null 2>&1
}

# open returns before Terminal has imported the file, so poll its preferences until the
# profile shows up, for at most TERMINAL_IMPORT_TIMEOUT seconds.
wait_for_terminal_profile(){
  local waited=0
  until terminal_has_profile "$1"; do
    if (( waited >= TERMINAL_IMPORT_TIMEOUT )); then return 1; fi
    sleep 1
    waited=$((waited + 1))
  done
}

# Present from just before the default profile is imported until it has been made the
# default, so a rerun finishes an interrupted setup but leaves a later choice of default alone.
terminal_default_pending_file(){ printf '%s/dotfiles/terminal-default-pending' "${XDG_STATE_HOME:-$HOME/.local/state}"; }

set_terminal_default_profile(){
  local name="$1"
  defaults write com.apple.Terminal "Default Window Settings" -string "$name" || return 1
  defaults write com.apple.Terminal "Startup Window Settings" -string "$name" || return 1
  rm -f "$(terminal_default_pending_file)" || return 1
  log "Made $name the default Terminal profile (restart Terminal if new windows still use the old one)"
}

# Opening a .terminal file is Terminal's own import: it adds the profile and opens a window
# with it. The file name must match the profile name inside it, as Terminal's export does.
install_terminal_profiles(){
  section "Importing Terminal profiles"
  if ! is_macos; then
    log "Terminal profiles are for macOS Terminal; skipping"
    return 0
  fi
  local profile name pending
  pending="$(terminal_default_pending_file)"
  for profile in "$SCRIPT_DIR"/themes/*.terminal; do
    if [[ ! -f "$profile" ]]; then continue; fi
    name="${profile##*/}"
    name="${name%.terminal}"
    if terminal_has_profile "$name"; then
      log "Terminal profile $name $ALREADY_INSTALLED_MSG"
    else
      if [[ "$name" == "$TERMINAL_DEFAULT_PROFILE" ]]; then
        if ! { mkdir -p "$(dirname "$pending")" && : > "$pending"; }; then
          err "Could not create $pending"
          return 1
        fi
      fi
      open -a Terminal "$profile" || { err "Terminal could not open $profile"; return 1; }
      if ! wait_for_terminal_profile "$name"; then
        err "Terminal has not imported $name after ${TERMINAL_IMPORT_TIMEOUT}s; check Terminal, then re-run install-themes.sh"
        return 1
      fi
      log "Imported Terminal profile $name"
    fi
    if [[ "$name" == "$TERMINAL_DEFAULT_PROFILE" && -f "$pending" ]]; then
      set_terminal_default_profile "$name" || { err "Could not make $name the default Terminal profile"; return 1; }
    fi
  done
}

main(){
  if ! has_command git; then
    err "Missing required tool: git"
    if is_macos; then err "  Install the Xcode Command Line Tools: xcode-select --install"; fi
    exit 1
  fi
  soft_step install_oh_my_zsh
  soft_step install_spaceship
  install_zsh_themes
  soft_step install_terminal_profiles
  if [[ -n "$FAILED_STEPS" ]]; then
    section "Themes finished with failures"
    warn "These steps failed:$FAILED_STEPS. Fix the cause shown above and re-run install-themes.sh."
    exit 1
  fi
  section "Themes installed"
  log "ZSH_THEME in this repo's .zshrc picks the zsh theme; start a new shell to load it"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
