{
  description = "Asuna - local AI companion (home-manager module)";

  outputs = { self }: {
    # asuna.nix is a curried home-manager module:
    #   { asunaSecretsDir }: { config, pkgs, lib, ... }: { ... }
    # The sops-encrypted secret files stay in the machine's nixos-config, so
    # the consumer supplies their directory at the import site:
    #   (import "${inputs.asuna}/nix/asuna.nix" { asunaSecretsDir = ../secrets; })
    homeManagerModules.default = import ./nix/asuna.nix;
  };
}
