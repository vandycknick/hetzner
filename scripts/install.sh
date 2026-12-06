# nix run .#install -- --confirm SERVER_NUMBER
#
# WIPES BOTH DISKS and installs NixOS from the local checkout with
# nixos-anywhere. The server must already be in Hetzner Rescue
# (nix run .#rescue).

confirm=""
while (($#)); do
  case $1 in
  --confirm)
    confirm=${2:-}
    shift 2
    ;;
  -h | --help)
    echo "usage: nix run .#install -- --confirm $(fact .serverNumber)"
    echo "Wipes both disks and installs NixOS from this checkout. The server must be in Rescue."
    exit 0
    ;;
  *) die "unknown argument: $1" ;;
  esac
done

require_confirm "$confirm"
root=$(repo_root)
host=$(fact .hostname)
ip=$(fact .network.ipv4)
port=$(fact .initrdSshPort)
admin=$(fact .adminUser)
server_item=$(fact .proton.serverItemId)

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
RESCUE_KNOWN_HOSTS=$tmp/rescue_known_hosts

# --- secrets -----------------------------------------------------------------
info "reading the Server item from Proton Pass"
proton_user=$(proton_field "$server_item" username)
proton_password=$(proton_field "$server_item" password)
proton_luks=$(proton_field "$server_item" luks)
proton_pubkey=$(proton_field "$server_item" id_rsa.pub)
proton_tailscale=$(proton_field "$server_item" tailscale) ||
  die "add a field 'tailscale' to the Server item: a one-time, untagged auth key (Tailscale admin → Settings → Keys)"
[[ $proton_tailscale == tskey-auth-* ]] ||
  die "Proton Pass field 'tailscale' does not look like a Tailscale auth key (tskey-auth-…)"
allowed_raw=$(home_ips) || die "add a field 'home_ip' to the Server item (the IP allowed to use public SSH)"
mapfile -t allowed_ips <<<"$allowed_raw"

[[ $proton_user == "$admin" ]] ||
  die "Proton Pass username '$proton_user' does not match adminUser '$admin' in hosts/nixner/facts.nix"
[[ $(key_body "$proton_pubkey") == "$(key_body "$(fact .sshPublicKey)")" ]] ||
  die "Proton Pass id_rsa.pub does not match sshPublicKey in hosts/nixner/facts.nix"

# --- Rescue preflight --------------------------------------------------------
require_rescue_key_in_agent
info "verifying $ip is Hetzner Rescue"
require_rescue

