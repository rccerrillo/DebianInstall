#!/usr/bin/env bash
# =============================================================================
# debian-sb-install.sh
# Debian STABLE (trixie) or SID on one NVMe: LUKS2 (argon2id) + btrfs +
# Snapper-ready subvolumes, shim + systemd-boot + signed Unified Kernel Images,
# TPM2 auto-unlock bound to PCR 7 (no passphrase at boot), zram, big Terminus
# font. The Secure Boot / auto-unlock counterpart of 01-debian-*install.sh,
# and the Debian twin of the Arch repo's arch-sb-install.sh.
#
# Run from a Debian LIVE USB session, as root:
#   sudo -i
#   ./debian-sb-install.sh            # full install (default)
#   ./debian-sb-install.sh check      # unlock + mount the installed system, run checks
#   ./debian-sb-install.sh mount      # unlock + mount it at /mnt for a rescue chroot
#
# Layout:
#   p1  1 GiB  FAT32 ESP            -> /boot/efi   (shim, systemd-boot, UKIs)
#   p2  rest   LUKS2 -> cryptroot   -> btrfs
#        @                -> /            (includes /boot; snapshotted)
#        @home            -> /home
#        @snapshots       -> /.snapshots
#        @var_log         -> /var/log
#        @var_cache       -> /var/cache
#        @libvirt_images  -> /var/lib/libvirt/images  (chattr +C, no CoW)
#
# Boot chain (Secure Boot stays in standard mode with the factory keys):
#   firmware -> shim (Microsoft-signed) -> systemd-boot (Debian-signed)
#            -> UKI = kernel + dracut initramfs + cmdline, signed with YOUR
#               MOK key (/var/lib/dkms/mok.key, the same key DKMS signs the
#               NVIDIA module with in 02's step 8b)
#   Kernel updates rebuild and sign the UKI automatically (kernel-install).
#   'sudo uki-rebuild' does it by hand.
#
# Snapshots: Snapper (set up by 02 step 2) works as usual; there's no boot
# menu for them (no GRUB). Roll back from the running system with:
#   snapper list   then   sudo snap-rollback <N>
#
# AFTER INSTALL:
#   1. Reboot. Blue MOK screen: Enroll MOK -> Continue -> Yes -> the one-time
#      password you chose -> Reboot.
#   2. Turn Secure Boot ON in firmware (standard mode, factory keys).
#   3. Boot, type the LUKS passphrase one last time, log in, connect (nmtui).
#   4. Run:  sudo tpm-enroll      (recovery key + TPM2/PCR7 slot)
#   5. Run:  ~/02-debian-stable-postinstall.sh   (or ~/02-debian-postinstall.sh on sid)
#   6. Reboot: the disk unlocks on its own from now on.
#
# THIS ERASES THE TARGET DISK.
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# Settings (defaults; most are asked for interactively)
# -----------------------------------------------------------------------------
MNT=/mnt
MAPPER=cryptroot
MIRROR=http://deb.debian.org/debian
SECURITY_MIRROR=http://security.debian.org/debian-security
STABLE=trixie                  # current stable; sid is bootstrapped from it
ESP_SIZE=1G
BTRFS_OPTS=noatime,compress=zstd:1,space_cache=v2
CONSOLE_FONTFACE=Terminus
CONSOLE_FONTSIZE=16x32
MOK_DIR=/var/lib/dkms          # DKMS's default key location (02 step 8b uses it)
LOG=/root/debian-sb-install.log

# Subvolume -> mountpoint (order matters: @ first)
SUBVOLS=(@ @home @snapshots @var_log @var_cache @libvirt_images)
declare -A SUBVOL_MNT=(
  [@]=/
  [@home]=/home
  [@snapshots]=/.snapshots
  [@var_log]=/var/log
  [@var_cache]=/var/cache
  [@libvirt_images]=/var/lib/libvirt/images
)

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
info() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

