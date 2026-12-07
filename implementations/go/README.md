# Go Server (clichatd)

## Run
```bash
cd implementations/go
go run ./cmd/clichatd
```

## Test
```bash
go test -race ./...
```

## Config
- `PORT` default: `3000`
- `DB_FILE` default: `$HOME/.clichat/db/chat.db`
- `HISTORY_LIMIT` messages sent per room on join, default: `100`
- `RATE_LIMIT_MSG` text shown to rate-limited clients

## Endpoints
- `GET /health`
- `WS /ws`

## Layout
- `main.go` HTTP/websocket setup, keepalive pings
- `handlers.go` event routing, auth, rooms, chat, games
- `hub.go` connected clients, room broadcast, rate limiting
- `games.go` game engines: tic-tac-toe, connect four, rock-paper-scissors, guess the number, dice
- `store.go` SQLite schema, migrations and queries
- `protocol.go` wire types

Rate limits: 15 chat/DM messages per minute and 60 other actions (joins,
moves, rolls) per minute per connection.
