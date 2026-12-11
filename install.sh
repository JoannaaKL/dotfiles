#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
# shellcheck source=helpers.sh
source "$SCRIPT_DIR/helpers.sh"
IN_SOFT_STEP=""
trap '[[ -n "$IN_SOFT_STEP" ]] || err "Failed near line $LINENO"' ERR

# soft_step <function>: a failure (usually the network) is remembered and the install goes on.
# The subshell forces errexit, which bash ignores in a function called from a condition.
FAILED_STEPS=""
soft_step(){
  local step="$1" status=0
  IN_SOFT_STEP=1
  set +e
  ( set -e; "$step" )
  status=$?
  set -e
  IN_SOFT_STEP=""
  if (( status != 0 )); then
    warn "$step failed (exit $status); continuing with the remaining steps"
    FAILED_STEPS="$FAILED_STEPS $step"
  fi
}

report_failed_steps(){
  if [[ -z "$FAILED_STEPS" ]]; then return 0; fi
  section "$1 finished with failures"
  warn "These steps failed:$FAILED_STEPS. Fix the cause shown above and re-run $(basename "$0")."
  exit 1
}

link_dotfiles(){
  section "Symlinking dotfiles"
  remove_retired_links
  local pair
  for pair in "${LINKED_DOTFILES[@]}"; do
    safe_link "$SCRIPT_DIR/${pair%%:*}" "$HOME/${pair#*:}"
  done
}

wrap_local_files(){
  section "Local config files (~/.zshrc, ~/.gitconfig)"
  local entry
  for entry in "${WRAPPED_DOTFILES[@]}"; do
    wrap_local_file "${entry%%:*}" "${entry#*:}"
  done
  seed_local_file "$SCRIPT_DIR/.zshrc.local.example" "$HOME/.zshrc.local"
}

# The shared .gitconfig has no email and sets user.useConfigOnly, so each machine sets its own.
warn_missing_git_email(){
  if has_git_email; then return 0; fi
  if [[ -L "$HOME/.gitconfig" ]]; then
    warn "git has no user.email. Once ~/.gitconfig is a local file (see above), set it with: $GIT_EMAIL_HINT"
  else
    warn "git has no user.email and will not guess one; set it on this machine with: $GIT_EMAIL_HINT"
  fi
}

install_fonts(){
  section "Fonts (Meslo Nerd Font)"
  if has_nerd_font; then
    log "Meslo Nerd Font $ALREADY_INSTALLED_MSG"
    return 0
  fi
  if is_macos; then
    brew install --cask font-meslo-lg-nerd-font || warn "Could not install the font; install it yourself: brew install --cask font-meslo-lg-nerd-font"
    return 0
  fi
  if [[ "${CODESPACES:-}" == true ]]; then
    log "Codespaces renders fonts in the client; skipping the download"
    return 0
  fi
  if ! has_command unzip; then
    warn "unzip not found; skipping the font download"
    return 0
  fi
  local dest="$HOME/.local/share/fonts" zip
  zip="$(mktemp)"
  if curl -fsSL -o "$zip" https://github.com/ryanoasis/nerd-fonts/releases/latest/download/Meslo.zip \
    && mkdir -p "$dest" && unzip -oq "$zip" -d "$dest"; then
    if has_command fc-cache; then fc-cache -f >/dev/null 2>&1 || true; fi
    log "Fonts installed"
  else
    warn "Font download or extraction failed; skipping"
  fi
  rm -f "$zip"
}

# A directory without oh-my-zsh.sh is moved aside and its custom/ content is merged into a fresh clone.
install_oh_my_zsh(){
  section "Installing Oh My Zsh"
  local zsh_dir="$HOME/.oh-my-zsh" partial=""
  if [[ -f "$zsh_dir/oh-my-zsh.sh" ]]; then
    log "Oh My Zsh $ALREADY_INSTALLED_MSG"
    return 0
  fi
  if [[ -e "$zsh_dir" ]]; then
    partial="$(aside_path "$zsh_dir" partial)"
    mv "$zsh_dir" "$partial"
  fi
  if ! git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$zsh_dir"; then
    err "Oh My Zsh clone failed"
    rm -rf "$zsh_dir"
    if [[ -n "$partial" ]]; then mv "$partial" "$zsh_dir"; fi
    return 1
  fi
  if [[ -d "$partial/custom" ]]; then
    mkdir -p "$zsh_dir/custom"
    cp -R "$partial/custom/." "$zsh_dir/custom/"
    rm -rf "$partial"
    log "Merged previous custom/ content into the new install"
  fi
  log "Oh My Zsh installed"
}