yesno() {
  local prompt=$1 default=${2:-n} reply hint
  [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
  read -r -p "$prompt $hint " reply || true
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

ask() {   # ask VAR "Prompt" "default"
  local __var=$1 prompt=$2 default=${3:-} reply
  read -r -p "$prompt${default:+ [$default]}: " reply || true
  printf -v "$__var" '%s' "${reply:-$default}"
}

# Partition device name: nvme0n1 -> nvme0n1p1, sda -> sda1
part() { [[ $1 =~ [0-9]$ ]] && echo "${1}p$2" || echo "${1}$2"; }

FAILS=0
check() {  # check "description" command...
  local desc=$1; shift
  if "$@" &>/dev/null; then ok "$desc"; else warn "FAIL: $desc"; FAILS=$((FAILS+1)); fi
}

need_root() { [[ $EUID -eq 0 ]] || die "Run as root: 'sudo -i' first, then run this script."; }

# -----------------------------------------------------------------------------
# Mount / unmount the target (used by install, check and mount)
# -----------------------------------------------------------------------------
mount_target() {
  local dev=/dev/mapper/$MAPPER sv mp opts
  mountpoint -q "$MNT" && return 0
  for sv in "${SUBVOLS[@]}"; do
    mp=$MNT${SUBVOL_MNT[$sv]}
    mkdir -p "$mp"
    opts="$BTRFS_OPTS,subvol=/$sv"
    [[ $sv == @libvirt_images ]] && opts="noatime,subvol=/$sv"   # no compression on VM images
    mount -o "$opts" "$dev" "$mp"
  done
  mkdir -p "$MNT/boot/efi"
  mount -o umask=0077 "$ESP" "$MNT/boot/efi"
}

umount_target() {
  sync
  umount -R "$MNT" 2>/dev/null || true
  cryptsetup close "$MAPPER" 2>/dev/null || true
}

find_disk_parts() {
  ESP=$(part "$DISK" 1)
  LUKSPART=$(part "$DISK" 2)
  [[ -b $ESP && -b $LUKSPART ]] || die "Expected $ESP and $LUKSPART to exist."
}

open_luks() {
  [[ -e /dev/mapper/$MAPPER ]] && return 0
  cryptsetup open --allow-discards "$LUKSPART" "$MAPPER"
}

pick_disk() {
  echo
  lsblk -d -e 7,11 -o NAME,SIZE,MODEL,TRAN
  echo
  local default
  default=$(lsblk -dn -e 7,11 -o NAME,TYPE | awk '$2=="disk" && $1 ~ /^nvme/ {print "/dev/"$1; exit}')
  ask DISK "Target disk" "${default:-/dev/nvme0n1}"
  [[ -b $DISK ]] || die "$DISK is not a block device."
}

# -----------------------------------------------------------------------------
# Post-install checks (also used by the 'check' subcommand)
# -----------------------------------------------------------------------------
run_checks() {
  FAILS=0
  local suite
  suite=$(. "$MNT/etc/debian-sb.conf" 2>/dev/null; echo "${SUITE:-?}")
  info "Checking the installed system"
  check "ESP has shim (EFI/debian/shimx64.efi)"   test -f "$MNT/boot/efi/EFI/debian/shimx64.efi"
  check "ESP has MOK manager (mmx64.efi)"          test -f "$MNT/boot/efi/EFI/debian/mmx64.efi"
  check "ESP has systemd-boot"                     bash -c "compgen -G '$MNT/boot/efi/EFI/systemd/systemd-boot*.efi'"
  check "loader.conf: editor disabled"             grep -q '^editor no' "$MNT/boot/efi/loader/loader.conf"
  check "A UKI exists in EFI/Linux"                bash -c "compgen -G '$MNT/boot/efi/EFI/Linux/*.efi'"
  check "Every UKI is signed with the MOK key" \
        arch-chroot "$MNT" bash -c 'shopt -s nullglob; u=(/boot/efi/EFI/Linux/*.efi); ((${#u[@]})) || exit 1; for f in "${u[@]}"; do sbverify --cert '"$MOK_DIR"'/mok.pem "$f" || exit 1; done'
  check "kernel-install builds UKIs (layout=uki)"  grep -q '^layout=uki' "$MNT/etc/kernel/install.conf"
  check "dracut is the initramfs generator"        bash -c "chroot '$MNT' dpkg -s dracut && ! chroot '$MNT' dpkg -s initramfs-tools"
  check "cmdline unlocks root (rd.luks.name)"      grep -q 'rd.luks.name=' "$MNT/etc/kernel/cmdline"
  check "cmdline: TPM2 unlock enabled"             grep -q 'tpm2-device=auto' "$MNT/etc/kernel/cmdline"
  check "cmdline: root is the @ subvolume"         grep -q 'rootflags=subvol=@' "$MNT/etc/kernel/cmdline"
  check "crypttab: TPM2 unlock enabled"            grep -q 'tpm2-device=auto' "$MNT/etc/crypttab"
  check "MOK key + certificate present"            test -s "$MNT$MOK_DIR/mok.key" -a -s "$MNT$MOK_DIR/mok.pub" -a -s "$MNT$MOK_DIR/mok.pem"
  check "MOK enrolled or pending enrollment" \
        bash -c "mokutil --test-key '$MNT$MOK_DIR/mok.pub' 2>&1 | grep -qi 'already enrolled' || mokutil --list-new 2>/dev/null | grep -qi 'debian-sb'"
  check "tpm-enroll / uki-rebuild / snap-rollback installed" \
        test -x "$MNT/usr/local/sbin/tpm-enroll" -a -x "$MNT/usr/local/sbin/uki-rebuild" -a -x "$MNT/usr/local/sbin/snap-rollback"
  check "fstab mounts by subvol= name"             grep -q 'subvol=/@[[:space:],]' "$MNT/etc/fstab"
  check "fstab has no subvolid= (rollback-safe)"   bash -c "! grep -q subvolid= '$MNT/etc/fstab'"
  check "VM image dir is No_COW (+C)"              bash -c "lsattr -d '$MNT/var/lib/libvirt/images' | awk '{print \$1}' | grep -q C"
  check "Persistent journal dir exists"            test -d "$MNT/var/log/journal"
  check "Console font is $CONSOLE_FONTFACE $CONSOLE_FONTSIZE" \
        grep -q "FONTSIZE=\"$CONSOLE_FONTSIZE\"" "$MNT/etc/default/console-setup"
  check "Wi-Fi firmware installed (firmware-iwlwifi)" bash -c "chroot '$MNT' dpkg -s firmware-iwlwifi"
  check "zram swap configured"                     grep -q '^ALGO=zstd' "$MNT/etc/default/zramswap"
  check "UEFI boot entry points at shim"           bash -c "efibootmgr -v | grep -qi shimx64"
  if [[ $suite == sid ]]; then
    check "apt suite is sid"                       grep -q "Suites: sid" "$MNT/etc/apt/sources.list.d/debian.sources"
  else
    check "apt suite is $STABLE"                   grep -q "Suites: $STABLE $STABLE-updates" "$MNT/etc/apt/sources.list.d/debian.sources"
    check "Security updates source present"        grep -q "Suites: $STABLE-security" "$MNT/etc/apt/sources.list.d/debian.sources"
    check "Intel graphics firmware installed"      bash -c "chroot '$MNT' dpkg -s firmware-intel-graphics"
  fi
  [[ -e /dev/tpmrm0 ]] || warn "No TPM2 device (/dev/tpmrm0) in this session; auto-unlock needs one."
  echo
  if ((FAILS)); then
    warn "$FAILS check(s) failed. Fix them (or paste this output) before rebooting."
  else
    ok "All checks passed"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Subcommands: check / mount
# -----------------------------------------------------------------------------
cmd_check_or_mount() {
  need_root
  pick_disk
  find_disk_parts
  open_luks
  mount_target
  if [[ $1 == check ]]; then
    run_checks
    if yesno "Unmount and close the disk now?" y; then umount_target; fi
  else
    ok "Mounted at $MNT. Enter it with: arch-chroot $MNT"
    ok "When done: umount -R $MNT && cryptsetup close $MAPPER"
  fi
}

# =============================================================================
# Full install
# =============================================================================
cmd_install() {
  need_root
  exec > >(tee -a "$LOG") 2>&1
  info "Debian encrypted btrfs install with Secure Boot + TPM2 auto-unlock (log: $LOG)"

  [[ -d /sys/firmware/efi ]] || die "Not booted in UEFI mode. Turn off CSM/Legacy boot in firmware."
  [[ $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null) == 64 ]] || die "64-bit UEFI required."
  getent hosts deb.debian.org >/dev/null || die "No network/DNS. Connect first (nmtui or the network applet)."
  if [[ -e /dev/tpmrm0 ]]; then ok "TPM2 device found"
  else warn "No TPM2 device found (/dev/tpmrm0). Install works, but auto-unlock won't be possible."; fi

  # ---------------------------------------------------------------------------
  # 0. Questions up front, then it runs unattended (except passwords)
  # ---------------------------------------------------------------------------
  pick_disk
  local HOST USERNAME TZONE PASS PASS2 HEADER_DIR SUITE GPU TPM_PIN=no
  ask SUITE    "Debian suite (stable/sid)" "stable"
  case ${SUITE,,} in
    stable|trixie) SUITE=$STABLE ;;
    sid|unstable)  SUITE=sid ;;
    *) die "Use stable or sid." ;;
  esac
  ask HOST     "Hostname" ""
  [[ $HOST =~ ^[a-zA-Z0-9-]+$ ]] || die "Hostname must be letters, digits and dashes."
  ask USERNAME "Username" "robert"
  [[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid username."
  ask TZONE    "Time zone" "America/Phoenix"
  [[ -e /usr/share/zoneinfo/$TZONE ]] || die "Unknown time zone: $TZONE"
  ask HEADER_DIR "Folder to save the LUKS header backup (ideally a 2nd USB stick)" "/root"
  mkdir -p "$HEADER_DIR"

  local UCODE=intel-microcode IS_INTEL=1
  if grep -q AuthenticAMD /proc/cpuinfo; then UCODE=amd64-microcode; IS_INTEL=0; fi

  # ---------- graphics ----------
  local NV_GPU IS_LAPTOP=0 PRODUCT GPU_DEFAULT
  NV_GPU=$(lspci -d 10de::0300 2>/dev/null; lspci -d 10de::0302 2>/dev/null) || true
  case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null) in 8|9|10|11|14|30|31|32) IS_LAPTOP=1 ;; esac
  compgen -G '/sys/class/power_supply/BAT*' >/dev/null && IS_LAPTOP=1
  PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
  echo
  if [[ -n $NV_GPU ]]; then
    info "NVIDIA GPU detected:"; echo "$NV_GPU"
    GPU_DEFAULT=nvidia
    ((IS_LAPTOP)) || warn "Desktop: pick 'intel' if this card will be passed through to a VM (02 step 8)."
  else
    info "No NVIDIA GPU detected."
    GPU_DEFAULT=intel
  fi
  echo "  intel  = Intel/AMD graphics only (no NVIDIA setup)"
  echo "  nvidia = Intel + NVIDIA hybrid (boot-safe kernel entries now,"
  echo "           driver from the post-install's step 8b)"
  ask GPU "Graphics (intel/nvidia)" "$GPU_DEFAULT"
  GPU=${GPU,,}
  [[ $GPU == intel || $GPU == nvidia ]] || die "Use intel or nvidia."
  if [[ $GPU == nvidia && -z $NV_GPU ]]; then
    warn "No NVIDIA card is visible; the NVIDIA entries will be skipped."; GPU=intel
  fi
  [[ $GPU == intel && -n $NV_GPU ]] && ((IS_LAPTOP)) \
    && warn "Intel-only on an NVIDIA laptop: nouveau may hang shutdown until 02 step 8b runs."

  yesno "Require a PIN with the TPM unlock (no = fully automatic unlock)?" n && TPM_PIN=yes

  # ---------- kernel command line ----------
  # No 'quiet' so you can see where boot stops. Add it later in /etc/kernel/cmdline
  # (then: sudo uki-rebuild).
  local KERNEL_CMDLINE NOUVEAU_NORUNPM=0
  if ((IS_INTEL)); then KERNEL_CMDLINE="intel_iommu=on iommu=pt"; else KERNEL_CMDLINE="iommu=pt"; fi
  # sid: without firmware-intel-graphics the sid kernel's i915 can't load GuC
  # and declares the iGPU "wedged". 02 step 3b installs the firmware on its own
  # and can turn GuC back on (same as 01-debian-install.sh).
  [[ $SUITE == sid ]] && ((IS_INTEL)) && KERNEL_CMDLINE+=" i915.enable_guc=0"
  # NVIDIA laptop: nouveau can't wake a powered-off dGPU, so shutdown hangs
  # for minutes. Keep it powered until 02 step 8b installs the driver (it
  # removes this option again).
  if [[ $GPU == nvidia ]] && ((IS_LAPTOP)); then KERNEL_CMDLINE+=" nouveau.runpm=0"; NOUVEAU_NORUNPM=1; fi

  echo
  warn "The LUKS passphrase is only typed until 'sudo tpm-enroll' runs; keep it as the fallback."
  while true; do
    read -r -s -p "LUKS passphrase: " PASS; echo
    read -r -s -p "Repeat passphrase: " PASS2; echo
    [[ -n $PASS && $PASS == "$PASS2" ]] && break
    warn "Empty or not matching. Try again."
  done
  unset PASS2

  echo
  info "Summary"
  local gpu_txt="Intel/AMD only"
  [[ $GPU == nvidia ]] && gpu_txt="Intel + NVIDIA (driver via 02 step 8b)"
  ((NOUVEAU_NORUNPM)) && gpu_txt+=", nouveau.runpm=0 until then"
  cat <<EOF
  Disk:        $DISK  (ESP $(part "$DISK" 1) = $ESP_SIZE FAT32, LUKS2 $(part "$DISK" 2) = rest)
  Suite:       $SUITE$( [[ $SUITE == sid ]] && echo "  (bootstrapped from $STABLE, moved to sid at the end)" )
  Hostname:    $HOST
  User:        $USERNAME (sudo; root login locked)
  Time zone:   $TZONE
  Microcode:   $UCODE
  Graphics:    $gpu_txt
  Boot:        shim -> systemd-boot -> signed UKI (dracut), Secure Boot factory keys + MOK
  TPM unlock:  PCR 7, PIN: $TPM_PIN   (enrolled after first boot: sudo tpm-enroll)
  Cmdline:     $KERNEL_CMDLINE
  Header:      backup to $HEADER_DIR
