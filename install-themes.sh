#!/usr/bin/env bash
#
# Installs only the themes, with the same steps as install.sh: Oh My Zsh with its bundled themes,
# the Spaceship prompt and, on macOS, the Solarized Light Terminal profile.
set -euo pipefail
IFS=$'\n\t'

# shellcheck source=install.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh"

require_tools git
soft_step install_oh_my_zsh
soft_step install_spaceship
soft_step install_terminal_profile
report_failed_steps Themes
section "Themes installed"
log "Start a new shell to load the prompt"