# A directory without the theme file is moved aside, not deleted.
install_spaceship(){
  section "Setting up Spaceship theme"
  local themes_dir="$HOME/.oh-my-zsh/custom/themes"
  local theme_dir="$themes_dir/spaceship-prompt" aside
  if [[ ! -f "$HOME/.oh-my-zsh/oh-my-zsh.sh" ]]; then
    warn "Oh My Zsh is not installed, so the Spaceship theme is skipped"
    return 0
  fi
  if [[ -d "$theme_dir" && ! -f "$theme_dir/spaceship.zsh-theme" ]]; then
    aside="$(aside_path "$theme_dir" partial)"
    mv "$theme_dir" "$aside"
    warn "Moved an incomplete Spaceship directory to $aside"
  fi
  if [[ -d "$theme_dir" ]]; then
    log "Spaceship theme $ALREADY_INSTALLED_MSG"
  else
    git clone https://github.com/spaceship-prompt/spaceship-prompt.git "$theme_dir" --depth=1
  fi
  safe_link "$theme_dir/spaceship.zsh-theme" "$themes_dir/spaceship.zsh-theme"
  log "Spaceship theme ready"
}

# Pinned and checksummed because a Terminal profile can set the command Terminal runs.
TERMINAL_PROFILE="Solarized Light"
TERMINAL_PROFILE_URL="https://raw.githubusercontent.com/tomislav/osx-terminal.app-colors-solarized/2e98d78b3110ff0632c8451a810c47f6f4d9ab35/Solarized%20Light.terminal"
TERMINAL_PROFILE_SHA256="1bfcb766f79b15abfdc233e90c87758f9be53cb82a43fba993e30e98c1fcadb9"
TERMINAL_IMPORT_TIMEOUT="${TERMINAL_IMPORT_TIMEOUT:-20}"

# plutil splits key paths on dots, so profile names must not contain one.
terminal_has_profile(){
  defaults export com.apple.Terminal - 2>/dev/null \
    | plutil -extract "Window Settings.$1" xml1 -o /dev/null - >/dev/null 2>&1
}

# open returns before Terminal has imported the profile.
wait_for_terminal_profile(){
  local waited=0
  until terminal_has_profile "$1"; do
    if (( waited >= TERMINAL_IMPORT_TIMEOUT )); then return 1; fi
    sleep 1
    waited=$((waited + 1))
  done
}

# Exists from the import until the profile is the default, so a rerun finishes an interrupted
# setup without overriding a later choice of default.
terminal_default_pending_file(){ printf '%s/dotfiles/terminal-default-pending' "${XDG_STATE_HOME:-$HOME/.local/state}"; }

set_terminal_default_profile(){
  local name="$1"
  defaults write com.apple.Terminal "Default Window Settings" -string "$name" || return 1
  defaults write com.apple.Terminal "Startup Window Settings" -string "$name" || return 1
  rm -f "$(terminal_default_pending_file)" || return 1
  log "Made $name the default Terminal profile (restart Terminal if new windows still use the old one)"
}

# keyed_archive <class> <root object keys> [<object>]: base64 NSKeyedArchiver data laid out as
# Terminal stores fonts and colours.
keyed_archive(){
  local class_uid=2
  if [[ -n "${3:-}" ]]; then class_uid=3; fi
  # shellcheck disable=SC2016  # The $ keys are literal NSKeyedArchiver keys.
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>$archiver</key><string>NSKeyedArchiver</string><key>$version</key><integer>100000</integer><key>$top</key><dict><key>root</key><dict><key>CF$UID</key><integer>1</integer></dict></dict><key>$objects</key><array><string>$null</string><dict><key>$class</key><dict><key>CF$UID</key><integer>%s</integer></dict>%s</dict>%s<dict><key>$classname</key><string>%s</string><key>$classes</key><array><string>%s</string><string>NSObject</string></array></dict></array></dict></plist>\n' \
    "$class_uid" "$2" "${3:-}" "$1" "$1" \
    | plutil -convert binary1 -o - - | base64 | tr -d '\n'
}

terminal_font(){ # terminal_font <PostScript name> <size>
  # shellcheck disable=SC2016
  keyed_archive NSFont "$(printf '<key>NSName</key><dict><key>CF$UID</key><integer>2</integer></dict><key>NSSize</key><real>%s</real><key>NSfFlags</key><integer>16</integer>' "$2")" "<string>$1</string>"
}

terminal_color(){ # terminal_color "<red> <green> <blue>"
  local rgb
  rgb="$(printf '%s\0' "$1" | base64 | tr -d '\n')" || return 1
  keyed_archive NSColor "<key>NSColorSpace</key><integer>1</integer><key>NSRGB</key><data>$rgb</data>"
}

