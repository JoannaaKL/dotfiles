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

# Opening a .terminal file is Terminal's own import: it adds the profile and opens a window
# with it. The file name must match the profile name inside it, as Terminal's export does.
install_terminal_profiles(){
  section "Importing Terminal profiles"
  if ! is_macos; then
    log "Terminal profiles are for macOS Terminal; skipping"
    return 0
  fi
  local profile name
  for profile in "$SCRIPT_DIR"/themes/*.terminal; do
    if [[ ! -f "$profile" ]]; then continue; fi
    name="${profile##*/}"
    name="${name%.terminal}"
    if terminal_has_profile "$name"; then
      log "Terminal profile $name $ALREADY_INSTALLED_MSG"
      continue
    fi
    open -a Terminal "$profile"
    log "Imported Terminal profile $name"
    if [[ "$name" == "$TERMINAL_DEFAULT_PROFILE" ]]; then
      defaults write com.apple.Terminal "Default Window Settings" -string "$name"
      defaults write com.apple.Terminal "Startup Window Settings" -string "$name"
      log "Made $name the default Terminal profile (restart Terminal if new windows still use the old one)"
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
