#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# Portable script directory resolution (macOS + Linux)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR

# Shared helpers: logging, safe_link, local wrappers, package setup (see helpers.sh)
# shellcheck source=helpers.sh
source "$SCRIPT_DIR/helpers.sh"
IN_SOFT_STEP=""
trap '[[ -n "$IN_SOFT_STEP" ]] || err "Failed near line $LINENO"' ERR

# soft_step <function>: run a step that can fail for reasons outside this repo, usually the
# network. A failure is reported and remembered, and the rest of the install still runs, so a
# flaky clone cannot leave the links, commands and git hooks undone; main exits non-zero at the
# end. The step runs in a subshell with errexit forced on: errexit is ignored inside a function
# called from a condition, and a failed cp must still stop the rm -rf that follows it.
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

link_dotfiles(){
  section "Symlinking dotfiles"
  # Older installs linked the repo's .gitignore as the global one. It is repo-local now.
  local legacy="$HOME/.gitignore"
  if [[ -L "$legacy" && "$(readlink "$legacy")" == "$SCRIPT_DIR/.gitignore" ]]; then
    rm -f "$legacy"
    log "Removed legacy link $legacy"
  fi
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

install_fonts(){
  section "Fonts (Meslo Nerd Font)"
  if is_macos; then
    log "Installed by the Brewfile (macOS reads ~/Library/Fonts, not ~/.local/share/fonts)"
    return 0
  fi
  if [[ "${CODESPACES:-}" == true ]]; then
    log "Codespaces renders fonts in the client; skipping the download"
    return 0
  fi
  local dest="$HOME/.local/share/fonts"
  mkdir -p "$dest"
  if [[ -n "$(find "$dest" -iname '*Meslo*Nerd*Font*.ttf' 2>/dev/null)" ]]; then
    log "Meslo Nerd Font already present"
    return 0
  fi
  local tmp_zip
  if ! command -v unzip >/dev/null 2>&1; then
    warn "unzip not found; skipping the font download"
    return 0
  fi
  tmp_zip="$(mktemp)"
  if curl -fsSL -o "$tmp_zip" https://github.com/ryanoasis/nerd-fonts/releases/latest/download/Meslo.zip; then
    if ! unzip -oq "$tmp_zip" -d "$dest"; then
      rm -f "$tmp_zip"
      warn "Font extraction failed; skipping"
      return 0
    fi
    rm -f "$tmp_zip"
    if command -v fc-cache >/dev/null 2>&1; then
      fc-cache -f >/dev/null 2>&1 || true
    fi
    log "Fonts installed"
  else
    rm -f "$tmp_zip"
    warn "Font download failed; skipping"
  fi
}

# Oh My Zsh must exist before the Spaceship theme is cloned into it. A directory that
# lacks oh-my-zsh.sh (for example one created by an older run) is moved aside, replaced
# by a fresh clone, and its custom/ content is merged back.
install_oh_my_zsh(){
  section "Installing Oh My Zsh"
  local zsh_dir="$HOME/.oh-my-zsh" partial=""
  if [[ -f "$zsh_dir/oh-my-zsh.sh" ]]; then
    log "Oh My Zsh $ALREADY_INSTALLED_MSG"
    return 0
  fi
  if [[ -e "$zsh_dir" ]]; then
    partial="${zsh_dir}.partial.$(date +%Y%m%d%H%M%S)"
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

# The theme goes into Oh My Zsh's custom themes. A directory without the theme file (an
# interrupted clone, or one restored from an old partial install) is moved aside, not deleted,
# and the theme link is ensured whether or not the directory was already there.
install_spaceship(){
  section "Setting up Spaceship theme"
  local themes_dir="$HOME/.oh-my-zsh/custom/themes"
  local theme_dir="$themes_dir/spaceship-prompt" aside
  if [[ ! -f "$HOME/.oh-my-zsh/oh-my-zsh.sh" ]]; then
    warn "Oh My Zsh is not installed, so the Spaceship theme is skipped"
    return 0
  fi
  if [[ -d "$theme_dir" && ! -f "$theme_dir/spaceship.zsh-theme" ]]; then
    aside="${theme_dir}.partial.$(date +%Y%m%d%H%M%S)"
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
  for c in git curl; do
    if ! has_command "$c"; then
      err "Missing required tool: $c"
      if is_macos; then err "  Install the Xcode Command Line Tools: xcode-select --install"; fi
      exit 1
    fi
  done
  if is_macos && ! init_homebrew; then
    install_homebrew || exit 1
    require_homebrew || exit 1
  fi
  log "Preflight OK"
}

install_sparse_checkout(){
  section "Installing sparse-checkout helper"
  mkdir -p "$HOME/bin"
  chmod +x "$SCRIPT_DIR/sparse-checkout.sh"
  safe_link "$SCRIPT_DIR/sparse-checkout.sh" "$HOME/bin/sparse-checkout.sh"
}

install_pr_review_loop(){
  section "Installing PR review agents, shared library, and Copilot skill"
  safe_link "$SCRIPT_DIR/.local/lib/pr-review-lib.sh" "$HOME/.local/lib/pr-review-lib.sh"
  local cmd
  for cmd in pr-review pr-address-feedback pr-review-loop; do
    chmod +x "$SCRIPT_DIR/.local/bin/$cmd"
    safe_link "$SCRIPT_DIR/.local/bin/$cmd" "$HOME/.local/bin/$cmd"
  done
  safe_link "$SCRIPT_DIR/.copilot/skills/multi-model-pr-loop/SKILL.md" \
            "$HOME/.copilot/skills/multi-model-pr-loop/SKILL.md"
  local legacy_skill="$HOME/.copilot/skills/pr-review-loop/SKILL.md"
  if [[ -L "$legacy_skill" && "$(readlink "$legacy_skill")" == "$SCRIPT_DIR/.copilot/skills/pr-review-loop/SKILL.md" ]]; then
    rm "$legacy_skill"
  fi
}

install_catchup(){
  section "Installing catchup command and Copilot skill"
  chmod +x "$SCRIPT_DIR/.local/bin/catchup"
  safe_link "$SCRIPT_DIR/.local/bin/catchup" "$HOME/.local/bin/catchup"
  safe_link "$SCRIPT_DIR/.copilot/skills/catchup/SKILL.md" \
            "$HOME/.copilot/skills/catchup/SKILL.md"
}

main(){
  init_homebrew || true
  preflight
  enable_git_hooks         # offline and quick: the secret scan is on even if a later step fails
  setup                    # packages: Homebrew bundle on macOS, apt on Linux (helpers.sh)
  restore_private_overlay  # optional private files, only where missing
  link_dotfiles
  wrap_local_files
  install_neovim
  soft_step install_oh_my_zsh
  soft_step install_spaceship
  install_fonts
  install_sparse_checkout
  install_pr_review_loop
  install_catchup
  install_overlay_packages # last: a stale entry in a long Brewfile must not block the steps above
  export SPACESHIP_CONFIG="$HOME/.spaceship.zsh"
  export PATH="$HOME/.local/bin:$HOME/bin:$PATH"
  if [[ -n "$FAILED_STEPS" ]]; then
    section "Bootstrap finished with failures"
    warn "These steps failed:$FAILED_STEPS. Fix the cause shown above and re-run install.sh."
    exit 1
  fi
  section "Bootstrap complete"
  log "Review any [warn] lines above, then run ./doctor.sh"
  log "Start a new shell or run: source ~/.zshrc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi