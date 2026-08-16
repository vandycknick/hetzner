{
  description = "Local tooling for Hetzner Rescue provisioning";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              bashInteractive
              curl
              jq
              openssh
              shellcheck
              shfmt
              coreutils
              gnugrep
              cacert
            ];
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          scripts = [
            ./install.sh
            ./provision.sh
          ];
        in
        {
          bash = pkgs.runCommand "bash-syntax" { nativeBuildInputs = [ pkgs.bash ]; } ''
            ${pkgs.bash}/bin/bash -n ${builtins.concatStringsSep " " (map toString scripts)}
            touch $out
          '';
          shellcheck = pkgs.runCommand "shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
            shellcheck ${builtins.concatStringsSep " " (map toString scripts)}
            touch $out
          '';
          shfmt = pkgs.runCommand "shfmt" { nativeBuildInputs = [ pkgs.shfmt ]; } ''
            shfmt -d ${builtins.concatStringsSep " " (map toString scripts)}
            touch $out
          '';
        }
      );

      formatter = forAllSystems (system: (import nixpkgs { inherit system; }).nixfmt);
    };
}
