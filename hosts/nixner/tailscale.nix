# Tailscale, logged in as your own user (not a tagged device), with Tailscale
# SSH as the primary way in.
#
# First login is automatic: `nix run .#install` copies a one-time, untagged
# auth key (Proton Pass Server item, field `tailscale`) to authKeyFile. On first
# boot tailscaled-autoconnect runs `tailscale up --auth-key=… --ssh`. A device
# that joins with an untagged key you created is owned by you. The key is spent
# after that; autoconnect does nothing once the node is logged in.
#
# `--ssh` is also re-applied with `tailscale set` every time tailscaled starts,
# so Tailscale SSH stays on. Never log in by hand with a bare `tailscale up` or
# `tailscale login`: those reset unspecified settings, turning SSH off. Use
# `tailscale up --ssh`.
{ config, pkgs, ... }:
{
  services.tailscale = {
    enable = true;
    openFirewall = true; # UDP 41641 for direct connections
    authKeyFile = "/etc/secrets/tailscale-authkey";
    extraUpFlags = [ "--ssh" ];
    extraSetFlags = [ "--ssh" ];
  };

  # The auth key is single-use and spent once the node is logged in, so delete
  # it then. A missing file is harmless: autoconnect only reads it while the
  # node needs a login (and would then need a fresh key anyway).
  systemd.services.tailscale-authkey-cleanup = {
    description = "Remove the spent Tailscale auth key";
    wantedBy = [ "multi-user.target" ];
    after = [
      "tailscaled.service"
      "tailscaled-autoconnect.service"
    ];
    unitConfig.ConditionPathExists = config.services.tailscale.authKeyFile;
    serviceConfig.Type = "oneshot";
    path = [
      config.services.tailscale.package
      pkgs.jq
    ];
    script = ''
      state=$(tailscale status --json --peers=false | jq -r .BackendState)
      if [ "$state" = Running ]; then
        rm -f ${config.services.tailscale.authKeyFile}
        echo "removed the spent auth key"
      else
        echo "tailscale is $state; keeping the auth key"
      fi
    '';
  };

  # Everything on the tailnet may reach every port; tailnet ACLs decide access.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
}
