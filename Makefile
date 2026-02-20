GO_SERVER_DIR  := implementations/go/cmd/clichatd
RUST_CLIENT_DIR := implementations/rust
CLIENT_BIN     := clichat

.PHONY: run-server run-client build-client

run-server:
	go run $(GO_SERVER_DIR)/main.go

run-client:
	cargo run --manifest-path $(RUST_CLIENT_DIR)/Cargo.toml

build-client:
	cargo build --manifest-path $(RUST_CLIENT_DIR)/Cargo.toml

run-client-bin:
	./$(RUST_CLIENT_DIR)/target/debug/$(CLIENT_BIN)

run-client-release:
	cargo run --release --manifest-path $(RUST_CLIENT_DIR)/Cargo.toml