EOF
  echo
  warn "This ERASES EVERYTHING on $DISK:"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS "$DISK"
  local confirm
  read -r -p "Type the disk name ($DISK) to confirm: " confirm
  [[ $confirm == "$DISK" ]] || die "Not confirmed. Nothing was changed."

  # ---------------------------------------------------------------------------
  # 1. Live-session tools
  # ---------------------------------------------------------------------------
  info "Step 1: Installing tools in the live session"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    debootstrap arch-install-scripts gdisk btrfs-progs cryptsetup dosfstools e2fsprogs \
    efibootmgr mokutil openssl pciutils
  ok "Live tools ready"

  # ---------------------------------------------------------------------------
  # 2. Partition, encrypt, btrfs + subvolumes
  # ---------------------------------------------------------------------------
  info "Step 2: Partitioning $DISK"
  umount -R "$MNT" 2>/dev/null || true
  cryptsetup close "$MAPPER" 2>/dev/null || true
  swapoff -a || true
  wipefs -af "$DISK"
  sgdisk --zap-all "$DISK"
  sgdisk -n1:0:+"$ESP_SIZE" -t1:ef00 -c1:EFI \
         -n2:0:0           -t2:8304 -c2:cryptroot "$DISK"
  partprobe "$DISK" || true
  udevadm settle
  find_disk_parts
  mkfs.fat -F32 -n EFI "$ESP"
  ok "Partitions created"

  info "Encrypting $LUKSPART (LUKS2, argon2id; unlocked by the initramfs, not the boot loader)"
  printf '%s' "$PASS" | cryptsetup luksFormat --batch-mode --type luks2 --pbkdf argon2id \
    --label cryptroot --key-file=- "$LUKSPART"
  printf '%s' "$PASS" | cryptsetup open --allow-discards --persistent --key-file=- "$LUKSPART" "$MAPPER"
  unset PASS
  ok "LUKS container open as /dev/mapper/$MAPPER"

  local HDR
  HDR="$HEADER_DIR/luks-header-$HOST-$(date +%Y%m%d).img"
  cryptsetup luksHeaderBackup "$LUKSPART" --header-backup-file "$HDR"
  ok "LUKS header backed up to $HDR"

  info "Creating btrfs and subvolumes"
  mkfs.btrfs -f -L debian "/dev/mapper/$MAPPER"
  mount "/dev/mapper/$MAPPER" "$MNT"
  local sv
  for sv in "${SUBVOLS[@]}"; do btrfs subvolume create "$MNT/$sv"; done
  umount "$MNT"
  mount_target
  chattr +C "$MNT/var/lib/libvirt/images"     # must be set while the dir is empty
  ok "Subvolumes mounted; VM image dir set to No_COW"

  # ---------------------------------------------------------------------------
  # 3. Debootstrap + fstab + crypttab
  # ---------------------------------------------------------------------------
  # sid is sometimes mid-transition and then debootstrap or apt can't install
  # base packages, so sid is bootstrapped AND fully installed from stable,
  # then moved to sid at the end with an upgrade that never removes packages.
  info "Step 3: debootstrap $STABLE"
  rm -rf "${MNT:?}"/debootstrap
  debootstrap --arch=amd64 "$STABLE" "$MNT" "$MIRROR"
  genfstab -U "$MNT" >> "$MNT/etc/fstab"
  sed -i 's/subvolid=[0-9]*,//; s/,subvolid=[0-9]*//' "$MNT/etc/fstab"

  local LUKS_UUID
  LUKS_UUID=$(blkid -s UUID -o value "$LUKSPART")
  echo "$MAPPER UUID=$LUKS_UUID none luks,discard,tpm2-device=auto" > "$MNT/etc/crypttab"
  mkdir -p "$MNT/etc/kernel"
  echo "rd.luks.name=$LUKS_UUID=$MAPPER rd.luks.options=$LUKS_UUID=tpm2-device=auto,discard root=/dev/mapper/$MAPPER rootfstype=btrfs rootflags=subvol=@ rw $KERNEL_CMDLINE" \
    > "$MNT/etc/kernel/cmdline"
  cat > "$MNT/etc/debian-sb.conf" <<EOF
