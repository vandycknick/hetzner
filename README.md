# Hetzner Arch Rescue Playbook

Destructive Ansible provisioning for an x86_64 Hetzner dedicated server. It
boots the Linux Rescue System and installs Arch Linux with:

- Legacy BIOS GRUB on both disks
- RAID1 `/boot`
- two LUKS2 root containers with Btrfs RAID1
- OpenSSH administration and TinySSH remote unlock
- systemd-networkd configured from the active Rescue network

The completed system remains mounted at `/mnt` for inspection. A separate
playbook verifies the active Rescue environment before rebooting it.

> **Warning:** provisioning wipes both configured disks. Verify the Robot
> server number, disk paths, and disk serials before running it.

## Quick Start

### 1. Open the development shell

Install Nix with flakes enabled, then log in using the pinned tool environment:

```bash
nix develop -c pass-cli login
```

### 2. Create Proton Pass items

Create these three items in one Proton Pass vault:

| Item | Required fields |
| --- | --- |
| Robot login | `username`, `password` |
| Server login | `username`, `password`; custom fields `id_rsa.pub`, `luks` |
| Initramfs key | custom field `Public key` containing an Ed25519 public key |

The Server login becomes the target administrator. Its public key and the
Initramfs public key must be different.

Find the stable Share and Item IDs:

```bash
pass-cli vault list --output json
pass-cli item list --share-id SHARE_ID --output json
```

Set all four identifiers in `vars/proton.yml`:

```yaml
proton_pass:
  vault_name: Development
  share_id: "..."
  robot_item_id: "..."
  server_item_id: "..."
  initramfs_item_id: "..."
```

Only the vault name, IDs, and lookup expressions are committed. Resolved
secrets stay in controller memory.

### 3. Configure the server

Edit `inventory/group_vars/all.yml` and review at least:

- `robot_server_number`
- `robot_rescue_key_fingerprint`
- `target_hostname`
- `timezone`
- both `target_disks` entries
- `initramfs_ssh_port`

Disk serials are optional but strongly recommended. The Rescue key fingerprint
must identify a key already registered in Hetzner Robot. Load its private key
into the current SSH agent:

```bash
ssh-add -l
```

### 4. Run the safe preflight

```bash
nix develop -c ansible-playbook playbooks/preflight.yml
```

This reads Proton Pass and Robot metadata but does not activate Rescue, reset
the server, inspect disks, or modify the server.

### 5. Provision

Pass the exact Robot server number as the destructive confirmation:

```bash
nix develop -c ansible-playbook playbooks/provision.yml \
  -e confirm_destroy_server=1234567
```

To use an already-running Rescue environment without activating or resetting
the server:

```bash
nix develop -c ansible-playbook playbooks/provision.yml \
  -e use_existing_rescue=true \
  -e confirm_destroy_server=1234567
```

## First Boot

After successful validation:

1. Inspect `/mnt` and the generated `artifacts/SERVER_NUMBER.md` runbook.
2. Install the generated TinySSH and OpenSSH host keys from its copyable
   `known_hosts` block.
3. Follow its instructions to reboot the verified Rescue environment, unlock
   the encrypted root devices, connect to Arch, and validate the system.

The reboot playbook refuses to continue if Robot still has Rescue armed for the
next boot or if the current SSH endpoint does not pass the Hetzner Rescue
runtime checks.

## Workflow

The playbooks use three lifecycle roles:

| Role | Responsibility |
| --- | --- |
| `provision_preflight` | Validate configuration, secrets, SSH identity, and Robot capabilities |
| `rescue_access` | Activate and authenticate Rescue, then add it to in-memory inventory |
| `arch_install` | Validate disks, install Arch, configure the target, validate it, and clean up on failure |

Rescue host keys are trusted on first use. The authenticated Rescue marker
protects subsequent connections in the same run, but first contact cannot
prevent an active man-in-the-middle attack.

## Checks

```bash
nix flake check "path:$PWD"
```

Static checks cannot validate physical disk identity, Robot reset behavior,
BIOS boot, or the first remote-unlock boot.
