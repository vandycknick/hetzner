#!/usr/bin/env bash
#
# Fully scripted Arch Linux installation for a Hetzner dedicated server.
#
# Storage / boot layout:
#   /dev/nvme0n1p1 + /dev/nvme1n1p1 : 2 MiB BIOS boot partitions
#   /dev/nvme0n1p2 + /dev/nvme1n1p2 : 1 GiB mdadm RAID1 -> ext4 -> /boot
#   /dev/nvme0n1p3                   : LUKS2 -> /dev/mapper/cryptroot0 --\
#                                                                              Btrfs RAID1
#   /dev/nvme1n1p3                   : LUKS2 -> /dev/mapper/cryptroot1 --/
#
# Boot path:
#   Legacy BIOS -> GRUB (installed to both disks) -> RAID1 /boot ->
#   systemd initramfs -> systemd-networkd -> TinySSH :2222 -> LUKS unlock ->
#   Btrfs RAID1 root -> Arch Linux -> OpenSSH :22
#
# Run this ONLY from the Hetzner Linux Rescue System.
# THIS SCRIPT DESTROYS BOTH CONFIGURED DISKS.
#
set -Eeuo pipefail
umask 022

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

DISK0="${DISK0:-/dev/nvme0n1}"
DISK1="${DISK1:-/dev/nvme1n1}"
TARGET_HOSTNAME="${TARGET_HOSTNAME:-arch-hetzner}"
ADMIN_USER="${ADMIN_USER:-nickvd}"
TIMEZONE="${TIMEZONE:-Etc/UTC}"

# Normal operating-system SSH key(s). May contain any key type supported by
# OpenSSH. This file is installed for nickvd and, by default, root as fallback.
LOGIN_KEY_FILE="${LOGIN_KEY_FILE:-/root/nickvd.pub}"

# Dedicated initramfs-unlock key(s). The sd-tinyssh hook currently accepts only
# plain ssh-ed25519 authorized-key lines. This key MUST be different from the
# normal operating-system SSH key.
UNLOCK_KEY_FILE="${UNLOCK_KEY_FILE:-/root/initramfs-unlock.pub}"
INITRAMFS_SSH_PORT="${INITRAMFS_SSH_PORT:-2222}"

# Optional root-only secret files for a completely non-interactive run. The
# first line is used.
LUKS_PASSPHRASE_FILE="${LUKS_PASSPHRASE_FILE:-}"
ADMIN_PASSWORD_FILE="${ADMIN_PASSWORD_FILE:-}"

# Explicitly set this to yes or the script refuses to wipe anything.
WIPE_DISKS="${WIPE_DISKS:-no}"

# Set to yes to reboot automatically once every validation has passed.
AUTO_REBOOT="${AUTO_REBOOT:-no}"

# Keep key-based root SSH access as an initial recovery path. It uses the
# NORMAL login key, never the initramfs unlock key.
ROOT_SSH_FALLBACK="${ROOT_SSH_FALLBACK:-yes}"

# Network values are normally autodetected from the running Hetzner Rescue
# System. Any of these may be overridden if needed.
NET_IF="${NET_IF:-}"
TARGET_IPV4="${TARGET_IPV4:-}"
IPV4_GATEWAY="${IPV4_GATEWAY:-}"
TARGET_IPV6="${TARGET_IPV6:-}"
IPV6_GATEWAY="${IPV6_GATEWAY:-}"
DNS_SERVERS="${DNS_SERVERS:-}"

MNT="${MNT:-/mnt}"
BOOT_MD="${BOOT_MD:-/dev/md0}"
CRYPT0_NAME="cryptroot0"
CRYPT1_NAME="cryptroot1"
ARCH_MIRROR="https://mirror.hetzner.com/archlinux"
HETZNER_INSTALLIMAGE="/root/.oldroot/nfs/install/installimage"
MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT="${MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT:-32377b41f200d4087b3cfd30b5dd14d9bd1e6266}"

STORAGE_ACTIVE=no
CRYPT0_OPENED=no
CRYPT1_OPENED=no
BOOT_MD_CREATED=no
AUR_BUILD_USER_CREATED=no
BOOTSTRAP_TMP=""
ARCHLINUX_GPG_KEYRING=""

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
	printf '\n\033[1;34m==> %s\033[0m\n' "$*"
}

warn() {
	printf '\n\033[1;33mWARNING: %s\033[0m\n' "$*" >&2
}

die() {
	printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2
	exit 1
}

on_error() {
	local rc=$?
	printf '\n\033[1;31mInstallation failed (exit %d) near line %s.\033[0m\n' \
		"$rc" "${BASH_LINENO[0]:-unknown}" >&2
	printf 'The machine remains in Rescue; installer-created storage will be cleaned up before exit.\n' >&2
	exit "$rc"
}

unmount_tree() {
	local root=$1 lazy=${2:-no}

	mountpoint -q "$root" || return 0
	mount --make-rprivate "$root" || return 1
	if [[ "$lazy" == yes ]]; then
		umount --lazy "$root"
	else
		umount --recursive "$root"
	fi
}

detach_chroot_mounts() {
	local path

	mountpoint -q "$MNT" || return 0
	mount --make-rprivate "$MNT" || return 1
	for path in run dev sys proc; do
		mountpoint -q "$MNT/$path" || continue
		# These are Rescue API bind mounts, not target storage. Detaching the
		# subtree avoids a busy devpts or tmpfs blocking the real unmount.
		umount --lazy "$MNT/$path" || return 1
	done
}

cleanup() {
	local rc=$?

	trap - ERR EXIT
	set +e
	unset LUKS_PASSPHRASE ADMIN_PASSWORD

	if [[ "$AUR_BUILD_USER_CREATED" == yes && -x "$MNT/usr/bin/userdel" ]]; then
		rm -f "$MNT/etc/sudoers.d/99-aurbuild"
		chroot "$MNT" userdel -r aurbuild >/dev/null 2>&1 || true
	fi

	if [[ -n "$BOOTSTRAP_TMP" ]]; then
		unmount_tree "$BOOTSTRAP_TMP/root.x86_64" yes >/dev/null 2>&1
		rm -rf "$BOOTSTRAP_TMP" 2>/dev/null
	fi
	if [[ -n "$ARCHLINUX_GPG_KEYRING" ]]; then
		rm -f "$ARCHLINUX_GPG_KEYRING"
	fi

	if ((rc != 0)) && [[ "$STORAGE_ACTIVE" == yes ]]; then
		detach_chroot_mounts >/dev/null 2>&1
		unmount_tree "$MNT" >/dev/null 2>&1
		[[ "$CRYPT1_OPENED" == yes ]] && cryptsetup close "$CRYPT1_NAME" 2>/dev/null || true
		[[ "$CRYPT0_OPENED" == yes ]] && cryptsetup close "$CRYPT0_NAME" 2>/dev/null || true
		[[ "$BOOT_MD_CREATED" == yes ]] && mdadm --stop "$BOOT_MD" 2>/dev/null || true
	fi

	exit "$rc"
}