# Written by debian-sb-install.sh. The post-install scripts read this to
# know the system boots systemd-boot + signed UKIs (not GRUB).
LUKS_UUID=$LUKS_UUID
TPM_PIN=$TPM_PIN
SUITE=$SUITE
MOK_DIR=$MOK_DIR
EOF
  ok "Base system ($STABLE) installed; fstab, crypttab and kernel cmdline written"

  # ---------------------------------------------------------------------------
  # 4. Boot configuration files (UKI build + signing), written before the
  #    kernel package is installed so its very first UKI is built this way
  # ---------------------------------------------------------------------------
  info "Step 4: UKI, dracut and loader configuration"
  mkdir -p "$MNT/etc/kernel" "$MNT/etc/dracut.conf.d"
  cat > "$MNT/etc/kernel/install.conf" <<'EOF'
# kernel-install: build one signed Unified Kernel Image per kernel
layout=uki
initrd_generator=dracut
uki_generator=ukify
EOF
  echo debian > "$MNT/etc/kernel/entry-token"
  cat > "$MNT/etc/kernel/uki.conf" <<EOF
# ukify: sign every UKI with the MOK key (enrolled in shim's MOK list)
[UKI]
SecureBootSigningTool=sbsign
SecureBootPrivateKey=$MOK_DIR/mok.key
SecureBootCertificate=$MOK_DIR/mok.pem
EOF
  cat > "$MNT/etc/dracut.conf.d/90-debian-sb.conf" <<'EOF'
