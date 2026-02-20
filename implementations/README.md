# Native Implementations

This directory contains the non-JS implementations of Clichat:
- `go/`: server (`clichatd`)
- `rust/`: client (`rurs-clichat`)
- `zig/`: client (`zig-clichat`)

## Protocol
JSON events over plain WebSocket (`/ws`).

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
