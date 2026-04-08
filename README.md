# Clichat

Terminal chat with a Go server and Rust/Zig clients.

## Stack
- Server: Go (`implementations/go`)
- Client (TUI): Zig (`implementations/zig`) — **primary client, actively developed**
- Client (CLI): Zig (`implementations/zig`)
- Storage: SQLite (`$HOME/.clichat/db/chat.db` by default)

> [!NOTE]
> The Rust client (`implementations/rust`) is **discontinued**. Development has moved fully to the Zig client.

## Project Layout
- `implementations/go` Go server (`clichatd`)
- `implementations/rust` Rust client (`rurs-clichat`) — **discontinued**
- `implementations/zig` Zig client (`zig-clichat`) — **active**

## Quick Start
1. Start server
```bash
cd implementations/go
go mod tidy
go run ./cmd/clichatd
```

2. Run Zig client
```bash
cd implementations/zig
zig build run
```

## Server Config
- `PORT` default: `3000`
- `DB_FILE` default: `$HOME/.clichat/db/chat.db`

Example:
```bash
PORT=3000 DB_FILE="$HOME/.clichat/db/chat.db" go run ./cmd/clichatd
```


