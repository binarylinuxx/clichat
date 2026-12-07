{
  description = "clichat: terminal chat (Zig client, Go server)";

  inputs = {
    zig2nix.url = "github:Cloudef/zig2nix";
  };

  outputs = { self, zig2nix, ... }: let
    flake-utils = zig2nix.inputs.flake-utils;
  in (flake-utils.lib.eachDefaultSystem (system: let
      # Pinned: Zig's std and build APIs change between minor versions.
      env = zig2nix.outputs.zig-env.${system} {
        zig = zig2nix.outputs.packages.${system}.zig-0_17_1;
      };
      pkgs = env.pkgs;
      lib = pkgs.lib;

      clientDir = ./implementations/zig;

      # Only what the build needs: no local caches, outputs or fetched deps.
      clientSrc = lib.cleanSourceWith {
        src = clientDir;
        filter = path: type: let base = baseNameOf path; in
          !(builtins.elem base [ ".zig-cache" "zig-cache" "zig-out" "zig-pkg" ])
          && lib.cleanSourceFilter path type;
      };
    in rec {
      # Static musl binary: no dynamic loader or glibc to find at runtime,
      # so it runs on NixOS and on any other Linux. (A glibc build from zig
      # looks for /lib64/ld-linux-*.so, which NixOS does not have.)
      #
      #   nix build            -> result/bin/zig-clichat
      packages.zig-clichat = env.package {
        pname = "zig-clichat";
        src = clientSrc;
        # Generated with: nix run github:Cloudef/zig2nix -- zon2lock build.zig.zon
        # Regenerate after changing dependencies in build.zig.zon.
        zigBuildZonLock = clientDir + "/build.zig.zon2json-lock";
        zigPreferMusl = true;

        # Images in formats other than PNG/PPM are converted with ImageMagick.
        zigWrapperBins = [ pkgs.imagemagick ];

        meta = {
          description = "Terminal chat client for clichat";
          mainProgram = "zig-clichat";
          platforms = lib.platforms.linux;
        };
      };
      # Go server. Pure Go (modernc sqlite), so no cgo. The checkPhase runs
      # the server's test suite.
      #
      #   nix build .#clichatd   -> result/bin/clichatd
      packages.clichatd = pkgs.buildGoModule {
        pname = "clichatd";
        version = "0.1.0";
        src = lib.cleanSource ./implementations/go;
        # Update after changing go.mod/go.sum: set to lib.fakeHash, build,
        # and copy the hash from the error.
        vendorHash = "sha256-J5QeibyG7o9pt7b3R9RAjXZMsoj6BnDUb++0ysLKxRo=";
        subPackages = [ "cmd/clichatd" ];
        env.CGO_ENABLED = "0";
        ldflags = [ "-s" "-w" ];
        meta = {
          description = "clichat server";
          mainProgram = "clichatd";
        };
      };

      packages.default = packages.zig-clichat;

      # nix run . -- -s http://localhost:3000
      apps.default = {
        type = "app";
        program = lib.getExe packages.zig-clichat;
      };

      # PORT=3000 nix run .#clichatd
      apps.clichatd = {
        type = "app";
        program = lib.getExe packages.clichatd;
      };

      # nix develop: zig 0.17 + zls for the client, go for the server.
      devShells.default = env.mkShell {
        nativeBuildInputs = with pkgs; [ go gopls imagemagick ];
      };
    })) // {
      # For installing from a NixOS / home-manager config:
      #   nixpkgs.overlays = [ clichat.overlays.default ];
      #   environment.systemPackages = [ pkgs.zig-clichat pkgs.clichatd ];
      overlays.default = final: prev: {
        inherit (self.packages.${prev.stdenv.hostPlatform.system}) zig-clichat clichatd;
      };
    };
}