# systemd-based initramfs: unlocks LUKS with the TPM2 (or the passphrase)
hostonly="yes"
hostonly_cmdline="no"
add_dracutmodules+=" systemd crypt tpm2-tss btrfs "
EOF

  # MOK key: created here so the first UKI is already signed. DKMS reuses
  # this exact key for the NVIDIA module (02 step 8b), so one enrollment.
  install -d -m 0700 "$MNT$MOK_DIR"
  openssl req -new -x509 -newkey rsa:2048 -nodes -days 36500 -sha256 \
    -subj "/CN=$HOST debian-sb MOK (UKI + DKMS)/" \
    -keyout "$MNT$MOK_DIR/mok.key" -outform DER -out "$MNT$MOK_DIR/mok.pub" 2>/dev/null
  openssl x509 -inform DER -in "$MNT$MOK_DIR/mok.pub" -out "$MNT$MOK_DIR/mok.pem"
  chmod 0600 "$MNT$MOK_DIR/mok.key"
  ok "MOK signing key created in $MOK_DIR"

  # ---------------------------------------------------------------------------
  # 5. Helper scripts inside the target
  # ---------------------------------------------------------------------------
  info "Step 5: Installing helpers (uki-rebuild, tpm-enroll, snap-rollback)"
  install -d "$MNT/usr/local/sbin"
  cat > "$MNT/usr/local/sbin/uki-rebuild" <<'EOF'
