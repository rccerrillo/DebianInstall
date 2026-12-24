#!/usr/bin/env bash
# =============================================================================
# 02-debian-postinstall.sh
# Post-install for the Debian sid encrypted-btrfs desktop built by
# 01-debian-install.sh. Ported from kubuntu-postinstall.sh, plus the
# Debian/btrfs pieces (Snapper, grub-btrfs, minimal KDE, VFIO).
#
# Also works after debian-sb-install.sh (shim + systemd-boot + signed UKIs,
# TPM2 auto-unlock), detected from /etc/debian-sb.conf: there the GRUB and
# keyfile parts are skipped, kernel options go in /etc/kernel/cmdline, and
# the UKIs are rebuilt and signed with 'uki-rebuild'. Rollback there:
# snapper list, then sudo snap-rollback <N> (no GRUB snapshot menu).
#
# Run as your NORMAL USER from the TTY after first boot, once you're online
# (nmtui). It asks yes/no before each step and takes a Snapper snapshot
# before every step that changes the system, so any step can be rolled back
# from the GRUB snapshot menu.
#
#    1. System update
#    2. Snapper + grub-btrfs (snapshots in the GRUB menu) + Btrfs Assistant GUI
#    3. Minimal KDE Plasma + Plasma add-ons (+ optional extras)
#   3a. Windows 11 look: Win11OS-dark theme, Win11 icons, Kvantum Manager,
#       + optional Start menu (Menu 11 Next Level)
#   3b. Intel graphics firmware (+ optional: turn GuC back on)
#    4. Core utilities + printing
#    5. Network tools + Remmina
#    6. Sync & VPN: Syncthing, Nextcloud desktop, Tailscale, Mullvad
#    7. Virtualization: QEMU/KVM/libvirt, OVMF, swtpm, SMB, hugepages
#    8. GPU passthrough: NVIDIA card -> vfio-pci (auto-detected; defaults to No on laptops)
#   8b. NVIDIA driver for hybrid laptops (PRIME offload, RTD3 power-off; replaces nouveau)
#    9. Flatpak + Flathub + apps
#   10. Brave Origin + Claude Desktop
#   11. Backup tools
#   11b. Bash setup: Oh My Bash, ble.sh, Atuin, fzf, zoxide, eza, bat (bash-setup.sh)
#   11c. Hibernation: RAM-sized swapfile + resume (hibernate-setup.sh)
#   12. UFW firewall (deny in / allow out + KDE Connect, KRdp, Syncthing, Tailscale, libvirt)
#   13. apt-listbugs
#
# Intel graphics: the installer boots with i915.enable_guc=0 so the iGPU works
# without extra firmware. Mesa goes in with KDE (step 3). Step 3b installs
# firmware-intel-graphics ON ITS OWN, behind a snapshot. It's proven to work
# on this hardware, with or without GuC. NOT installed: intel-media-va-driver-non-free,
# a suspect in the two earlier white-dash boot freezes.
#
# Logs: ~/debian-postinstall.log
# =============================================================================
set -euo pipefail

LOG="$HOME/debian-postinstall.log"
SNAPPER_CFG=root
WIN11_LNF="$HOME/.local/share/plasma/look-and-feel/com.github.yeyushengfan258.Win11OS-dark"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
info() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
have() { command -v "$1" &>/dev/null; }

