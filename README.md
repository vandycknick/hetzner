# Hetzner Arch Rescue Installer

`install.sh` installs Arch Linux on a Hetzner dedicated server from the Linux
Rescue System. It creates BIOS boot partitions, RAID1 `/boot`, two LUKS2
devices, and a Btrfs RAID1 root. It is intentionally destructive.

## Local provisioning

Create a dedicated Robot Webservice user in Robot under **Settings > Web
service and app settings**. Register the Rescue SSH public key under Robot
SSH keys and put its Robot fingerprint in the environment file. The
orchestrator does not create or register Robot keys.

Start with `.env.example`, create a private `.env`, and set the required local
configuration:

- `ROBOT_USER`, `ROBOT_SERVER_NUMBER`, and `ROBOT_KEY_FINGERPRINT`
- `RESCUE_SSH_PRIVATE_KEY`, the local private half of the registered Rescue key
- `LOCAL_LOGIN_KEY_FILE` and `LOCAL_UNLOCK_KEY_FILE`, public key files
- `LOCAL_LUKS_PASSPHRASE_FILE` and `LOCAL_ADMIN_PASSWORD_FILE`, nonempty files
  protected from group and other reads; their first lines are used
- `ROBOT_PASSWORD_FILE`, also nonempty and private, or enter the password at the
  secure terminal prompt

The repository ignores both `.env` and `.secrets/`; keeping the referenced
password and passphrase files under `.secrets/` prevents accidental staging.

Run `./provision.sh` or `./provision.sh --env path/to/env`. The env file is
sourced only on the local machine. `provision.sh` sends Robot API credentials
through a mode-0600 temporary curl config, never sends Robot credentials, the
Rescue private key, or the original env file to the server, and removes its
local temporary files.

If the server is already booted into Hetzner Rescue, skip activation and reset:

```bash
nix develop -c ./provision.sh --env .env --existing-rescue
```

The flag still verifies the Rescue-only `installimage` path before uploading
secrets or starting the installer.

From outside the development shell, run it with
`nix develop -c ./provision.sh --env .env`.

The script queries Robot server and boot metadata, activates Linux Rescue with
the already-registered key fingerprint, then resets the server. It prefers a
software reset and, if Rescue SSH does not appear within five minutes, tries an
advertised hardware reset unless `ROBOT_RESET_TYPE` is set. It builds a
temporary `known_hosts` file and accepts a first-seen key only when the
authenticated host exposes `apt-get` and Hetzner's Rescue-only absolute
`installimage` path. This is trust on first use: it protects later connections
in the same run from host-key changes, but the first connection is not
independently protected against an active man-in-the-middle attack. Every file
transfer and installer command uses strict verification against the pinned key.

After pinned Rescue SSH is available, only the installer allowlist and copied
public/secret files are placed in `/run/hetzner-installer` on Rescue. The
directory is removed after the installer exits, including on an installer
failure. Installer booleans must be lower-case `yes` or `no`.

Input validation is intentionally shallow. The launcher checks that required
values and files are present and that secret files have private permissions;
the caller is responsible for supplying valid SSH keys, account names, network
values, passwords, and passphrases. The installer retains only destructive
safety checks, Rescue/hardware checks, and validation of the generated system.

`WIPE_DISKS='yes'` is required for the installer to proceed. It permanently
erases both configured disks. Review disk and network settings before invoking
the provisioner. Set `AUTO_REBOOT='no'` if you want to inspect the completed
system in Rescue before rebooting. With `AUTO_REBOOT='yes'`, the launcher
treats the SSH disconnect after the installer's clean storage teardown as the
expected reboot transition.

## Nix development shell

Use `nix develop` for local Bash tooling only. It provides Bash, curl, jq,
OpenSSH, ShellCheck, shfmt, coreutils, and CA certificates; it does not package
server-side installation software.

Run all syntax and formatting checks before the files are committed with
`nix flake check "path:$PWD"`; once tracked by Git, plain `nix flake check`
works too. Format Nix files with `nix fmt`.

## Initramfs SSH dependency

The systemd initramfs still needs networking and SSH hooks for remote LUKS
unlock. The current ArchWiki recommendation for those hooks is the
`mkinitcpio-systemd-extras` AUR package, which this installer builds. The
official `systemd-tool` approach is more bespoke, and the old official BusyBox
hooks are not recommended for this systemd initramfs design.

The Hetzner Rescue image supplies the Arch bootstrap and detached signature on
its NFS mount but may omit the adjacent `release-key.pgp`. The installer uses
Debian's `archlinux-keyring` package and `gpgv` to verify that signature against
the packaged Arch Linux keyring before touching either disk. Its armored
keyring is converted to a private temporary GPG keyring and removed immediately
after verification.

## Direct Rescue use

For a manual Rescue session, copy `install.sh`, the normal login public key,
the distinct initramfs unlock public key, and one-line secret files to the
Rescue System. Export the installer variables and run it as root:

```bash
export LOGIN_KEY_FILE=/root/login.pub
export UNLOCK_KEY_FILE=/root/unlock.pub
export LUKS_PASSPHRASE_FILE=/root/luks-passphrase
export ADMIN_PASSWORD_FILE=/root/admin-password
WIPE_DISKS=yes AUTO_REBOOT=no ROOT_SSH_FALLBACK=yes ./install.sh
```
