#!/usr/bin/env bash
# =============================================================================
# bash-setup.sh — bash shell setup for Arch and Debian (same file in both repos)
#
#   * Oh My Bash (powerline-multiline theme; git, bashmarks, sudo, man colors)
#   * ble.sh: syntax highlighting + autosuggestions as you type
#   * Atuin on Ctrl-R, fzf on Ctrl-T / Alt-C, sudo toggle on Alt-S, bash-completion
#   * zoxide (z <dir>), eza (ls), bat (cat)
#   * Meslo Nerd Font (the prompt and eza icons need it), set in Konsole unless
#     you already have a default Konsole profile
#
# Run as your NORMAL USER:   bash bash-setup.sh
# Safe to re-run. An existing ~/.bashrc is saved as ~/.bashrc.bak-<date> first.
# Your own aliases/exports go in ~/.bashrc.local, which this never touches.
# =============================================================================
set -Eeuo pipefail
trap 'printf "\e[1;31mERROR:\e[0m line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

NERD_FONTS_VERSION=v3.5.1   # Debian only; Arch has a package

info() { printf '\e[1;36m==>\e[0m %s\n' "$*"; }
ok()   { printf '\e[1;32m  ✓\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m  !\e[0m %s\n' "$*"; }
die()  { printf '\e[1;31mERROR:\e[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

[[ $EUID -ne 0 ]] || die "Run as your normal user, not root."
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# ---------- packages ---------------------------------------------------------
info "Installing packages"
PKGS=(git curl make gawk fontconfig bash-completion fzf atuin zoxide eza bat)
if have pacman; then
  sudo pacman -S --needed --noconfirm "${PKGS[@]}" ttf-meslo-nerd
elif have apt-get; then
  PKGS+=(xz-utils)
  # One at a time if the batch fails, so one broken package (sid) can't block the rest
  sudo apt-get install -y "${PKGS[@]}" || for p in "${PKGS[@]}"; do
    sudo apt-get install -y "$p" || warn "Couldn't install $p; skipping it"
  done
else
  die "Only Arch (pacman) and Debian (apt) are supported."
fi
for c in git make gawk; do have "$c" || die "$c is missing; can't continue."; done

# ---------- Nerd Font --------------------------------------------------------
if ! fc-list | grep 'MesloLGM Nerd Font' >/dev/null; then
  info "Installing the Meslo Nerd Font"
  FONT_DIR="$HOME/.local/share/fonts/MesloNerdFont"
  mkdir -p "$FONT_DIR"
  if curl -fsSL --retry 3 -o "$TMP/Meslo.tar.xz" \
       "https://github.com/ryanoasis/nerd-fonts/releases/download/$NERD_FONTS_VERSION/Meslo.tar.xz" \
     && tar -xJf "$TMP/Meslo.tar.xz" -C "$FONT_DIR"; then
    fc-cache -f "$HOME/.local/share/fonts"
    ok "Font installed"
  else
    warn "Font install failed; prompt symbols show as boxes until you install a Nerd Font."
  fi
fi

# ---------- Oh My Bash + ble.sh ----------------------------------------------
# Cloned directly: Oh My Bash's own installer would replace ~/.bashrc itself
if [[ -f $HOME/.oh-my-bash/oh-my-bash.sh ]]; then
  ok "Oh My Bash already installed (it updates itself)"
else
  info "Installing Oh My Bash"
  git clone -q --depth 1 https://github.com/ohmybash/oh-my-bash.git "$HOME/.oh-my-bash"
fi

info "Installing ble.sh"
git clone -q --recursive --depth 1 --shallow-submodules https://github.com/akinomyoga/ble.sh.git "$TMP/ble.sh"
make -s -C "$TMP/ble.sh" install PREFIX="$HOME/.local" >"$TMP/ble.log" 2>&1 \
  || { cat "$TMP/ble.log"; die "ble.sh build failed."; }
ok "Oh My Bash and ble.sh installed"

# ---------- ~/.bashrc --------------------------------------------------------
cat > "$TMP/bashrc" <<'EOF'
# ~/.bashrc — written by bash-setup.sh. Put your own additions in ~/.bashrc.local

[[ :$PATH: == *:"$HOME/.local/bin":* ]] || export PATH="$HOME/.local/bin:$PATH"

# Only run the rest in interactive shells
case $- in
  *i*) ;;
    *) return;;
esac

# ── ble.sh: must load FIRST (syntax highlighting + autosuggestions) ──
[[ -f ~/.local/share/blesh/ble.sh ]] && source ~/.local/share/blesh/ble.sh --attach=none

# ── bash-completion (skipped if the system already loaded it) ──
if [[ -z ${BASH_COMPLETION_VERSINFO-} && -f /usr/share/bash-completion/bash_completion ]]; then
  source /usr/share/bash-completion/bash_completion
fi

# ── Oh My Bash ──
export OSH="$HOME/.oh-my-bash"
OSH_THEME="powerline-multiline"   # also: font, agnoster, powerline, brainy, modern
OMB_USE_SUDO=true
# DISABLE_AUTO_UPDATE="true"                # stop the update checks
# SCM_GIT_DISABLE_UNTRACKED_DIRTY="true"    # faster prompt in big repos

