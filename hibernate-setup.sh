#!/usr/bin/env bash
# =============================================================================
# hibernate-setup.sh
# Hibernation (suspend-to-disk) for the Arch and Debian Btrfs + LUKS installs.
#
# zram can't hold a hibernation image (it lives in RAM), so this adds a
# disk-backed swapfile next to it:
#   * @swap Btrfs subvolume mounted at /swap (top level: never snapshotted)
#   * /swap/swapfile sized to all of RAM by default. A VM's memory is part of
#     that RAM (hugepages included), so a RAM-sized file covers a running VM.
#   * priority 0, below zram (100): zram still handles everyday swapping, the
#     swapfile is only used for the hibernation image
#   * resume= / resume_offset= on the kernel command line, plus the resume
#     hook or config the initramfs needs, then rebuilds initramfs / UKIs
#
# Works with every install in rccerrillo/ArchLinux and rccerrillo/DebianInstall:
#   Arch:   01-arch-install.sh (GRUB, mkinitcpio busybox hooks)
#           arch-sb-install.sh (systemd-boot + UKIs, systemd initramfs)
#   Debian: 01-debian*-install.sh (GRUB, initramfs-tools)
#           debian-sb-install.sh  (systemd-boot + UKIs, dracut)
#
# Debian kernels turn on kernel lockdown whenever Secure Boot is on, and
# lockdown disables hibernation outright. The script detects that and stops
# before changing anything (Arch kernels don't do this).
#
# Safe to re-run: it reuses a big-enough swapfile and fixes the resume offset.
# Run as your normal user (it uses sudo) or as root:
#     bash hibernate-setup.sh
# Optional: HIBERNATE_SWAP_GB=72 bash hibernate-setup.sh
# =============================================================================
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || exec sudo env HIBERNATE_SWAP_GB="${HIBERNATE_SWAP_GB:-}" bash "$(readlink -f "$0")" "$@"

