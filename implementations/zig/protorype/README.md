# WebSocket Prototype

This folder is for isolated websocket experiments against `https://chat.zapzig.org`.

Run the probe:

```bash
zig run protorype/ws_probe.zig
```

The probe currently:

1. Normalizes `https://chat.zapzig.org` to `wss://chat.zapzig.org/ws`.
2. Performs a websocket upgrade handshake.
3. Sends an auth/register payload with a unique test username.
4. Prints incoming text events for quick protocol verification.
