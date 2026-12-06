# nix run .#allowlist
#
# Pushes the public-SSH allowlist (Proton Pass Server item, field `home_ip`)
# to the running server and reloads it into the firewall. Use it when your home
# IP changes; Tailscale SSH works from anywhere, so connect that way:
#   NIXNER_TARGET=nickvd@nixner nix run .#allowlist

case ${1:-} in
-h | --help)
  echo "usage: nix run .#allowlist"
  echo "target: \$NIXNER_TARGET (default root@$(fact .network.ipv4)); over Tailscale: NIXNER_TARGET=nickvd@nixner"
  exit 0
  ;;
esac

target=$(ssh_target)
sudo=""
[[ ${target%%@*} == root ]] || sudo="sudo"

ips_raw=$(home_ips)
mapfile -t ips <<<"$ips_raw"
info "setting the public SSH allowlist on $target"
# shellcheck disable=SC2029 # expanded locally on purpose (validated addresses)
ssh -t "$target" "$sudo nixner-ssh-allowlist set ${ips[*]}"
