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
{ ... }:
{
  services.tailscale = {
    enable = true;
    openFirewall = true; # UDP 41641 for direct connections
    authKeyFile = "/etc/secrets/tailscale-authkey";
    extraUpFlags = [ "--ssh" ];
    extraSetFlags = [ "--ssh" ];
  };

  # Everything on the tailnet may reach every port; tailnet ACLs decide access.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
}
