{
  lib,
  stdenvNoCC,
  fetchurl,
  fetchFromGitHub,
  linkFarm,
}:

let
  # Official prebuilt Zig from ziglang.org: works with any nixpkgs and never
  # compiles Zig/LLVM. Hashes are the sha256 sums from ziglang.org/download.
  zigVersion = "0.17.1";
  zigRelease =
    {
      x86_64-linux = {
        file = "zig-x86_64-linux-${zigVersion}.tar.xz";
        sha256 = "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a";
      };
      aarch64-linux = {
        file = "zig-aarch64-linux-${zigVersion}.tar.xz";
        sha256 = "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795";
      };
    }
    .${stdenvNoCC.hostPlatform.system} or (throw "zig-clichat: unsupported system");

  zig = stdenvNoCC.mkDerivation {
    pname = "zig-bin";
    version = zigVersion;
    src = fetchurl {
      url = "https://ziglang.org/download/${zigVersion}/${zigRelease.file}";
      inherit (zigRelease) sha256;
    };
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      mkdir -p $out/bin
      cp -r . $out/lib-zig
      ln -s $out/lib-zig/zig $out/bin/zig
    '';
  };

  src = lib.cleanSourceWith {
    src = ../implementations/zig;
    filter =
      path: type:
      !(builtins.elem (baseNameOf path) [ ".zig-cache" "zig-out" "zig-pkg" ])
      && lib.cleanSourceFilter path type;
  };

  # Dependencies from build.zig.zon, fetched by Nix (the sandbox has no CA
  # certificates for zig's own fetcher). Each entry is named by its zig
  # package hash from build.zig.zon; `zig build --system` then uses them
  # without touching the network. Keep revs in sync with build.zig.zon.
  deps = linkFarm "zig-clichat-deps" [
    {
      name = "N-V-__8AAGuKAQAWlAO1N6yQMKu8SrcsZx3R-Tf7UqEFjBAB";
      # GitHub mirror of codeberg.org/blx/zigtui
      path = fetchFromGitHub {
        owner = "binarylinuxx";
        repo = "zigtui";
        rev = "ea4476edd5b83852a8e2588bc0a9f763f15186e3";
        hash = "sha256-9xfE9hP94VUuuHGJxev7qPqeVRm1jm1BgTnxQqN0JF8=";
      };
    }
    {
      name = "zigimg-0.1.0-8_eo2k2sGAA2W-wzlu9NVeIXOhzDrOde9ZiRoHsv15FN";
      path = fetchFromGitHub {
        owner = "zigimg";
        repo = "zigimg";
        rev = "7bc6e14b9af263ba28b6ff9cc02c1bc456363bd3";
        hash = "sha256-IENYcvo6ntPXQ6k3vly3YbJZHFFW91cYJ8K7WvAp5k0=";
      };
    }
  ];

  # Static musl binary: no dynamic loader to find at runtime, runs on NixOS
  # and any other Linux.
  target = "${stdenvNoCC.hostPlatform.parsed.cpu.name}-linux-musl";
in
stdenvNoCC.mkDerivation {
  pname = "zig-clichat";
  version = "0.1.0";
  inherit src;

  nativeBuildInputs = [ zig ];

  dontConfigure = true;
  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
    zig build install --system ${deps} --prefix $out -j$NIX_BUILD_CORES \
      -Doptimize=ReleaseSafe -Dcpu=baseline -Dtarget=${target}
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    runHook postInstall
  '';

  passthru = { inherit zig deps; };

  meta = {
    description = "Terminal chat client for clichat";
    homepage = "https://github.com/binarylinuxx/clichat";
    mainProgram = "zig-clichat";
    platforms = [ "x86_64-linux" "aarch64-linux" ];
  };
}
