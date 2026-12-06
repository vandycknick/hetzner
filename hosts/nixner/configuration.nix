{
  lib,
  pkgs,
  modulesPath,
  facts,
  ...
}:
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    ./disko.nix
    ./network.nix
    ./initrd-unlock.nix
    ./ssh.nix
    ./tailscale.nix
    ./rex.nix
    ./opencode.nix
  ];

  nixpkgs.hostPlatform = "x86_64-linux";

  # Hetzner AX41 (AMD Ryzen) booted in Legacy BIOS mode. disko adds both disks
  # to boot.loader.grub.devices because each has a BIOS boot (EF02) partition.
  boot.loader.grub = {
    enable = true;
    efiSupport = false;
    configurationLimit = 20;
  };
  boot.kernelPackages = pkgs.linuxPackages_latest; # 7.x mainline
  boot.supportedFilesystems = [ "btrfs" ];
  boot.initrd.availableKernelModules = [
    "nvme"
    "ahci"
    "xhci_pci"
    "usbhid"
    "sd_mod"
  ];
  boot.kernelModules = [ "kvm-amd" ];
  boot.kernelParams = [ "consoleblank=0" ];

  hardware.cpu.amd.updateMicrocode = lib.mkDefault true;
  hardware.enableRedistributableFirmware = true;

  networking.hostName = facts.hostname;
  time.timeZone = facts.timezone;
  i18n.defaultLocale = "en_US.UTF-8";

  nix = {
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      trusted-users = [
        "root"
        facts.adminUser
      ];
      auto-optimise-store = true;
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };
  };

  # Pull this flake from GitHub every hour. Only what flake.lock pins is
  # installed; bump it with `nix flake update`. Never reboots on its own: a
  # reboot waits at the LUKS prompt in the initrd.
  system.autoUpgrade = {
    enable = true;
    flake = facts.flake;
    dates = "hourly";
    randomizedDelaySec = "10min";
    allowReboot = false;
  };

  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
    fileSystems = [ "/" ];
  };
  services.fstrim.enable = true;

  environment.systemPackages = with pkgs; [
    btrfs-progs
    curl
    git
    htop
    jq
    vim
  ];

  system.stateVersion = facts.stateVersion;
}
