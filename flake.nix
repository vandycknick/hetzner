{
  description = "Local tooling for Hetzner Rescue provisioning";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  inputs.proton-pass-ansible = {
    url = "github:protonpass/proton-pass-ansible-integration/4bd0741c347646060ec59c73f8adf7ed8e706cf3";
    flake = false;
  };

  outputs =
    { nixpkgs, proton-pass-ansible, ... }:
    let
      systems = [
        "aarch64-darwin"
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
              ansible
              ansible-lint
              curl
              jq
              openssh
              proton-pass-cli
              coreutils
              gnugrep
              cacert
            ];

            shellHook = ''
              export ANSIBLE_LOOKUP_PLUGINS="${proton-pass-ansible}/lookup_plugins''${ANSIBLE_LOOKUP_PLUGINS:+:$ANSIBLE_LOOKUP_PLUGINS}"
            '';
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          source = ./.;
        in
        {
          ansible =
            pkgs.runCommand "ansible-checks"
              {
                nativeBuildInputs = with pkgs; [
                  ansible
                  ansible-lint
                  openssh
                ];
                ANSIBLE_LOOKUP_PLUGINS = "${proton-pass-ansible}/lookup_plugins";
              }
              ''
                    cp -R ${source} source
                    chmod -R u+w source
                cd source
                export HOME="$TMPDIR/home"
                export ANSIBLE_LOCAL_TEMP="$TMPDIR/ansible-local"
                mkdir -p "$HOME" "$ANSIBLE_LOCAL_TEMP"
                    ansible-doc community.hrobot.boot >/dev/null
                    ansible-doc community.hrobot.reset >/dev/null
                    ansible-doc ansible.builtin.mount_facts >/dev/null
                    ansible-doc ansible.posix.mount >/dev/null
                    ansible-doc community.crypto.luks_device >/dev/null
                    ansible-doc community.general.filesystem >/dev/null
                    ansible-doc -t filter ansible.utils.ipv4 >/dev/null
                    ansible-doc -t filter ansible.utils.ipv6 >/dev/null
                    ansible-doc -t lookup proton_pass >/dev/null
                    ansible-playbook --syntax-check playbooks/preflight.yml
                    ansible-playbook --syntax-check playbooks/provision.yml
                    ansible-playbook --syntax-check playbooks/reboot_rescue.yml
                    ansible-lint --offline playbooks roles vars
                    touch $out
              '';
        }
      );

      formatter = forAllSystems (system: (import nixpkgs { inherit system; }).nixfmt);
    };
}