yesno() {
  local prompt=$1 default=${2:-n} reply hint
  [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
  read -r -p "$prompt $hint " reply || true
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

# apt without dialogs; apt-listbugs stays quiet inside the script
APT=(sudo env DEBIAN_FRONTEND=noninteractive APT_LISTBUGS_FRONTEND=none apt-get -y
     -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Wait for the network (DNS) before downloads; let the user fix it if needed
wait_net() {

  for _ in {1..30}; do
    getent hosts deb.debian.org >/dev/null && return 0
    sleep 2
  done
  warn "No network. Fix it in another terminal (nmtui, or:"
  warn "  nmcli networking off && nmcli networking on), then press Enter."
  read -r _ || true
  getent hosts deb.debian.org >/dev/null
}

# retry CMD...  (3 tries, waiting for the network between them)
retry() {
  local n=1
  until "$@"; do
    ((n >= 3)) && return 1
    warn "Command failed (try $n/3): $*"
    wait_net || true
    n=$((n+1))
  done
}

# Install only packages that exist in the repos, so one renamed package
# doesn't abort the whole transaction (sid renames things).
# When sid is mid-transition (e.g. a new perl whose rebuilt packages haven't
# landed yet), installs fail with "Unable to satisfy dependencies". Then we
# retry the same packages from testing (forky), which only accepts packages
# that install cleanly. forky is pinned at 100, so sid stays the default and
# a later full-upgrade moves everything forward.
install_pkgs() {   # install_pkgs [--no-install-recommends] pkg...
  local opts=() avail=() missing=() p
  [[ ${1:-} == --no-install-recommends ]] && { opts+=("$1"); shift; }
  for p in "$@"; do
    if apt-cache show "$p" &>/dev/null; then avail+=("$p"); else missing+=("$p"); fi
  done
  ((${#missing[@]})) && warn "Not in the repos, skipping: ${missing[*]}"
  ((${#avail[@]})) || return 0
  wait_net
  if "${APT[@]}" install "${opts[@]}" "${avail[@]}"; then
    return 0
  fi
  if ! apt-cache policy | grep -q 'n=forky'; then
    warn "Install failed and no forky fallback source is configured."
    return 1
  fi
  warn "sid can't satisfy these right now (likely a transition); trying testing (forky)"
  if sudo apt-get -s -t forky install "${opts[@]}" "${avail[@]}" | grep -q '^Remv'; then
    warn "forky would REMOVE packages; not doing that automatically:"
    sudo apt-get -s -t forky install "${opts[@]}" "${avail[@]}" | awk '/^Remv/ {print "      " $2}'
    return 1
  fi
  retry "${APT[@]}" -t forky install "${opts[@]}" "${avail[@]}"
}
apt_install()       { install_pkgs "$@"; }
apt_install_norec() { install_pkgs --no-install-recommends "$@"; }

# Snapshot before a step (no-op until Snapper is set up in step 2)
snap() {
  if have snapper && sudo snapper -c "$SNAPPER_CFG" get-config &>/dev/null; then
    sudo snapper -c "$SNAPPER_CFG" create -c number --userdata important=yes -d "$1" && ok "Snapshot: $1"
  fi
}

# Boot setup:  grub   = 01-debian-*install.sh (GRUB, keyfile in the initramfs)
#              sdboot = debian-sb-install.sh  (shim + systemd-boot, signed UKIs, TPM2)
if [[ -f /etc/debian-sb.conf ]]; then
  BOOT_MODE=sdboot; CMDLINE_FILE=/etc/kernel/cmdline
else
  BOOT_MODE=grub;   CMDLINE_FILE=/etc/default/grub
fi

# Any change to the initramfs must keep the LUKS keyfile in it (grub), or be
# rebuilt into a signed UKI (sdboot), or the next boot goes wrong.
rebuild_initramfs() {
  if [[ $BOOT_MODE == sdboot ]]; then
    if sudo uki-rebuild; then ok "UKIs rebuilt and signed"
    else warn "uki-rebuild reported a problem; fix it before rebooting (sudo uki-rebuild)."; fi
    return 0
  fi
  sudo update-initramfs -u -k all
  local img bad=0
  for img in /boot/initrd.img-*; do
    if sudo lsinitramfs "$img" | grep -qE 'cryptroot/keyfiles/.+\.key'; then
      ok "Keyfile present in $(basename "$img")"
    else
      warn "Keyfile MISSING from $(basename "$img")"; bad=1
    fi
  done
  ((bad == 0)) || warn "Check /etc/crypttab and /etc/cryptsetup-initramfs/conf-hook before rebooting!"
}

# kernel_opt add|remove OPTION: edit the kernel command line for this boot setup
kernel_opt() {
  local action=$1 opt=$2
  if [[ $action == add ]]; then
    grep -q -- "$opt" "$CMDLINE_FILE" && return 0
    if [[ $BOOT_MODE == sdboot ]]; then
      sudo sed -i "s|\$| $opt|" "$CMDLINE_FILE"
    else
      sudo sed -i -E "s|^(GRUB_CMDLINE_LINUX_DEFAULT=\")|\1$opt |" "$CMDLINE_FILE"
    fi
  else
    grep -q -- "$opt" "$CMDLINE_FILE" || return 0
    sudo sed -i -E "s| ?${opt//./\\.}||" "$CMDLINE_FILE"
  fi
  if [[ $BOOT_MODE == sdboot ]]; then rebuild_initramfs; else sudo update-grub; fi
}

if [[ $EUID -eq 0 ]]; then
  echo "Run this as your normal user, not root. It uses sudo when needed." >&2
  exit 1
fi

exec > >(tee -a "$LOG") 2>&1
info "Debian sid post-install (log: $LOG)"
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

wait_net

# =============================================================================
# 1. System update
# =============================================================================
info "Step 1: Updating the system"
# testing (forky) as a low-priority fallback for when sid is mid-transition
if [[ ! -f /etc/apt/sources.list.d/forky.sources ]]; then
  sudo tee /etc/apt/sources.list.d/forky.sources >/dev/null <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: forky
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  sudo tee /etc/apt/preferences.d/forky-fallback >/dev/null <<'EOF'
# sid stays the default (500); forky is only used when asked for (-t forky)
Package: *
Pin: release n=forky
Pin-Priority: 100
EOF
  ok "Added testing (forky) as a pinned fallback source"
fi
retry sudo apt-get update
retry "${APT[@]}" upgrade --with-new-pkgs
# full-upgrade only if it removes nothing (sid transitions can propose removals)
if sudo apt-get -s full-upgrade | grep -q '^Remv'; then
  warn "sid is mid-transition; holding back these (full-upgrade would remove them):"
  sudo apt-get -s full-upgrade | awk '/^Remv/ {print "      " $2}'
  warn "Run 'sudo apt full-upgrade' by hand in a few days, once sid settles."
else
  retry "${APT[@]}" full-upgrade
fi
apt_install curl ca-certificates gnupg git make gawk inotify-tools \
            pciutils usbutils lsb-release
ok "System up to date"

if have mokutil; then
  if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    ok "Secure Boot is enabled"
  else
    warn "Secure Boot is OFF. Turn it on in firmware (standard mode, factory keys) when convenient."
  fi
fi

# =============================================================================
# 2. Snapper + grub-btrfs
# =============================================================================
STEP2_Q="Step 2: set up Snapper and grub-btrfs (snapshots in the GRUB menu)?"
[[ $BOOT_MODE == sdboot ]] && STEP2_Q="Step 2: set up Snapper (systemd-boot: roll back with snap-rollback)?"
if yesno "$STEP2_Q" y; then
  info "Installing Snapper and Btrfs Assistant"
  apt_install snapper btrfs-progs btrfs-assistant   # btrfs-assistant: Qt GUI for Snapper/subvolumes

  if ! sudo snapper -c "$SNAPPER_CFG" get-config &>/dev/null; then
    # snapper create-config insists on creating its own nested .snapshots
    # subvolume; swap our @snapshots subvolume back in afterwards.
    sudo umount /.snapshots 2>/dev/null || true
    sudo rmdir /.snapshots 2>/dev/null || true
    sudo snapper -c "$SNAPPER_CFG" create-config /
    sudo btrfs subvolume delete /.snapshots
    sudo mkdir /.snapshots
    sudo mount -a
    sudo chmod 750 /.snapshots
    findmnt -no SOURCE /.snapshots | grep -q '@snapshots' \
      && ok "/.snapshots is the @snapshots subvolume" \
      || warn "/.snapshots is not mounted from @snapshots; check /etc/fstab"
  else
    ok "Snapper config '$SNAPPER_CFG' already exists"
  fi

  sudo snapper -c "$SNAPPER_CFG" set-config ALLOW_GROUPS=sudo SYNC_ACL=yes \
    TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 \
    TIMELINE_LIMIT_WEEKLY=2 TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0 \
    NUMBER_LIMIT=20 NUMBER_LIMIT_IMPORTANT=10
  sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer
  if compgen -G '/etc/apt/apt.conf.d/*snapper*' >/dev/null; then
    ok "Snapper apt hook present (pre/post snapshots on every apt run)"
  else
    warn "No Snapper apt hook found in /etc/apt/apt.conf.d/"
  fi

  if [[ $BOOT_MODE == grub ]]; then
    info "Installing grub-btrfs"
    if dpkg -s grub-btrfs &>/dev/null || [[ -x /etc/grub.d/41_snapshots-btrfs ]]; then
      ok "grub-btrfs already installed"
    elif apt-cache show grub-btrfs &>/dev/null; then
      apt_install grub-btrfs
    else
      warn "grub-btrfs isn't in Debian's repos; installing from upstream"
      if [[ ! -d /opt/grub-btrfs ]]; then
        retry sudo git clone --depth 1 https://github.com/Antynea/grub-btrfs.git /opt/grub-btrfs
      else
        sudo git -C /opt/grub-btrfs pull --ff-only || true
      fi
      sudo make -C /opt/grub-btrfs install
    fi
    sudo systemctl daemon-reload
    sudo systemctl enable --now grub-btrfsd.service \
      && ok "grub-btrfsd watching /.snapshots" \
      || warn "Couldn't start grub-btrfsd; check: systemctl status grub-btrfsd"
  fi

  sudo snapper -c "$SNAPPER_CFG" create -c number --userdata important=yes -d "baseline (post-install start)"
  if [[ $BOOT_MODE == grub ]]; then
    sudo update-grub
    ok "Snapper + grub-btrfs ready"
  else
    ok "Snapper ready. Roll back with: snapper list  then  sudo snap-rollback <N>"
  fi
fi

# =============================================================================
# 3. Minimal KDE Plasma (+ optional extras)
# =============================================================================
if yesno "Step 3: install minimal KDE Plasma?" y; then
  snap "pre-KDE"
  info "Installing minimal KDE Plasma (no recommends)"
  KDE_PKGS=(
    plasma-desktop plasma-workspace kwin-wayland   # shell, panel, compositor
    plasma-login-manager                           # login screen (Plasma's own; replaces SDDM)
    plasma-nm                                      # network applet
    plasma-pa pipewire-audio wireplumber           # sound + volume applet
    konsole dolphin                                # terminal, file manager
    systemsettings kscreen powerdevil              # settings, displays, power
    power-profiles-daemon                          # Power Save / Balanced / Performance modes
    upower                                         # battery info; without it Plasma hides the On AC/On Battery settings
    kinfocenter                                    # Info Center (the battery applet's Energy Information page)
    kde-config-screenlocker kscreenlocker-dev      # Screen Locking page in System Settings
    xdg-desktop-portal-kde polkit-kde-agent-1      # file pickers, admin prompts
    breeze fonts-noto-core                         # theme, fonts
    libgl1-mesa-dri libegl-mesa0 libglx-mesa0      # Mesa OpenGL/EGL (userspace only)
    mesa-vulkan-drivers
    kwalletmanager libpam-kwallet5                 # wallet unlocks at login (no Brave prompts)
    ksshaskpass openssh-client                     # SSH key passphrase from KDE Wallet
    kdeconnect                                     # phone integration (ports opened in step 12)
    partitionmanager                               # KDE Partition Manager
    isoimagewriter                                 # KDE ISO Image Writer (bootable USB sticks)
    plasma-discover packagekit                     # software center
    plasma-discover-backend-flatpak                # Flathub apps in Discover
    krdp                                           # RDP server: System Settings -> Remote Desktop (port 3389, opened in step 12)
    openssl                                        # krdp generates its TLS certificate with it
    plasma-widgets-addons                          # extra widgets (weather, notes, color picker, ...)
    plasma-wallpapers-addons                       # picture-of-the-day, haenau, hunyango, ...
    plasma-runners-addons                          # extra KRunner plugins (units, dictionary, ...)
    plasma-calendar-addons                         # holidays/astronomical events in the clock
    plasma-dataengines-addons                      # data sources some add-on widgets need
    kwin-addons                                    # extra KWin effects and scripts
  )
  apt_install_norec "${KDE_PKGS[@]}"
  # Plasma Login Manager (Plasma 6.6+, testing/sid only). Find its unit and
  # PAM file on the system rather than assuming the packaged names.
  PLM_UNIT=$(systemctl list-unit-files --type=service --no-legend 2>/dev/null \
             | awk '{print $1}' | grep -E '^plasma-?login(-manager)?\.service$' | head -n1)
  if [[ -n $PLM_UNIT ]]; then
    # SDDM pulled in by something else? Make sure it doesn't also start.
    dpkg -s sddm &>/dev/null && sudo systemctl disable sddm.service 2>/dev/null || true
    sudo systemctl enable -f "$PLM_UNIT"     # -f takes over display-manager.service
    # Debian DM units check this file; point it at the login manager
    PLM_BIN=$(systemctl show -p ExecStart --value "$PLM_UNIT" 2>/dev/null \
              | grep -oE 'path=[^ ;]+' | head -n1 | cut -d= -f2)
    [[ -n $PLM_BIN ]] && echo "$PLM_BIN" | sudo tee /etc/X11/default-display-manager >/dev/null
    sudo systemctl set-default graphical.target
    ok "Plasma installed; Plasma Login Manager ($PLM_UNIT) starts on next boot"
  else
    warn "No Plasma Login Manager service found; falling back to SDDM"
    apt_install_norec sddm sddm-theme-breeze
    sudo systemctl enable -f sddm.service
    sudo systemctl set-default graphical.target
  fi

  # KDE Wallet auto-unlock: pam_kwallet5 opens 'kdewallet' with your login
  # password, so Brave and other apps don't prompt for it.
  DM_PAM=""
  for f in /etc/pam.d/plasmalogin /etc/pam.d/plasma-login /etc/pam.d/plasma-login-manager /etc/pam.d/sddm; do
    [[ -f $f ]] && { DM_PAM=$f; break; }
  done
  if [[ -z $DM_PAM ]]; then
    warn "No login-manager PAM file found; KDE Wallet won't auto-unlock at login"
  elif grep -q 'pam_kwallet5' "$DM_PAM"; then
    ok "pam_kwallet5 is in $DM_PAM (wallet unlocks at login)"
  else
    warn "Adding pam_kwallet5 to $DM_PAM"
    sudo sed -i '/^@include common-auth/a -auth   optional        pam_kwallet5.so' "$DM_PAM"
    sudo sed -i '/^@include common-session/a -session optional        pam_kwallet5.so auto_start' "$DM_PAM"
    grep -q 'pam_kwallet5' "$DM_PAM" && ok "pam_kwallet5 added to $DM_PAM" \
      || warn "Couldn't add pam_kwallet5; check $DM_PAM"
  fi

  # SSH agent + KDE Wallet. Debian's openssh-client already provides a
  # per-session agent (ssh-agent.socket -> $XDG_RUNTIME_DIR/openssh_agent),
  # so we only add: ksshaskpass for the passphrase (stored in KDE Wallet)
  # and an autostart that loads the key at login. Don't create a custom
  # ssh-agent.service: it shadows Debian's and every ssh/git call hangs.
  info "Setting up SSH key unlock via KDE Wallet"
  mkdir -p "$HOME/.config/environment.d" "$HOME/.config/autostart" "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  rm -f "$HOME/.config/systemd/user/ssh-agent.service"   # remove any old custom unit
  cat > "$HOME/.config/environment.d/ssh.conf" <<'EOF'
SSH_ASKPASS=/usr/bin/ksshaskpass
SSH_ASKPASS_REQUIRE=prefer
EOF
  cat > "$HOME/.config/autostart/ssh-add.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=SSH key (from KDE Wallet)
Exec=sh -c 'ssh-add -q < /dev/null'
X-KDE-autostart-phase=2
EOF
  if ! grep -qs AddKeysToAgent "$HOME/.ssh/config"; then
    printf 'Host *\n    AddKeysToAgent yes\n' >> "$HOME/.ssh/config"
  fi
  chmod 600 "$HOME/.ssh/config"
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user enable ssh-agent.socket 2>/dev/null \
    && ok "Debian's ssh-agent.socket enabled; key passphrase comes from KDE Wallet" \
    || warn "After logging in to Plasma, check: systemctl --user status ssh-agent.socket"

  if yesno "  Also install the KDE extras (Dolphin plugins, Gwenview, Spectacle, Bluetooth, Ark, Kate)?" y; then
    KDE_EXTRAS=(
      dolphin-plugins          # Git/SVN status, mount ISO, etc. in Dolphin
      gwenview                 # image viewer
      kde-spectacle            # screenshots
      bluedevil                # Bluetooth
      ark kate                 # archives, text editor
      plasma-systemmonitor
      plasma-firewall          # Firewall page in System Settings (manages UFW)
      print-manager            # Printers page in System Settings
    )
    apt_install_norec "${KDE_EXTRAS[@]}"
    ok "KDE extras installed"
  fi
fi

# =============================================================================
# 3a. Windows 11 look (Win11OS-dark global theme, Win11 icons, Kvantum, Start menu)
# =============================================================================
# The repos are pinned to the commits these fixes were tested against.
# To update: change the hashes (git ls-remote <url> HEAD).
WIN11_THEME_REPO=https://github.com/yeyushengfan258/Win11OS-kde
WIN11_THEME_COMMIT=9f021c3e71da7baf59a0614ab858d53b1e455fd5
WIN11_ICONS_REPO=https://github.com/yeyushengfan258/Win11-icon-theme
WIN11_ICONS_COMMIT=a5b460a407da143b32f19a503d7fcebb3edf2371
WIN11_MENU_REPO=https://github.com/dane-berryman/menu-11-next-level
WIN11_MENU_COMMIT=9f68d00301b159c06ff3513336e1ed9b218b41a4

fetch_commit() {   # fetch_commit URL COMMIT DIR
  git init -q "$3" \
    && retry git -C "$3" fetch -q --depth 1 "$1" "$2" \
    && git -C "$3" checkout -q FETCH_HEAD
}

install_win11_theme() {
  local tmp=$1 kvconf="$HOME/.config/Kvantum/kvantum.kvconfig"
  local once="$HOME/.local/share/win11os-theme/apply-once.sh"

  # Kvantum Manager is part of qt-style-kvantum. kwin-style-aurorae draws the
  # theme's title bars (split out of KWin in newer Plasma).
  apt_install_norec qt-style-kvantum qt-style-kvantum-themes kwin-style-aurorae \
                    gtk-update-icon-cache python3 || return 1

  # The theme's own installers; as a normal user they only write to $HOME
  fetch_commit "$WIN11_THEME_REPO" "$WIN11_THEME_COMMIT" "$tmp/theme" || return 1
  fetch_commit "$WIN11_ICONS_REPO" "$WIN11_ICONS_COMMIT" "$tmp/icons" || return 1
  bash "$tmp/theme/install.sh" || return 1
  bash "$tmp/icons/install.sh" || return 1

  # Fix 1: the tooltips carry a leftover light stylesheet that overrides the
  # dark one (light text on a light bubble). Drop it.
  python3 - "$HOME/.local/share/plasma/desktoptheme/Win11OS-dark" <<'EOF' || return 1
import gzip, re, sys
from pathlib import Path
for name in ("widgets/tooltip.svgz", "solid/widgets/tooltip.svgz"):
    f = Path(sys.argv[1]) / name
    svg = gzip.decompress(f.read_bytes()).decode()
    svg = re.sub(r'<style\b(?![^>]*current-color-scheme)[^>]*>.*?</style>', '', svg, flags=re.S)
    f.write_bytes(gzip.compress(svg.encode()))
EOF
  # Fix 2: dark icons, a cursor theme that exists, and window buttons left
  # where Plasma has them (the theme would move them to the left side).
  sed -i -e 's/^Theme=Win11$/Theme=Win11-dark/' \
         -e 's/^cursorTheme=.*/cursorTheme=breeze_cursors/' \
         -e '/^ButtonsOn\(Left\|Right\)=/d' "$WIN11_LNF/contents/defaults" || return 1

  # Same as picking Win11OS-dark in Kvantum Manager
  mkdir -p "$(dirname "$kvconf")"
  if grep -qs '^theme=' "$kvconf"; then
    sed -i 's/^theme=.*/theme=Win11OS-dark/' "$kvconf"
  else
    printf '[General]\ntheme=Win11OS-dark\n' > "$kvconf"
  fi

  # A global theme can only be applied inside a Plasma session, so do it once
  # at the next login. The autostart entry removes itself when that works.
  mkdir -p "$(dirname "$once")" "$HOME/.config/autostart"
  cat > "$once" <<'EOF'
#!/bin/sh
rm -f "$HOME"/.cache/plasma_theme_*.kcache "$HOME"/.cache/plasma-svgelements* "$HOME"/.cache/ksvg-elements*
plasma-apply-lookandfeel -a com.github.yeyushengfan258.Win11OS-dark \
  && rm -f "$HOME/.config/autostart/win11os-theme.desktop"

# Start menu: swap the stock launcher for Menu 11 in place, so it keeps its
# spot on the panel. Plasma must be stopped while its panel config is edited.
rc="$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
flag="$HOME/.local/share/win11os-theme/swap-launcher"
if [ -e "$flag" ] && [ -d "$HOME/.local/share/plasma/plasmoids/menu.11.next.level" ]; then
  n=0
  until grep -qs '^plugin=org\.kde\.plasma\.kickoff$' "$rc" || [ "$n" -ge 60 ]; do
    sleep 1; n=$((n+1))
  done
  if [ "$n" -lt 60 ] && systemctl --user is-active --quiet plasma-plasmashell.service; then
    systemctl --user stop plasma-plasmashell.service
    cp "$rc" "$rc.before-menu11"
    sed -i 's/^plugin=org\.kde\.plasma\.kickoff$/plugin=menu.11.next.level/' "$rc"
    systemctl --user start plasma-plasmashell.service
  fi
  rm -f "$flag"
fi
EOF
  cat > "$HOME/.config/autostart/win11os-theme.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Apply the Win11OS-dark theme (once)
Exec=sh "$once"
OnlyShowIn=KDE;
X-KDE-autostart-phase=2
EOF
}

install_win11_menu() {
  local tmp=$1 dest="$HOME/.local/share/plasma/plasmoids/menu.11.next.level"
  # QML modules it imports (KDE is installed without recommends), plus
  # iproute2/python3 for its system information panel
  apt_install_norec qml6-module-org-kde-plasma-plasma5support \
                    qml6-module-org-kde-kitemmodels qml6-module-org-kde-draganddrop \
                    qml6-module-org-kde-kquickcontrolsaddons qml6-module-org-kde-iconthemes \
                    iproute2 python3 || return 1
  fetch_commit "$WIN11_MENU_REPO" "$WIN11_MENU_COMMIT" "$tmp/menu" || return 1

  # It runs nvidia-smi every 5s while open, even with "Show GPU usage" off,
  # which would wake a powered-down NVIDIA GPU (step 8b). Turn that off.
  sed -i "s/if shutil.which('nvidia-smi'):/if False:  # nvidia-smi would wake the dGPU/" \
    "$tmp/menu/contents/ui/code/system_info.py" || return 1
  sed -i '/name="showGpuUsage"/s/true/false/' "$tmp/menu/contents/config/main.xml" || return 1
  grep -q 'if False:  # nvidia-smi' "$tmp/menu/contents/ui/code/system_info.py" || return 1

  # A plain QML widget: installing it is just copying it into place
  rm -rf "$dest"; mkdir -p "$dest"
  cp -r "$tmp/menu/metadata.json" "$tmp/menu/contents" "$dest/" || return 1
  touch "$HOME/.local/share/win11os-theme/swap-launcher"   # apply-once.sh does the swap
}

if yesno "Step 3a: install the Windows 11 look (Win11OS-dark theme, icons, Kvantum Manager)?" y; then
  snap "pre-win11-theme"
  info "Installing the Win11OS-dark theme, Win11 icons and Kvantum Manager"
  WIN11_TMP=$(mktemp -d)
  if install_win11_theme "$WIN11_TMP"; then
    ok "Win11OS-dark installed; it's applied at your next Plasma login"
    if yesno "  Also use the Windows 11-style Start menu (Menu 11 Next Level)?" y; then
      if install_win11_menu "$WIN11_TMP"; then
        ok "Start menu installed; it replaces the stock launcher at your next Plasma login"
      else
        warn "Start menu install didn't finish; you keep the stock launcher."
      fi
    fi
  else
    warn "Theme install didn't finish; Plasma keeps its default look. Re-run this step later."
  fi
  rm -rf "$WIN11_TMP"
fi

# =============================================================================
# 3b. Intel graphics firmware (DMC, GuC, HuC) + optional GuC enable
# =============================================================================
if yesno "Step 3b: install the Intel graphics firmware (firmware-intel-graphics)?" y; then
  snap "pre-intel-firmware"
  info "Installing firmware-intel-graphics (on its own)"
  apt_install firmware-intel-graphics
  rebuild_initramfs
  ok "Intel firmware installed. With i915.enable_guc=0 still set, the DMC"
  ok "firmware loads after reboot (display power management)."

  if grep -q 'i915.enable_guc=0' "$CMDLINE_FILE"; then
    warn "GuC is currently disabled (i915.enable_guc=0)."
    warn "With the firmware in place GuC worked on this hardware, but if the next"
    warn "boot hangs at a white dash: GRUB -> snapshots -> 'pre-enable-guc'."
    if yesno "  Turn GuC back on (remove i915.enable_guc=0)?" n; then
      snap "pre-enable-guc"
      kernel_opt remove i915.enable_guc=0
      ok "GuC enabled from next boot. Check after reboot: sudo dmesg | grep -i guc"
    else
      if [[ $BOOT_MODE == grub ]]; then
        ok "Keeping i915.enable_guc=0 (safe default). To test GuC once: at GRUB press 'e',"
        ok "delete i915.enable_guc=0 from the 'linux' line, Ctrl+X."
      else
        ok "Keeping i915.enable_guc=0 (safe default). To try GuC later: remove it from"
        ok "/etc/kernel/cmdline, then sudo uki-rebuild (snapshot first: roll back with snap-rollback)."
      fi
    fi
  fi
fi

# =============================================================================
# 4. Core utilities + printing
# =============================================================================
if yesno "Step 4: install core utilities and printing?" y; then
  snap "pre-core-utils"
  info "Installing core utilities and printing"
  CORE_PKGS=(
    plocate                  # fast 'locate'
    man-db manpages
    wget git rclone rsync
    unzip zip 7zip
    htop btop tree jq fastfetch
    fonts-terminus fonts-terminus-otb   # Terminus for Konsole too

    # Printing
    cups cups-filters cups-browsed
    printer-driver-cups-pdf  # print-to-PDF
    printer-driver-gutenprint
    ghostscript
    print-manager

    # Network printer discovery
    avahi-daemon libnss-mdns
  )
  apt_install "${CORE_PKGS[@]}"
  sudo systemctl enable --now cups.service avahi-daemon.service 2>/dev/null || true
  sudo systemctl enable --now plocate-updatedb.timer 2>/dev/null || true
  sudo usermod -aG lpadmin "$USER"
  ok "Core utilities and printing installed"
fi

# =============================================================================
# 5. Network tools
# =============================================================================
if yesno "Step 5: install network tools?" y; then
  snap "pre-network-tools"
  info "Installing network tools"
  NET_PKGS=(
    bind9-dnsutils bind9-host         # dig, nslookup, host
    iputils-ping iputils-tracepath iputils-arping
    inetutils-telnet
    net-tools                         # ifconfig, netstat (legacy)
    traceroute mtr-tiny
    nmap tcpdump iperf3 ethtool whois
    netcat-openbsd
  )
  apt_install "${NET_PKGS[@]}"

  # Remote support client. No recommends (would pull gnome-keyring, which
  # clashes with KDE Wallet); the secret plugin saves passwords in KDE Wallet.
  info "Installing Remmina (RDP/VNC/SSH client)"
  apt_install_norec remmina remmina-plugin-rdp remmina-plugin-vnc remmina-plugin-secret
  ok "Network tools installed"
fi

# =============================================================================
# 6. Sync & VPN: Syncthing, Nextcloud desktop, Tailscale, Mullvad
# =============================================================================
if yesno "Step 6: install Syncthing, Nextcloud desktop, Tailscale and Mullvad VPN?" y; then
  snap "pre-sync-vpn"

  info "Installing Syncthing"
  apt_install syncthing
  systemctl --user enable syncthing.service 2>/dev/null \
    && ok "Syncthing enabled as a user service (http://127.0.0.1:8384 after login)" \
    || warn "Enable it after logging in to Plasma: systemctl --user enable --now syncthing"

  info "Installing Nextcloud desktop client (+ Dolphin integration)"
  apt_install_norec nextcloud-desktop dolphin-nextcloud
  dpkg -s nextcloud-desktop &>/dev/null \
    && ok "Nextcloud installed; launch it once to add your server (it autostarts after that)"

  info "Installing Tailscale"
  if have tailscale; then
    ok "Tailscale already installed"
  elif wait_net && curl -fsSL https://tailscale.com/install.sh | sh; then
    ok "Tailscale installed"
  else
    warn "Tailscale install failed. Retry with: curl -fsSL https://tailscale.com/install.sh | sh"
  fi
  have tailscale && sudo systemctl enable tailscaled.service

  info "Installing Mullvad VPN"
  if ! dpkg -s mullvad-vpn &>/dev/null; then
    retry sudo curl -fsSLo /usr/share/keyrings/mullvad-keyring.asc \
      https://repository.mullvad.net/deb/mullvad-keyring.asc
    echo "deb [signed-by=/usr/share/keyrings/mullvad-keyring.asc arch=$(dpkg --print-architecture)] https://repository.mullvad.net/deb/stable stable main" \
      | sudo tee /etc/apt/sources.list.d/mullvad.list >/dev/null
    retry sudo apt-get update
  fi
  apt_install mullvad-vpn
  if dpkg -s mullvad-vpn &>/dev/null; then
    sudo systemctl enable mullvad-daemon.service
    ok "Mullvad VPN installed (daemon starts on next boot)"
  fi
fi

# =============================================================================
# 7. Virtualization: QEMU / KVM / libvirt + TPM + SMB + hugepages
# =============================================================================
if yesno "Step 7: install the virtualization stack?" y; then
  snap "pre-virtualization"
  info "Installing virtualization stack"
  VIRT_PKGS=(
    qemu-system-x86 qemu-utils
    libvirt-daemon-system libvirt-clients
    virt-manager virt-viewer virtinst
    ovmf                     # UEFI + Secure Boot firmware for Win11
    swtpm swtpm-tools        # TPM 2.0 for Win11
    dnsmasq-base
    virtiofsd
    bridge-utils
    cpu-checker              # kvm-ok

    # SMB / CIFS
    samba smbclient cifs-utils kio-extras
  )
  apt_install "${VIRT_PKGS[@]}"

  info "Configuring virtualization"
  [[ -e /dev/kvm ]] && ok "KVM is available" \
    || warn "/dev/kvm missing: enable Intel VT-x and VT-d in firmware"
  sudo systemctl enable --now libvirtd.service 2>/dev/null || true
  sudo usermod -aG libvirt,kvm "$USER"

  mkdir -p "$HOME/.config/libvirt"
  grep -qs '^uri_default' "$HOME/.config/libvirt/libvirt.conf" \
    || echo 'uri_default = "qemu:///system"' >> "$HOME/.config/libvirt/libvirt.conf"

  # Move libvirt's NAT network off 192.168.122.x if the LAN already uses it
  if sudo virsh net-info default &>/dev/null; then
    if ip -4 route | grep -v virbr | grep -q '192\.168\.122\.'; then
      warn "Your LAN uses 192.168.122.0/24; moving libvirt's network to 192.168.123.0/24"
      sudo virsh net-destroy default 2>/dev/null || true
      sudo virsh net-dumpxml default | sed 's/192\.168\.122\./192.168.123./g' > /tmp/default-net.xml
      sudo virsh net-define /tmp/default-net.xml && rm -f /tmp/default-net.xml
    fi
    sudo virsh net-autostart default >/dev/null
    sudo virsh net-start default 2>/dev/null || true
    ok "libvirt 'default' network active and set to autostart"
  fi

  # Samba server off until you configure shares
  sudo systemctl disable --now smbd.service nmbd.service 2>/dev/null || true

  # VM disk images must live on the No_COW subvolume
  if lsattr -d /var/lib/libvirt/images 2>/dev/null | awk '{print $1}' | grep -q C; then
    ok "/var/lib/libvirt/images is No_COW (+C)"
  else
    warn "/var/lib/libvirt/images is NOT No_COW. If it's empty: sudo chattr +C /var/lib/libvirt/images"
  fi

  # Hugepages for the Win11 VM
  MEM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
  if yesno "  Reserve hugepages for the Win11 VM? (this RAM is set aside permanently)" y; then
    read -r -p "  VM memory in GiB [16] (host has ~${MEM_GB} GiB): " HP_GB || true
    HP_GB=${HP_GB:-16}
    if [[ $HP_GB =~ ^[0-9]+$ ]] && ((HP_GB > 0 && HP_GB < MEM_GB - 8)); then
      echo "vm.nr_hugepages = $((HP_GB * 512))" | sudo tee /etc/sysctl.d/40-hugepages.conf >/dev/null
      sudo sysctl --system >/dev/null
      ok "Hugepages: $((HP_GB * 512)) x 2 MiB = ${HP_GB} GiB ($(awk '/HugePages_Total/ {print $2}' /proc/meminfo) allocated now; all after reboot)"
    else
      warn "Skipped: enter a whole number leaving at least 8 GiB for the host."
    fi
  fi
  ok "Virtualization configured (Samba server left disabled)"
fi

# =============================================================================
# 8. GPU passthrough: NVIDIA -> vfio-pci
# =============================================================================
# Laptops (hybrid Intel + NVIDIA, e.g. Precision 5540) power the dGPU off
# when idle. Bound to vfio-pci with no VM using it, it drops to D3cold and
# never wakes ("vfio-pci ...: not ready 65535ms after resume; giving up"),
# which hangs shutdown and reboot. So on a laptop this step defaults to No,
# and if you bind anyway the card is kept out of D3 (disable_idle_d3=1).
IS_LAPTOP=0
case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null) in
  8|9|10|11|14|30|31|32) IS_LAPTOP=1 ;;   # portable/laptop/notebook/tablet/convertible
esac
compgen -G '/sys/class/power_supply/BAT*' >/dev/null && IS_LAPTOP=1
STEP8_DEFAULT=y
if ((IS_LAPTOP)); then
  STEP8_DEFAULT=n
  warn "This looks like a laptop ($(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown))."
  warn "Binding a laptop's NVIDIA GPU to vfio-pci can hang shutdown/reboot; skipping is recommended."
  [[ -f /etc/modprobe.d/vfio.conf ]] \
    && warn "/etc/modprobe.d/vfio.conf already exists; remove it + rebuild the initramfs if you don't pass the GPU through."
fi
if yesno "Step 8: bind the NVIDIA card to vfio-pci for passthrough?" "$STEP8_DEFAULT"; then
  info "Detecting NVIDIA devices"
  mapfile -t NV_LINES < <(lspci -Dnn -d 10de: || true)
  if ((${#NV_LINES[@]} == 0)); then
    warn "No NVIDIA devices found; skipping."
  else
    printf '    %s\n' "${NV_LINES[@]}"
    NV_IDS=$(printf '%s\n' "${NV_LINES[@]}" | grep -o '\[10de:[0-9a-f]\{4\}\]' | tr -d '[]' | sort -u | paste -sd, -)

    # Warn if the NVIDIA card is the boot display (should be the iGPU)
    for line in "${NV_LINES[@]}"; do
      addr=${line%% *}
      if [[ $(cat "/sys/bus/pci/devices/$addr/boot_vga" 2>/dev/null) == 1 ]]; then
        warn "$addr is the BOOT display. Set the iGPU as primary in firmware and"
        warn "plug the monitor into the motherboard, or you'll get no host display."
      fi
    done

    if [[ -z $(ls -A /sys/kernel/iommu_groups 2>/dev/null) ]]; then
      warn "IOMMU is not active. Check VT-d in firmware and intel_iommu=on in /proc/cmdline."
    else
      for line in "${NV_LINES[@]}"; do
        addr=${line%% *}
        grp=$(basename "$(readlink -f "/sys/bus/pci/devices/$addr/iommu_group")" 2>/dev/null || echo '?')
        ok "$addr is in IOMMU group $grp"
      done
    fi

    if yesno "  Bind these IDs to vfio-pci: $NV_IDS ?" "$STEP8_DEFAULT"; then
      snap "pre-vfio"
      sudo tee /etc/modprobe.d/vfio.conf >/dev/null <<EOF
# T1000 (and its audio function) reserved for the Win11 VM
options vfio-pci ids=$NV_IDS
softdep nouveau pre: vfio-pci
softdep nvidia pre: vfio-pci
softdep snd_hda_intel pre: vfio-pci
EOF
      if ((IS_LAPTOP)); then
        # Keep the dGPU in D0 so it can't get stuck in D3cold (costs battery/heat)
        echo 'options vfio-pci disable_idle_d3=1' | sudo tee -a /etc/modprobe.d/vfio.conf >/dev/null
        warn "Laptop: added disable_idle_d3=1 (GPU stays powered; expect more battery drain)."
      fi
      if [[ $BOOT_MODE == sdboot ]]; then
        # dracut: load vfio early so it claims the card before nouveau/nvidia
        echo 'force_drivers+=" vfio vfio_iommu_type1 vfio_pci "' \
          | sudo tee /etc/dracut.conf.d/20-vfio.conf >/dev/null
      else
        for m in vfio vfio_iommu_type1 vfio_pci; do
          grep -qx "$m" /etc/initramfs-tools/modules || echo "$m" | sudo tee -a /etc/initramfs-tools/modules >/dev/null
        done
      fi
      rebuild_initramfs
      ok "vfio-pci binding set; after reboot check: lspci -nnk -d 10de:"
    fi
  fi
fi

# =============================================================================
# 8b. NVIDIA driver for hybrid laptops (Intel display + NVIDIA offload)
# =============================================================================
# On laptops nouveau can't reliably wake a powered-off Turing dGPU, so
# shutdown hangs for minutes in kwin_wayland/user@ (nouveau rpm_resume).
# Debian's NVIDIA driver powers the card down (RTD3) and wakes it cleanly.
# Skipped when the card is reserved for a VM (vfio.conf from step 8).
NV_PRESENT=0
lspci -d 10de::0300 2>/dev/null | grep -q . && NV_PRESENT=1
lspci -d 10de::0302 2>/dev/null | grep -q . && NV_PRESENT=1
if ((NV_PRESENT)) && [[ ! -f /etc/modprobe.d/vfio.conf ]] \
   && yesno "Step 8b: install the NVIDIA driver (PRIME offload, dGPU powers off when idle)?" "$( ((IS_LAPTOP)) && echo y || echo n)"; then
  snap "pre-nvidia"
  info "Installing the NVIDIA driver (DKMS build for each kernel; takes a few minutes)"
  # headers so DKMS can build for every installed kernel; GSP firmware for Turing+
  apt_install linux-headers-amd64 nvidia-kernel-dkms nvidia-driver firmware-nvidia-gsp \
              nvidia-suspend-common switcheroo-control

  info "Configuring power management and modesetting"
  # Debian names the modules nvidia-current*, upstream nvidia*; options for
  # both so it works whichever the package uses.
  sudo tee /etc/modprobe.d/nvidia-laptop.conf >/dev/null <<'EOF'
# Written by the post-install script (step 8b)
# Fine-grained runtime power management (RTD3): dGPU powers off when idle (Turing needs 0x02)
options nvidia         NVreg_DynamicPowerManagement=0x02 NVreg_PreserveVideoMemoryAllocations=1 NVreg_TemporaryFilePath=/var/tmp
options nvidia-current NVreg_DynamicPowerManagement=0x02 NVreg_PreserveVideoMemoryAllocations=1 NVreg_TemporaryFilePath=/var/tmp
options nvidia-drm         modeset=1 fbdev=1
options nvidia-current-drm modeset=1 fbdev=1
EOF
  sudo tee /etc/modprobe.d/blacklist-nouveau.conf >/dev/null <<'EOF'
# NVIDIA's driver owns the dGPU; nouveau hung shutdown on this hardware
blacklist nouveau
options nouveau modeset=0
EOF
  # Let the PCI core runtime-suspend the dGPU (VGA/3D + its audio function)
  sudo tee /etc/udev/rules.d/80-nvidia-pm.rules >/dev/null <<'EOF'
ACTION=="bind",   SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030000", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind",   SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030200", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="bind",   SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030000", TEST=="power/control", ATTR{power/control}="on"
ACTION=="unbind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030200", TEST=="power/control", ATTR{power/control}="on"
EOF
  # Dell Precision 5540 / XPS 15 7590 (same board): the dGPU doesn't come back
  # from D3cold ("not ready 65535ms after resume; giving up"), hanging shutdown
  # and resume under any driver. Keep it out of D3cold; it still idles in D3hot.
  if grep -qiE 'Precision 5540|XPS 15 7590' /sys/class/dmi/id/product_name 2>/dev/null; then
    echo 'ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030[02]00", ATTR{d3cold_allowed}="0"' \
      | sudo tee /etc/udev/rules.d/81-nvidia-no-d3cold.rules >/dev/null
    ok "$(cat /sys/class/dmi/id/product_name): dGPU kept out of D3cold (avoids shutdown/resume hang)"
  fi

  for svc in nvidia-suspend nvidia-hibernate nvidia-resume; do
    systemctl list-unit-files "$svc.service" &>/dev/null && sudo systemctl enable "$svc.service" 2>/dev/null || true
  done
  sudo systemctl enable switcheroo-control.service 2>/dev/null || true

  # prime-run: start one app on the NVIDIA GPU (KDE also offers
  # right-click -> "Run using Dedicated Graphics Card" via switcheroo-control)
  sudo tee /usr/local/bin/prime-run >/dev/null <<'EOF'
#!/bin/sh
export __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only
exec "$@"
EOF
  sudo chmod 755 /usr/local/bin/prime-run

  # The SB installer's boot-safe fallback isn't needed once the driver owns the dGPU
  if grep -q 'nouveau.runpm=0' "$CMDLINE_FILE"; then
    sudo sed -i -E 's/ ?nouveau\.runpm=0//' "$CMDLINE_FILE"
    [[ $BOOT_MODE == grub ]] && sudo update-grub
    ok "Removed nouveau.runpm=0 from the kernel command line"
  fi
  rebuild_initramfs

  # Did DKMS build the module for the running kernel?
  if dkms status 2>/dev/null | grep -E "nvidia.*$(uname -r).*installed" >/dev/null; then
    ok "NVIDIA module built for $(uname -r)"
  else
    warn "DKMS didn't report an NVIDIA module for $(uname -r). Check: dkms status"
    warn "Until it builds, the dGPU stays unused (nouveau is blacklisted), so shutdown won't hang."
  fi

  # Secure Boot: DKMS signs the module with /var/lib/dkms/mok.key; the
  # matching certificate must be enrolled once in shim's MOK list.
  MOK_PUB=/var/lib/dkms/mok.pub
  if have mokutil && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    if [[ ! -f $MOK_PUB ]]; then
      warn "No $MOK_PUB yet; after DKMS creates it, run: sudo mokutil --import $MOK_PUB"
    elif mokutil --test-key "$MOK_PUB" 2>/dev/null | grep -qi 'already enrolled'; then
      ok "DKMS signing key already enrolled for Secure Boot"
    else
      warn "Secure Boot is on: enroll the DKMS signing key so the NVIDIA module can load."
      warn "Pick a one-time password now; you'll type it ONCE in the blue MOK screen at next boot."
      sudo mokutil --import "$MOK_PUB" || warn "mokutil failed; rerun: sudo mokutil --import $MOK_PUB"
      warn "NEXT BOOT: blue 'Perform MOK management' screen -> Enroll MOK -> Continue -> Yes"
      warn "           -> type that password -> Reboot. (Miss it and NVIDIA just won't load.)"
    fi
  fi
  ok "NVIDIA driver configured (active after reboot)"
fi

# =============================================================================
# 9. Flatpak apps
# =============================================================================
if yesno "Step 9: install Flatpak and apps?" y; then
  snap "pre-flatpak"
  info "Installing Flatpak"
  apt_install flatpak
  dpkg -s plasma-discover &>/dev/null && apt_install_norec plasma-discover-backend-flatpak
  retry sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo

  FLATPAKS=(
    com.github.tchx84.Flatseal              # Flatpak permissions editor
    io.github.flattool.Warehouse            # Flatpak manager
    io.github.giantpinkrobots.flatsweep     # leftover cleaner
    com.microsoft.Edge
    com.ticktick.TickTick
    com.notesnook.Notesnook                 # notes (replaces Joplin)
    io.github.diegopvlk.Cine                # mpv-based video player
    org.fkoehler.KTailctl                   # Tailscale GUI for KDE
    org.gnome.Calculator
    org.kde.kamoso                          # webcam
    org.libreoffice.LibreOffice
    org.mozilla.Thunderbird
    us.zoom.Zoom
    org.gtk.Gtk3theme.Breeze                # Breeze for GTK Flatpaks
  )
  info "Installing Flatpak apps"
  wait_net
  retry sudo flatpak install -y --noninteractive --system flathub "${FLATPAKS[@]}"
  ok "Flatpak apps installed"
fi

# =============================================================================
# 10. Vendor apps: Brave Origin, Claude Desktop
# =============================================================================
if yesno "Step 10: install Brave Origin and Claude Desktop?" y; then
  snap "pre-vendor-apps"
  info "Installing Brave Origin (official Brave installer)"
  if dpkg -s brave-origin &>/dev/null; then
    ok "Brave Origin already installed"
  elif wait_net && curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh; then
    ok "Brave Origin installed"
  else
    warn "Brave Origin install failed. Retry: curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh"
  fi

  info "Installing Claude Desktop (Anthropic's apt repository)"
  if dpkg -s claude-desktop &>/dev/null; then
    ok "Claude Desktop already installed"
  else
    CLAUDE_KEY=/usr/share/keyrings/claude-desktop-archive-keyring.asc
    CLAUDE_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
    retry sudo curl -fsSLo "$CLAUDE_KEY" https://downloads.claude.ai/claude-desktop/key.asc
    if gpg --show-keys --with-colons "$CLAUDE_KEY" 2>/dev/null | grep -q "^fpr:.*$CLAUDE_FPR"; then
      echo "deb [arch=amd64,arm64 signed-by=$CLAUDE_KEY] https://downloads.claude.ai/claude-desktop/apt/stable stable main" \
        | sudo tee /etc/apt/sources.list.d/claude-desktop.list >/dev/null
      retry sudo apt-get update
      # No recommends: they'd pull gnome-keyring, which fights KDE Wallet over
      # the sign-in. Cowork's VM needs (qemu-system-x86, ovmf, virtiofsd) are
      # listed explicitly; step 7 installs them too.
      apt_install_norec claude-desktop qemu-system-x86 ovmf virtiofsd
    else
      warn "Claude signing key fingerprint didn't match $CLAUDE_FPR; skipping."
      sudo rm -f "$CLAUDE_KEY"
    fi
  fi
  if dpkg -s claude-desktop &>/dev/null; then
    # Cowork also needs /dev/vhost-vsock (kvm group is added in step 7)
    echo vhost_vsock | sudo tee /etc/modules-load.d/vhost_vsock.conf >/dev/null
    sudo modprobe vhost_vsock 2>/dev/null || true
    sudo usermod -aG kvm "$USER"
    ok "Claude Desktop installed (updates come with apt upgrade)"
  fi
fi

# =============================================================================
# 11. Backup tools
# =============================================================================
if yesno "Step 11: install backup tools?" y; then
  snap "pre-backup-tools"
  info "Installing backup tools"
  # No Timeshift: Snapper already handles system snapshots on btrfs, and
  # running both against the same subvolumes causes conflicts.
  BACKUP_PKGS=(
    restic                  # encrypted, deduplicated backups
    borgbackup borgmatic    # Borg + config-driven runs
    vorta                   # Qt GUI for Borg
    rsync rclone
    btrfs-progs             # btrfs send/receive for snapshot backups
    partclone clonezilla    # imaging
  )
  apt_install "${BACKUP_PKGS[@]}"
  ok "Backup tools installed"
fi

# =============================================================================
# 11b. Bash setup: Oh My Bash, ble.sh, Atuin, fzf, zoxide, eza, bat
# =============================================================================
if yesno "Step 11b: set up bash (Oh My Bash, ble.sh, Atuin, fzf, zoxide, eza, bat)?" y; then
  # Use the copy next to this script if there is one, else get it from the repo
  BASH_SETUP="$(dirname "$(readlink -f "$0")")/bash-setup.sh"
  if [[ ! -f $BASH_SETUP ]]; then
    BASH_SETUP="$HOME/bash-setup.sh"
    curl -fsSL --retry 3 -o "$BASH_SETUP" \
      https://raw.githubusercontent.com/rccerrillo/DebianInstall/main/bash-setup.sh || rm -f "$BASH_SETUP"
  fi
  if [[ -f $BASH_SETUP ]] && bash "$BASH_SETUP"; then
    ok "Bash set up"
  else
    warn "Bash setup didn't finish. Retry later with bash-setup.sh from the DebianInstall repo."
  fi
fi

# =============================================================================
# 11c. Hibernation: RAM-sized swapfile next to zram + resume setup
# =============================================================================
# zram can't hold a hibernation image, so Plasma won't offer Hibernate until a
# disk swapfile exists. hibernate-setup.sh adds one (sized to RAM, which also
# covers a running VM) and the resume settings. With Secure Boot on, Debian's
# kernel lockdown blocks hibernation; the script detects that and says so.
if yesno "Step 11c: set up hibernation (RAM-sized swapfile + resume)?" "$( ((IS_LAPTOP)) && echo y || echo n)"; then
  HIB_SETUP="$(dirname "$(readlink -f "$0")")/hibernate-setup.sh"
  if [[ ! -f $HIB_SETUP ]]; then
    HIB_SETUP="$HOME/hibernate-setup.sh"
    curl -fsSL --retry 3 -o "$HIB_SETUP" \
      https://raw.githubusercontent.com/rccerrillo/DebianInstall/main/hibernate-setup.sh || rm -f "$HIB_SETUP"
  fi
  if [[ -f $HIB_SETUP ]] && bash "$HIB_SETUP"; then
    ok "Hibernation step done"
  else
    warn "Hibernation setup didn't finish. Retry later with hibernate-setup.sh from the DebianInstall repo."
  fi
fi

# =============================================================================
# 12. UFW firewall
# =============================================================================
if yesno "Step 12: set up the UFW firewall?" y; then
  snap "pre-ufw"
  info "Configuring UFW"
  apt_install ufw
  sudo ufw default deny incoming
  sudo ufw default allow outgoing

  sudo ufw allow 1714:1764/tcp comment 'KDE Connect'
  sudo ufw allow 1714:1764/udp comment 'KDE Connect'
  ok "KDE Connect ports 1714-1764 open"

  if dpkg -s krdp &>/dev/null; then
    sudo ufw allow 3389/tcp comment 'KRdp (Remote Desktop)'
    ok "KRdp port 3389/tcp open"
  fi

  if have syncthing; then
    sudo ufw allow 22000/tcp comment 'Syncthing'
    sudo ufw allow 22000/udp comment 'Syncthing'
    sudo ufw allow 21027/udp comment 'Syncthing discovery'
    ok "Syncthing ports open"
  fi

  if have tailscale; then
    sudo ufw allow in on tailscale0 comment 'Tailscale'
    ok "Inbound on tailscale0 allowed (Tailscale ACLs still apply)"
  fi

  if have virsh; then
    # libvirt NAT network (virbr0): DHCP + DNS from the host, and routing
    sudo ufw allow in on virbr0 to any port 67 proto udp comment 'libvirt DHCP'
    sudo ufw allow in on virbr0 to any port 53 comment 'libvirt DNS'
    sudo ufw route allow in on virbr0 comment 'libvirt NAT'
    sudo ufw route allow out on virbr0 comment 'libvirt NAT'
    ok "libvirt virbr0 rules added (bridged br0 VMs aren't filtered by UFW)"
  fi

  sudo ufw --force enable
  sudo systemctl enable --now ufw.service
  sudo ufw status verbose
  ok "UFW enabled"
fi

# =============================================================================
# 13. apt-listbugs (last, so it can't block the vendor installers above)
# =============================================================================
if yesno "Step 13: install apt-listbugs (warns about known sid bugs before upgrades)?" y; then
  apt_install apt-listbugs
  ok "apt-listbugs installed: 'sudo apt full-upgrade' now lists RC bugs and lets you pin"
fi

# =============================================================================
# Checks
# =============================================================================
info "Final checks"
FAILS=0
chk() { local d=$1; shift; if "$@" &>/dev/null; then ok "$d"; else warn "FAIL: $d"; FAILS=$((FAILS+1)); fi; }
chk "Root is the @ subvolume"            bash -c "findmnt -no SOURCE / | grep -q '\[/@\]'"
if [[ $BOOT_MODE == sdboot ]]; then
  chk "Secure Boot enabled"                bash -c "mokutil --sb-state | grep -qi 'SecureBoot enabled'"
  chk "Every UKI signed with the MOK key"  sudo bash -c 'source /etc/debian-sb.conf; shopt -s nullglob; u=(/boot/efi/EFI/Linux/*.efi); ((${#u[@]})) || exit 1; for f in "${u[@]}"; do sbverify --cert "$MOK_DIR/mok.pem" "$f" || exit 1; done'
  chk "TPM2 key slot enrolled (auto-unlock)" sudo bash -c 'source /etc/debian-sb.conf; systemd-cryptenroll "/dev/disk/by-uuid/$LUKS_UUID" | grep -q tpm2'
else
  chk "Keyfile in current initramfs"       bash -c "sudo lsinitramfs /boot/initrd.img-\$(uname -r) | grep -qE 'cryptroot/keyfiles/.+\\.key'"
  dpkg -s firmware-intel-graphics &>/dev/null && chk "firmware-intel-graphics in initramfs" bash -c "sudo lsinitramfs /boot/initrd.img-\$(uname -r) | grep -q 'i915/.*dmc'"
fi
chk "Intel GPU not wedged"               bash -c "! sudo dmesg | grep -qi 'declaring it wedged'"
have snapper  && chk "Snapper config '$SNAPPER_CFG'"       sudo snapper -c "$SNAPPER_CFG" get-config
[[ $BOOT_MODE == grub ]] && have snapper && chk "grub-btrfsd running" systemctl is-active grub-btrfsd
chk "Login manager enabled"              bash -c "systemctl is-enabled display-manager.service >/dev/null && systemctl show -p Id --value display-manager.service | grep -qE 'plasma|sddm'"
have virsh    && chk "libvirtd active"                     systemctl is-active libvirtd
[[ -f /etc/modprobe.d/vfio.conf ]] && chk "vfio.conf present" test -s /etc/modprobe.d/vfio.conf
chk "KDE Wallet unlocks at login (pam_kwallet5)" bash -c "grep -qs pam_kwallet5 /etc/pam.d/plasmalogin /etc/pam.d/plasma-login /etc/pam.d/plasma-login-manager /etc/pam.d/sddm"
[[ -f $HOME/.config/autostart/ssh-add.desktop ]] && chk "No custom ssh-agent.service shadowing Debian's" test ! -e "$HOME/.config/systemd/user/ssh-agent.service"
[[ -f /etc/udev/rules.d/81-nvidia-no-d3cold.rules ]] && chk "NVIDIA dGPU kept out of D3cold" bash -c "grep -qx 0 /sys/bus/pci/devices/0000:01:00.0/d3cold_allowed"
[[ -f /etc/modprobe.d/nvidia-laptop.conf ]] && chk "NVIDIA driver loaded (not nouveau)" bash -c "lsmod | grep -q '^nvidia' && ! lsmod | grep -q '^nouveau'"
have ufw      && chk "UFW active"                          bash -c "sudo ufw status | grep -q 'Status: active'"
have ufw      && chk "UFW allows KDE Connect (1714-1764)"  bash -c "sudo ufw status | grep -q '1714:1764'"
dpkg -s krdp &>/dev/null && have ufw && chk "UFW allows KRdp (3389/tcp)" bash -c "sudo ufw status | grep -q '3389/tcp'"
dpkg -s claude-desktop &>/dev/null && chk "vhost_vsock loads at boot (Cowork)" test -s /etc/modules-load.d/vhost_vsock.conf
compgen -G '/sys/class/power_supply/BAT*' >/dev/null && chk "UPower sees the battery" bash -c "upower -e | grep -q battery"
[[ -d $WIN11_LNF ]] && chk "Kvantum Manager installed"    have kvantummanager
[[ -d $WIN11_LNF ]] && chk "Win11OS-dark theme + icons"    test -d "$HOME/.local/share/icons/Win11-dark" -a -f "$HOME/.config/Kvantum/Win11OS-dark/Win11OS-dark.kvconfig"
((FAILS)) && warn "$FAILS check(s) failed; see above and $LOG" || ok "All checks passed"

# Lean Hyper-V block that fixed the Win11 boot loop on the other PC
cat > "$HOME/win11-hyperv-block.xml" <<'EOF'
<!-- Paste into the Win11 VM's <features> (virsh edit). Leave out
     reenlightenment and stimer/direct: they caused the repair-loop boot.
     Keep VMX exposed (no vmx 'disable' line) so VBS/Credential Guard work. -->
<hyperv mode="custom">
  <relaxed state="on"/>
  <vapic state="on"/>
  <spinlocks state="on" retries="8191"/>
  <vpindex state="on"/>
  <runtime state="on"/>
  <synic state="on"/>
  <stimer state="on"/>
  <frequencies state="on"/>
  <tlbflush state="on"/>
  <ipi state="on"/>
  <avic state="on"/>
</hyperv>
<!-- Also add:  <memoryBacking><hugepages/></memoryBacking> -->
EOF
ok "Saved ~/win11-hyperv-block.xml for the VM"

echo
ok "Post-install complete."
cat <<'EOF'

Next steps:
  * Graphics: in Plasma, check the renderer says "Mesa Intel" (not llvmpipe):
      qdbus6 org.kde.KWin /KWin supportInformation | grep -i renderer
    and that the firmware loaded:  sudo dmesg | grep -iE 'dmc|guc'
    If boot hangs at a white dash: GRUB -> snapshots -> "pre-intel-firmware",
    then restore it with Btrfs Assistant.
  * Theme:       (step 3a) Win11OS-dark is applied at your first Plasma login;
                 log out and back in once so every app picks it up. Change the
                 app style in Kvantum Manager. Back to stock:
                   plasma-apply-lookandfeel -a org.kde.breezedark.desktop
  * Start menu:  (step 3a) the panel restarts once at the first login while Menu
                 11 Next Level takes the launcher's place. To switch launchers,
                 right-click it -> Show Alternatives.
  * Bash:        (step 11b) open a new Konsole window. Ctrl-R history search, Ctrl-T
                 find files, Alt-C jump to a folder, Alt-S toggle sudo, z <dir>.
                 Put your own aliases in ~/.bashrc.local.
  * KDE Wallet: let the first app create the wallet named 'kdewallet', type
    Blowfish (not GPG), password = your LOGIN password. It then opens
    automatically at every login. (Doesn't work with autologin; if you
    change your login password, change the wallet's in KWallet Manager too.)
  * SSH keys: if you have one (~/.ssh/id_ed25519), the first Plasma login
    asks for its passphrase. Tick "Remember password"; after that the key
    loads silently every login. Check with: ssh-add -l
  * Reboot: the Plasma login screen starts, group changes (libvirt, kvm, lpadmin) take effect,
    hugepages and vfio-pci binding apply.
  * After reboot:
      lspci -nnk -d 10de:        -> "Kernel driver in use: vfio-pci"
      grep Huge /proc/meminfo    -> HugePages_Total as reserved
      snapper list               -> snapshots; also in GRUB's snapshot menu
  * Tailscale:   sudo tailscale up
                 sudo tailscale set --operator=$USER   (KTailctl without root)
  * Mullvad:     mullvad account login <account-number>
  * Syncthing:   http://127.0.0.1:8384  (systemctl --user enable --now syncthing if not running)
  * Nextcloud:   open "Nextcloud Desktop" once to add your server; sync status
                 then shows as overlay icons in Dolphin.
  * Claude:      launch "Claude" from the menu and sign in. The sign-in is kept
                 in KDE Wallet (don't install gnome-keyring alongside it).
                 Cowork needs the kvm group, so log out/in (or reboot) first.
  * Remote:      System Settings -> Remote Desktop: add a user + password, turn
                 on "Enable RDP server" and "Autostart". Connect from any RDP
                 client to <host>:3389 (UFW allows it; over Tailscale too).
                 KRdp shares the logged-in Plasma session, so someone has to
                 be logged in (it can't start a session after a reboot).
  * NVIDIA:      (laptops, step 8b) if a blue MOK screen appears on the first
                 reboot: Enroll MOK -> Continue -> Yes -> password -> Reboot.
                 Run an app on the NVIDIA GPU: prime-run <app>, or right-click
                 it in the menu -> "Run using Dedicated Graphics Card".
                 Check: nvidia-smi ; cat /sys/bus/pci/devices/0000:01:00.0/power/runtime_status
  * KDE Connect: pair your phone from System Settings -> KDE Connect
                 (UFW already allows 1714-1764 TCP/UDP).
  * Win11 VM:    virt-manager -> UEFI with Secure Boot, TPM 2.0 (CRB), VirtIO disk
                 in /var/lib/libvirt/images, add both NVIDIA PCI functions,
                 then apply ~/win11-hyperv-block.xml. Pin vCPUs to P-cores
                 (check 'lscpu -e'), emulator/iothreads to E-cores.
  * Samba:       server disabled; edit /etc/samba/smb.conf, then
                 sudo systemctl enable --now smbd
  * Backups:     restic or Borg for data; Snapper covers system rollback.
  * sid transitions: when sid is mid-update (e.g. a new perl), installs fall
    back to testing (forky) automatically and full-upgrade holds back anything
    it would remove. To catch up later, a few days on:
      apt list --upgradable          # what's waiting
      sudo apt full-upgrade          # read the summary; say No if it removes things you need
    forky is pinned at 100, so normal upgrades always prefer sid.
  * Rollback:    boot a snapshot from GRUB to test it, then make it permanent
                 with Btrfs Assistant (Snapper tab -> Restore) or the doc's section 5.

Note: Mullvad and Tailscale can conflict over routing/DNS when both are
connected. Mullvad's "Local network sharing" may be needed for VM <-> LAN.
EOF
if [[ $BOOT_MODE == sdboot ]]; then
  cat <<'EOF'
This machine boots systemd-boot + signed UKIs (debian-sb-install.sh), not GRUB:
  * Snapshots:  no GRUB snapshot menu. Roll back with:
                  snapper list   then   sudo snap-rollback <N>
  * Kernel options: edit /etc/kernel/cmdline, then: sudo uki-rebuild
  * Auto-unlock stopped (firmware/dbx update)? Type the passphrase, then: sudo tpm-enroll
EOF
fi
if yesno "Reboot now?" y; then
  sudo systemctl reboot
fi
