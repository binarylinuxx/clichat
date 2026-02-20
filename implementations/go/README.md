# Go Server (clichatd)

## Run
```bash
cd implementations/go
go mod tidy
go run ./cmd/clichatd
```

## Config
- `PORT` default: `3000`
- `DB_FILE` default: `$HOME/.clichat/db/chat.db`

## Endpoints
- `GET /health`
- `WS /ws`
