{
  description = "Perla - local AI companion (home-manager module)";

  outputs = { self }: {
    # perla.nix is a curried home-manager module:
    #   { perlaSecretsDir }: { config, pkgs, lib, ... }: { ... }
    # The sops-encrypted secret files stay in the machine's nixos-config, so
    # the consumer supplies their directory at the import site:
    #   (import "${inputs.perla}/nix/perla.nix" { perlaSecretsDir = ../secrets; })
    homeManagerModules.default = import ./nix/perla.nix;
  };
}
