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

Or with Nix (only input is nixpkgs; Zig 0.17.1 comes prebuilt from ziglang.org):
```bash
nix run . -- --server http://localhost:3000   # client (nix build -> result/bin/zig-clichat)
PORT=3000 nix run .#clichatd                  # server
nix develop                                  # zig 0.17, go
```
After changing Zig dependencies in `build.zig.zon`, mirror them in the
`deps` list of `nix/zig-clichat.nix` (zig package hash as name, same rev, and
`nix flake prefetch github:owner/repo/<rev>` for the hash). After changing
`go.mod`, set `vendorHash` in `nix/clichatd.nix` to `lib.fakeHash`, build, and
copy the hash from the error.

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

