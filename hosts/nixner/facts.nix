# Non-secret facts about the server. Everything here is public: the repo is
# public and the server pulls its configuration from GitHub every hour.
# Secrets (passwords, LUKS passphrase, private keys) never belong in this file.
{
  hostname = "nixner";
  stateVersion = "26.11";
  timezone = "Europe/Brussels";

  # Flake the server pulls from (system.autoUpgrade).
  flake = "github:vandycknick/hetzner#nixner";

  # Hetzner Robot
  serverNumber = 3051824;
  robot.rescueKeyFingerprint = "c6:66:3c:83:4f:0f:b3:ad:1e:1a:9d:48:8e:25:81:0e";

  # Administrator. Must match the Proton Pass "Server" item (checked by install).
  adminUser = "nickvd";
  # YubiKey (OpenPGP applet) public key, from the Proton Pass `id_rsa.pub` field.
  # Authorized for nickvd, root, and initrd unlock on initrdSshPort.
  sshPublicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCdXVD5yyU9EpZiiQn7JKCLKEiAzeXPZxI9H9ZyGU8Jx47dIUyvS978JSbQVlMmBFhW22Vmo6j/u7uBY0qOjf45dmD52S3DwLWqcewYLBhZy2g2mVag+L9cg2V4fpZvs9VlaHzOAmnJa2jIAIA/XRVw21EwNbS480QNd7gQU5rr8sqZ0qmbvxrdS97dmrT+Z/uCnJxpSjCkJVz9APJXI+yra7mvZXg7ynvAyVJZ0n44KEan7k0nq6sqjlqqPyyRUZlo++9WMNx0tRZLiUgLojZBKj9R8+UuFrfPjHkzMvrWerhOWPM2lRQElTzCkDgVfEagfAHws+zpLpBftEGMKurHm97ZIBXtri1XoVmak9oWeuO+arSVt8Y46lSGa7/tI+S+9do+h2WPt1puUdU6HhlVO+BZTV0CysXh+1AJp/LOnbOOLWB40Vt0qyd6EvKdfpnGQmXB0tTKjtbvM8my0Gc/1Sw9BDISmdOMQuEiK65EhZHj2jM7xortH4a/Mbvku/ar26qnQiKoZkvnso2N+eAccvLRKL92e/f162eX+M+A3QBYPssjbvukyRZsClOhB+yKqUYDJJPE5D2FE1DK/dg1ggG8bVZg9V48eDkIpIHb2gdTmt4b5rLHqmXau6egKKGY3PTmM8P//ovlHgTdg8Fke66lYsAzHNgKh0KoCT9ejw== openpgp:0x26C9C29B";

  # Public OpenSSH (port 22) only accepts the addresses in the Proton Pass
  # Server item, field `home_ip` (kept out of this repo; see ssh.nix).

  initrdSshPort = 2222;

  # Values confirmed through the Robot API (/ip and /subnet).
  network = {
    # Set this if the server ever has more than one wired NIC; otherwise every
    # interface named en* is configured with the address below.
    mac = null;
    ipv4 = "95.217.202.68";
    ipv4Gateway = "95.217.202.65";
    ipv6 = "2a01:4f9:4a:454c::2/64";
    ipv6Gateway = "fe80::1";
    # NIC drivers loaded in the initrd. This AX41 uses igb (Intel I210); the
    # rest cover other Hetzner boards. `nix run .#install` refuses to wipe the
    # disks if the NIC driver Rescue reports is not in this list.
    initrdNicDrivers = [
      "igb"
      "igc"
      "e1000e"
      "r8169"
      "ixgbe"
      "i40e"
    ];
    dns = [
      "185.12.64.1"
      "185.12.64.2"
      "2a01:4ff:ff00::add:1"
      "2a01:4ff:ff00::add:2"
    ];
  };

  # Both disks are wiped and combined into one encrypted Btrfs filesystem.
  disks = [
    "/dev/nvme0n1"
    "/dev/nvme1n1"
  ];

  # Proton Pass identifiers (not secrets).
  proton = {
    vaultName = "Development";
    shareId = "IsofpnOZ-heL9KMmxICqx5NSAMCXG6NAeSkLZ39czugOg0v8UR0QBHKYBcI4djrqbV1EFl9FWllPJbz44nAQ7Q==";
    # Fields: username, password
    robotItemId = "YVcWLsoUkdW_ZP2wh1xeHZMaV5-mh2lBsZJxJmHb9zIsebXKt6OL7wdMq49RrmhjVgN6Is_ZRnShb6oo48CGLg=";
    # Fields: username, password, luks, id_rsa.pub, tailscale, home_ip
    serverItemId = "eMN9NumN4cuHUEOu88nh6FuV2oXbP2Ur642kbsLhjjBZRK7nMOHeb6x4vNaDks7hP_Sv6GJhCH0oJ7DlbsK8bg==";
  };
}
