#!/usr/bin/env bash
#
# Installs the shell and Terminal themes without the rest of install.sh: Oh My Zsh with its
# bundled themes, the Spaceship prompt, and on macOS the Solarized Light Terminal profile.
# Nothing theme-related is stored in this repo; everything is downloaded. Rerunning it leaves
# what is already installed alone.
set -euo pipefail
IFS=$'\n\t'

# install.sh provides the Oh My Zsh and Spaceship steps and the helpers; sourcing it does not
# run its main.
# shellcheck source=install.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh"

# Pinned to a commit and checked against its SHA-256 because a Terminal profile can tell
# Terminal which command to run. The profile becomes the default and startup profile when it
# is first imported.
TERMINAL_PROFILE="Solarized Light"
TERMINAL_PROFILE_URL="https://raw.githubusercontent.com/tomislav/osx-terminal.app-colors-solarized/2e98d78b3110ff0632c8451a810c47f6f4d9ab35/Solarized%20Light.terminal"
TERMINAL_PROFILE_SHA256="1bfcb766f79b15abfdc233e90c87758f9be53cb82a43fba993e30e98c1fcadb9"
TERMINAL_IMPORT_TIMEOUT="${TERMINAL_IMPORT_TIMEOUT:-20}"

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

# Present from just before the profile is imported until it has been made the default, so a
# rerun finishes an interrupted setup but leaves a later choice of default alone.
terminal_default_pending_file(){ printf '%s/dotfiles/terminal-default-pending' "${XDG_STATE_HOME:-$HOME/.local/state}"; }

set_terminal_default_profile(){
  local name="$1"
  defaults write com.apple.Terminal "Default Window Settings" -string "$name" || return 1
  defaults write com.apple.Terminal "Startup Window Settings" -string "$name" || return 1
  rm -f "$(terminal_default_pending_file)" || return 1
  log "Made $name the default Terminal profile (restart Terminal if new windows still use the old one)"
}

# keyed_archive <class> <root object keys> [<object>]: base64 of an NSKeyedArchiver archive
# laid out as Terminal writes its fonts and colours, with the optional object (UID 2) between
# the root and its class.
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

# The personal changes to the upstream profile: SF Mono 18, a grey steady block cursor, a
# light selection, Option as Meta and no bell.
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

# Opening a .terminal file is Terminal's own import: it adds the profile and opens a window
# with it. The file name must match the profile name inside it, as Terminal's export does.
# The body is a subshell so the EXIT trap removes the downloaded file however it ends.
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
      err "Terminal has not imported $name after ${TERMINAL_IMPORT_TIMEOUT}s; check Terminal, then re-run install-themes.sh"
      exit 1
    fi
    log "Imported Terminal profile $name"
  fi
  if [[ -f "$pending" ]]; then
    set_terminal_default_profile "$name" || { err "Could not make $name the default Terminal profile"; exit 1; }
  fi
)

main(){
  if ! has_command git; then
    err "Missing required tool: git"
    if is_macos; then err "  Install the Xcode Command Line Tools: xcode-select --install"; fi
    exit 1
  fi
  soft_step install_oh_my_zsh
  soft_step install_spaceship
  soft_step install_terminal_profile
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
