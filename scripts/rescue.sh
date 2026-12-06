# nix run .#rescue -- --confirm SERVER_NUMBER
#
# Activates the Hetzner Linux Rescue system with the Robot SSH key, hardware
# resets the server, waits for Rescue, and verifies it really is Rescue.
# This reboots the server (without wiping anything).

confirm=""
while (($#)); do
  case $1 in
  --confirm)
    confirm=${2:-}
    shift 2
    ;;
  -h | --help)
    echo "usage: nix run .#rescue -- --confirm $(fact .serverNumber)"
    echo "Arms Hetzner Rescue, hardware-resets the server and waits until Rescue is reachable."
    exit 0
    ;;
  *) die "unknown argument: $1" ;;
  esac
done

require_confirm "$confirm"
require_rescue_key_in_agent

server=$(fact .serverNumber)
ip=$(fact .network.ipv4)
fp=$(fact .robot.rescueKeyFingerprint)

RESCUE_KNOWN_HOSTS=$(mktemp)
trap 'rm -f "$RESCUE_KNOWN_HOSTS"' EXIT

info "checking Robot server $server"
robot_ip=$(robot GET "server/$server" | jq -er .server.server_ip)
[[ $robot_ip == "$ip" ]] || die "Robot reports $robot_ip for server $server, facts.nix says $ip"

if robot GET "boot/$server/rescue" | jq -e '.rescue.active == true' >/dev/null; then
  info "Rescue is already armed for the next boot"
else
  info "arming Linux Rescue with key $fp"
  robot POST "boot/$server/rescue" \
    --data-urlencode "os=linux" \
    --data-urlencode "authorized_key[]=$fp" >/dev/null
fi

info "hardware reset of server $server"
robot POST "reset/$server" --data-urlencode "type=hw" >/dev/null

info "waiting for the running system to go down"
wait_port "$ip" 22 closed 180 || warn "port 22 never closed; continuing anyway"

info "waiting for Rescue SSH (this usually takes 1-3 minutes)"
wait_port "$ip" 22 open 600 || die "Rescue SSH did not come up within 10 minutes"
sleep 5

require_rescue
info "server $server ($ip) is in Hetzner Rescue"
echo "next: nix run .#install -- --confirm $server"