c_info=$'\e[1;36m'; c_ok=$'\e[1;32m'; c_warn=$'\e[1;33m'; c_err=$'\e[1;31m'; c_off=$'\e[0m'
info() { printf '%s==>%s %s\n' "$c_info" "$c_off" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$c_ok" "$c_off" "$*"; }
warn() { printf '%s  !%s %s\n' "$c_warn" "$c_off" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$c_err" "$c_off" "$*" >&2; exit 1; }
trap 'printf "%sERROR:%s line %s: %s\n" "$c_err" "$c_off" "$LINENO" "$BASH_COMMAND" >&2' ERR

yesno() {
  local prompt=$1 default=$2 reply hint
  [[ $default == y ]] && hint="Y/n" || hint="y/N"
  read -rp "$prompt [$hint]: " reply
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

SWAPDIR=/swap
SWAPFILE=$SWAPDIR/swapfile
GIB=$((1024 * 1024 * 1024))

# =============================================================================
# 1. What kind of system is this?
# =============================================================================
info "Checking the system"
if [[ -f /etc/arch-release ]]; then DISTRO=arch
elif [[ -f /etc/debian_version ]]; then DISTRO=debian
else die "Only Arch and Debian are supported."; fi

[[ $(findmnt -no FSTYPE /) == btrfs ]] || die "Root is not Btrfs; this script expects the Btrfs installs."
ROOT_DEV=$(findmnt -no SOURCE / | sed 's/\[.*\]$//')   # /dev/mapper/cryptroot[/@] -> /dev/mapper/cryptroot
FS_UUID=$(findmnt -no UUID /)
[[ -b $ROOT_DEV ]] || die "Couldn't work out the root device (got '$ROOT_DEV')."

# Boot setup: GRUB, or systemd-boot with UKIs (cmdline in /etc/kernel/cmdline)
if [[ -f /etc/arch-sb.conf || -f /etc/debian-sb.conf ]] \
   || { [[ ! -f /boot/grub/grub.cfg && -f /etc/kernel/cmdline ]] && bootctl is-installed &>/dev/null; }; then
  BOOT=sdboot
elif [[ -f /boot/grub/grub.cfg ]]; then
  BOOT=grub
else
  die "Couldn't tell whether this system boots with GRUB or systemd-boot."
fi

# Initramfs generator
if [[ $DISTRO == arch ]]; then INITRD=mkinitcpio
elif dpkg -s dracut &>/dev/null && ! dpkg -s initramfs-tools &>/dev/null; then INITRD=dracut
else INITRD=initramfs-tools; fi

ok "$DISTRO, $BOOT, $INITRD, root on $ROOT_DEV"

# =============================================================================
# 2. Can this kernel hibernate at all? (Debian + Secure Boot = lockdown = no)
# =============================================================================
LOCKDOWN=none
[[ -r /sys/kernel/security/lockdown ]] && LOCKDOWN=$(grep -o '\[[a-z]*\]' /sys/kernel/security/lockdown | tr -d '[]')
if [[ $LOCKDOWN != none ]] || ! grep -qw disk /sys/power/state; then
  echo
  if [[ $LOCKDOWN != none ]]; then
    warn "This kernel can't hibernate right now: kernel lockdown is '$LOCKDOWN'."
  else
    warn "This kernel doesn't offer hibernation (no 'disk' in /sys/power/state)."
  fi
  if [[ $DISTRO == debian ]]; then
    warn "Debian's kernel turns lockdown on whenever Secure Boot is on, and lockdown"
    warn "disables hibernation. More swap won't change that. Your options:"
    if [[ -f /etc/debian-sb.conf ]]; then
      warn "  * This is the Secure Boot + TPM install: turning Secure Boot off changes PCR 7,"
      warn "    so TPM auto-unlock stops working too. Use suspend (sleep) on this install,"
      warn "    or reinstall with 01-debian-stable-install.sh (GRUB) if hibernation matters more."
    else
      warn "  * Turn Secure Boot off in the firmware (the disk stays encrypted; you still type"
      warn "    the passphrase at boot), then re-run this script."
      warn "  * Or keep Secure Boot and use suspend (sleep) instead of hibernate."
    fi
  else
    warn "Something has enabled lockdown on this Arch kernel (lockdown= on the command line?)."
  fi
  echo
  yesno "Set up the swapfile anyway, so hibernation works once lockdown is off?" n || exit 0
fi

# =============================================================================
# 3. Size the swapfile
# =============================================================================
RAM_KIB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
RAM_GB=$(( (RAM_KIB + 1048575) / 1048576 ))                 # round up to whole GiB
ZRAM_GB=$(awk '$1 ~ /zram/ {s+=$3} END {printf "%d", (s+1048575)/1048576}' /proc/swaps)
HP_GB=$(awk '/^HugePages_Total:/ {t=$2} /^Hugepagesize:/ {k=$2} END {printf "%d", t*k/1048576}' /proc/meminfo)

echo
echo "  RAM:            ${RAM_GB} GiB"
echo "  zram swap:      ${ZRAM_GB} GiB (compressed, in RAM: can't hold a hibernation image)"
(( HP_GB > 0 )) && echo "  Hugepages:      ${HP_GB} GiB reserved for VMs (part of RAM, saved in the image)"
echo "  The hibernation image can be as big as everything in RAM, including a running"
echo "  VM's memory, so a swapfile the size of RAM covers the worst case."
echo

SWAP_GB=${HIBERNATE_SWAP_GB:-}
if [[ -z $SWAP_GB ]]; then
  read -rp "Swapfile size in GiB [${RAM_GB}]: " SWAP_GB
  SWAP_GB=${SWAP_GB:-$RAM_GB}
fi
[[ $SWAP_GB =~ ^[0-9]+$ && $SWAP_GB -gt 0 ]] || die "Swap size must be a whole number of GiB."
(( SWAP_GB >= RAM_GB )) || warn "${SWAP_GB} GiB is less than RAM; hibernation can fail when memory is full."

# =============================================================================
# 4. @swap subvolume, mounted at /swap
# =============================================================================
info "Preparing the @swap subvolume"
TOP=$(mktemp -d)
mount -o subvolid=5 "$ROOT_DEV" "$TOP"
if [[ -d $TOP/@swap ]]; then
  ok "@swap subvolume already exists"
else
  btrfs subvolume create "$TOP/@swap" >/dev/null
  ok "Created @swap (top level, so snapper never snapshots it)"
fi
umount "$TOP"; rmdir "$TOP"

mkdir -p "$SWAPDIR"
if ! awk -v d="$SWAPDIR" '$2==d && $3=="btrfs" {f=1} END {exit !f}' /etc/fstab; then
  printf '\n# Hibernation swapfile subvolume (hibernate-setup.sh)\nUUID=%s  %s  btrfs  noatime,subvol=/@swap  0 0\n' \
    "$FS_UUID" "$SWAPDIR" >> /etc/fstab
  ok "Added $SWAPDIR to /etc/fstab"
fi
systemctl daemon-reload
findmnt "$SWAPDIR" >/dev/null || mount "$SWAPDIR"
[[ $(findmnt -no FSTYPE "$SWAPDIR") == btrfs ]] || die "$SWAPDIR is not mounted from @swap."

# =============================================================================
# 5. The swapfile itself
# =============================================================================
want_bytes=$(( SWAP_GB * GIB ))
have_bytes=0
[[ -f $SWAPFILE ]] && have_bytes=$(stat -c %s "$SWAPFILE")

if (( have_bytes >= want_bytes )); then
  ok "$SWAPFILE already exists ($(( have_bytes / GIB )) GiB); keeping it"
else
  if (( have_bytes > 0 )); then
    info "Replacing the $(( have_bytes / GIB )) GiB swapfile with a ${SWAP_GB} GiB one"
    if grep -q "^$SWAPFILE " /proc/swaps && ! swapoff "$SWAPFILE"; then
      die "Couldn't turn off the old swapfile (not enough free RAM?). Close some apps and re-run."
    fi
    rm -f "$SWAPFILE"
  fi
  free_bytes=$(btrfs filesystem usage -b "$SWAPDIR" 2>/dev/null | awk '/Free \(estimated\)/ {print $3; exit}')
  if [[ -n $free_bytes ]] && (( free_bytes < want_bytes + 10 * GIB )); then
    die "Not enough free space: need ${SWAP_GB} GiB plus 10 GiB headroom, have $(( free_bytes / GIB )) GiB."
  fi
  info "Creating ${SWAP_GB} GiB swapfile (takes a moment)"
  if btrfs filesystem mkswapfile --help &>/dev/null; then
    btrfs filesystem mkswapfile --size "${SWAP_GB}g" --uuid clear "$SWAPFILE" >/dev/null
  else                                   # older btrfs-progs: do it by hand
    truncate -s 0 "$SWAPFILE"
    chattr +C "$SWAPFILE"
    fallocate -l "${SWAP_GB}G" "$SWAPFILE"
    chmod 600 "$SWAPFILE"
    mkswap "$SWAPFILE" >/dev/null
  fi
  ok "Created $SWAPFILE"
fi

if ! awk -v f="$SWAPFILE" '$1==f && $3=="swap" {x=1} END {exit !x}' /etc/fstab; then
  printf '%s  none  swap  defaults,pri=0  0 0\n' "$SWAPFILE" >> /etc/fstab
  ok "Added the swapfile to /etc/fstab (priority 0, below zram)"
fi
grep -q "^$SWAPFILE " /proc/swaps || swapon --priority 0 "$SWAPFILE"
ok "Swapfile active"

RESUME_OFFSET=$(btrfs inspect-internal map-swapfile -r "$SWAPFILE")
RESUME_ARGS="resume=$ROOT_DEV resume_offset=$RESUME_OFFSET"
ok "Resume target: $RESUME_ARGS"

# =============================================================================
# 6. Kernel command line
# =============================================================================
info "Setting resume= on the kernel command line"
case $BOOT in
  grub)
    # Drop old resume tokens from both GRUB lines, add ours to the default one
    sed -i -E '/^GRUB_CMDLINE_LINUX(_DEFAULT)?=/ s/ ?resume(_offset)?=[^ "]*//g' /etc/default/grub
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
      sed -i -E "s|^(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*)\"|\1 $RESUME_ARGS\"|; s|^(GRUB_CMDLINE_LINUX_DEFAULT=\") |\1|" /etc/default/grub
    else
      echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$RESUME_ARGS\"" >> /etc/default/grub
    fi
    grep -q "resume_offset=$RESUME_OFFSET" /etc/default/grub || die "Failed to update /etc/default/grub."
    ok "/etc/default/grub updated" ;;
  sdboot)
    sed -i -E "s/ ?resume(_offset)?=[^ ]*//g; s|\$| $RESUME_ARGS|; s/^ //" /etc/kernel/cmdline
    grep -q "resume_offset=$RESUME_OFFSET" /etc/kernel/cmdline || die "Failed to update /etc/kernel/cmdline."
    ok "/etc/kernel/cmdline updated" ;;
esac

# =============================================================================
# 7. Initramfs resume support
# =============================================================================
info "Configuring the initramfs to resume"
case $INITRD in
  mkinitcpio)
    HOOKS_FILE=/etc/mkinitcpio.conf
    for f in /etc/mkinitcpio.conf.d/*.conf; do
      [[ -f $f ]] && grep -q '^HOOKS=' "$f" && HOOKS_FILE=$f
    done
    if grep -qE '^HOOKS=.*\bsystemd\b' "$HOOKS_FILE"; then
      ok "systemd initramfs: resume is built in (no hook needed)"
    elif grep -qE '^HOOKS=.*\bresume\b' "$HOOKS_FILE"; then
      ok "resume hook already in $HOOKS_FILE"
    else
      # busybox initramfs: resume must run after encrypt, before filesystems
      if grep -qE '^HOOKS=.*\bencrypt\b' "$HOOKS_FILE"; then
        sed -i -E '/^HOOKS=/ s/\bencrypt\b/encrypt resume/' "$HOOKS_FILE"
      else
        sed -i -E '/^HOOKS=/ s/\bfilesystems\b/resume filesystems/' "$HOOKS_FILE"
      fi
      grep -qE '^HOOKS=.*\bresume\b' "$HOOKS_FILE" || die "Failed to add the resume hook."
      ok "Added the resume hook to $HOOKS_FILE"
    fi ;;
  initramfs-tools)
    printf 'RESUME=%s\nRESUME_OFFSET=%s\n' "$ROOT_DEV" "$RESUME_OFFSET" > /etc/initramfs-tools/conf.d/resume
    ok "Wrote /etc/initramfs-tools/conf.d/resume" ;;
  dracut)
    echo 'add_dracutmodules+=" resume "' > /etc/dracut.conf.d/91-resume.conf
    ok "Wrote /etc/dracut.conf.d/91-resume.conf" ;;
esac

# =============================================================================
# 8. Rebuild initramfs / UKIs and the boot menu
# =============================================================================
info "Rebuilding boot images"
case $DISTRO-$BOOT in
  arch-grub)
    mkinitcpio -P
    if grep -q '^FILES=.*crypto_keyfile' /etc/mkinitcpio.conf; then
      lsinitcpio /boot/initramfs-linux.img | grep 'crypto_keyfile.bin' >/dev/null \
        || die "Keyfile missing from the initramfs after rebuild. Check FILES= in mkinitcpio.conf."
    fi
    grub-mkconfig -o /boot/grub/grub.cfg ;;
  arch-sdboot)
    mkinitcpio -P                                   # sbctl's hook re-signs the UKIs
    command -v sbctl >/dev/null && { sbctl verify >/dev/null 2>&1 || warn "Run: sudo sbctl sign-all"; } ;;
  debian-grub)
    if [[ $INITRD == dracut ]]; then dracut --regenerate-all --force; else update-initramfs -u -k all; fi
    update-grub ;;
  debian-sdboot)
    if command -v uki-rebuild >/dev/null; then
      uki-rebuild
    else
      for img in /boot/vmlinuz-*; do kver=${img#/boot/vmlinuz-}; kernel-install add "$kver" "$img"; done
    fi ;;
esac
ok "Boot images rebuilt"

# =============================================================================
# Done
# =============================================================================
echo
swapon --show
echo
ok "Hibernation is set up. Reboot so the new command line takes effect, then test:"
cat <<EOF

    cat /sys/power/resume_offset     # should print $RESUME_OFFSET
    systemctl hibernate              # or Hibernate in the Plasma power menu

  Plasma shows Hibernate once systemd reports it's possible:
    busctl call org.freedesktop.login1 /org/freedesktop/login1 \\
      org.freedesktop.login1.Manager CanHibernate      # expect "yes"

  A VM can stay running while you hibernate; it's frozen and saved with the
  host. Shutting it down first is safer for a VM with a passed-through GPU
  (VFIO devices often can't hibernate).
EOF