info "inspecting Rescue hardware"
mapfile -t disks < <(fact '.disks[]')
# shellcheck disable=SC2016 # expanded on the remote side
preflight=$(rescue_ssh bash -s -- "${disks[@]}" <<'REMOTE'
set -euo pipefail
[ -d /sys/firmware/efi ] && echo "boot=efi" || echo "boot=bios"
for d in "$@"; do
  echo "disk $d $(lsblk -dnro TYPE,SIZE,MODEL,SERIAL "$d" 2>/dev/null || echo missing)"
done
n=0
for i in /sys/class/net/*; do [ -e "$i/device" ] && n=$((n + 1)); done
echo "nics=$n"
gw=$(ip -4 route show default | awk '{ print $3; exit }')
dev=$(ip -4 route show default | awk '{ print $5; exit }')
echo "gw4=$gw dev=$dev"
echo "mac=$(cat "/sys/class/net/$dev/address")"
echo "nicdriver=$(basename "$(readlink -f "/sys/class/net/$dev/device/driver")")"
for a in $(ip -4 -o addr show dev "$dev" scope global | awk '{ print $4 }'); do echo "ipv4=${a%/*}"; done
REMOTE
)
printf '%s\n' "$preflight" | sed 's/^/    /' >&2

grep -qx 'boot=bios' <<<"$preflight" || die "Rescue booted in EFI mode; this config uses Legacy BIOS GRUB"
for d in "${disks[@]}"; do
  grep -q "^disk $d disk " <<<"$preflight" || die "$d is missing or not a whole disk"
done
grep -qx "ipv4=$ip" <<<"$preflight" || die "Rescue does not hold $ip"
grep -q "^gw4=$(fact .network.ipv4Gateway) " <<<"$preflight" ||
  die "Rescue default gateway differs from facts.nix network.ipv4Gateway"
nic_driver=$(sed -n 's/^nicdriver=//p' <<<"$preflight")
fact '.network.initrdNicDrivers[]' | grep -qx "$nic_driver" ||
  die "NIC driver '$nic_driver' is not in network.initrdNicDrivers in facts.nix; the initrd would have no network to unlock"
if ! grep -qx 'nics=1' <<<"$preflight" && [[ $(fact '.network.mac // ""') == "" ]]; then
  die "more than one NIC detected; set network.mac in facts.nix to the mac= value above"
fi

# --- files copied onto the new system ------------------------------------------
info "preparing host keys and password hash"
extra=$tmp/extra
mkdir -p "$extra/etc/ssh" "$extra/etc/secrets/initrd"
chmod 755 "$extra" "$extra/etc" "$extra/etc/ssh"
chmod 700 "$extra/etc/secrets" "$extra/etc/secrets/initrd"

printf '%s\n' "$proton_password" | openssl passwd -6 -stdin >"$extra/etc/secrets/$admin.passwd"
chmod 400 "$extra/etc/secrets/$admin.passwd"

ssh-keygen -q -t ed25519 -N "" -C "root@$host" -f "$extra/etc/ssh/ssh_host_ed25519_key"
ssh-keygen -q -t ed25519 -N "" -C "root@$host-initrd" -f "$extra/etc/secrets/initrd/ssh_host_ed25519_key"
rm "$extra/etc/secrets/initrd/ssh_host_ed25519_key.pub"
ssh-keygen -y -f "$extra/etc/secrets/initrd/ssh_host_ed25519_key" >"$tmp/initrd_host_key.pub"

printf '%s\n' "$proton_tailscale" >"$extra/etc/secrets/tailscale-authkey"
chmod 400 "$extra/etc/secrets/tailscale-authkey"

printf '%s\n' "${allowed_ips[@]}" >"$extra/etc/secrets/ssh-allowed-ips"
chmod 400 "$extra/etc/secrets/ssh-allowed-ips"

printf '%s' "$proton_luks" >"$tmp/luks.key"
chmod 600 "$tmp/luks.key"
unset proton_password proton_luks proton_tailscale

# --- install -----------------------------------------------------------------
cat >&2 <<EOF

    About to WIPE $(fact '.disks | join(" and ")') on server $(fact .serverNumber) ($ip)
    and install NixOS ($host) from $root

EOF
read -r -p "Type the hostname ($host) to continue: " answer
[[ $answer == "$host" ]] || die "aborted"

info "running nixos-anywhere (kexec -> disko -> install -> reboot)"
nixos-anywhere \
  --flake "$root#$host" \
  --target-host "root@$ip" \
  --build-on remote \
  --extra-files "$extra" \
  --disk-encryption-keys /tmp/luks.key "$tmp/luks.key"

# --- known_hosts -------------------------------------------------------------
info "pinning the new host keys in ~/.ssh/known_hosts"
mkdir -p "$HOME/.ssh"
touch "$HOME/.ssh/known_hosts"
ssh-keygen -R "$ip" >/dev/null 2>&1 || true
ssh-keygen -R "[$ip]:$port" >/dev/null 2>&1 || true
{
  printf '%s %s\n' "$ip" "$(key_body "$(cat "$extra/etc/ssh/ssh_host_ed25519_key.pub")")"
  printf '[%s]:%s %s\n' "$ip" "$port" "$(key_body "$(cat "$tmp/initrd_host_key.pub")")"
} >>"$HOME/.ssh/known_hosts"

mkdir -p "$root/hosts/nixner/host-keys"
key_body "$(cat "$extra/etc/ssh/ssh_host_ed25519_key.pub")" >"$root/hosts/nixner/host-keys/openssh.pub"
key_body "$(cat "$tmp/initrd_host_key.pub")" >"$root/hosts/nixner/host-keys/initrd.pub"

cat >&2 <<EOF

NixOS is installed and the server is rebooting into the initrd.

  OpenSSH host key: $(ssh-keygen -lf "$root/hosts/nixner/host-keys/openssh.pub")
  initrd  host key: $(ssh-keygen -lf "$root/hosts/nixner/host-keys/initrd.pub")

Next:
  1. nix run .#unlock          # enter the LUKS passphrase; Tailscale then joins by itself
  2. Tailscale admin console: nixner -> Disable key expiry
  3. git add hosts/nixner/host-keys && git commit && git push
     (the server pulls github:vandycknick/hetzner every hour)
EOF
