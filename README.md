# Clichat

Terminal chat with a Go server and Rust/Zig clients.

## Stack
- Server: Go (`implementations/go`)
- Client (TUI): Rust + Ratatui (`implementations/rust`)
- Client (CLI): Zig (`implementations/zig`)
- Storage: SQLite (`$HOME/.clichat/db/chat.db` by default)

## Project Layout
- `implementations/go` Go server (`clichatd`)
- `implementations/rust` Rust client (`rurs-clichat`)
- `implementations/zig` Zig client (`zig-clichat`) Currently not fullu done

## Quick Start
1. Start server
```bash
cd implementations/go
go mod tidy
go run ./cmd/clichatd
```

2. Run Rust client
```bash
cd implementations/rust
cargo run
```

or use make:
```bash
make run-client
```

3. Or run Zig client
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

## Endpoints
- `GET /health`
- `WS /ws`

## Cloudflare Tunnel
For domain routing point tunnel ingress to local server:

```yaml
ingress:
  - hostname: yourdomain
    service: http://localhost:3000
  - service: http_status:404
```

Verify:
```bash
curl -i https://yourdomain/health
```

## Protocol
JSON events over WebSocket (`/ws`).

Client -> server:
- `auth_register`
- `auth_login`
- `chat_message`

Server -> client:
- `auth_result`
- `history`
- `chat_message`
- `user_joined`
- `user_left`
- `error`
