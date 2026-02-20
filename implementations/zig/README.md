# Zig Client (zig-clichat)

Experimental Zig client using Zig stdlib HTTPS/TLS (`std.http.Client`) and WebSocket upgrade.

## Build + run
```bash
cd implementations/zig
zig build run
```

## Flow
- Enter server URL (default `https://chat.zapzig.org`)
- Login/register
- Chat over `/ws`

## Commands
- `/help`
- `/clear`
- `/server`
- `/quit` or `/exit`
