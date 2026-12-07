{
  lib,
  stdenvNoCC,
  fetchurl,
  makeWrapper,
  imagemagick,
  # ImageMagick lets /image send JPEG, GIF, WebP...; PNG/PPM work without it.
  withImageMagick ? false,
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

  # Dependencies from build.zig.zon (zigtui). Update the hash after changing
  # them: set it to lib.fakeHash, build, and copy the hash from the error.
  deps = stdenvNoCC.mkDerivation {
    name = "zig-clichat-deps";
    inherit src;
    nativeBuildInputs = [ zig ];
    dontConfigure = true;
    dontFixup = true;
    buildPhase = ''
      export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
      zig build --fetch
    '';
    installPhase = ''
      mv $ZIG_GLOBAL_CACHE_DIR/p $out
    '';
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = "sha256-PmtVQZ5qigVIUbAwuWtLLu/jiAYuxursP6IVn4W41O0=";
  };

  # Static musl binary: no dynamic loader to find at runtime, runs on NixOS
  # and any other Linux.
  target = "${stdenvNoCC.hostPlatform.parsed.cpu.name}-linux-musl";
in
stdenvNoCC.mkDerivation {
  pname = "zig-clichat";
  version = "0.1.0";
  inherit src;

  nativeBuildInputs = [ zig ] ++ lib.optional withImageMagick makeWrapper;

  dontConfigure = true;
  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
    mkdir -p $ZIG_GLOBAL_CACHE_DIR
    ln -s ${deps} $ZIG_GLOBAL_CACHE_DIR/p
    zig build install --prefix $out -j$NIX_BUILD_CORES \
      -Doptimize=ReleaseSafe -Dcpu=baseline -Dtarget=${target}
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    runHook postInstall
  '';

  postFixup = lib.optionalString withImageMagick ''
    wrapProgram $out/bin/zig-clichat --prefix PATH : ${lib.makeBinPath [ imagemagick ]}
  '';

  passthru = { inherit zig deps; };

  meta = {
    description = "Terminal chat client for clichat";
    homepage = "https://github.com/binarylinuxx/clichat";
    mainProgram = "zig-clichat";
    platforms = [ "x86_64-linux" "aarch64-linux" ];
  };
}
