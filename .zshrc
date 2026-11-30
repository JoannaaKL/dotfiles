# ---------- Homebrew ----------
# Login shells get this from ~/.zprofile. Repeat it so non-login shells (IDE terminals)
# and a fresh Mac without a Homebrew line in ~/.zprofile still find brew-installed tools.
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
# GOPROXY/GONOSUMDB and any private module proxy live in ~/.zshrc.local (untracked).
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

# ── Sparse checkout ──
alias sclone="sparse-checkout.sh clone"
alias sconvert="sparse-checkout.sh convert"
alias sbulk="sparse-checkout.sh bulk-convert"
alias slist="sparse-checkout.sh list"
alias sadd="sparse-checkout.sh add"
alias sremove="sparse-checkout.sh remove"
alias spull="sparse-checkout.sh pull"
alias sbpull="sparse-checkout.sh bulk-pull"

export SPACESHIP_CONFIG="$HOME/.spaceship.zsh"
export EDITOR=nvim
export GPG_TTY=$TTY   # zsh sets $TTY itself; avoids forking tty(1) on every shell start

# ---------- Local overrides (not tracked in git) ----------
# Machine-specific and employer-specific values (hosts, proxies, SAVE_RESULTS_DIR, tokens
# via a password manager) go here. See .zshrc.local.example.
[ -f ~/.zshrc.local ] && source ~/.zshrc.local
