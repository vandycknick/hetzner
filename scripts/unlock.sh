# nix run .#unlock
#
# Waits for the initrd SSH server, copies the LUKS passphrase from Proton Pass
# to the clipboard, and connects. Paste at the prompt; the clipboard is cleared
# when the session ends. Authenticates with the YubiKey.

case ${1:-} in
-h | --help)
  echo "usage: nix run .#unlock"
  echo "Copies the LUKS passphrase to the clipboard and connects to the initrd on port $(fact .initrdSshPort)."
  exit 0
  ;;
esac

ip=$(fact .network.ipv4)
port=$(fact .initrdSshPort)

info "waiting for the initrd SSH server on $ip:$port"
wait_port "$ip" "$port" open 600 || die "$ip:$port did not open within 10 minutes"

command -v pbcopy >/dev/null || die "pbcopy not found (macOS only); unlock by hand: ssh -p $port root@$ip"
proton_field "$(fact .proton.serverItemId)" luks | pbcopy
trap 'pbcopy </dev/null' EXIT

info "LUKS passphrase copied to the clipboard: paste it at the prompt"
ssh -tt -p "$port" -o StrictHostKeyChecking=yes "root@$ip" || true

info "waiting for the system to come up"
if wait_port "$ip" 22 open 300; then
  info "$ip is up"
else
  warn "port 22 is not reachable from here (it only accepts the Proton Pass home_ip); try Tailscale"
fi
