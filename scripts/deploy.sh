# nix run .#deploy [-- switch|boot|test|dry-activate]
#
# Deploys the LOCAL checkout immediately (tracked files, committed or not),
# without waiting for the hourly GitHub pull. The flake source is copied to the
# server and built there, so nothing is built on this machine.
#
# Target: $NIXNER_TARGET, default root@<public IP> (works from an
# allowed IP). Over Tailscale: NIXNER_TARGET=nickvd@nixner (asks for the
# sudo password).

action=${1:-switch}
case $action in
switch | boot | test | dry-activate) ;;
-h | --help)
  echo "usage: nix run .#deploy [-- switch|boot|test|dry-activate]"
  echo "target: \$NIXNER_TARGET (default root@$(fact .network.ipv4))"
  exit 0
  ;;
*) die "unknown action: $action" ;;
esac

root=$(repo_root)
host=$(fact .hostname)
target=$(ssh_target)
sudo=""
[[ ${target%%@*} == root ]] || sudo="sudo"

if [[ -n $(git -C "$root" status --porcelain) ]]; then
  warn "deploying uncommitted changes; the hourly GitHub pull will revert them unless you push"
fi

info "copying flake source to $target"
src=$(nix flake archive --json --to "ssh-ng://$target" "$root" | jq -er .path)

info "nixos-rebuild $action on $target"
# shellcheck disable=SC2029 # expanded locally on purpose
ssh -t "$target" "$sudo nixos-rebuild $action --flake '$src#$host'"
