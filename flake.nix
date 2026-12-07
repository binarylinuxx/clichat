{
  description = "clichat: terminal chat (Zig client, Go server)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      # In a NixOS / home-manager flake:
      #   inputs.clichat.url = "github:binarylinuxx/clichat";
      #   inputs.clichat.inputs.nixpkgs.follows = "nixpkgs";
      #   nixpkgs.overlays = [ inputs.clichat.overlays.default ];
      #   environment.systemPackages = [ pkgs.zig-clichat pkgs.clichatd ];
      overlays.default = final: prev: {
        zig-clichat = final.callPackage ./nix/zig-clichat.nix { };
        clichatd = final.callPackage ./nix/clichatd.nix { };
      };

      packages = forAllSystems (pkgs: rec {
        zig-clichat = pkgs.callPackage ./nix/zig-clichat.nix { };
        clichatd = pkgs.callPackage ./nix/clichatd.nix { };
        default = zig-clichat;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          # Same prebuilt Zig the package uses, whatever nixpkgs provides.
          packages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.zig-clichat.zig ]
            ++ (with pkgs; [ go gopls imagemagick ]);
        };
      });
    };
}
