# nixner-ssh-allowlist [set ADDR...]
#
# Loads the public SSH allowlist from $ALLOWLIST_FILE into the nftables sets
# of table "inet $NFT_TABLE". With `set`, first replaces the file with ADDR...
# (IPv4/IPv6 addresses or CIDRs). Runs as root.
#
# The addresses are kept out of the public repo: they come from the Proton
# Pass Server item (field `home_ip`) through `nix run .#install` or
# `nix run .#allowlist`. Without the file, public SSH stays closed; Tailscale
# SSH is unaffected.

if [[ ${1:-} == set ]]; then
  shift
  (($#)) || {
    echo "usage: nixner-ssh-allowlist set ADDR..." >&2
    exit 2
  }
  for addr in "$@"; do
    [[ $addr =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]] || {
      echo "error: not an IP address or CIDR: $addr" >&2
      exit 2
    }
  done
  install -d -m 0700 "$(dirname "$ALLOWLIST_FILE")"
  tmp=$(mktemp "$ALLOWLIST_FILE.XXXXXX")
  printf '%s\n' "$@" >"$tmp"
  chmod 0400 "$tmp"
  mv "$tmp" "$ALLOWLIST_FILE"
fi

v4=()
v6=()
if [[ -r $ALLOWLIST_FILE ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%#*}     # strip comments
    line=${line//,/ }    # commas separate addresses too
    for addr in $line; do
      [[ $addr =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]] || {
        echo "error: $ALLOWLIST_FILE contains '$addr', which is not an IP address or CIDR" >&2
        exit 1
      }
      if [[ $addr == *:* ]]; then v6+=("$addr"); else v4+=("$addr"); fi
    done
  done <"$ALLOWLIST_FILE"
else
  echo "warning: $ALLOWLIST_FILE is missing; public SSH stays closed (Tailscale SSH still works)" >&2
fi

join() {
  local IFS=,
  echo "$*"
}

# One nft transaction: on any invalid entry nothing changes, including the flush.
{
  echo "flush set inet $NFT_TABLE allow4"
  echo "flush set inet $NFT_TABLE allow6"
  if ((${#v4[@]})); then echo "add element inet $NFT_TABLE allow4 { $(join "${v4[@]}") }"; fi
  if ((${#v6[@]})); then echo "add element inet $NFT_TABLE allow6 { $(join "${v6[@]}") }"; fi
} | nft -f -

echo "public SSH (port 22) allowed from: ${v4[*]} ${v6[*]}"
