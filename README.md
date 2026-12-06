# nixner: NixOS on Hetzner

NixOS 26.11 on a Hetzner AX41 dedicated server (Robot #3051824), managed from
this flake.

- **Storage:** two NVMe disks, each a LUKS2 container, combined into one Btrfs
  filesystem (data `raid0`, metadata `raid1`). You get the full combined
  capacity with no redundancy: losing a disk loses the system. Development
  box only.
- **Boot:** Legacy BIOS GRUB on both disks, `/boot` (ext4) on the first disk.
  Kernel: `linuxPackages_latest` (7.x).
- **Remote unlock:** an OpenSSH server runs in the systemd initrd on port
  2222, reachable from anywhere, YubiKey key only. You enter the passphrase
  once and it unlocks both disks.
- **Access:** Tailscale SSH is the main way in. Public OpenSSH on port 22 is
  only open to the home IP, for both `nickvd` and `root`, with the YubiKey
  key. It's the way back in if Tailscale or an update breaks. The home IP
  isn't in this repo: it comes from Proton Pass and is loaded into the
  firewall at runtime.
- **Rex:** a personal Rex server runs as `nickvd`, reachable over Tailscale
  SSH at `ssh://nickvd@nixner`.
- **Updates:** the server pulls `github:vandycknick/hetzner#nixner` every hour.

The previous Arch Linux + Ansible setup is in git history under the
`arch-ansible-final` tag.

## Layout

| Path | Purpose |
| --- | --- |
| `hosts/nixner/facts.nix` | All non-secret settings: IPs, disks, keys, Proton Pass IDs |
| `hosts/nixner/configuration.nix` | Base system, kernel, autoUpgrade |
| `hosts/nixner/disko.nix` | Partitioning, LUKS, Btrfs layout |
| `hosts/nixner/network.nix` | Static Hetzner network (system and initrd) |
| `hosts/nixner/initrd-unlock.nix` | SSH in the initrd for LUKS unlock |
| `hosts/nixner/ssh.nix` | Users, OpenSSH, firewall |
| `hosts/nixner/tailscale.nix` | Tailscale and Tailscale SSH |
| `hosts/nixner/rex.nix` | Rex personal server for `nickvd` |
| `hosts/nixner/opencode.nix` | OpenCode server for `nickvd`, on the tailnet via Tailscale Serve |
| `hosts/nixner/host-keys/` | Public host keys from the last install |
| `scripts/` | `nix run .#…` helpers |

## Secrets

Secrets never go in this (public) repository. They come from Proton Pass
(vault `Development`) when they're needed:

| Item | Fields | Used by |
| --- | --- | --- |
| Robot login | `username`, `password` | `rescue` (Robot API) |
| Server | `username` | must match `adminUser` in `facts.nix` |
| Server | `password` | `install`: hashed locally and copied to `/etc/secrets/nickvd.passwd` (sudo password) |
| Server | `luks` | `install` (formatting), `unlock` (every boot) |
| Server | `id_rsa.pub` | must match `sshPublicKey` in `facts.nix` |
| Server | `tailscale` | `install`: one-time Tailscale auth key, copied to `/etc/secrets/tailscale-authkey` |
| Server | `home_ip` | `install`, `allowlist`: addresses allowed to use public SSH (comma or space separated, IPv4/IPv6, CIDR allowed), copied to `/etc/secrets/ssh-allowed-ips` |

The `tailscale` field must hold a **one-time, untagged** auth key that you
create yourself (Tailscale admin → Settings → Keys → Generate auth key). A
device that joins with an untagged key you created is owned by your user,
like a browser login. Keys expire after at most 90 days, so create a new one
right before each reinstall. The running server never needs it again.

The YubiKey public key and username are also committed in `facts.nix`. The
server rebuilds itself from GitHub, so its configuration has to be complete
without Proton Pass. `install` refuses to continue if they don't match
Proton Pass.

Log in to Proton Pass first:

```bash
nix develop -c pass-cli login
```

## First install

You need the YubiKey and the Hetzner Rescue key loaded in your SSH agent
(`ssh-add -l`). Run this from the home IP.

```bash
# 1. Arm Rescue and hardware-reset the server into it (reboots the server)
nix run .#rescue -- --confirm 3051824

# 2. WIPE BOTH DISKS and install NixOS from this checkout
nix run .#install -- --confirm 3051824

# 3. Unlock the disks (copies the passphrase to the clipboard; paste it).
#    On first boot the server joins your tailnet by itself, with Tailscale SSH on.
nix run .#unlock

# 4. Commit the new public host keys, then push
git add hosts/nixner/host-keys
git commit -m "nixner: host keys"
git push
```

What `install` does:

1. Reads the Server item from Proton Pass and checks it against `facts.nix`.
2. Checks that the target really is Hetzner Rescue in BIOS mode, that both
   disks exist, that the IPv4 address and gateway match `facts.nix`, and that
   the NIC driver is in `network.initrdNicDrivers` (otherwise the initrd would
   have no network and you couldn't unlock).
3. Generates the OpenSSH and initrd SSH host keys, hashes the password, and
   prepares the Tailscale auth key.
4. Runs `nixos-anywhere`: kexec into a NixOS installer, partition with disko,
   build on the server, install, reboot.
5. Pins the new host keys in `~/.ssh/known_hosts` and writes them to
   `hosts/nixner/host-keys/`.

### Tailscale admin console, once

- **Machines → nixner → Disable key expiry.** Otherwise the node logs out
  after about 180 days. The home-IP SSH path still works if that happens.
- **Access controls:** make sure an `ssh` rule lets you in, for example:

  ```json
  "ssh": [
    {
      "action": "accept",
      "src": ["autogroup:member"],
      "dst": ["autogroup:self"],
      "users": ["autogroup:nonroot", "root"]
    }
  ]
  ```

## Getting in

```bash
ssh nickvd@nixner                 # Tailscale SSH (primary, from anywhere)
tailscale ssh nickvd@nixner       # same, with host keys checked by Tailscale
ssh nickvd@95.217.202.68          # OpenSSH break-glass (home IP only, YubiKey)
ssh root@95.217.202.68            # same, as root
```

### Public SSH allowlist

Port 22 only accepts the addresses in `/etc/secrets/ssh-allowed-ips`, plus
anything over Tailscale. The `nixner-ssh` nftables table enforces this. Its
sets are filled from the file by `nixner-ssh-allowlist.service`, which runs
again on every firewall reload. If the file is missing, public SSH stays closed
and Tailscale SSH still works.

When your home IP changes, update `home_ip` in Proton Pass and push it over
Tailscale:

```bash
NIXNER_TARGET=nickvd@nixner nix run .#allowlist    # asks for the sudo password
ssh nixner sudo nft list table inet nixner-ssh     # check
```

### Tailscale troubleshooting

`tailscale ssh` says *"No ED25519 host key is known … Host key verification
failed"*, or `ssh-keyscan <tailscale-ip>` answers with `OpenSSH` instead of
`Tailscale`: Tailscale SSH is off on the server. Usually that means someone
ran a bare `tailscale up`/`tailscale login`, which resets settings that
aren't on the command line. Turn it back on:

```bash
ssh nickvd@nixner sudo tailscale set --ssh     # or: ssh root@95.217.202.68 tailscale set --ssh
```

Restarting tailscaled (or rebooting) also re-applies it. To log in by hand,
for example after removing the node, always pass `--ssh`:

```bash
ssh root@95.217.202.68 tailscale up --ssh      # prints a login URL
```

## Dotfiles and shell

`nickvd`'s login shell is fish (`hosts/nixner/ssh.nix`). It's the system's
fish, so logins still work before the dotfiles are installed. `root` keeps
bash.

The dotfiles ([vandycknick/dotfiles](https://github.com/vandycknick/dotfiles),
standalone Home Manager) aren't part of this repo. Target `nickvd@nixner`
uses the agent identity, like Coder workspaces. Install them once on the
server:

```bash
ssh nixner
git clone https://github.com/vandycknick/dotfiles.git ~/.dotfiles
~/.dotfiles/install.sh
```

Then import the agent key once, from your Mac:

```bash
scp ~/.ssh/agent_ed25519 nixner:.ssh/agent_ed25519
ssh -t nixner 'chmod 600 ~/.ssh/agent_ed25519 && ssh-add ~/.ssh/agent_ed25519'
```

Update later with `git -C ~/.dotfiles pull --ff-only && dot switch`, or
`dot update`.

## OpenCode

`hosts/nixner/opencode.nix` runs an OpenCode server as `nickvd` (systemd
user service `opencode`) on `127.0.0.1:49374`. Tailscale Serve publishes it
on the tailnet only, at `https://nixner.kudu-pancake.ts.net`. It uses the
`opencode` binary from the dotfiles, so it matches the Mac's version. It starts
from a fish login shell, so tools get your dotfiles environment (agent
identity, gpg-agent SSH socket).

Attach the desktop app or a CLI with a one-time pairing link (single use,
valid for 5 minutes; sessions last 30 days):

```bash
ssh nixner opencode pair --url https://nixner.kudu-pancake.ts.net
```

Paste the link into the desktop app's server address field, or open it in a
browser for the web UI.

```bash
ssh nixner systemctl --user status opencode     # state
ssh nixner journalctl --user -u opencode -f     # logs
ssh nixner systemctl --user restart opencode    # after `dot update` bumps opencode
ssh root@nixner tailscale serve status          # the tailnet HTTPS mapping
```

Upgrades don't restart the server. A new opencode from the dotfiles takes over
after `systemctl --user restart opencode`.

## Rex

`hosts/nixner/rex.nix` runs a Rex personal server as `nickvd` (a systemd user
service). Lingering is on, so it starts at boot and keeps running when you log
out. It opens no port: clients tunnel to it over Tailscale SSH.

- **Rex for Mac:** *Add Remote Host…* → `ssh://nickvd@nixner`
- **CLI:** `rex -S ssh://nickvd@nixner ls`

Rex tunnels with SSH forwarding to the server's Unix socket, so your SSH
config must not disable forwarding for `nixner`, and the tailnet `ssh` rule
must allow `nickvd` (the rule below does).

```bash
ssh nixner systemctl --user status rex         # state
ssh nixner journalctl --user -u rex -f         # logs
ssh nixner systemctl --user restart rex        # restart (ends every session)
```

Updates: `nix flake update rex`, then push. The hourly upgrade installs the new
binary but **doesn't restart a running server**, so your sessions survive. The
new version takes over after the next reboot or a manual restart.

## After a reboot

Every boot stops in the initrd and waits for the LUKS passphrase:

```bash
ssh root@nixner sudo reboot       # or: ssh root@95.217.202.68 reboot
nix run .#unlock
```

`unlock` waits for port 2222, copies the passphrase from Proton Pass to the
clipboard, connects, and clears the clipboard afterwards. To unlock by hand:
`ssh -p 2222 root@95.217.202.68` and paste the `luks` field.

The server never reboots on its own. New kernels take effect on the next
reboot you do yourself.

## Updating

### Automatic (hourly)

`system.autoUpgrade` runs every hour (plus up to 10 minutes of random delay).
It runs `nixos-rebuild switch --refresh --flake github:vandycknick/hetzner#nixner`,
so whatever is on `main` gets applied, using exactly the versions pinned in
`flake.lock`.

```bash
git push                                            # applied within the hour
ssh nixner sudo systemctl start nixos-upgrade       # pull from GitHub now
ssh nixner journalctl -u nixos-upgrade -n 50        # see what the last run did
ssh nixner systemctl list-timers nixos-upgrade      # when it runs next
```

### Right now, from your checkout

```bash
nix run .#deploy                  # switch (default)
nix run .#deploy -- boot          # activate on next boot only
nix run .#deploy -- test          # activate without adding a boot entry
```

`deploy` copies the local flake (tracked files, committed or not) to the
server and builds it there, so nothing is built on your Mac. The default
target is `root@95.217.202.68`, which only works from the home IP. From
elsewhere, use Tailscale:

```bash
NIXNER_TARGET=nickvd@nixner nix run .#deploy   # asks for the sudo password
```

Push afterwards. Otherwise the next hourly pull puts the server back to
what's on GitHub.

### Package and kernel updates

```bash
nix flake update                  # bump nixpkgs (and the 7.x kernel), disko, rex
nix flake update rex              # or just one input
git commit -am "flake: update" && git push
# after the server switched: reboot + unlock to run the new kernel
```

### Next NixOS release

In `flake.nix`, change `nixos-26.11` to `nixos-27.05` (after May 2027), run
`nix flake update`, read the release notes, then push. Don't change
`stateVersion` in `facts.nix`.

### Rollback

```bash
ssh nixner sudo nixos-rebuild switch --rollback
```

If the system no longer boots or no network comes up, every previous
generation is still in the GRUB menu. Pick one through the Robot KVM console.
Remember that the hourly pull applies `main` again, so revert the commit too.

## Checks

```bash
nix flake check                   # evaluates the system, shellchecks the scripts
nix eval .#nixosConfigurations.nixner.config.system.build.toplevel.drvPath
```

## Reinstalling

`rescue` followed by `install` wipes everything and starts fresh. New host keys
are generated and replace the old `known_hosts` entries.

Before you run `install`:

- Put a fresh one-time, untagged auth key in the Server item's `tailscale`
  field.
- Remove the old `nixner` machine in the Tailscale admin console. Otherwise the
  new one gets called `nixner-1`.
- After first boot, disable key expiry for the new node.
