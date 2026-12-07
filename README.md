# Clichat

Terminal chat with a Go server and Zig TUI client: public rooms, private
end-to-end encrypted rooms joined by invite link, game rooms (tic-tac-toe,
connect four, rock-paper-scissors, guess the number, dice), encrypted DMs and images (shown as sixel graphics or colour half blocks).

## Stack
- Server: Go (`implementations/go`)
- Client: Zig 0.17 (`implementations/zig`)
- Storage: SQLite (`$HOME/.clichat/db/chat.db` by default)

## Project Layout
- `implementations/go` Go server (`clichatd`)
- `implementations/zig` Zig client (`zig-clichat`)

## Quick Start
1. Start server
```bash
cd implementations/go
go run ./cmd/clichatd
```

2. Run Zig client
```bash
cd implementations/zig
zig build run -- --server http://localhost:3000
```

Or with Nix (static musl binary, built with zig2nix):
```bash
nix run . -- --server http://localhost:3000   # or: nix build && ./result/bin/zig-clichat
PORT=3000 nix run .#clichatd                  # server (nix build .#clichatd)
nix develop                                  # zig 0.17, zls, go
```
After changing dependencies in `implementations/zig/build.zig.zon`, refresh
the lock with `nix run github:Cloudef/zig2nix -- zon2lock build.zig.zon`
(run in `implementations/zig`).

3. Type `/help`. See `implementations/zig/README.md` for commands and keys,
   and `implementations/README.md` for the protocol and the private room
   security model.

Run all tests with `make test`.

## Server Config
- `PORT` default: `3000`
- `DB_FILE` default: `$HOME/.clichat/db/chat.db`

Example:
```bash
PORT=3000 DB_FILE="$HOME/.clichat/db/chat.db" go run ./cmd/clichatd
```

