#!/usr/bin/env bash
#
# Local-only Hetzner Robot and Rescue System orchestrator.
#
set -Eeuo pipefail
umask 077

readonly ROBOT_API_BASE='https://robot-ws.your-server.de'
readonly REMOTE_DIR='/run/hetzner-installer'

env_file='.env'
existing_rescue=no
declare -a temp_files=()
remote_cleanup_needed='no'

usage() {
	cat <<'EOF'
Usage: provision.sh [--env FILE] [--existing-rescue]

Boot a Hetzner dedicated server into Rescue through Robot, pin its first-seen
SSH host key, and run install.sh. FILE defaults to .env. Use --existing-rescue
to skip Rescue activation and reset when the server is already in Rescue.
EOF
}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

warn() {
	printf 'WARNING: %s\n' "$*" >&2
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
	local rc=$?
	local file
	if [[ "$remote_cleanup_needed" == 'yes' ]]; then
		ssh "${ssh_options[@]}" "root@$server_ip" 'rm -rf -- /run/hetzner-installer' >/dev/null 2>&1 || true
	fi
	for file in "${temp_files[@]:-}"; do
		rm -f -- "$file"
	done
	exit "$rc"
}

# shellcheck disable=SC2329 # Invoked by the INT/TERM traps.
on_signal() {
	trap - INT TERM
	exit "$1"
}

trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

new_temp_file() {
	TEMP_FILE=$(mktemp "${TMPDIR:-/tmp}/hetzner-provision.XXXXXXXX")
	chmod 0600 "$TEMP_FILE"
	temp_files+=("$TEMP_FILE")
}

