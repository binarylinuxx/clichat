{
  lib,
  stdenv,
  zig_0_17,
  makeWrapper,
  imagemagick,
  # ImageMagick lets /image send JPEG, GIF, WebP...; PNG/PPM work without it.
  withImageMagick ? false,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "zig-clichat";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ../implementations/zig;
    filter =
      path: type:
      !(builtins.elem (baseNameOf path) [ ".zig-cache" "zig-out" "zig-pkg" ])
      && lib.cleanSourceFilter path type;
  };

  # Dependencies from build.zig.zon (zigtui). Update the hash after changing
  # them: set it to lib.fakeHash, build, and copy the hash from the error.
  deps = zig_0_17.fetchDeps {
    inherit (finalAttrs) pname version src;
    hash = "sha256-PmtVQZ5qigVIUbAwuWtLLu/jiAYuxursP6IVn4W41O0=";
  };

  nativeBuildInputs = [ zig_0_17.hook ] ++ lib.optional withImageMagick makeWrapper;

  postConfigure = ''
    ln -s ${finalAttrs.deps} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  postFixup = lib.optionalString withImageMagick ''
    wrapProgram $out/bin/zig-clichat --prefix PATH : ${lib.makeBinPath [ imagemagick ]}
  '';

  meta = {
    description = "Terminal chat client for clichat";
    homepage = "https://github.com/binarylinuxx/clichat";
    mainProgram = "zig-clichat";
    platforms = lib.platforms.linux;
  };
})