# SF Mono 18, a grey steady block cursor, a light selection, Option as Meta and no bell.
customize_terminal_profile(){
  local file="$1" font cursor selection
  font="$(terminal_font SFMono-Regular 18)" || return 1
  cursor="$(terminal_color "0.5059919357 0.564858377 0.5636365414")" || return 1
  selection="$(terminal_color "0.9161106348 0.8900123835 0.7978110313")" || return 1
  plutil -replace Font -data "$font" "$file" || return 1
  plutil -replace FontWidthSpacing -float 1 "$file" || return 1
  plutil -replace CursorColor -data "$cursor" "$file" || return 1
  plutil -replace CursorType -integer 0 "$file" || return 1
  plutil -replace CursorBlink -bool NO "$file" || return 1
  plutil -replace SelectionColor -data "$selection" "$file" || return 1
  plutil -replace useOptionAsMetaKey -bool YES "$file" || return 1
  plutil -replace Bell -bool NO "$file" || return 1
}

download_terminal_profile(){
  local dest="$1" sum
  curl -q -fsSL --proto '=https' --proto-redir '=https' -o "$dest" "$TERMINAL_PROFILE_URL" || {
    err "Could not download $TERMINAL_PROFILE from $TERMINAL_PROFILE_URL"
    return 1
  }
  sum="$(shasum -a 256 "$dest")" || { err "Could not checksum the downloaded $TERMINAL_PROFILE profile"; return 1; }
  if [[ "${sum%% *}" != "$TERMINAL_PROFILE_SHA256" ]]; then
    err "The downloaded $TERMINAL_PROFILE profile does not match its pinned checksum; not importing it"
    return 1
  fi
}

# Opening a .terminal file imports it; its name must match the profile name inside. The subshell
# body lets the EXIT trap remove the download however it ends.
install_terminal_profile() (
  section "Importing the Terminal profile"
  if ! is_macos; then
    log "The Terminal profile is for macOS Terminal; skipping"
    exit 0
  fi
  name="$TERMINAL_PROFILE"
  pending="$(terminal_default_pending_file)"
  if terminal_has_profile "$name"; then
    log "Terminal profile $name $ALREADY_INSTALLED_MSG"
  else
    tmp="$(mktemp -d)" || { err "Could not create a temporary directory for $name"; exit 1; }
    trap 'rm -rf "$tmp"' EXIT
    profile="$tmp/$name.terminal"
    download_terminal_profile "$profile" || exit 1
    customize_terminal_profile "$profile" || { err "Could not apply the personal settings to $name"; exit 1; }
    if ! { mkdir -p "$(dirname "$pending")" && : > "$pending"; }; then
      err "Could not create $pending"
      exit 1
    fi
    open -a Terminal "$profile" || { err "Terminal could not open $profile"; exit 1; }
    if ! wait_for_terminal_profile "$name"; then
      err "Terminal has not imported $name after ${TERMINAL_IMPORT_TIMEOUT}s; check Terminal, then re-run $(basename "$0")"
      exit 1
    fi
    log "Imported Terminal profile $name"
  fi
  if [[ -f "$pending" ]]; then
    set_terminal_default_profile "$name" || { err "Could not make $name the default Terminal profile"; exit 1; }
  fi
)

install_homebrew() (
  log "Installing Homebrew (its installer may prompt for confirmation or an administrator password)"
  installer="$(mktemp)" || {
    err "Could not create a temporary file for the Homebrew installer"
    exit 1
  }
  trap 'rm -f "$installer"' EXIT
  curl -q -fsSL --proto '=https' --proto-redir '=https' -o "$installer" \
    https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh || {
    err "Could not download the Homebrew installer; check your connection and re-run ./install.sh"
    exit 1
  }
  /bin/bash "$installer" || {
    err "Homebrew installation failed; resolve the error above and re-run ./install.sh"
    exit 1
  }
)

preflight(){
  section "Preflight checks"
  local c
  if ! is_macos; then
    for c in git curl; do
      has_command "$c" || apt_install "$c"
    done
  fi
  require_tools git curl
  if is_macos && ! init_homebrew; then
    install_homebrew || exit 1
    require_homebrew || exit 1
  fi
  log "Preflight OK"
}

main(){
  init_homebrew || true
  preflight
  enable_git_hooks         # first, so the secret scan is on even if a later step fails
  setup
  restore_private_overlay
  link_dotfiles
  wrap_local_files
  warn_missing_git_email
  install_neovim
  soft_step install_oh_my_zsh
  soft_step install_spaceship
  install_fonts
  soft_step install_terminal_profile
  install_overlay_packages # last: a stale entry in a long Brewfile must not block the steps above
  report_failed_steps Bootstrap
  section "Bootstrap complete"
  log "Review any [warn] lines above, then run ./doctor.sh"
  log "Start a new shell or run: source ~/.zshrc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
