# Two NVMe disks -> two LUKS2 containers -> one Btrfs filesystem.
#
#   data     raid0  (striped: full combined capacity, no redundancy)
#   metadata raid1  (lets btrfs repair metadata checksum errors; costs a few GB)
#
# Losing either disk loses the filesystem. That is intentional: this is a
# development box.
#
# disko processes disks in alphabetical order. crypt0 (nvme0) must be open
# before mkfs.btrfs runs on nvme1, which references /dev/mapper/crypt0.
#
# /tmp/luks.key only exists during installation (nixos-anywhere
# --disk-encryption-keys). At boot the passphrase is typed over SSH in the
# initrd; systemd-cryptsetup caches it and reuses it for the second disk.
{ facts, ... }:
let
  btrfsMountOptions = [
    "compress=zstd:3"
    "noatime"
  ];

  # Both disks get a BIOS boot partition so GRUB can be installed on either
  # MBR; whichever one the firmware boots finds /boot by filesystem UUID.
  biosBoot = {
    size = "1M";
    type = "EF02";
  };

  luks =
    name: extra:
    {
      type = "luks";
      inherit name;
      passwordFile = "/tmp/luks.key";
      extraFormatArgs = [
        "--type"
        "luks2"
      ];
      settings.allowDiscards = true;
    }
    // extra;
in
{
  disko.devices.disk = {
    nvme0 = {
      type = "disk";
      device = builtins.elemAt facts.disks 0;
      content = {
        type = "gpt";
        partitions = {
          bios = biosBoot;
          boot = {
            size = "1G";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/boot";
              extraArgs = [
                "-L"
                "boot"
              ];
            };
          };
          crypt = {
            size = "100%";
            content = luks "crypt0" { };
          };
        };
      };
    };

    nvme1 = {
      type = "disk";
      device = builtins.elemAt facts.disks 1;
      content = {
        type = "gpt";
        partitions = {
          bios = biosBoot;
          crypt = {
            size = "100%";
            content = luks "crypt1" {
              content = {
                type = "btrfs";
                extraArgs = [
                  "-f"
                  "--label"
                  "nixos"
                  "--data"
                  "raid0"
                  "--metadata"
                  "raid1"
                  "/dev/mapper/crypt0"
                ];
                subvolumes = {
                  "@" = {
                    mountpoint = "/";
                    mountOptions = btrfsMountOptions;
                  };
                  "@nix" = {
                    mountpoint = "/nix";
                    mountOptions = btrfsMountOptions;
                  };
                  "@home" = {
                    mountpoint = "/home";
                    mountOptions = btrfsMountOptions;
                  };
                  "@var_log" = {
                    mountpoint = "/var/log";
                    mountOptions = btrfsMountOptions;
                  };
                  "@snapshots" = {
                    mountpoint = "/.snapshots";
                    mountOptions = btrfsMountOptions;
                  };
                };
              };
            };
          };
        };
      };
    };
  };
}
