# Shared helpers, prepended to every script by flake.nix.
# NIXNER_FACTS points at hosts/nixner/facts.nix rendered as JSON.

info() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

fact() { jq -er "$1" "$NIXNER_FACTS"; }

repo_root() {
  local root
  root=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this from inside the hetzner repository"
  [[ -f $root/flake.nix && -d $root/hosts/nixner ]] || die "$root does not look like the hetzner repository"
  printf '%s\n' "$root"
}

# proton_field ITEM_ID FIELD
proton_field() {
  local value
  value=$(pass-cli item view \
    --share-id "$(fact .proton.shareId)" \
    --item-id "$1" \
    --field "$2") || die "could not read field '$2' from Proton Pass (run: pass-cli login)"
  [[ -n $value ]] || die "Proton Pass field '$2' is empty"
  printf '%s' "$value"
}

# Addresses allowed to reach public SSH, from the Server item's `home_ip`
# field (IPv4/IPv6 addresses or CIDRs, separated by commas or whitespace).
# Printed one per line.
home_ips() {
  local raw addr found=0
  raw=$(proton_field "$(fact .proton.serverItemId)" home_ip)
  for addr in $(tr ',' ' ' <<<"$raw"); do
    [[ $addr =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]] ||
      die "Proton Pass field 'home_ip' contains '$addr', which is not an IP address or CIDR"
    printf '%s\n' "$addr"
    found=1
  done
  ((found)) || die "Proton Pass field 'home_ip' is empty"
}

# SSH target for deploy/allowlist: $NIXNER_TARGET, default root@<public IP>
# (only reachable from an allowed IP). Over Tailscale: NIXNER_TARGET=nickvd@nixner.
ssh_target() { printf '%s\n' "${NIXNER_TARGET:-root@$(fact .network.ipv4)}"; }

# First two fields of an OpenSSH public key (type and base64), without the comment.
key_body() { awk '{ print $1 " " $2 }' <<<"$1"; }

require_confirm() {
  local expected
  expected=$(fact .serverNumber)
  [[ ${1:-} == "$expected" ]] ||
    die "this is destructive; pass --confirm $expected after checking it is the right server"
}

# Check that the SSH agent holds the private key registered in Robot for Rescue.
require_rescue_key_in_agent() {
  local fp
  fp=$(fact .robot.rescueKeyFingerprint)
  ssh-add -l -E md5 2>/dev/null | grep -qi "MD5:$fp" ||
    die "the SSH agent does not hold the Rescue key (MD5 $fp) registered in Hetzner Robot; load it with ssh-add"
}

# tcp_open HOST PORT
tcp_open() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# wait_port HOST PORT open|closed TIMEOUT_SECONDS
wait_port() {
  local host=$1 port=$2 want=$3 deadline=$((SECONDS + $4))
  while ((SECONDS < deadline)); do
    if tcp_open "$host" "$port"; then
      [[ $want == open ]] && return 0
    else
      [[ $want == closed ]] && return 0
    fi
    sleep 2
  done
  return 1
}

# robot METHOD PATH [curl args...]   (credentials go through stdin, never argv)
robot() {
  local method=$1 path=$2
  shift 2
  if [[ -z ${ROBOT_USER:-} ]]; then
    ROBOT_USER=$(proton_field "$(fact .proton.robotItemId)" username)
    ROBOT_PASSWORD=$(proton_field "$(fact .proton.robotItemId)" password)
  fi
  printf 'user = "%s:%s"\n' "$ROBOT_USER" "$ROBOT_PASSWORD" |
    curl --silent --show-error --fail-with-body --config - \
      --request "$method" "https://robot-ws.your-server.de/$path" "$@"
}

# Runs a command on Hetzner Rescue. Rescue host keys change on every
# activation, so they are trusted on first use into a throwaway known_hosts.
rescue_ssh() {
  ssh -o BatchMode=yes \
    -o ConnectTimeout=10 \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$RESCUE_KNOWN_HOSTS" \
    -o GlobalKnownHostsFile=/dev/null \
    "root@$(fact .network.ipv4)" "$@"
}

require_rescue() {
  rescue_ssh 'test -x /usr/bin/apt-get &&
    test -x /root/.oldroot/nfs/install/installimage &&
    findmnt --noheadings --types nfs,nfs4 --mountpoint /root/.oldroot/nfs >/dev/null' ||
    die "$(fact .network.ipv4) is not a Hetzner Rescue system (run: nix run .#rescue -- --confirm $(fact .serverNumber))"
}