trap on_error ERR
trap cleanup EXIT

validate_boolean() {
	local name=$1 value=${!1}
	[[ "$value" == yes || "$value" == no ]] || die "$name must be lower-case yes or no"
}

validate_no_control_chars() {
	local name=$1 value=$2
	[[ "$value" != *$'\n'* && "$value" != *$'\r'* && "$value" != *$'\t'* ]] ||
		die "$name contains whitespace or control characters"
}

partition_path() {
	local disk=$1 number=$2
	if [[ "$disk" =~ [0-9]$ ]]; then
		printf '%sp%s\n' "$disk" "$number"
	else
		printf '%s%s\n' "$disk" "$number"
	fi
}

read_secret() {
	# Usage: read_secret VARIABLE FILE_VARIABLE "Prompt"
	local __var=$1
	local file_var=$2
	local prompt=$3
	local file=${!file_var:-}
	local first second

	if [[ -n "$file" ]]; then
		[[ -f "$file" ]] || die "$file_var points to missing file: $file"
		[[ ! -L "$file" ]] || die "$file_var must not point to a symbolic link: $file"
		[[ $(stat -c '%u' "$file") == 0 ]] || die "Secret file must be owned by root: $file"
		(((8#$(stat -c '%a' "$file") & 8#077) == 0)) ||
			die "Secret file must not be accessible by group or others: $file"
		IFS= read -r first <"$file" || true
		[[ -n "$first" ]] || die "Secret file is empty: $file"
		printf -v "$__var" '%s' "$first"
		return
	fi

	[[ -t 0 ]] || die "$__var is required. Use $file_var for a non-interactive run."

	while true; do
		read -r -s -p "$prompt: " first
		printf '\n' >&2
		read -r -s -p "Confirm $prompt: " second
		printf '\n' >&2
		[[ -n "$first" ]] || {
			warn "$prompt cannot be empty"
			continue
		}
		[[ "$first" == "$second" ]] || {
			warn "Values did not match; try again"
			continue
		}
		printf -v "$__var" '%s' "$first"
		return
	done
}

chroot_run() {
	chroot "$MNT" /bin/bash -euo pipefail -c "$1"
}

wait_for_path() {
	local path=$1
	local _i
	for _i in {1..50}; do
		[[ -e "$path" ]] && return 0
		sleep 0.1
	done
	die "Timed out waiting for $path"
}

unmount_disk_children() {
	local disk=$1
	local mp
	while read -r mp; do
		[[ -n "$mp" ]] || continue
		umount "$mp" || die "Could not unmount $mp on target disk $disk"
	done < <(lsblk -nrpo MOUNTPOINT "$disk" | awk 'NF' | tac)
}

deactivate_disk_children() {
	local disk=$1 dev type

	unmount_disk_children "$disk"

	while read -r dev; do
		[[ -n "$dev" ]] || continue
		if lsblk -nrpo NAME "$disk" | grep -Fxq "$dev"; then
			swapoff "$dev" || die "Could not disable target swap device $dev"
		fi
	done < <(swapon --show=NAME --noheadings --raw 2>/dev/null || true)

	while read -r dev type; do
		[[ "$type" == crypt ]] || continue
		cryptsetup close "${dev##*/}" || die "Could not close target LUKS mapping $dev"
	done < <(lsblk -nrpo NAME,TYPE "$disk" | tac)

	while read -r dev type; do
		[[ "$type" == raid* ]] || continue
		mdadm --stop "$dev" || die "Could not stop target mdraid array $dev"
	done < <(lsblk -nrpo NAME,TYPE "$disk" | tac)

	while read -r dev type; do
		case "$type" in
		disk | part) ;;
		lvm) die "Target disk has an active LVM holder ($dev); deactivate its volume group before retrying" ;;
		*) die "Target disk still has an active $type holder: $dev" ;;
		esac
	done < <(lsblk -nrpo NAME,TYPE "$disk")
}

write_resolv_conf() {
	local root=$1 ns
	: >"$root/etc/resolv.conf"
	for ns in "${DNS[@]}"; do
		printf 'nameserver %s\n' "$ns" >>"$root/etc/resolv.conf"
	done
	chmod 0644 "$root/etc/resolv.conf"
}

# -----------------------------------------------------------------------------
# Preflight
# -----------------------------------------------------------------------------

[[ $EUID -eq 0 ]] || die "Run this script as root in the Hetzner Rescue System"
[[ "$(uname -m)" == "x86_64" ]] || die "This installer currently supports x86_64 only"
command -v apt-get >/dev/null || die "apt-get not found; boot the Hetzner Linux Rescue System first"
if [[ -x "$HETZNER_INSTALLIMAGE" ]]; then
	INSTALLIMAGE_BIN=$(readlink -f "$HETZNER_INSTALLIMAGE")
elif command -v installimage >/dev/null; then
	INSTALLIMAGE_BIN=$(readlink -f "$(command -v installimage)")
else
	die "Hetzner installimage not found; this does not look like the Hetzner Rescue System"
fi
[[ ! -d /sys/firmware/efi ]] || die "This installer creates a Legacy-BIOS layout, but Rescue was booted in UEFI mode"

