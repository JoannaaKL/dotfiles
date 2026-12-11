# Dotfiles

[![Shell Lint](https://github.com/JoannaaKL/dotfiles/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/JoannaaKL/dotfiles/actions/workflows/shellcheck.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/JoannaaKL/dotfiles/badge)](https://scorecard.dev/viewer/?uri=github.com/JoannaaKL/dotfiles)

Workstation and Codespaces setup for macOS and Linux. The installer configures
Zsh, Git, tmux, Neovim, and command-line tools from the [Brewfile](Brewfile).
It is designed to be rerun: existing files are preserved, with backups made
when replacement is needed.

## Install

You need `git` to clone the repo. On a fresh Mac, run `xcode-select --install`
first if Git is not usable yet. Run `install.sh` from a terminal: it installs
[Homebrew](https://brew.sh/) if missing and continues with the Brewfile.
Homebrew's installer may ask for confirmation or an administrator password.
On Linux and Codespaces, the installer uses `apt-get` and installs `curl` if
it is missing.
It installs only the tools that are missing, from the Brewfile on macOS and
from the list in `helpers.sh` on Linux. Tools already installed are not
upgraded, but installing a missing one can update packages it depends on.

```bash
git clone https://github.com/JoannaaKL/dotfiles.git ~/dotfiles
~/dotfiles/install.sh
source ~/.zshrc
```

The installer sets up packages, Oh My Zsh and the Spaceship prompt, shared
configuration links, and local shell and Git config files. It also enables this
clone's Git hooks unless custom hooks are already configured.

## Local configuration and safety

Machine-specific settings and credentials do not belong in this public
repository:

- Shared files such as `.tmux.conf` and `.gitmessage` are linked from the repo.
- `~/.zshrc` and `~/.gitconfig` are local files that load the shared settings.
- Put private shell settings in `~/.zshrc.local` (start with
  [`.zshrc.local.example`](.zshrc.local.example)).
- Keep tokens and keys in a password manager, never in dotfiles.

`scan-secrets.sh` checks tracked files, staged changes, or Git history for
common credentials and sensitive machine-specific data. Git hooks and CI run
the scanner as a backstop. Use `./doctor.sh` to check permissions and local
configuration; `./doctor.sh --fix` tightens credential-file permissions.

## Moving to a new Mac

1. On the old Mac, run `./snapshot-private.sh` to collect eligible local
   settings and installed packages in `~/.dotfiles-private`. Add
   `--with-skills` to include Copilot skills. Review the files, then store the
   overlay in a **private** repository.
2. Keep SSH keys, tokens, and other credentials in a password manager; they
   are not included in the overlay.
3. On the new Mac, clone this repo and your private overlay to
   `~/.dotfiles-private`, then run `~/dotfiles/install.sh`. It restores overlay
   files only where a target does not already exist. Sign in again to tools
   such as `gh` and `copilot`, then run `./doctor.sh`.

## Utilities

| Command | Purpose |
|---|---|
| `./doctor.sh` | Check local tools, permissions, and configuration |
| `./install-themes.sh` | Install only the themes: Oh My Zsh's bundled themes, Spaceship, and (macOS) the [Solarized Light](https://github.com/tomislav/osx-terminal.app-colors-solarized) Terminal profile, downloaded at a pinned commit, checksum-verified, given personal font and cursor settings, and made the default when first imported |
| `./snapshot-private.sh` | Back up eligible local settings for a new machine |
| `./export_codespace_cfg` | Export Codespaces SSH entries to `~/.ssh/config` |
| `./clean-codespaces.sh --dry-run` | Preview stale Codespaces cleanup |

`./install.sh` also links the `pr-review`, `pr-address-feedback`,
`pr-review-loop`, and `catchup` commands and their Copilot skills.

## Multi-model PR review

In a Copilot app session, ask: `Use the multi-model-pr-loop skill on <PR URL>`.
Or run the standalone command:

```bash
pr-review-loop <pr-url> [max-iters]
```

The loop uses the standalone `copilot` CLI, `gh`, Node.js, `git`, and `jq`.
It stops at PASS or the iteration limit (6 by default); fixes remain local and
are not pushed. See the [PR review commands guide](.local/bin/README-pr-review.md)
for options and details.

## Checks

```bash
make lint
make test
make doctor
make hooks
```

CI runs `make lint` and `make test` on Ubuntu, and the tests again under macOS
`/bin/bash` 3.2, on every push and pull request.
