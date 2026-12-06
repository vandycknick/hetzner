# Rex (https://www.superlogical.com/rex), modelled on conveo's
# gitops/coder-images/conveo-os/nixos/rex.nix.
#
# A *personal* server running as facts.adminUser, so its terminals see your
# home, repos, groups and tools. Not the flake's NixOS module, which only runs
# the shared server (separate `rex` account) or the login server.
#
# Clients reach it over Tailscale SSH: `ssh://nickvd@nixner` in Rex for Mac
# (Add Remote Host…) or `rex -S ssh://nickvd@nixner`. Rex tunnels through SSH
# to the server's Unix socket, so it adds no listener and nothing is exposed
# beyond SSH. Rex's own Tailscale listeners don't fit: the built-in one joins
# the tailnet as a second device, and Serve only serves the shared and login
# servers.
{
  pkgs,
  facts,
  rex,
  ...
}:
let
  package = rex.packages.${pkgs.stdenv.hostPlatform.system}.rex;
in
{
  # The package also puts xterm-rex in /run/current-system/sw/share/terminfo,
  # so curses programs in a Rex terminal work in any shell.
  environment.systemPackages = [ package ];

  # Rex terminals set TERM=xterm-rex. This guard makes ssh from inside a Rex
  # terminal announce xterm-256color to hosts that lack the entry. NixOS
  # generates /etc/ssh/ssh_config and never reads ssh_config.d, so it's
  # included by path.
  programs.ssh.extraConfig = ''
    Include ${package}/share/rex/ssh_config.d/50-rex.conf
  '';

  # Start the user manager at boot and keep it running after logout, so the
  # personal server (and its sessions) survive disconnects.
  users.users.${facts.adminUser}.linger = true;

  # Mirrors the unit in Rex's home-manager module (services.rex). The socket
  # and state come from XDG_RUNTIME_DIR, so a `rex` command over SSH finds this
  # server instead of starting its own.
  systemd.user.services.rex = {
    description = "Rex personal server";
    documentation = [ "https://www.superlogical.com/rex/docs/linux/server-modes" ];
    wantedBy = [ "default.target" ];
    after = [ "network-online.target" ];
    # NixOS gives units a minimal PATH; whatever the server runs needs the
    # system's tools.
    path = [ "/run/current-system/sw" ];
    unitConfig.ConditionUser = facts.adminUser;
    environment = {
      # The server looks itself up in TERMINFO_DIRS before it claims xterm-rex,
      # and its terminals inherit it. The trailing ':' keeps the default search.
      TERMINFO_DIRS = "${package}/share/terminfo:";
      # A GODEBUG naming a removed Go behaviour stops the binary from starting.
      GODEBUG = "";
      # Lets the server give each terminal its own cgroup. Only valid together
      # with Delegate below.
      REX_CGROUP_DELEGATED = "1";
    };
    serviceConfig = {
      Type = "notify";
      NotifyAccess = "main";
      ExecStart = "${package}/bin/rex server run --log-format text";
      Restart = "on-failure";
      RestartSec = "5s";
      # SIGTERM to the server only, so it saves every session before its
      # terminals close.
      KillMode = "mixed";
      # One OOM-killed terminal must not take down every other session.
      OOMPolicy = "continue";
      OOMScoreAdjust = 0;
      Delegate = true;
      DelegateSubgroup = "server";
    };
    # A restart ends every session. `nixos-rebuild switch` (including the
    # hourly auto-upgrade) re-execs user managers but doesn't restart their
    # units, so a running server keeps its old version until the next boot or
    # `systemctl --user restart rex`.
  };
}