completions=(git ssh system)
aliases=(general)
plugins=(
  git
  bashmarks          # s <name> to save dir, g <name> to jump, l to list
  sudo               # Alt-S adds/removes sudo in front of the command
  colored-man-pages
)
[[ -f $OSH/oh-my-bash.sh ]] && source "$OSH/oh-my-bash.sh"
# The sudo plugin's own key (Esc Esc) isn't recognized under ble.sh
if [[ ${BLE_VERSION-} ]] && declare -F _omb_plugin_sudo_add_sudo >/dev/null; then
  ble-bind -m emacs -x 'M-s' _omb_plugin_sudo_add_sudo
fi

# ── Editor ──
export EDITOR=nano
export VISUAL="$EDITOR"

# ── fzf: Ctrl-T file picker, Alt-C cd into dir, **<Tab> fuzzy completion ──
# (its Ctrl-R is turned off so it never fights with Atuin)
export FZF_CTRL_R_COMMAND=
command -v fzf >/dev/null && eval "$(fzf --bash)"

# ── Atuin: Ctrl-R history search; Up arrow stays plain bash history ──
command -v atuin >/dev/null && eval "$(atuin init bash --disable-up-arrow)"

# ── zoxide: z <dir> jumps to a directory you've used, zi picks from a list ──
command -v zoxide >/dev/null && eval "$(zoxide init bash)"

# ── eza and bat ──
if command -v eza >/dev/null; then
  alias ls='eza --group-directories-first --icons=auto'
  alias ll='eza -l --group-directories-first --icons=auto --git'
  alias la='eza -la --group-directories-first --icons=auto --git'
  alias lt='eza --tree --level=2 --icons=auto'
fi
if command -v bat >/dev/null; then
  alias cat='bat --paging=never --style=plain'
elif command -v batcat >/dev/null; then   # Debian's name for it
  alias bat='batcat'
  alias cat='batcat --paging=never --style=plain'
fi

# ── Personal ──
alias bashrc='${EDITOR} ~/.bashrc.local && exec bash'
[[ -f ~/.bashrc.local ]] && source ~/.bashrc.local

# ── ble.sh: must attach LAST — keep this as the final line ──
[[ ! ${BLE_VERSION-} ]] || ble-attach
EOF
bash -n "$TMP/bashrc"
if cmp -s "$TMP/bashrc" "$HOME/.bashrc"; then
  ok "$HOME/.bashrc is already up to date"
else
  if [[ -f $HOME/.bashrc ]]; then
    BAK="$HOME/.bashrc.bak-$(date +%Y%m%d-%H%M%S)"
    cp "$HOME/.bashrc" "$BAK"
    ok "Old ~/.bashrc saved as $BAK"
  fi
  cp "$TMP/bashrc" "$HOME/.bashrc"
  ok "$HOME/.bashrc written"
fi

# ---------- Atuin config + history import ------------------------------------
if have atuin; then
  if [[ ! -f $HOME/.config/atuin/config.toml ]]; then
    mkdir -p "$HOME/.config/atuin"
    cat > "$HOME/.config/atuin/config.toml" <<'EOF'
inline_height = 20
style = "compact"
search_mode = "fuzzy"
filter_mode = "global"
filter_mode_shell_up_key_binding = "global"
update_check = false   # pacman/apt keep it up to date
EOF
  fi
  if [[ -s $HOME/.bash_history && ! -f $HOME/.local/share/atuin/history.db ]]; then
    HISTFILE="$HOME/.bash_history" atuin import bash >/dev/null 2>&1 \
      || warn "Couldn't import old history; try: atuin import bash"
  fi
fi

# ---------- Konsole font -----------------------------------------------------
# Only when no default profile is set, so your own profile is left alone
KRC="$HOME/.config/konsolerc"
if grep -qs '^DefaultProfile=' "$KRC"; then
  grep -qsr 'Nerd Font' "$HOME/.local/share/konsole" \
    || warn "Set Konsole's font to MesloLGM Nerd Font: Settings -> Edit Current Profile -> Appearance"
else
  mkdir -p "$HOME/.local/share/konsole" "$HOME/.config"
  cat > "$HOME/.local/share/konsole/NerdFont.profile" <<'EOF'
[Appearance]
Font=MesloLGM Nerd Font,11,-1,5,50,0,0,0,0,0

[General]
Name=Nerd Font
Parent=FALLBACK/
EOF
  if grep -qs '^\[Desktop Entry\]' "$KRC"; then
    sed -i '/^\[Desktop Entry\]/a DefaultProfile=NerdFont.profile' "$KRC"
  else
    printf '\n[Desktop Entry]\nDefaultProfile=NerdFont.profile\n' >> "$KRC"
  fi
  ok "Konsole set to use MesloLGM Nerd Font"
fi

ok "Bash setup done. Open a new terminal, or run: exec bash"
LOGIN_SHELL=$(getent passwd "$(id -un)" | cut -d: -f7)
[[ $LOGIN_SHELL == */bash ]] \
  || warn "Your login shell is $LOGIN_SHELL. To switch to bash: chsh -s /bin/bash"
