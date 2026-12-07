# Native Implementations

This directory contains the non-JS implementations of Clichat:
- `go/`: server (`clichatd`)
- `zig/`: client (`zig-clichat`)

## Protocol
JSON events over WebSocket (`/ws`), one object per text message, each with a
`type`. Room-scoped events carry `room` (the room id; defaults to the lobby,
`worldwide`). Field definitions live in
`go/cmd/clichatd/protocol.go` and `zig/src/protocol.zig`.

Client -> server:
- auth: `auth_register`, `auth_login`, `auth_recover` (`username`, `access`,
  `password` = new), `pubkey_announce`
- devices: `device_enroll` (`access`), `device_list` (`access`, to mark the
  current device), `device_forget` (`device` = id or `all`)
- chat: `chat_message` (`room`, `message`, `encrypted`, `image`)
- DMs: `dm_request`, `dm_accept`, `dm_decline`, `dm_message` (`to`, `payload`, `image`)
- rooms: `room_create` (`name`, `kind`, `private`), `room_join` (`room`, `access`),
  `room_leave`, `room_list`, `room_members`
- invites: `invite_create` (`room`, `access` = token, `ttl` seconds, `uses`),
  `invite_list`, `invite_revoke` (`invite` = id or `all`)
- games: `game_new` (`game`), `game_join`, `game_move` (`move`), `game_quit`,
  `game_state`, `roll` (`message` = `NdM`), `scores`

Server -> client:
- `auth_result`, `user_list`, `user_joined`, `user_left`, `pubkey_update`
- `chat_message`, `dm_*`
- `room_joined` (`info`, `messages`, `game`), `room_update`, `room_left`,
  `room_list`, `room_members`, `room_notice`
- `game_state`, `scores`
- `invite_created` (`invite`), `invite_list` (`invites`)
- `device_list` (`devices`, optional `message`)
- `rate_limited` (`retry_after` seconds), `error`

## Images
`image: true` on `chat_message` / `dm_message` marks the body as an image
blob instead of text:

    "CIM2" | width u16le | height u16le | n u8 | n*3 palette bytes (RGB)
           | zlib(width*height palette indices)

Each image carries its own palette of up to 255 colours; index 255 (and any
index >= n) is transparent. Sides are at most 2048 (clients send at most
640x480). The older `CIM1` blob has no palette and uses a fixed 6x6x6 colour
cube plus 24 greys; clients still decode it. In public rooms the blob is
base64; in private rooms and DMs it is encrypted exactly like text. The
server caps image bodies at 576 KiB (websocket frames at 1 MiB), allows 6
images a minute per client, and replays only the newest 5 images of a room's
history (older ones arrive with an empty `message`). Clients render the
pixels themselves (sixel or half blocks), so a peer can never send raw
terminal escapes.

## Password recovery
Each client keeps a random 32-byte device secret (`~/.config/clichat/device`,
0600). For an account it derives
`token = BLAKE3-KDF("clichat 2026-12 device recovery token", secret || host || 0 || username)`
(host and username lowercased) and enrolls it with `device_enroll` after
every login. The server stores only a fresh 32-byte salt and
`BLAKE3-keyed(salt, token)` per device (at most 20 per account), the same
scheme as invite tokens. `auth_recover` with a token that matches one of the
account's devices (compared in constant time) sets the new password and logs
in. The secret never leaves the device, and because the token is bound to
the host, one server cannot replay it against another. Anyone with a copy of
the device secret can reset the password, so `/devices forget` removes lost
devices.

## Private rooms
An invite link looks like `clichat://<host>/<room-id>#<secret>.<token>`.

- **secret** (32 bytes) is the room's key material, the same in every link.
  It never reaches the server and is kept in `~/.config/clichat/rooms` (0600).
  The client derives the XChaCha20-Poly1305 **message key** from it with a
  BLAKE3 KDF (room id bound as associated data). The server stores and relays
  ciphertext only and refuses plaintext in private rooms.
- **token** (32 random bytes) is new for every `/invite`. The server stores
  only `BLAKE3-keyed(salt, token)` with a fresh 32-byte salt, an expiry
  (5 minutes to 30 days, default 24 hours) and an optional use limit, and
  checks it in constant time on `room_join`. Expired, used-up or revoked
  invites are refused; a leaked database grants nothing.

Expiry and revocation control who can *join*. Members stay members, and
anyone who ever saw a link still knows the secret, so to cut someone off
completely make a new room. Links without `.<token>` (from before invites
had lifetimes) carry no expiry; the owner's `/revoke all` disables them.

The server still sees metadata: room names, members and timing. Game moves
are server-authoritative and therefore not encrypted.

## DMs
X25519 with a fresh ephemeral key per message; the ChaCha20-Poly1305 key is
`BLAKE3-KDF(shared || ephemeral_pk || recipient_pk)`. DMs are relayed live
and not stored by the server.
