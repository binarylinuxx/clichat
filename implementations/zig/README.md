# Zig Client (zig-clichat)

Zig 0.17 TUI client using the stdlib HTTPS/TLS client (`std.http.Client`) and
a websocket upgrade. Requires Zig 0.17 (0.16 and older will not build it).

## Build + run
```bash
cd implementations/zig
zig build run                      # prompts for server, user, password
zig build run -- -s http://localhost:3000 -u alice
zig build run -- --register -u newname
zig build test
```

After the first login the server and username are remembered in
`~/.config/clichat/config`, so a plain `zig-clichat` connects straight away.
Set `CLICHAT_PASSWORD` to skip the (non-echoing) password prompt.

## Forgot your password
Every device you log in on can later reset your password:

```bash
zig-clichat --recover -u alice     # asks for a new password, then logs in
```

It works only on a device that has logged in to that account before (and on
the same server address). `/devices` lists the devices that can do this;
`/devices forget <id>` (or `all`) removes lost ones.

## Rooms
- `#` public room, `◆` private room (end-to-end encrypted), `♟` game room, `@` DM
- `/join lobby` or `/join clichat://host/<id>#<secret>.<token>` (invite link)
- `/create zig-talk`, `/create private book-club`, `/create private game poker-night`
- `/invite [lifetime] [max-uses]` makes a new expiring link for the current
  private room: `/invite` (24h), `/invite 30m 1` (single use), `/invite 7d`.
  Lifetimes go from 5m to 30d.
- `/invites` lists live links; `/revoke <id|all>` kills them (the owner can
  revoke anyone's, members only their own). Existing members stay in.
- `/leave`, `/rooms`, `/who`, `/online`

## Games (in game rooms)
`/game ttt|c4|rps|guess`, `/play` to join, `/mv <move>`, `/ff` to forfeit,
`/board`, `/roll 2d6` (any room), `/scores [game]`.

## Messages
- `/msg <user> <text>` encrypted DM, `/dm <user>` request a DM (or Ctrl+S)
- `/me waves` emote, `//text` sends a message starting with `/`
- messages that mention your name are highlighted

## Images
- `/image <path>` (or `/img`) sends a picture to the current room or DM.
  Paths may be quoted, use `~/`, or be dropped into the terminal as `file://`.
  Decoding uses [zigimg](https://github.com/zigimg/zigimg): PNG, JPEG (EXIF
  rotation applied), GIF (first frame), BMP, TIFF, TGA, QOI, PNM and more,
  with no external tools. WebP, AVIF and HEIC are not supported.
- Images are shrunk to at most 640x480 and dithered to a palette of up to 255
  colours picked for that image before sending. Private rooms and DMs keep them end-to-end encrypted.
- Display is chosen at startup: **kitty graphics** in kitty and Ghostty
  (images sit in the chat log and scroll with it), **sixel** if the terminal
  reports it (foot, WezTerm, xterm -ti vt340, mlterm, Konsole, Windows
  Terminal...), otherwise coloured **half blocks**, which work in any
  truecolor terminal (e.g. Alacritty, which has no image support).
  `/images kitty|sixel|blocks|off` switches at runtime and
  `CLICHAT_IMAGES=...` sets it up front.

`/help` lists every command and `/help <cmd>` shows one with its aliases.

## Keys
| key | action |
| --- | --- |
| Tab | complete command / username (switch conversation when input is empty) |
| Ctrl+N / Ctrl+P | next / previous conversation |
| Up / Down | input history |
| PgUp / PgDn, Home / End | scroll |
| Ctrl+A / Ctrl+E, Ctrl+←/→ | start / end of line, word jump |
| Ctrl+W / Ctrl+U / Ctrl+K | delete word / line before / line after cursor |
| Esc | clear input (or jump to latest) |
| Ctrl+S | find an online user to DM |
| Ctrl+C, Ctrl+Q | quit |

## Layout
- `main.zig` arguments, login prompts, startup
- `app.zig` state, event loop, network event handling, keys
- `commands.zig` slash command table and tab completion
- `ui.zig` rendering
- `crypto.zig` DM and private-room crypto, invite links
- `ws.zig` websocket framing (with fragment reassembly)
- `image.zig` loading (via zigimg), palette, wire blob, sixel encoder
- `protocol.zig` wire types
- `config.zig` saved settings and private-room keyring
