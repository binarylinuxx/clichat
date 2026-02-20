# Rust Client (rurs-clichat)

Ratatui-based interface that mirrors the JS/TS CLI layout:
- header (title/user/status/server)
- message pane
- footer command bar + `chat>` input

## Run
```bash
cd implementations/rust
cargo run
```

At prompt, use server URL like:
- `https://chat.zapzig.org`
- `http://localhost:3000`

The client automatically maps it to WebSocket endpoint `/ws`.

## Commands
- `/help`
- `/clear`
- `/server`
- `/quit` or `/exit`
