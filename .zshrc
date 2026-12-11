# ---------- Homebrew ----------
# Also for non-login shells (IDE terminals) and a Mac without the ~/.zprofile line.
if [[ -z "${HOMEBREW_PREFIX:-}" ]]; then
  for _brew in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
    if [[ -x "$_brew" ]]; then
      eval "$("$_brew" shellenv)"
      break
    fi
  done
  unset _brew
fi

# ---------- PATH ----------
typeset -U path PATH   # keep the first occurrence of every entry
export GOPATH="$HOME/go"
export PATH="$HOME/.local/bin:$HOME/bin:$GOPATH/bin:/usr/local/bin:$PATH"

# ---------- Go ----------
# Private module proxies live in ~/.zshrc.local.
export GOPRIVATE=
export GONOPROXY=

# ---------- Oh My Zsh ----------
export ZSH="$HOME/.oh-my-zsh"

ZSH_THEME="spaceship"
ENABLE_CORRECTION="${ENABLE_CORRECTION:-false}"

plugins=(git
         alias-finder
	 kubectl
         docker
	 gh
	 fzf
	)

if [[ -r "$ZSH/oh-my-zsh.sh" ]]; then
  source "$ZSH/oh-my-zsh.sh"
else
  print -u2 "dotfiles: Oh My Zsh not found at $ZSH; run install.sh from your dotfiles clone"
fi

# ---------- Functions ----------
# Interactive git diff browser (https://medium.com/@GroundControl/better-git-diffs-with-fzf-89083739a9cb)
fd() {
  preview="git diff $@ --color=always -- {-1}"
  git diff $@ --name-only | fzf -m --ansi --preview $preview
}

# ---------- Aliases ----------
alias g="git"
alias cl="clear"
alias ccreate="gh codespace create"
alias cdelete="gh codespace delete"
alias clist="gh codespace list"
alias copen="gh codespace code"
alias cssh="gh codespace ssh --config"
alias tailscale="/Applications/Tailscale.app/Contents/MacOS/Tailscale"

export SPACESHIP_CONFIG="$HOME/.spaceship.zsh"
export EDITOR=nvim
export GPG_TTY=$TTY   # zsh sets $TTY itself; avoids forking tty(1) on every shell start

# ---------- Machine-local settings (untracked, see .zshrc.local.example) ----------
[ -f ~/.zshrc.local ] && source ~/.zshrc.local