[[ "$MNT" == /* && "$MNT" != / ]] || die "MNT must be an absolute path other than /"
[[ "$BOOT_MD" =~ ^/dev/md[0-9]+$ ]] || die "BOOT_MD must use a numeric md device such as /dev/md0"

[[ -b "$DISK0" ]] || die "Disk not found: $DISK0"
[[ -b "$DISK1" ]] || die "Disk not found: $DISK1"
DISK0=$(readlink -f "$DISK0")
DISK1=$(readlink -f "$DISK1")
[[ $(lsblk -dnro TYPE "$DISK0") == disk ]] || die "DISK0 is not a whole disk: $DISK0"
[[ $(lsblk -dnro TYPE "$DISK1") == disk ]] || die "DISK1 is not a whole disk: $DISK1"
[[ $(stat -c '%t:%T' "$DISK0") != "$(stat -c '%t:%T' "$DISK1")" ]] ||
	die "DISK0 and DISK1 resolve to the same block device"

validate_boolean WIPE_DISKS
validate_boolean AUTO_REBOOT
validate_boolean ROOT_SSH_FALLBACK
[[ "$WIPE_DISKS" == yes ]] || die \
	"Refusing destructive install. Re-run with WIPE_DISKS=yes after checking DISK0=$DISK0 and DISK1=$DISK1"

[[ "$TARGET_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] ||
	die "TARGET_HOSTNAME is not a valid single-label hostname: $TARGET_HOSTNAME"
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid ADMIN_USER: $ADMIN_USER"
validate_no_control_chars TIMEZONE "$TIMEZONE"
[[ "$TIMEZONE" != *'..'* && -e "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Invalid TIMEZONE: $TIMEZONE"
[[ "$INITRAMFS_SSH_PORT" =~ ^[0-9]+$ ]] || die "INITRAMFS_SSH_PORT must be a decimal integer"
((10#$INITRAMFS_SSH_PORT >= 1 && 10#$INITRAMFS_SSH_PORT <= 65535)) ||
	die "INITRAMFS_SSH_PORT must be between 1 and 65535"
[[ "$MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT" =~ ^[0-9a-f]{40}$ ]] ||
	die "MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT must be a full Git commit SHA"

[[ -s "$LOGIN_KEY_FILE" ]] || die "Normal login public key file missing/empty: $LOGIN_KEY_FILE"
[[ -s "$UNLOCK_KEY_FILE" ]] || die "Initramfs unlock public key file missing/empty: $UNLOCK_KEY_FILE"

if mountpoint -q "$MNT"; then
	die "$MNT is already a mountpoint; unmount it before running this installer"
fi

read_secret LUKS_PASSPHRASE LUKS_PASSPHRASE_FILE "LUKS passphrase"
read_secret ADMIN_PASSWORD ADMIN_PASSWORD_FILE "Password for $ADMIN_USER (used by sudo)"
export -n LUKS_PASSPHRASE ADMIN_PASSWORD 2>/dev/null || true

log "Current target disks"
lsblk -d -o NAME,SIZE,MODEL,SERIAL "$DISK0" "$DISK1"
printf '\nTHIS INSTALL WILL ERASE BOTH DISKS ABOVE.\n'

# -----------------------------------------------------------------------------
# Capture Hetzner networking before touching the disks
# -----------------------------------------------------------------------------

log "Detecting current Hetzner network configuration"

if [[ -z "$NET_IF" ]]; then
	NET_IF=$(ip -4 route show default | awk 'NR == 1 { print $5 }')
fi
[[ -n "$NET_IF" ]] || die "Could not determine the primary network interface"
[[ "$NET_IF" =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Invalid network interface name: $NET_IF"
[[ -e "/sys/class/net/$NET_IF/address" ]] || die "Network interface does not exist: $NET_IF"
NET_MAC=$(<"/sys/class/net/$NET_IF/address")
[[ "$NET_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || die "Invalid MAC address: $NET_MAC"

if [[ -z "$TARGET_IPV4" ]]; then
	TARGET_IPV4=$(ip -4 -o addr show dev "$NET_IF" scope global | awk 'NR == 1 { print $4 }')
fi
[[ -n "$TARGET_IPV4" ]] || die "Could not determine the server IPv4 address"
IPV4_ADDR=${TARGET_IPV4%%/*}
IPV4_PREFIX=${TARGET_IPV4#*/}
[[ "$TARGET_IPV4" == */* && "$IPV4_PREFIX" =~ ^[0-9]+$ ]] || die "TARGET_IPV4 must include a CIDR prefix"
((10#$IPV4_PREFIX >= 0 && 10#$IPV4_PREFIX <= 32)) || die "Invalid TARGET_IPV4 prefix: $TARGET_IPV4"
ip -4 route get "$IPV4_ADDR" >/dev/null 2>&1 || die "Invalid TARGET_IPV4 address: $TARGET_IPV4"

if [[ -z "$IPV4_GATEWAY" ]]; then
	IPV4_GATEWAY=$(ip -4 route show default dev "$NET_IF" | awk 'NR == 1 { print $3 }')
fi
[[ -n "$IPV4_GATEWAY" ]] || die "Could not determine the IPv4 gateway"
validate_no_control_chars IPV4_GATEWAY "$IPV4_GATEWAY"
ip -4 route get "$IPV4_GATEWAY" >/dev/null 2>&1 || die "Invalid IPV4_GATEWAY: $IPV4_GATEWAY"

if [[ -z "$TARGET_IPV6" ]]; then
	TARGET_IPV6=$(ip -6 -o addr show dev "$NET_IF" scope global | awk 'NR == 1 { print $4 }' || true)
fi
if [[ -z "$IPV6_GATEWAY" && -n "$TARGET_IPV6" ]]; then
	IPV6_GATEWAY=$(ip -6 route show default dev "$NET_IF" | awk 'NR == 1 { print $3 }' || true)
fi
if [[ -n "$TARGET_IPV6" ]]; then
	[[ -n "$IPV6_GATEWAY" ]] || die "TARGET_IPV6 is configured but no IPv6 gateway is available"
	IPV6_ADDR=${TARGET_IPV6%%/*}
	IPV6_PREFIX=${TARGET_IPV6#*/}
	[[ "$TARGET_IPV6" == */* && "$IPV6_PREFIX" =~ ^[0-9]+$ ]] || die "TARGET_IPV6 must include a CIDR prefix"
	((10#$IPV6_PREFIX >= 0 && 10#$IPV6_PREFIX <= 128)) || die "Invalid TARGET_IPV6 prefix: $TARGET_IPV6"
	ip -6 route get "$IPV6_ADDR" >/dev/null 2>&1 || die "Invalid TARGET_IPV6 address: $TARGET_IPV6"
fi
if [[ -n "$IPV6_GATEWAY" ]]; then
	validate_no_control_chars IPV6_GATEWAY "$IPV6_GATEWAY"
	ip -6 route get "$IPV6_GATEWAY" >/dev/null 2>&1 || die "Invalid IPV6_GATEWAY: $IPV6_GATEWAY"
fi

DNS=()
if [[ -n "$DNS_SERVERS" ]]; then
	read -r -a DNS <<<"$DNS_SERVERS"
else
	while read -r ns; do
		[[ -n "$ns" ]] && DNS+=("$ns")
	done < <(awk '$1 == "nameserver" && $2 !~ /^(127\.|::1$)/ { print $2 }' /etc/resolv.conf)
fi

# Rescue normally contains Hetzner resolvers. Fall back to the resolver addresses
# used by Hetzner installimage if the running resolv.conf contains only a stub.
if ((${#DNS[@]} == 0)); then
	DNS=(185.12.64.1 185.12.64.2)
	[[ -n "$TARGET_IPV6" ]] && DNS+=(2a01:4ff:ff00::add:1 2a01:4ff:ff00::add:2)
fi
for ns in "${DNS[@]}"; do
	validate_no_control_chars DNS_SERVERS "$ns"
	if [[ "$ns" == *:* ]]; then
		ip -6 route get "$ns" >/dev/null 2>&1 || die "Invalid IPv6 DNS server: $ns"
	else
		ip -4 route get "$ns" >/dev/null 2>&1 || die "Invalid IPv4 DNS server: $ns"
	fi
done

printf 'Interface : %s\n' "$NET_IF"
printf 'MAC       : %s\n' "$NET_MAC"
printf 'IPv4      : %s\n' "$IPV4_ADDR"
printf 'IPv4 GW   : %s\n' "$IPV4_GATEWAY"
printf 'IPv6      : %s\n' "${TARGET_IPV6:-none}"
printf 'IPv6 GW   : %s\n' "${IPV6_GATEWAY:-none}"
printf 'DNS       : %s\n' "${DNS[*]}"

# -----------------------------------------------------------------------------
# Rescue prerequisites and Hetzner Arch bootstrap
# -----------------------------------------------------------------------------

log "Installing Rescue-System prerequisites"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
	archlinux-keyring \
	btrfs-progs \
	ca-certificates \
	cryptsetup \
	e2fsprogs \
	gdisk \
	gnupg \
	mdadm \
	openssh-client \
	zstd

INSTALLIMAGE_DIR=$(dirname "$INSTALLIMAGE_BIN")
ARCHLINUX_DIR=$(readlink -f "$INSTALLIMAGE_DIR/../archlinux")
ARCHLINUX_BOOTSTRAP="$ARCHLINUX_DIR/archlinux-bootstrap-latest-x86_64.tar.zst"
ARCHLINUX_SIGNATURE="$ARCHLINUX_BOOTSTRAP.sig"
ARCHLINUX_KEYRING="/usr/share/keyrings/archlinux.gpg"

[[ -s "$ARCHLINUX_BOOTSTRAP" ]] || die "Hetzner Arch bootstrap not found: $ARCHLINUX_BOOTSTRAP"
[[ -s "$ARCHLINUX_SIGNATURE" ]] || die "Hetzner Arch bootstrap signature not found: $ARCHLINUX_SIGNATURE"
[[ -s "$ARCHLINUX_KEYRING" ]] || die "Debian Arch Linux keyring not found: $ARCHLINUX_KEYRING"

log "Verifying the Hetzner-provided Arch bootstrap signature"
ARCHLINUX_GPG_KEYRING=$(mktemp)
gpg --batch --yes --dearmor --output "$ARCHLINUX_GPG_KEYRING" "$ARCHLINUX_KEYRING"
gpgv --keyring "$ARCHLINUX_GPG_KEYRING" "$ARCHLINUX_SIGNATURE" "$ARCHLINUX_BOOTSTRAP"
rm -f "$ARCHLINUX_GPG_KEYRING"
ARCHLINUX_GPG_KEYRING=""

# -----------------------------------------------------------------------------
# Destroy old layout and partition both disks
# -----------------------------------------------------------------------------

log "Stopping old arrays/mounts and wiping both disks"
deactivate_disk_children "$DISK0"
deactivate_disk_children "$DISK1"
[[ ! -e "$BOOT_MD" ]] || die "$BOOT_MD is already in use by an array unrelated to the target disks"

for disk in "$DISK0" "$DISK1"; do
	while read -r dev; do
		[[ "$dev" == "$disk" ]] && continue
		wipefs -af "$dev"
	done < <(lsblk -nrpo NAME "$disk")
	wipefs -af "$disk"
	sgdisk --zap-all "$disk"
done

for disk in "$DISK0" "$DISK1"; do
	sgdisk \
		-n 1:1MiB:+2MiB -t 1:EF02 -c 1:BIOSBOOT \
		-n 2:0:+1GiB -t 2:FD00 -c 2:BOOTRAID \
		-n 3:0:0 -t 3:8309 -c 3:CRYPTROOT \
		"$disk"
	partprobe "$disk"
done
udevadm settle

D0P1=$(partition_path "$DISK0" 1)
D0P2=$(partition_path "$DISK0" 2)
D0P3=$(partition_path "$DISK0" 3)
D1P1=$(partition_path "$DISK1" 1)
D1P2=$(partition_path "$DISK1" 2)
D1P3=$(partition_path "$DISK1" 3)

for p in "$D0P1" "$D0P2" "$D0P3" "$D1P1" "$D1P2" "$D1P3"; do
	wait_for_path "$p"
done

# Remove signatures that may have existed at the same offsets before repartitioning.
for p in "$D0P2" "$D0P3" "$D1P2" "$D1P3"; do
	wipefs -af "$p" 2>/dev/null || true
done
mdadm --zero-superblock --force "$D0P2" "$D1P2" 2>/dev/null || true

log "New partition layout"
lsblk -o NAME,SIZE,TYPE,FSTYPE "$DISK0" "$DISK1"

# -----------------------------------------------------------------------------
# Redundant unencrypted /boot
# -----------------------------------------------------------------------------

log "Creating mdadm RAID1 for /boot"
STORAGE_ACTIVE=yes
BOOT_MD_CREATED=yes
mdadm --create "$BOOT_MD" \
	--metadata=1.0 \
	--name=boot \
	--level=1 \
	--raid-devices=2 \
	"$D0P2" "$D1P2"
udevadm settle
mkfs.ext4 -F -L boot "$BOOT_MD"

# -----------------------------------------------------------------------------
# Two independent LUKS2 containers
# -----------------------------------------------------------------------------

log "Creating LUKS2 containers"
printf '%s' "$LUKS_PASSPHRASE" |
	cryptsetup luksFormat --batch-mode --type luks2 --label cryptroot0 --key-file=- "$D0P3"
printf '%s' "$LUKS_PASSPHRASE" |
	cryptsetup luksFormat --batch-mode --type luks2 --label cryptroot1 --key-file=- "$D1P3"

printf '%s' "$LUKS_PASSPHRASE" |
	cryptsetup open --key-file=- "$D0P3" "$CRYPT0_NAME"
CRYPT0_OPENED=yes
printf '%s' "$LUKS_PASSPHRASE" |
	cryptsetup open --key-file=- "$D1P3" "$CRYPT1_NAME"
CRYPT1_OPENED=yes

CRYPT0="/dev/mapper/$CRYPT0_NAME"
CRYPT1="/dev/mapper/$CRYPT1_NAME"
wait_for_path "$CRYPT0"
wait_for_path "$CRYPT1"

# -----------------------------------------------------------------------------
# Native Btrfs RAID1 and subvolumes
# -----------------------------------------------------------------------------

log "Creating native Btrfs RAID1"
mkfs.btrfs -f \
	-L archroot \
	-d raid1 \
	-m raid1 \
	"$CRYPT0" "$CRYPT1"

mkdir -p "$MNT"
mount "$CRYPT0" "$MNT"
btrfs subvolume create "$MNT/@"
btrfs subvolume create "$MNT/@home"
btrfs subvolume create "$MNT/@var_log"
btrfs subvolume create "$MNT/@snapshots"
umount "$MNT"

mount -o noatime,compress=zstd:3,subvol=@ "$CRYPT0" "$MNT"
mkdir -p "$MNT/home" "$MNT/var/log" "$MNT/.snapshots" "$MNT/boot"
mount -o noatime,compress=zstd:3,subvol=@home "$CRYPT0" "$MNT/home"
mount -o noatime,compress=zstd:3,subvol=@var_log "$CRYPT0" "$MNT/var/log"
mount -o noatime,compress=zstd:3,subvol=@snapshots "$CRYPT0" "$MNT/.snapshots"
mount "$BOOT_MD" "$MNT/boot"

# -----------------------------------------------------------------------------
# Bootstrap current Arch directly into the final filesystem
# -----------------------------------------------------------------------------

log "Bootstrapping current Arch Linux directly onto the final filesystem"
BOOTSTRAP_TMP=$(mktemp -d /tmp/arch-bootstrap.XXXXXX)
tar --zstd -xf "$ARCHLINUX_BOOTSTRAP" -C "$BOOTSTRAP_TMP"
BOOTSTRAP_ROOT="$BOOTSTRAP_TMP/root.x86_64"
[[ -x "$BOOTSTRAP_ROOT/usr/bin/arch-chroot" ]] || die "Extracted Arch bootstrap is invalid"

# arch-chroot/pacman CheckSpace expects its root to be a mountpoint.
mount --bind "$BOOTSTRAP_ROOT" "$BOOTSTRAP_ROOT"
mount --make-private "$BOOTSTRAP_ROOT"
write_resolv_conf "$BOOTSTRAP_ROOT"
ARCH_CHROOT="$BOOTSTRAP_ROOT/usr/bin/arch-chroot"

"$ARCH_CHROOT" "$BOOTSTRAP_ROOT" pacman-key --init
"$ARCH_CHROOT" "$BOOTSTRAP_ROOT" pacman-key --populate archlinux
# shellcheck disable=SC2016 # Pacman expands $repo and $arch.
printf 'Server = %s/$repo/os/$arch\n' "$ARCH_MIRROR" >"$BOOTSTRAP_ROOT/etc/pacman.d/mirrorlist"
"$ARCH_CHROOT" "$BOOTSTRAP_ROOT" pacman -Syy --noconfirm
"$ARCH_CHROOT" "$BOOTSTRAP_ROOT" pacman -S --noconfirm --needed archlinux-keyring

CPU_VENDOR=$(lscpu | awk -F: '/Vendor ID/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')
case "$CPU_VENDOR" in
AuthenticAMD) MICROCODE_PACKAGE=amd-ucode ;;
GenuineIntel) MICROCODE_PACKAGE=intel-ucode ;;
*)
	warn "Unknown CPU vendor '$CPU_VENDOR'; no microcode package will be explicitly installed"
	MICROCODE_PACKAGE=""
	;;
esac

mkdir -p "$BOOTSTRAP_ROOT/target"
mount --rbind "$MNT" "$BOOTSTRAP_ROOT/target"
mount --make-rprivate "$BOOTSTRAP_ROOT/target"

ARCH_PACKAGES=(
	base
	archlinux-keyring
	ca-certificates
	linux
	linux-firmware
	btrfs-progs
	cryptsetup
	mdadm
	grub
	sudo
	openssh
	tinyssh
	base-devel
	git
)
[[ -n "$MICROCODE_PACKAGE" ]] && ARCH_PACKAGES+=("$MICROCODE_PACKAGE")

"$ARCH_CHROOT" "$BOOTSTRAP_ROOT" pacstrap -G -M /target "${ARCH_PACKAGES[@]}"

unmount_tree "$BOOTSTRAP_ROOT" yes || die "Could not detach the Arch bootstrap tree"
rm -rf "$BOOTSTRAP_TMP"
BOOTSTRAP_TMP=""

# Make package installation/AUR builds inside the target use Rescue DNS until
# systemd-resolved takes over on the first real boot.
write_resolv_conf "$MNT"
# shellcheck disable=SC2016 # Pacman expands $repo and $arch.
printf 'Server = %s/$repo/os/$arch\n' "$ARCH_MIRROR" >"$MNT/etc/pacman.d/mirrorlist"

# Prepare a conventional chroot environment for the remainder of installation.
mount -t proc /proc "$MNT/proc"
mount --rbind /sys "$MNT/sys"
mount --make-rslave "$MNT/sys"
mount --rbind /dev "$MNT/dev"
mount --make-rslave "$MNT/dev"
mount --rbind /run "$MNT/run"
mount --make-rslave "$MNT/run"

chroot_run 'pacman-key --init'
chroot_run 'pacman-key --populate archlinux'
chroot_run 'pacman -Syu --noconfirm --disable-sandbox'

# -----------------------------------------------------------------------------
# Base OS configuration
# -----------------------------------------------------------------------------

log "Configuring hostname, locale and time"
printf '%s\n' "$TARGET_HOSTNAME" >"$MNT/etc/hostname"
cat >"$MNT/etc/hosts" <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $TARGET_HOSTNAME.localdomain $TARGET_HOSTNAME
EOF

sed -i 's/^#en_US\.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$MNT/etc/locale.gen"
printf 'LANG=en_US.UTF-8\n' >"$MNT/etc/locale.conf"
chroot_run 'locale-gen'
ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$MNT/etc/localtime"
chroot_run 'hwclock --systohc || true'

# -----------------------------------------------------------------------------
# Hetzner network configuration, shared by initramfs and the final OS
# -----------------------------------------------------------------------------

log "Writing systemd-networkd configuration"
mkdir -p "$MNT/etc/systemd/network"
NETWORK_FILE="$MNT/etc/systemd/network/10-hetzner.network"
{
	echo '### Generated from the active Hetzner Rescue network configuration'
	echo '[Match]'
	echo "MACAddress=$NET_MAC"
	echo
	echo '[Network]'
	echo "Address=$IPV4_ADDR/32"
	if [[ -n "$TARGET_IPV6" ]]; then
		echo "Address=$TARGET_IPV6"
	fi
	for ns in "${DNS[@]}"; do
		echo "DNS=$ns"
	done
	echo
	echo '[Route]'
	echo "Gateway=$IPV4_GATEWAY"
	echo 'GatewayOnLink=yes'
	if [[ -n "$IPV6_GATEWAY" ]]; then
		echo
		echo '[Route]'
		echo "Gateway=$IPV6_GATEWAY"
	fi
} >"$NETWORK_FILE"
chmod 644 "$NETWORK_FILE"

chroot_run 'systemctl enable systemd-networkd.service systemd-resolved.service systemd-timesyncd.service sshd.service'

# -----------------------------------------------------------------------------
# nickvd + sudo + normal SSH
# -----------------------------------------------------------------------------

log "Creating $ADMIN_USER and configuring normal SSH access"
if ! chroot "$MNT" id "$ADMIN_USER" >/dev/null 2>&1; then
	chroot "$MNT" useradd --create-home --groups wheel --shell /bin/bash "$ADMIN_USER"
fi
printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASSWORD" | chroot "$MNT" chpasswd

cat >"$MNT/etc/sudoers.d/10-wheel" <<'EOF'
%wheel ALL=(ALL:ALL) ALL
EOF
chmod 0440 "$MNT/etc/sudoers.d/10-wheel"
chroot "$MNT" visudo -cf /etc/sudoers.d/10-wheel

install -d -m 0700 -o "$(chroot "$MNT" id -u "$ADMIN_USER")" -g "$(chroot "$MNT" id -g "$ADMIN_USER")" \
	"$MNT/home/$ADMIN_USER/.ssh"
cp "$LOGIN_KEY_FILE" "$MNT/home/$ADMIN_USER/.ssh/authorized_keys"
chown "$(chroot "$MNT" id -u "$ADMIN_USER"):$(chroot "$MNT" id -g "$ADMIN_USER")" \
	"$MNT/home/$ADMIN_USER/.ssh/authorized_keys"
chmod 0600 "$MNT/home/$ADMIN_USER/.ssh/authorized_keys"

mkdir -p "$MNT/root/.ssh"
chmod 0700 "$MNT/root/.ssh"
if [[ "$ROOT_SSH_FALLBACK" == yes ]]; then
	cp "$LOGIN_KEY_FILE" "$MNT/root/.ssh/authorized_keys"
	chmod 0600 "$MNT/root/.ssh/authorized_keys"
else
	rm -f "$MNT/root/.ssh/authorized_keys"
fi

mkdir -p "$MNT/etc/ssh/sshd_config.d"
cat >"$MNT/etc/ssh/sshd_config.d/20-remote-admin.conf" <<EOF
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin $([[ "$ROOT_SSH_FALLBACK" == yes ]] && echo prohibit-password || echo no)
EOF
chroot_run 'ssh-keygen -A'
# shellcheck disable=SC2016 # The loop and key variable are evaluated in chroot.
chroot "$MNT" /bin/bash -c \
	'for key in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$key" -E sha256; done' \
	>"$MNT/root/openssh-host-fingerprints.txt"
chmod 0600 "$MNT/root/openssh-host-fingerprints.txt"
chroot_run 'passwd -l root >/dev/null || true'

# -----------------------------------------------------------------------------
# fstab, crypttab, mdadm
# -----------------------------------------------------------------------------

log "Writing storage configuration"
BTRFS_UUID=$(blkid -s UUID -o value "$CRYPT0")
BOOT_UUID=$(blkid -s UUID -o value "$BOOT_MD")
LUKS0_UUID=$(cryptsetup luksUUID "$D0P3")
LUKS1_UUID=$(cryptsetup luksUUID "$D1P3")

cat >"$MNT/etc/fstab" <<EOF
UUID=$BTRFS_UUID  /           btrfs  rw,noatime,compress=zstd:3,degraded,subvol=@           0 0
UUID=$BTRFS_UUID  /home       btrfs  rw,noatime,compress=zstd:3,degraded,subvol=@home       0 0
UUID=$BTRFS_UUID  /var/log    btrfs  rw,noatime,compress=zstd:3,degraded,subvol=@var_log    0 0
UUID=$BTRFS_UUID  /.snapshots btrfs  rw,noatime,compress=zstd:3,degraded,subvol=@snapshots  0 0
UUID=$BOOT_UUID   /boot       ext4   defaults                                            0 2
EOF

cat >"$MNT/etc/crypttab.initramfs" <<EOF
$CRYPT0_NAME UUID=$LUKS0_UUID none luks,x-initrd.attach,nofail,x-systemd.device-timeout=15s
$CRYPT1_NAME UUID=$LUKS1_UUID none luks,x-initrd.attach,nofail,x-systemd.device-timeout=15s
EOF
cp "$MNT/etc/crypttab.initramfs" "$MNT/etc/crypttab"

mdadm --detail --scan >"$MNT/etc/mdadm.conf"

# -----------------------------------------------------------------------------
# Current systemd mkinitcpio remote-unlock hooks
# -----------------------------------------------------------------------------

log "Installing mkinitcpio-systemd-extras for sd-network + sd-tinyssh"
chroot_run 'useradd -m -s /bin/bash aurbuild'
AUR_BUILD_USER_CREATED=yes
install -d -m 0755 -o "$(chroot "$MNT" id -u aurbuild)" -g "$(chroot "$MNT" id -g aurbuild)" \
	"$MNT/home/aurbuild/mkinitcpio-systemd-extras"

# shellcheck disable=SC2016 # AUR_COMMIT is expanded by the chroot shell.
chroot "$MNT" runuser -u aurbuild -- env \
	HOME=/home/aurbuild \
	GIT_CONFIG_NOSYSTEM=1 \
	GIT_TERMINAL_PROMPT=0 \
	AUR_COMMIT="$MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT" \
	/bin/bash -euo pipefail -c '
    umask 022
    cd /home/aurbuild/mkinitcpio-systemd-extras
    git init --quiet
    git remote add origin https://aur.archlinux.org/mkinitcpio-systemd-extras.git
    for attempt in 1 2 3 4 5; do
      git fetch --quiet --depth=1 origin "$AUR_COMMIT" && break
      ((attempt < 5)) || exit 1
      printf "AUR fetch failed; retrying in 10 seconds...\n" >&2
      sleep 10
    done
    git checkout --quiet --detach FETCH_HEAD
    [[ "$(git rev-parse HEAD)" == "$AUR_COMMIT" ]]
    makepkg --noconfirm
  '

SYSTEMD_EXTRAS_PKG=$(find "$MNT/home/aurbuild/mkinitcpio-systemd-extras" -maxdepth 1 \
	-type f -name 'mkinitcpio-systemd-extras-*.pkg.tar.zst' -print -quit)
[[ -n "$SYSTEMD_EXTRAS_PKG" ]] || die "AUR build did not produce mkinitcpio-systemd-extras package"
TARGET_PKG_PATH=${SYSTEMD_EXTRAS_PKG#"$MNT"}
chroot "$MNT" pacman -U --noconfirm --disable-sandbox "$TARGET_PKG_PATH"
SYSTEMD_EXTRAS_PACKAGE=$(chroot "$MNT" pacman -Q mkinitcpio-systemd-extras)
SYSTEMD_EXTRAS_PACKAGE_SHA256=$(sha256sum "$SYSTEMD_EXTRAS_PKG" | awk '{ print $1 }')
chroot_run 'userdel -r aurbuild'
AUR_BUILD_USER_CREATED=no

# The initramfs authorization file intentionally contains ONLY the dedicated
# unlock key. It is not used by the normal OpenSSH daemon.
mkdir -p "$MNT/etc/initramfs-ssh"
awk '$1 == "ssh-ed25519" { print $1 " " $2 }' "$UNLOCK_KEY_FILE" | sort -u \
	>"$MNT/etc/initramfs-ssh/authorized_keys"
chmod 0600 "$MNT/etc/initramfs-ssh/authorized_keys"

# Dedicated TinySSH host key, separate from the normal operating-system SSH host
# key. This avoids the initramfs and real OS presenting the same host identity.
rm -rf "$MNT/etc/tinyssh/initramfs-hostkeys"
mkdir -p "$MNT/etc/tinyssh"
chroot "$MNT" tinysshd-makekey /etc/tinyssh/initramfs-hostkeys

# Record the initramfs SSH host public key and its SHA256 fingerprint. This lets
# you verify the very first port-2222 connection instead of relying purely on TOFU.
chroot "$MNT" tinysshd-printkey /etc/tinyssh/initramfs-hostkeys \
	>"$MNT/root/initramfs-ssh-host-keys.pub"
chroot "$MNT" ssh-keygen -lf /root/initramfs-ssh-host-keys.pub -E sha256 \
	>"$MNT/root/initramfs-ssh-host-fingerprints.txt"
chmod 0600 \
	"$MNT/root/initramfs-ssh-host-keys.pub" \
	"$MNT/root/initramfs-ssh-host-fingerprints.txt"

cat >"$MNT/etc/mkinitcpio.conf" <<EOF
MODULES=(btrfs)
BINARIES=()
FILES=()
HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block mdadm_udev sd-network sd-tinyssh sd-encrypt filesystems fsck)
COMPRESSION="zstd"

SD_NETWORK_CONFIG="/etc/systemd/network"
SD_TINYSSH_PORT=$INITRAMFS_SSH_PORT
SD_TINYSSH_KEYDIR="/etc/tinyssh/initramfs-hostkeys"
SD_TINYSSH_AUTHORIZED_KEYS="/etc/initramfs-ssh/authorized_keys"
SD_TINYSSH_COMMAND="systemd-tty-ask-password-agent --query --watch"
EOF

log "Building initramfs"
chroot_run 'mkinitcpio -P'

# -----------------------------------------------------------------------------
# Legacy-BIOS GRUB on both disks
# -----------------------------------------------------------------------------

log "Installing Legacy-BIOS GRUB onto both physical disks"
cat >"$MNT/etc/default/grub" <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="Arch"
GRUB_CMDLINE_LINUX_DEFAULT="consoleblank=0"
GRUB_CMDLINE_LINUX="root=UUID=$BTRFS_UUID rootflags=subvol=@,degraded,x-systemd.device-timeout=0 rw"
GRUB_PRELOAD_MODULES="part_gpt mdraid1x"
GRUB_TERMINAL_INPUT=console
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
EOF

chroot "$MNT" grub-install \
	--target=i386-pc \
	--recheck \
	--modules='part_gpt mdraid1x ext2' \
	"$DISK0"

chroot "$MNT" grub-install \
	--target=i386-pc \
	--recheck \
	--modules='part_gpt mdraid1x ext2' \
	"$DISK1"

chroot_run 'grub-mkconfig -o /boot/grub/grub.cfg'

# Package/network operations are complete. On the installed OS, hand resolver
# management to systemd-resolved on first boot.
ln -sf /run/systemd/resolve/stub-resolv.conf "$MNT/etc/resolv.conf"

# -----------------------------------------------------------------------------
# Validation
# -----------------------------------------------------------------------------

log "Validating installation"

[[ -s "$MNT/boot/vmlinuz-linux" ]] || die "Kernel missing from /boot"
[[ -s "$MNT/boot/initramfs-linux.img" ]] || die "Initramfs missing from /boot"
[[ -s "$MNT/boot/grub/grub.cfg" ]] || die "GRUB configuration missing"

grep -Fq "UUID=$BTRFS_UUID" "$MNT/etc/fstab" || die "Btrfs UUID missing from fstab"
grep -Fq "UUID=$LUKS0_UUID" "$MNT/etc/crypttab.initramfs" || die "First LUKS UUID missing from crypttab.initramfs"
grep -Fq "UUID=$LUKS1_UUID" "$MNT/etc/crypttab.initramfs" || die "Second LUKS UUID missing from crypttab.initramfs"
grep -Fq "root=UUID=$BTRFS_UUID" "$MNT/boot/grub/grub.cfg" || die "GRUB config does not contain the Btrfs root UUID"

INITRAMFS_LIST=$(chroot "$MNT" lsinitcpio /boot/initramfs-linux.img)
grep -q 'usr/bin/tinysshd' <<<"$INITRAMFS_LIST" || die "TinySSH is missing from initramfs"
grep -q 'root/.ssh/authorized_keys' <<<"$INITRAMFS_LIST" || die "Initramfs authorized_keys is missing"
grep -q 'etc/systemd/network/10-hetzner.network' <<<"$INITRAMFS_LIST" || die "Network config is missing from initramfs"
grep -q 'etc/crypttab' <<<"$INITRAMFS_LIST" || die "crypttab is missing from initramfs"

# Extract the generated image once and prove that its authorized_keys contains
# exactly the dedicated unlock key material, not the normal OS login key.
INITRAMFS_CHECK_DIR=$(mktemp -d "$MNT/tmp/initramfs-check.XXXXXX")
INITRAMFS_CHECK_IN_CHROOT=${INITRAMFS_CHECK_DIR#"$MNT"}
chroot "$MNT" /bin/bash -euo pipefail -c "cd '$INITRAMFS_CHECK_IN_CHROOT' && lsinitcpio -x /boot/initramfs-linux.img >/dev/null"
INITRAMFS_AUTH="$INITRAMFS_CHECK_DIR/root/.ssh/authorized_keys"
[[ -s "$INITRAMFS_AUTH" ]] || die "Extracted initramfs authorized_keys is empty"
grep -Fq "UUID=$LUKS0_UUID" "$INITRAMFS_CHECK_DIR/etc/crypttab" ||
	die "First LUKS UUID is missing from the extracted initramfs crypttab"
grep -Fq "UUID=$LUKS1_UUID" "$INITRAMFS_CHECK_DIR/etc/crypttab" ||
	die "Second LUKS UUID is missing from the extracted initramfs crypttab"
if ! diff -u <(awk '$1 == "ssh-ed25519" { print $1 " " $2 }' "$UNLOCK_KEY_FILE" | sort -u) <(awk '$1 == "ssh-ed25519" { print $1 " " $2 }' "$INITRAMFS_AUTH" | sort -u); then
	die "Initramfs authorized_keys does not exactly match the dedicated unlock key(s)"
fi
rm -rf "$INITRAMFS_CHECK_DIR"

chroot "$MNT" id "$ADMIN_USER"
chroot "$MNT" visudo -c
chroot "$MNT" sshd -t

MD_DETAIL=$(mdadm --detail "$BOOT_MD")
grep -Eq 'Active Devices[[:space:]]*:[[:space:]]*2' <<<"$MD_DETAIL" || die "/boot RAID1 does not have two active devices"
grep -Eq 'Failed Devices[[:space:]]*:[[:space:]]*0' <<<"$MD_DETAIL" || die "/boot RAID1 reports a failed device"
BTRFS_SHOW=$(btrfs filesystem show "$MNT")
grep -Eq 'Total devices[[:space:]]+2' <<<"$BTRFS_SHOW" || die "Btrfs root does not contain exactly two devices"
BTRFS_DF=$(btrfs filesystem df "$MNT")
grep -Fq 'Data, RAID1:' <<<"$BTRFS_DF" || die "Btrfs data profile is not RAID1"
grep -Fq 'Metadata, RAID1:' <<<"$BTRFS_DF" || die "Btrfs metadata profile is not RAID1"
btrfs device stats -c "$MNT" >/dev/null || die "Btrfs reports non-zero device error counters"

printf '\n--- mdadm /boot ---\n'
mdadm --detail "$BOOT_MD"
printf '\n--- Btrfs filesystem ---\n'
btrfs filesystem show "$MNT"
printf '\n--- Btrfs allocation ---\n'
btrfs filesystem usage "$MNT"
printf '\n--- Final block layout ---\n'
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINTS "$DISK0" "$DISK1"

# Save a compact description in the installed system for later reference.
cat >"$MNT/root/INSTALL-LAYOUT.txt" <<EOF
Installed by hetzner-arch-btrfs-raid1-install.sh

Legacy BIOS + GPT + GRUB on both disks
Disk 0: $DISK0
Disk 1: $DISK1
/boot:  mdadm RAID1, metadata 1.0, ext4, UUID=$BOOT_UUID
root:   two independent LUKS2 containers -> native Btrfs RAID1 UUID=$BTRFS_UUID
LUKS 0: $D0P3 UUID=$LUKS0_UUID -> $CRYPT0_NAME
LUKS 1: $D1P3 UUID=$LUKS1_UUID -> $CRYPT1_NAME
Admin:  $ADMIN_USER
Normal SSH: port 22, LOGIN_KEY_FILE used for authorization
Initramfs SSH: port $INITRAMFS_SSH_PORT, separate UNLOCK_KEY_FILE authorization
Initramfs command: systemd-tty-ask-password-agent --query --watch
mkinitcpio-systemd-extras: $SYSTEMD_EXTRAS_PACKAGE
AUR commit: $MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT
AUR package SHA256: $SYSTEMD_EXTRAS_PACKAGE_SHA256
EOF
chmod 0600 "$MNT/root/INSTALL-LAYOUT.txt"

sync

# Remove secret values from this shell before returning/rebooting.
unset LUKS_PASSPHRASE ADMIN_PASSWORD

log "Installation completed successfully"
printf '\nFirst boot sequence:\n'
printf '  1. Reboot.\n'
printf '  2. Verify the TinySSH host fingerprint printed below, then connect with the DEDICATED unlock private key:\n'
cat "$MNT/root/initramfs-ssh-host-fingerprints.txt"
printf '       ssh -p %s root@%s\n' "$INITRAMFS_SSH_PORT" "$IPV4_ADDR"
printf '  3. Enter the LUKS passphrase when systemd asks for it.\n'
printf '  4. After boot completes, connect with the NORMAL login private key:\n'
cat "$MNT/root/openssh-host-fingerprints.txt"
printf '       ssh %s@%s\n' "$ADMIN_USER" "$IPV4_ADDR"
printf '  5. Verify sudo with: sudo -v\n\n'

if [[ "$AUTO_REBOOT" == yes ]]; then
	log "AUTO_REBOOT=yes: unmounting cleanly and rebooting into Arch"
	sync
	detach_chroot_mounts || die "Could not detach the chroot API mounts"
	unmount_tree "$MNT" || die "Could not unmount the installed system"
	cryptsetup close "$CRYPT1_NAME"
	CRYPT1_OPENED=no
	cryptsetup close "$CRYPT0_NAME"
	CRYPT0_OPENED=no
	mdadm --stop "$BOOT_MD"
	BOOT_MD_CREATED=no
	STORAGE_ACTIVE=no
	sleep 2
	printf 'HETZNER_INSTALL_COMPLETE\n'
	reboot
else
	printf 'AUTO_REBOOT is not yes, so the machine remains in Rescue for inspection.\n'
	printf 'When ready, run: reboot\n'
	printf 'HETZNER_INSTALL_COMPLETE\n'
fi
