# OpenCode server for facts.adminUser, reachable from the tailnet over HTTPS at
# https://<hostname>.<tailnet>.ts.net (Tailscale Serve). Attach a desktop app or
# CLI with a link from `opencode pair --url https://nixner.<tailnet>.ts.net`.
#
# - The binary is the one from the dotfiles (~/.nix-profile/bin/opencode), not
#   nixpkgs: it tracks the same release as the Mac, and client and server
#   versions should match. Until the dotfiles are installed the unit is skipped.
# - It runs the managed background service in the foreground
#   (`opencode serve --service`), so `opencode` commands on the box (pair,
#   service status, the TUI) find and share this server and its password.
# - It listens on 127.0.0.1:49374 only. Tailscale Serve terminates HTTPS on the
#   tailnet and proxies to it; nothing is reachable from the internet. OpenCode
#   still requires its own password / pairing on top of tailnet access.
# - It starts from a login shell, so tools see the same environment as your
#   terminals (dotfiles PATH, MACHINE_IDENTITY=agent, gpg-agent SSH socket).
{
  config,
  pkgs,
  facts,
  ...
}:
let
  port = 49374; # OpenCode's default service port on Linux
in
{
  systemd.user.services.opencode = {
    description = "OpenCode server";
    documentation = [ "https://opencode.ai/docs/cli/web/" ];
    wantedBy = [ "default.target" ];
    after = [ "network-online.target" ];
    unitConfig = {
      ConditionUser = facts.adminUser;
      ConditionPathExists = "%h/.nix-profile/bin/opencode";
    };
    serviceConfig = {
      ExecStart = "${pkgs.fish}/bin/fish --login --command 'exec opencode serve --service --hostname 127.0.0.1 --port ${toString port}'";
      Restart = "on-failure";
      RestartSec = "5s";
      # Stop the server, not every tool process it started, first.
      KillMode = "mixed";
      # A runaway tool must not take the server (and every session) down.
      OOMPolicy = "continue";
    };
    # Like Rex: `nixos-rebuild switch` (and the hourly auto-upgrade) doesn't
    # restart user units, so running sessions survive upgrades. Update the
    # binary with the dotfiles, then `systemctl --user restart opencode`.
  };

  # Publish 127.0.0.1:49374 on the tailnet as https://<host>.<tailnet>.ts.net.
  # Serve settings persist in tailscaled's state; re-applying is idempotent.
  # The first run requests a Let's Encrypt certificate for the node name.
  systemd.services.tailscale-serve-opencode = {
    description = "Expose OpenCode on the tailnet with Tailscale Serve";
    wantedBy = [ "multi-user.target" ];
    after = [
      "tailscaled.service"
      "tailscaled-autoconnect.service"
    ];
    wants = [ "tailscaled.service" ];
    path = [ config.services.tailscale.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # tailscaled may still be connecting right after boot.
      Restart = "on-failure";
      RestartSec = "10s";
    };
    script = ''
      tailscale serve --bg --yes --https=443 http://127.0.0.1:${toString port}
    '';
  };
}
