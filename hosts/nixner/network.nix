# Static Hetzner network, used both by the running system and by the initrd
# (so the remote-unlock SSH server is reachable before the disks are open).
#
# Hetzner routes the main IPv4 as a /32 with an on-link gateway, and IPv6 via
# the link-local gateway fe80::1.
{ lib, facts, ... }:
let
  net = facts.network;

  hetznerNetwork = {
    matchConfig =
      if net.mac != null then
        { MACAddress = net.mac; }
      else
        {
          Name = "en*";
          Type = "ether";
        };
    address = [
      "${net.ipv4}/32"
      net.ipv6
    ];
    routes = [
      {
        Gateway = net.ipv4Gateway;
        GatewayOnLink = true;
      }
      { Gateway = net.ipv6Gateway; }
    ];
    dns = net.dns;
    networkConfig.IPv6AcceptRA = false;
    linkConfig.RequiredForOnline = "routable";
  };
in
{
  networking = {
    useDHCP = false;
    useNetworkd = true;
  };

  systemd.network = {
    enable = true;
    networks."10-hetzner" = hetznerNetwork;
  };

  services.resolved.enable = true;

  boot.initrd.systemd.network = {
    enable = true;
    networks."10-hetzner" = hetznerNetwork;
  };

  # NIC drivers for the initrd (facts.network.initrdNicDrivers). Without the
  # right one the initrd has no network and the disks cannot be unlocked.
  boot.initrd.availableKernelModules = lib.mkAfter net.initrdNicDrivers;
  # This AX41's Intel I210, loaded unconditionally (as the old facter report did).
  boot.initrd.kernelModules = [ "igb" ];
}