require_command() {
	command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

require_var() {
	local name=$1
	[[ -n ${!name:-} ]] || die "Missing required configuration: $name"
}

expand_home_path() {
	local name=$1 value=${!1:-}
	# shellcheck disable=SC2088 # This intentionally matches a literal quoted tilde.
	if [[ "$value" == '~/'* ]]; then
		printf -v "$name" '%s/%s' "$HOME" "${value:2}"
	fi
}

file_mode() {
	if stat -f '%Lp' "$1" >/dev/null 2>&1; then
		stat -f '%Lp' "$1"
	else
		stat -c '%a' "$1"
	fi
}

require_file() {
	local name=$1 file=${!1}
	[[ -f "$file" && -r "$file" ]] || die "$name must name a readable regular file: $file"
}

require_nonempty_file() {
	local name=$1 file=${!1}
	require_file "$name"
	[[ -s "$file" ]] || die "$name must not be empty: $file"
}

require_secret_file() {
	local name=$1 file=${!1} mode
	require_nonempty_file "$name"
	mode=$(file_mode "$file")
	(((8#$mode & 8#077) == 0)) || die "$name must not be readable by group or others: $file"
	[[ "$mode" == '600' ]] || warn "$name should normally be mode 0600: $file"
}

require_private_file() {
	local name=$1 file=${!1} mode
	require_nonempty_file "$name"
	mode=$(file_mode "$file")
	(((8#$mode & 8#077) == 0)) || die "$name must not be readable by group or others: $file"
	[[ "$mode" == '600' ]] || warn "$name should normally be mode 0600: $file"
}

validate_boolean() {
	local name=$1 value=${!1:-}
	[[ -z "$value" || "$value" == 'yes' || "$value" == 'no' ]] ||
		die "$name must be lower-case yes or no"
}

curl_escape() {
	local value=$1
	value=${value//\\/\\\\}
	value=${value//\"/\\\"}
	printf '%s' "$value"
}

robot_api() {
	curl --disable --fail --silent --show-error --config "$curl_config" \
		--connect-timeout 10 --max-time 30 \
		--header 'Accept: application/json' "$@"
}

write_remote_env() {
	local file=$1 name value
	local -a installer_vars=(
		DISK0 DISK1 TARGET_HOSTNAME ADMIN_USER TIMEZONE INITRAMFS_SSH_PORT
		WIPE_DISKS AUTO_REBOOT ROOT_SSH_FALLBACK NET_IF TARGET_IPV4 IPV4_GATEWAY
		TARGET_IPV6 IPV6_GATEWAY DNS_SERVERS MNT BOOT_MD
		MKINITCPIO_SYSTEMD_EXTRAS_AUR_COMMIT
	)

	{
		for name in "${installer_vars[@]}"; do
			declare -p "$name" >/dev/null 2>&1 || continue
			value=${!name}
			printf '%s=%q\n' "$name" "$value"
		done
		printf 'LOGIN_KEY_FILE=%q\n' "$REMOTE_DIR/login.pub"
		printf 'UNLOCK_KEY_FILE=%q\n' "$REMOTE_DIR/unlock.pub"
		printf 'LUKS_PASSPHRASE_FILE=%q\n' "$REMOTE_DIR/luks-passphrase"
		printf 'ADMIN_PASSWORD_FILE=%q\n' "$REMOTE_DIR/admin-password"
	} >"$file"
}

while (($#)); do
	case "$1" in
	--env)
		(($# >= 2)) || die '--env requires a file path'
		env_file=$2
		shift 2
		;;
	--existing-rescue)
		existing_rescue=yes
		shift
		;;
	--help | -h)
		usage
		exit 0
		;;
	*)
		usage >&2
		die "Unknown argument: $1"
		;;
	esac
done

[[ -f "$env_file" && -r "$env_file" ]] || die "Environment file is not readable: $env_file"
# The local env file is intentionally trusted and is never copied to the server.
# shellcheck disable=SC1090
source "$env_file"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
install_script="$script_dir/install.sh"
[[ -f "$install_script" && -r "$install_script" ]] || die "Installer is not readable: $install_script"

for command in curl jq ssh scp ssh-keygen grep stat mktemp tee; do
	require_command "$command"
done

for name in \
	ROBOT_USER ROBOT_SERVER_NUMBER ROBOT_KEY_FINGERPRINT RESCUE_SSH_PRIVATE_KEY \
	LOCAL_LOGIN_KEY_FILE LOCAL_UNLOCK_KEY_FILE LOCAL_LUKS_PASSPHRASE_FILE \
	LOCAL_ADMIN_PASSWORD_FILE; do
	require_var "$name"
done

for name in \
	RESCUE_SSH_PRIVATE_KEY LOCAL_LOGIN_KEY_FILE LOCAL_UNLOCK_KEY_FILE \
	LOCAL_LUKS_PASSPHRASE_FILE LOCAL_ADMIN_PASSWORD_FILE ROBOT_PASSWORD_FILE; do
	expand_home_path "$name"
done

require_private_file RESCUE_SSH_PRIVATE_KEY
require_nonempty_file LOCAL_LOGIN_KEY_FILE
require_nonempty_file LOCAL_UNLOCK_KEY_FILE
require_secret_file LOCAL_LUKS_PASSPHRASE_FILE
require_secret_file LOCAL_ADMIN_PASSWORD_FILE
validate_boolean WIPE_DISKS
validate_boolean AUTO_REBOOT
validate_boolean ROOT_SSH_FALLBACK

if [[ -n ${ROBOT_PASSWORD_FILE:-} ]]; then
	require_secret_file ROBOT_PASSWORD_FILE
	IFS= read -r robot_password <"$ROBOT_PASSWORD_FILE" || true
else
	[[ -t 0 ]] || die 'ROBOT_PASSWORD_FILE is required when stdin is not a terminal'
	read -r -s -p 'Robot Webservice password: ' robot_password
	printf '\n' >&2
	[[ -n "$robot_password" ]] || die 'Robot Webservice password cannot be empty'
fi

new_temp_file
curl_config=$TEMP_FILE
printf 'user = "%s:%s"\n' "$(curl_escape "$ROBOT_USER")" "$(curl_escape "$robot_password")" >"$curl_config"
unset robot_password

printf 'Checking Robot server metadata and Rescue support...\n'
server_json=$(robot_api "$ROBOT_API_BASE/server/$ROBOT_SERVER_NUMBER")
jq -e '.server.rescue == true and .server.reset == true' <<<"$server_json" >/dev/null ||
	die 'Robot reports that this server does not support both Rescue and reset'
server_ip=$(jq -er '.server.server_ip | strings | select(test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$"))' <<<"$server_json") ||
	die 'Robot returned no usable IPv4 address for this server'
jq -r '"Server: \(.server.server_number)  IP: \(.server.server_ip)  Product: \(.server.product)  DC: \(.server.dc)"' \
	<<<"$server_json"

if [[ "$existing_rescue" == yes ]]; then
	printf 'Using existing Rescue; skipping Rescue activation and reset.\n'
	reset_type=''
	reset_type_was_explicit=yes
	hardware_reset_available=no
	ssh_wait_timeout=60
else
	rescue_options=$(robot_api "$ROBOT_API_BASE/boot/$ROBOT_SERVER_NUMBER/rescue")
	jq -e '(.rescue.os // []) | if type == "array" then any(.[]; . == "linux") else . == "linux" end' \
		<<<"$rescue_options" >/dev/null || die 'Robot Rescue does not offer Linux for this server'
	unset rescue_options
	reset_options=$(robot_api "$ROBOT_API_BASE/reset/$ROBOT_SERVER_NUMBER")

	if [[ -n ${ROBOT_RESET_TYPE:-} ]]; then
		reset_type=$ROBOT_RESET_TYPE
		reset_type_was_explicit=yes
		[[ "$reset_type" =~ ^[a-z0-9_-]+$ ]] || die 'ROBOT_RESET_TYPE contains invalid characters'
	else
		reset_type_was_explicit=no
		for reset_type in sw hw; do
			jq -e --arg type "$reset_type" '
      if (.reset.type? | type) == "array" then .reset.type | index($type) != null
      elif (.reset | type) == "array" then any(.reset[]; .type == $type and .possible != false)
      else false
      end
    ' \
				<<<"$reset_options" >/dev/null && break
		done
	fi
	jq -e --arg type "$reset_type" '
  if (.reset.type? | type) == "array" then .reset.type | index($type) != null
  elif (.reset | type) == "array" then any(.reset[]; .type == $type and .possible != false)
  else false
  end
' \
		<<<"$reset_options" >/dev/null || die "Requested reset type is not available: $reset_type"
	if jq -e '
  if (.reset.type? | type) == "array" then .reset.type | index("hw") != null
  elif (.reset | type) == "array" then any(.reset[]; .type == "hw" and .possible != false)
  else false
  end
' <<<"$reset_options" >/dev/null; then
		hardware_reset_available=yes
	else
		hardware_reset_available=no
	fi

	printf 'Activating Linux Rescue and requesting a %s reset...\n' "$reset_type"
	rescue_json=$(robot_api --request POST \
		--data-urlencode 'os=linux' \
		--data-urlencode "authorized_key[]=$ROBOT_KEY_FINGERPRINT" \
		"$ROBOT_API_BASE/boot/$ROBOT_SERVER_NUMBER/rescue")
	jq -e --arg ip "$server_ip" '.rescue.active == true and .rescue.server_ip == $ip' <<<"$rescue_json" >/dev/null ||
		die 'Robot did not activate Rescue for the expected server IP'
	jq -e --arg fingerprint "$ROBOT_KEY_FINGERPRINT" '
  any(.rescue.authorized_key[]?;
    (.key.fingerprint? // .fingerprint? // (if type == "string" then . else empty end)) == $fingerprint)
' <<<"$rescue_json" >/dev/null || die 'Robot did not authorize the requested Rescue SSH key'
	unset rescue_json
	robot_api --request POST --data-urlencode "type=$reset_type" \
		"$ROBOT_API_BASE/reset/$ROBOT_SERVER_NUMBER" >/dev/null
	ssh_wait_timeout=300
fi

new_temp_file
known_hosts=$TEMP_FILE

ssh_common_options=(
	-i "$RESCUE_SSH_PRIVATE_KEY"
	-o BatchMode=yes
	-o IdentitiesOnly=yes
	-o PasswordAuthentication=no
	-o PreferredAuthentications=publickey
	-o UserKnownHostsFile="$known_hosts"
	-o GlobalKnownHostsFile=/dev/null
	-o ConnectTimeout=10
)
bootstrap_ssh_options=("${ssh_common_options[@]}" -o StrictHostKeyChecking=accept-new)
ssh_options=("${ssh_common_options[@]}" -o StrictHostKeyChecking=yes)

printf 'Waiting for Rescue SSH at %s...\n' "$server_ip"
started=$SECONDS
delay=2
while true; do
	if ssh "${bootstrap_ssh_options[@]}" "root@$server_ip" \
		'test -x /usr/bin/apt-get && test -x /root/.oldroot/nfs/install/installimage' \
		>/dev/null 2>&1; then
		printf 'Pinned first-seen Rescue SSH host key:\n'
		ssh-keygen -lf "$known_hosts"
		break
	fi
	# A reset may expose the old OS briefly. Forget failed first-seen keys until
	# an authenticated host also proves it is the Hetzner Rescue environment.
	: >"$known_hosts"

	if ((SECONDS - started >= ssh_wait_timeout)); then
		if [[ "$reset_type_was_explicit" == no && "$reset_type" == sw && "$hardware_reset_available" == yes ]]; then
			printf 'Software reset did not reach Rescue SSH; requesting a hardware reset...\n'
			robot_api --request POST --data-urlencode 'type=hw' \
				"$ROBOT_API_BASE/reset/$ROBOT_SERVER_NUMBER" >/dev/null
			reset_type=hw
			started=$SECONDS
			delay=2
			continue
		fi
		if [[ "$existing_rescue" == yes ]]; then
			die 'Server is not reachable as an authenticated Hetzner Rescue system'
		fi
		die 'Timed out waiting for authenticated Hetzner Rescue SSH'
	fi
	sleep "$delay"
	if ((delay < 15)); then
		((delay += 2))
	fi
done
rm -f -- "$curl_config"

new_temp_file
remote_env=$TEMP_FILE
write_remote_env "$remote_env"

printf 'Copying installer inputs to verified Rescue SSH...\n'
ssh "${ssh_options[@]}" "root@$server_ip" 'install -d -m 0700 /run/hetzner-installer'
remote_cleanup_needed='yes'
scp "${ssh_options[@]}" "$install_script" "root@$server_ip:$REMOTE_DIR/install.sh"
scp "${ssh_options[@]}" "$LOCAL_LOGIN_KEY_FILE" "root@$server_ip:$REMOTE_DIR/login.pub"
scp "${ssh_options[@]}" "$LOCAL_UNLOCK_KEY_FILE" "root@$server_ip:$REMOTE_DIR/unlock.pub"
scp "${ssh_options[@]}" "$LOCAL_LUKS_PASSPHRASE_FILE" "root@$server_ip:$REMOTE_DIR/luks-passphrase"
scp "${ssh_options[@]}" "$LOCAL_ADMIN_PASSWORD_FILE" "root@$server_ip:$REMOTE_DIR/admin-password"
scp "${ssh_options[@]}" "$remote_env" "root@$server_ip:$REMOTE_DIR/env"
ssh "${ssh_options[@]}" "root@$server_ip" \
	'chmod 0700 /run/hetzner-installer/install.sh && chmod 0644 /run/hetzner-installer/login.pub /run/hetzner-installer/unlock.pub && \
 chmod 0600 /run/hetzner-installer/env /run/hetzner-installer/luks-passphrase /run/hetzner-installer/admin-password'

printf 'Starting destructive installer in Rescue...\n'
# shellcheck disable=SC2016 # This literal is evaluated by the remote shell.
remote_command='cleanup() { rc=$?; trap - EXIT; rm -rf -- /run/hetzner-installer; exit "$rc"; }; trap cleanup EXIT; set -a; source /run/hetzner-installer/env; set +a; /run/hetzner-installer/install.sh'
new_temp_file
installer_log=$TEMP_FILE
set +e
ssh -tt "${ssh_options[@]}" "root@$server_ip" "$remote_command" | tee "$installer_log"
installer_rc=${PIPESTATUS[0]}
set -e

if grep -q 'HETZNER_INSTALL_COMPLETE' "$installer_log"; then
	remote_cleanup_needed='no'
	installer_rc=0
fi
exit "$installer_rc"
