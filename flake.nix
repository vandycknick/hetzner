{
  description = "NixOS on a Hetzner dedicated server (nixner)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Rex (hosts/nixner/rex.nix). Not nixpkgs' `rex`, an unrelated Perl tool.
    # The flake packages Superlogical's release binary; `nix flake update rex`
    # moves to the newest stable release.
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      rex,
      ...
    }:
    let
      facts = import ./hosts/nixner/facts.nix;

      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      scripts =
        pkgs:
        let
          factsJson = pkgs.writeText "nixner-facts.json" (builtins.toJSON facts);
          mkScript =
            name: runtimeInputs:
            pkgs.writeShellApplication {
              name = "nixner-${name}";
              runtimeInputs =
                with pkgs;
                [
                  coreutils
                  gawk
                  gnugrep
                  gnused
                  jq
                  openssh
                  proton-pass-cli
                ]
                ++ runtimeInputs;
              text = ''
                export NIXNER_FACTS=${factsJson}
                ${builtins.readFile ./scripts/common.sh}
                ${builtins.readFile (./scripts + "/${name}.sh")}
              '';
            };
        in
        {
          rescue = mkScript "rescue" [ pkgs.curl ];
          install = mkScript "install" [
            pkgs.git
            pkgs.nixos-anywhere
            pkgs.openssl
          ];
          unlock = mkScript "unlock" [ ];
          deploy = mkScript "deploy" [ pkgs.git ];
          allowlist = mkScript "allowlist" [ ];
        };
    in
    {
      inherit facts;

      nixosConfigurations.${facts.hostname} = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit facts rex; };
        modules = [
          disko.nixosModules.disko
          ./hosts/nixner/configuration.nix
        ];
      };

      packages = forAllSystems scripts;

      apps = forAllSystems (
        pkgs:
        builtins.mapAttrs (name: drv: {
          type = "app";
          program = "${drv}/bin/nixner-${name}";
          meta.description = "nixner ${name}";
        }) (scripts pkgs)
      );

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            curl
            jq
            nixfmt
            nixos-anywhere
            openssh
            proton-pass-cli
            shellcheck
          ];
        };
      });

      checks = forAllSystems (
        pkgs:
        scripts pkgs
        // nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          nixner = self.nixosConfigurations.${facts.hostname}.config.system.build.toplevel;
        }
      );

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