#!/usr/bin/env bash
# Rebuild and sign the UKI for every installed kernel, then verify signatures.
# Run after changing /etc/kernel/cmdline, dracut config or firmware.
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
source /etc/debian-sb.conf
export SYSTEMD_RELAX_ESP_CHECKS=1   # also works from a rescue chroot
shopt -s nullglob
for img in /boot/vmlinuz-*; do
  kver=${img#/boot/vmlinuz-}
  [[ -d /usr/lib/modules/$kver ]] || continue
  echo ">>> Building UKI for $kver"
  kernel-install add "$kver" "$img"
done
ESP=$(bootctl --print-esp-path 2>/dev/null || echo /boot/efi)
rc=0
for u in "$ESP"/EFI/Linux/*.efi; do
  if sbverify --cert "$MOK_DIR/mok.pem" "$u" >/dev/null 2>&1; then
    echo "  signed: $u"
  else
    echo "  NOT SIGNED with the MOK key: $u" >&2; rc=1
  fi
done
exit $rc
EOF

  cat > "$MNT/usr/local/sbin/tpm-enroll" <<'EOF'
#!/usr/bin/env bash
# Enroll a recovery key and a TPM2 (PCR 7) key slot. Run once Secure Boot is
# ON and the MOK key is enrolled. Re-run whenever auto-unlock stops working
# (e.g. after a firmware or dbx update).
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
source /etc/debian-sb.conf
DEV="/dev/disk/by-uuid/$LUKS_UUID"

if ! mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'; then
  echo "Secure Boot is NOT enabled. Turn it on in firmware (standard mode), then re-run." >&2
  mokutil --sb-state || true; exit 1
fi
if ! mokutil --test-key "$MOK_DIR/mok.pub" 2>&1 | grep -qi 'already enrolled'; then
  echo "The MOK key isn't enrolled yet. Run: sudo mokutil --import $MOK_DIR/mok.pub" >&2
  echo "then reboot and accept it in the blue MOK screen, and re-run this." >&2
  exit 1
fi
[[ -e /dev/tpmrm0 ]] || { echo "No TPM2 device (/dev/tpmrm0)." >&2; exit 1; }

if ! systemd-cryptenroll "$DEV" 2>/dev/null | grep -q recovery; then
  echo; echo ">>> Generating a RECOVERY KEY. Store it in your password manager NOW."
  systemd-cryptenroll --recovery-key "$DEV"
  read -rp "Press Enter once the recovery key is saved..."
fi

PIN_OPT=()
[[ ${TPM_PIN:-no} == yes ]] && PIN_OPT=(--tpm2-with-pin=yes)

echo; echo ">>> Enrolling TPM2 bound to PCR 7 (enter the LUKS passphrase when asked)"
systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 "${PIN_OPT[@]}" "$DEV"
echo; systemd-cryptenroll "$DEV"
echo; echo "Done. Reboot to test automatic unlock."
EOF

  cat > "$MNT/usr/local/sbin/snap-rollback" <<'EOF'
#!/usr/bin/env bash
# Roll the root subvolume back to a Snapper snapshot (no GRUB needed).
#   snap-rollback <number>     (list with: snapper list)
# The current root is kept as @old-<timestamp>. UKIs are rebuilt from the
# restored root, so the kernel in each UKI matches its /usr/lib/modules.
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
N="${1:?usage: snap-rollback <snapshot number>  (see: snapper list)}"
DEV=/dev/mapper/cryptroot
TOP=$(mktemp -d); NEW=$(mktemp -d)
cleanup() { umount -R "$NEW" 2>/dev/null || true; umount "$TOP" 2>/dev/null || true; rmdir "$TOP" "$NEW" 2>/dev/null || true; }
trap cleanup EXIT

mount -o subvolid=5 "$DEV" "$TOP"
SRC="$TOP/@snapshots/$N/snapshot"
[[ -d $SRC ]] || { echo "Snapshot $N not found." >&2; exit 1; }
grep -m1 -o '<description>.*</description>' "$TOP/@snapshots/$N/info.xml" || true
read -rp "Roll back root to snapshot $N? [y/N] " a; [[ $a == [yY] ]] || exit 1

STAMP=$(date +%Y%m%d-%H%M%S)
mv "$TOP/@" "$TOP/@old-$STAMP"
btrfs subvolume snapshot "$SRC" "$TOP/@"

echo ">>> Rebuilding and signing UKIs from the restored root"
mount -o subvol=@ "$DEV" "$NEW"
for d in dev proc sys run; do mount --rbind "/$d" "$NEW/$d"; done
mount --bind /boot/efi "$NEW/boot/efi"
chroot "$NEW" /usr/local/sbin/uki-rebuild

echo
echo "Rolled back. Reboot now."
echo "Old root kept as @old-$STAMP. To delete it later:"
echo "  sudo mount -o subvolid=5 $DEV /mnt && sudo btrfs subvolume list -o /mnt/@old-$STAMP"
echo "  (delete any nested subvolumes listed, then) sudo btrfs subvolume delete /mnt/@old-$STAMP"
EOF
  chmod 755 "$MNT"/usr/local/sbin/{uki-rebuild,tpm-enroll,snap-rollback}
  ok "Helpers installed in /usr/local/sbin"

  # ---------- NVIDIA laptop (driver comes from 02 step 8b) ----------
  if [[ $GPU == nvidia ]] && grep -qiE 'Precision 5540|XPS 15 7590' <<<"$PRODUCT"; then
    # Same board: the dGPU doesn't come back from D3cold, hanging shutdown and
    # resume under ANY driver (nouveau too). Keep it out of D3cold from day one.
    mkdir -p "$MNT/etc/udev/rules.d"
    echo 'ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030[02]00", ATTR{d3cold_allowed}="0"' \
      > "$MNT/etc/udev/rules.d/81-nvidia-no-d3cold.rules"
    ok "$PRODUCT: dGPU kept out of D3cold"
  fi

  # ---------------------------------------------------------------------------
  # 6. Configure inside the chroot
  # ---------------------------------------------------------------------------
  info "Step 6: Configuring the system (chroot)"
  cat > "$MNT/root/chroot-setup.sh" <<'CHROOT'
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
# bootctl/kernel-install can't always prove /boot/efi is the ESP from inside
# a chroot (no udev database); it is, so relax that check here.
export SYSTEMD_RELAX_ESP_CHECKS=1
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
APTO=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
# install only what exists in the repos (a renamed package can't abort the run)
inst() {
  local opts=() p avail=()
  [[ ${1:-} == --no-install-recommends ]] && { opts+=("$1"); shift; }
  for p in "$@"; do apt-cache show "$p" &>/dev/null && avail+=("$p") || warn "not in repos, skipping: $p"; done
  ((${#avail[@]})) && apt-get "${APTO[@]}" install "${opts[@]}" "${avail[@]}"
}

# Hostname
echo "$HOST" > /etc/hostname
printf '127.0.0.1 localhost\n127.0.1.1 %s\n\n::1 localhost ip6-localhost ip6-loopback\n' "$HOST" > /etc/hosts

# apt sources (stable first; sid gets switched at the end)
write_stable_sources() {
  rm -f /etc/apt/sources.list
  cat > /etc/apt/sources.list.d/debian.sources <<EOF
Types: deb
URIs: $MIRROR
Suites: $STABLE $STABLE-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: $SECURITY_MIRROR
Suites: $STABLE-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  cat > /etc/apt/sources.list.d/debian-backports.sources <<EOF
# Backports are opt-in: apt install -t $STABLE-backports <package>
Types: deb
URIs: $MIRROR
Suites: $STABLE-backports
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  apt-get update
}
write_stable_sources
apt-get "${APTO[@]}" full-upgrade

# Pre-answer debconf so nothing pops up a dialog
debconf-set-selections <<EOF
locales locales/locales_to_be_generated multiselect en_US.UTF-8 UTF-8
locales locales/default_environment_locale select en_US.UTF-8
keyboard-configuration keyboard-configuration/layoutcode string us
keyboard-configuration keyboard-configuration/modelcode string pc105
console-setup console-setup/charmap47 select UTF-8
console-setup console-setup/codeset47 select Guess optimal character set
console-setup console-setup/fontface47 select $FONTFACE
console-setup console-setup/fontsize-fb47 select $FONTSIZE
console-setup console-setup/fontsize-text47 select $FONTSIZE
EOF

# Locale + time zone
apt-get "${APTO[@]}" install locales tzdata
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8
ln -sf "/usr/share/zoneinfo/$TZONE" /etc/localtime
echo "$TZONE" > /etc/timezone
dpkg-reconfigure -f noninteractive tzdata
ok "Locale en_US.UTF-8, time zone $TZONE"

# Big Terminus console font
apt-get "${APTO[@]}" install console-setup keyboard-configuration kbd
sed -i -e "s/^FONTFACE=.*/FONTFACE=\"$FONTFACE\"/" \
       -e "s/^FONTSIZE=.*/FONTSIZE=\"$FONTSIZE\"/" /etc/default/console-setup
grep -q '^FONTFACE=' /etc/default/console-setup || echo "FONTFACE=\"$FONTFACE\"" >> /etc/default/console-setup
grep -q '^FONTSIZE=' /etc/default/console-setup || echo "FONTSIZE=\"$FONTSIZE\"" >> /etc/default/console-setup
ok "Console font $FONTFACE $FONTSIZE"

# Persistent journal, so a failed boot leaves logs behind
mkdir -p /var/log/journal
systemd-machine-id-setup >/dev/null 2>&1 || true

# Initramfs + unlock + UKI tooling FIRST (dracut, not initramfs-tools), so the
# kernel package below is built straight into a signed UKI.
inst --no-install-recommends dracut dracut-core systemd-cryptsetup cryptsetup-bin \
  tpm2-tools libtss2-tcti-device0t64 libtss2-tcti-device0 btrfs-progs \
  systemd-ukify sbsigntool openssl binutils
inst systemd-boot systemd-boot-efi-amd64-signed shim-signed mokutil efibootmgr
dpkg -s initramfs-tools &>/dev/null && apt-get "${APTO[@]}" purge initramfs-tools cryptsetup-initramfs || true

mkdir -p /boot/efi/loader
cat > /boot/efi/loader/loader.conf <<'EOF'
timeout 3
console-mode max
editor no
EOF

# Our own kernel hooks, unless the systemd-boot package already ships one
if [[ ! -e /etc/kernel/postinst.d/zz-systemd-boot ]]; then
  mkdir -p /etc/kernel/postinst.d /etc/kernel/postrm.d
  printf '#!/bin/sh\n# build + sign the UKI for a newly installed kernel\nexec kernel-install add "$1" "${2:-/boot/vmlinuz-$1}"\n' \
    > /etc/kernel/postinst.d/zz-uki
  printf '#!/bin/sh\n# drop the UKI of a removed kernel\nexec kernel-install remove "$1"\n' \
    > /etc/kernel/postrm.d/zz-uki
  chmod 755 /etc/kernel/postinst.d/zz-uki /etc/kernel/postrm.d/zz-uki
fi

# Kernel, firmware (incl. Wi-Fi), microcode
FW=(firmware-linux firmware-iwlwifi firmware-realtek firmware-atheros wireless-regdb iw)
[[ $SUITE != sid ]] && FW+=(firmware-intel-graphics)   # sid: added by 02 step 3b
inst linux-image-amd64 "$UCODE" "${FW[@]}"
dpkg -s initramfs-tools &>/dev/null && warn "initramfs-tools got pulled in; dracut should be the generator."
/usr/local/sbin/uki-rebuild
ok "Kernel installed; UKI built and signed"

# Swap, network, sudo, helpers
inst sudo network-manager zram-tools bash-completion ca-certificates curl nano less pciutils
sed -i 's/^#\?ALGO=.*/ALGO=zstd/; s/^#\?PERCENT=.*/PERCENT=25/' /etc/default/zramswap
grep -q '^ALGO=' /etc/default/zramswap    || echo 'ALGO=zstd'  >> /etc/default/zramswap
grep -q '^PERCENT=' /etc/default/zramswap || echo 'PERCENT=25' >> /etc/default/zramswap
systemctl enable NetworkManager zramswap 2>/dev/null || true
systemctl enable systemd-boot-update.service 2>/dev/null || true
ok "zram, NetworkManager, sudo"

# User
if ! id "$USERNAME" &>/dev/null; then
  useradd -m -s /bin/bash -G sudo "$USERNAME"
fi
echo
echo "Set the login password for $USERNAME:"
until passwd "$USERNAME"; do echo "Try again."; done
passwd -l root >/dev/null
ok "User $USERNAME created (sudo); root login locked"

# ---- Move to sid, safely ---------------------------------------------------
if [[ $SUITE == sid ]]; then
  rm -f /etc/apt/sources.list.d/debian-backports.sources
  cat > /etc/apt/sources.list.d/debian.sources <<EOF
Types: deb
URIs: $MIRROR
Suites: sid
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  # testing (forky) as a low-priority fallback: sid stays the default (500)
  cat > /etc/apt/sources.list.d/forky.sources <<EOF
Types: deb
URIs: $MIRROR
Suites: forky
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
  cat > /etc/apt/preferences.d/forky-fallback <<'EOF'
# sid stays the default (500); forky is only used when asked for (-t forky)
Package: *
Pin: release n=forky
Pin-Priority: 100
EOF
  apt-get update
  apt-get "${APTO[@]}" upgrade --with-new-pkgs
  if apt-get -s full-upgrade | grep -q '^Remv'; then
    echo "  -> sid is mid-transition; holding back (would remove):"
    apt-get -s full-upgrade | awk '/^Remv/ {print "       " $2}'
    echo "  -> Run 'sudo apt full-upgrade' after first boot, once sid settles."
  else
    apt-get "${APTO[@]}" full-upgrade
  fi
  ok "System moved to sid"
  /usr/local/sbin/uki-rebuild
  ok "UKIs rebuilt and signed for the sid kernel"
fi

# ---- Boot entry: firmware -> shim -> systemd-boot ---------------------------
# Debian's systemd-boot postinst sets this up when shim-signed is installed
# and GRUB isn't. If it didn't (e.g. no EFI variables in this chroot), do it
# by hand: shim loads 'grubx64.efi' from its own folder, so systemd-boot
# goes there under that name.
ESP=/boot/efi
SDB=/usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed
SHIM=/usr/lib/shim/shimx64.efi.signed
MM=/usr/lib/shim/mmx64.efi.signed
[[ -f $SDB && -f $SHIM ]] || { echo "Signed systemd-boot or shim missing." >&2; exit 1; }
bootctl install --esp-path=$ESP --no-variables --graceful >/dev/null 2>&1 || true
if [[ ! -f $ESP/EFI/debian/shimx64.efi ]]; then
  install -D -m 0644 "$SHIM" $ESP/EFI/debian/shimx64.efi
  install -D -m 0644 "$MM"   $ESP/EFI/debian/mmx64.efi
  install -D -m 0644 "$SDB"  $ESP/EFI/debian/grubx64.efi
  # Keep those copies current when shim or systemd-boot are upgraded
  cat > /usr/local/sbin/sb-sync-esp <<'EOF'
#!/bin/sh
# Copy the signed shim / MOK manager / systemd-boot onto the ESP if they changed
set -e
ESP=/boot/efi; D=$ESP/EFI/debian; B=$ESP/EFI/BOOT
cp_if() { [ -f "$1" ] && ! cmp -s "$1" "$2" && install -D -m 0644 "$1" "$2" || true; }
cp_if /usr/lib/shim/shimx64.efi.signed                    $D/shimx64.efi
cp_if /usr/lib/shim/mmx64.efi.signed                      $D/mmx64.efi
cp_if /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed $D/grubx64.efi
cp_if /usr/lib/shim/shimx64.efi.signed                    $B/BOOTX64.EFI
cp_if /usr/lib/shim/mmx64.efi.signed                      $B/mmx64.efi
cp_if /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed $B/grubx64.efi
EOF
  chmod 755 /usr/local/sbin/sb-sync-esp
  echo 'DPkg::Post-Invoke { "[ -x /usr/local/sbin/sb-sync-esp ] && /usr/local/sbin/sb-sync-esp || true"; };' \
    > /etc/apt/apt.conf.d/99sb-sync-esp
  ok "shim + systemd-boot placed in EFI/debian (kept current by an apt hook)"
fi
# Removable-media fallback path also goes through shim
install -D -m 0644 "$SHIM" $ESP/EFI/BOOT/BOOTX64.EFI
install -D -m 0644 "$MM"   $ESP/EFI/BOOT/mmx64.efi
install -D -m 0644 "$SDB"  $ESP/EFI/BOOT/grubx64.efi
[[ -x /usr/local/sbin/sb-sync-esp ]] && /usr/local/sbin/sb-sync-esp
ok "systemd-boot installed behind shim"

# ---- MOK enrollment (one-time password, confirmed at the first reboot) -----
echo
echo "Enrolling the MOK key that signs your UKIs (and DKMS modules)."
echo "Pick a ONE-TIME password; you type it ONCE in the blue MOK screen at the next boot."
if mokutil --test-key "$MOK_DIR/mok.pub" 2>&1 | grep -qi 'already enrolled'; then
  ok "MOK key already enrolled"
else
  until mokutil --import "$MOK_DIR/mok.pub"; do echo "Try again."; done
  ok "MOK key queued for enrollment"
fi
CHROOT
  chmod 700 "$MNT/root/chroot-setup.sh"

  arch-chroot "$MNT" /usr/bin/env \
    HOST="$HOST" USERNAME="$USERNAME" TZONE="$TZONE" SUITE="$SUITE" STABLE="$STABLE" \
    MIRROR="$MIRROR" SECURITY_MIRROR="$SECURITY_MIRROR" UCODE="$UCODE" MOK_DIR="$MOK_DIR" \
    FONTFACE="$CONSOLE_FONTFACE" FONTSIZE="$CONSOLE_FONTSIZE" \
    bash /root/chroot-setup.sh
  rm -f "$MNT/root/chroot-setup.sh"

  # UEFI boot entry -> shim, first in the boot order (from the live side, where
  # efivars are certainly writable). Drop a direct "Linux Boot Manager" entry:
  # without shim, Secure Boot would refuse Debian-signed systemd-boot.
  info "Step 7: UEFI boot entry"
  local num
  while read -r num; do efibootmgr -q -b "$num" -B || true; done \
    < <(efibootmgr | awk '/Linux Boot Manager/ {sub(/^Boot/,"",$1); sub(/\*$/,"",$1); print $1}')
  if ! grep -qi 'EFI\\debian\\shimx64.efi' <<<"$(efibootmgr -v)"; then
    efibootmgr -q -c -d "$DISK" -p 1 -L "Debian" -l '\EFI\debian\shimx64.efi'
  fi
  # Put the shim entry first in BootOrder
  num=$(efibootmgr -v | grep -i 'EFI\\debian\\shimx64.efi' | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' | head -n1)
  if [[ -n $num ]]; then
    local order rest
    order=$(efibootmgr | sed -n 's/^BootOrder: //p')
    rest=$(tr ',' '\n' <<<"$order" | grep -vix "$num" | paste -sd, -)
    efibootmgr -q -o "$num${rest:+,$rest}" || true
    ok "Boot entry Boot$num -> shim, first in BootOrder"
  else
    warn "Couldn't find the shim boot entry; the removable path EFI/BOOT/BOOTX64.EFI (shim) still boots."
  fi

  # Hand the matching post-install script to the new user
  local here post
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  [[ $SUITE == sid ]] && post=02-debian-postinstall.sh || post=02-debian-stable-postinstall.sh
  if [[ -f $here/$post ]]; then
    install -m 0755 "$here/$post" "$MNT/home/$USERNAME/$post"
    arch-chroot "$MNT" chown "$USERNAME:$USERNAME" "/home/$USERNAME/$post"
    ok "Copied $post to /home/$USERNAME"
  else
    warn "$post not found next to this script; download it after first boot."
  fi
  cp "$LOG" "$MNT/var/log/debian-sb-install.log" 2>/dev/null || true

  # ---------------------------------------------------------------------------
  # 8. Verify
  # ---------------------------------------------------------------------------
  run_checks

  echo
  warn "LUKS header backup: $HDR"
  warn "Copy it somewhere OFF this machine (vault / USB) before you reboot."
  [[ $HEADER_DIR == /root* ]] && warn "/root in a live session is RAM: it is gone after reboot."
  cat <<EOF

Next:
  1. Copy the LUKS header backup off this machine.
  2. Reboot, remove the USB. Blue MOK screen: Enroll MOK -> Continue -> Yes
     -> the one-time password -> Reboot.
  3. Firmware: turn Secure Boot ON (standard mode, factory keys).
  4. Boot: type the LUKS passphrase (last time). Log in as $USERNAME on the TTY,
     connect: nmtui. Check:  mokutil --sb-state   -> SecureBoot enabled
  5. Run:    sudo tpm-enroll          (saves a recovery key, adds the TPM2/PCR7 slot)
  6. Run:    ~/$post
  7. Reboot: the disk unlocks on its own.

  Kernel updates rebuild + sign the UKI automatically; by hand: sudo uki-rebuild
  Rollback later:  snapper list   then   sudo snap-rollback <N>
EOF
  if ((NOUVEAU_NORUNPM)); then
    echo "  NVIDIA: nouveau.runpm=0 is set so shutdown can't hang. Step 8b in"
    echo "          $post installs the driver and removes it."
  fi
  cat <<EOF

If something won't boot: boot this USB again, 'sudo -i', then
  ./debian-sb-install.sh mount     and     arch-chroot $MNT
EOF
  if yesno "Unmount, close the disk and reboot now?" n; then
    umount_target
    systemctl reboot
  fi
}

# -----------------------------------------------------------------------------
case "${1:-install}" in
  install)      cmd_install ;;
  check|mount)  cmd_check_or_mount "$1" ;;
  *) echo "Usage: $0 [install|check|mount]" >&2; exit 2 ;;
esac
