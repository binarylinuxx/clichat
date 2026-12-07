{ lib, buildGoModule }:

# Pure Go (modernc sqlite), so no cgo.
buildGoModule {
  pname = "clichatd";
  version = "0.1.0";
  src = lib.cleanSource ../implementations/go;

  # Update after changing go.mod/go.sum: set to lib.fakeHash, build, and copy
  # the hash from the error.
  vendorHash = "sha256-J5QeibyG7o9pt7b3R9RAjXZMsoj6BnDUb++0ysLKxRo=";
  subPackages = [ "cmd/clichatd" ];
  # Tests are for development (go test ./... / make test), not packaging.
  doCheck = false;
  env.CGO_ENABLED = "0";
  ldflags = [ "-s" "-w" ];

  meta = {
    description = "clichat server";
    homepage = "https://github.com/binarylinuxx/clichat";
    mainProgram = "clichatd";
  };
}
