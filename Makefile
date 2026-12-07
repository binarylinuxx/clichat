GO_DIR         := implementations/go
ZIG_CLIENT_DIR := implementations/zig
CLIENT_BIN     := zig-clichat

.PHONY: run-server run-client build-client test test-server test-client

run-server:
	cd $(GO_DIR) && go run ./cmd/clichatd

run-client:
	zig build --build-file $(ZIG_CLIENT_DIR)/build.zig run

build-client:
	zig build --build-file $(ZIG_CLIENT_DIR)/build.zig

run-client-bin:
	./$(ZIG_CLIENT_DIR)/zig-out/bin/$(CLIENT_BIN)

run-client-release:
	zig build --build-file $(ZIG_CLIENT_DIR)/build.zig run -Doptimize=ReleaseSafe

test: test-server test-client

test-server:
	cd $(GO_DIR) && go test -race ./...

test-client:
	zig build --build-file $(ZIG_CLIENT_DIR)/build.zig test
