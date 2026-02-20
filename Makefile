go_server = implementations/go/cmd/clichatd # SERVER DEAMON
rs_client = implementations/rust # RUST CLIENT
client_bin = clichat

run-server:
	go run $(go_server)/main.go
run-client:
	cargo run --manifest-path $(rs_client)/Cargo.toml
build-client: 
	cargo build --manifest-path $(rs_client)/Cargo.toml
