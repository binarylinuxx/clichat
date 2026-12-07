const std = @import("std");
const zt = @import("zigtui");
const crypto = @import("crypto.zig");
const proto = @import("protocol.zig");
const ws = @import("ws.zig");
const config = @import("config.zig");
const commands = @import("commands.zig");
const ui = @import("ui.zig");
const image = @import("image.zig");

const Allocator = std.mem.Allocator;

pub const lobby_id = "worldwide";
const max_entries = 500;
const max_history = 100;

pub fn nowMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

// ---- state types ----

pub const EntryKind = enum { chat, emote, notice, system, err, image };

pub const Entry = struct {
    kind: EntryKind,
    ts_ms: i64,
    username: []u8,
    /// For .image: a caption shown above (or instead of) the picture.
    message: []u8,
    color: []u8,
    image: ?image.Image = null,
    /// Id of this image in the terminal (kitty graphics), never 0.
    gfx_id: u32 = 0,

    fn deinit(self: Entry, a: Allocator) void {
        a.free(self.username);
        a.free(self.message);
        a.free(self.color);
        if (self.image) |img| img.deinit(a);
    }
};

/// How images are shown: kitty graphics (kitty, Ghostty), sixel graphics,
/// coloured half blocks (works in any truecolor terminal), or only a caption.
pub const ImageMode = enum { kitty, sixel, blocks, off };

/// An image laid out in the current frame for the kitty graphics protocol.
pub const KittySlot = struct { id: u32, img: *const image.Image, cols: u16, rows: u16 };

/// An image laid out in the current frame for sixel drawing. ui.zig marks
/// its placeholder rows; drawSixels finds them in the screen buffer.
pub const SixelSlot = struct { img: *const image.Image, fit: image.Fit };

pub const Game = struct {
    name: []u8,
    board: []u8,
    status: []u8,
    players: []u8,
    turn: []u8,
    over: bool,

    fn init(a: Allocator, g: proto.GameInfo) !Game {
        const players = try std.mem.join(a, " vs ", g.players);
        errdefer a.free(players);
        return .{
            .name = try a.dupe(u8, g.name),
            .board = try a.dupe(u8, g.board),
            .status = try a.dupe(u8, g.status),
            .players = players,
            .turn = try a.dupe(u8, g.turn orelse ""),
            .over = g.over,
        };
    }

    fn deinit(self: Game, a: Allocator) void {
        a.free(self.name);
        a.free(self.board);
        a.free(self.status);
        a.free(self.players);
        a.free(self.turn);
    }
};

pub const Conv = struct {
    kind: enum { room, dm },
    /// Room id, or the peer's username for DMs.
    id: []u8,
    name: []u8,
    color: []u8,
    is_game: bool = false,
    private: bool = false,
    secret: ?crypto.RoomSecret = null,
    pubkey: ?[32]u8 = null,
    members: u32 = 0,
    unread: bool = false,
    messages: std.ArrayList(Entry) = .empty,
    game: ?Game = null,

    pub fn isLobby(self: *const Conv) bool {
        return self.kind == .room and std.mem.eql(u8, self.id, lobby_id);
    }

    pub fn clearMessages(self: *Conv, a: Allocator) void {
        for (self.messages.items) |e| e.deinit(a);
        self.messages.clearRetainingCapacity();
    }

    fn setGame(self: *Conv, a: Allocator, g: ?proto.GameInfo) !void {
        if (self.game) |old| old.deinit(a);
        self.game = null;
        if (g) |info| self.game = try Game.init(a, info);
    }

    fn deinit(self: *Conv, a: Allocator) void {
        self.clearMessages(a);
        self.messages.deinit(a);
        if (self.game) |g| g.deinit(a);
        a.free(self.id);
        a.free(self.name);
        a.free(self.color);
    }
};

pub const Peer = struct {
    name: []u8,
    color: []u8,
    pubkey: ?[32]u8,

    fn deinit(self: Peer, a: Allocator) void {
        a.free(self.name);
        a.free(self.color);
    }
};

/// Hands complete messages from the reader thread to the UI thread.
pub const NetQueue = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList([]u8) = .empty,
    head: usize = 0,

    pub fn deinit(self: *NetQueue) void {
        for (self.items.items[self.head..]) |b| self.allocator.free(b);
        self.items.deinit(self.allocator);
    }

    /// Takes ownership of `msg`, which must come from `allocator`.
    pub fn push(self: *NetQueue, msg: []u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.items.append(self.allocator, msg) catch self.allocator.free(msg);
    }

    pub fn pop(self: *NetQueue) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
            return null;
        }
        defer self.head += 1;
        return self.items.items[self.head];
    }
};

pub fn readerThread(conn: *ws.Conn, queue: *NetQueue) void {
    while (conn.running.load(.monotonic)) {
        const msg = conn.readMessage() catch break orelse break;
        queue.push(msg);
    }
    conn.running.store(false, .monotonic);
}

pub const Mode = enum { normal, user_picker, dm_request };

pub const Popup = struct {
    title: []const u8,
    message: []u8,
    until_ms: i64,
};

const PendingCreate = struct { name: []u8, secret: ?crypto.RoomSecret };
const PendingJoin = struct { room_id: []u8, secret: ?crypto.RoomSecret };
const PendingInvite = struct { room_id: []u8, token: crypto.InviteToken };

pub const App = struct {
    allocator: Allocator,
    io: std.Io,
    conn: *ws.Conn,
    queue: *NetQueue,
    identity: crypto.Identity,
    keyring: *config.Keyring,
    server_url: []const u8,
    host: []const u8,

    username: []u8,
    connected: bool = true,
    should_quit: bool = false,

    convs: std.ArrayList(Conv) = .empty,
    active: usize = 0,
    scroll: usize = 0,
    peers: std.ArrayList(Peer) = .empty,

    input_storage: [2048]u8 = undefined,
    input: zt.InputModel = undefined,
    history: std.ArrayList([]u8) = .empty,
    history_pos: ?usize = null,

    mode: Mode = .normal,
    picker_query: [64]u8 = undefined,
    picker_len: usize = 0,
    picker_sel: usize = 0,
    incoming_from: ?[]u8 = null,
    popup: ?Popup = null,

    pending_create: ?PendingCreate = null,
    pending_join: ?PendingJoin = null,
    pending_invite: ?PendingInvite = null,

    welcomed: bool = false,
    ticks: u64 = 0,
    cursor_visible: bool = true,
    frame_arena: std.heap.ArenaAllocator,
    utc_offset_s: i64 = 0,
    home: []const u8 = "",
    /// This device's recovery token for the logged-in account (hex).
    device_token: [64]u8 = @splat('0'),

    image_mode: ImageMode = .blocks,
    /// Set by CLICHAT_IMAGES or /images; skips terminal detection.
    image_mode_forced: bool = false,
    cell_w: u16 = 10,
    cell_h: u16 = 20,
    /// Images laid out by the last render (frame arena memory).
    sixel_slots: []const SixelSlot = &.{},
    sixel_sig: u64 = 0,
    sixels_on_screen: bool = false,
    /// Kitty graphics: the terminal says it supports them (TERM etc.).
    kitty_hint: bool = false,
    next_gfx_id: u32 = 0,
    kitty_slots: []const KittySlot = &.{},
    /// Images already in the terminal, with the cell size they were sent at.
    kitty_sent: std.AutoHashMapUnmanaged(u32, [2]u16) = .empty,
    /// Lines in the active log at the last render, to bound scrolling.
    log_lines: usize = 0,

    pub const Options = struct {
        allocator: Allocator,
        io: std.Io,
        conn: *ws.Conn,
        queue: *NetQueue,
        identity: crypto.Identity,
        keyring: *config.Keyring,
        server_url: []const u8,
        username: []const u8,
        utc_offset_s: i64 = 0,
        home: []const u8 = "",
        device_token: [64]u8 = @splat('0'),
        image_mode: ?ImageMode = null,
        kitty_hint: bool = false,
    };

    /// Initialises in place because `input` points into `input_storage`.
    pub fn init(self: *App, o: Options) !void {
        self.* = .{
            .allocator = o.allocator,
            .io = o.io,
            .conn = o.conn,
            .queue = o.queue,
            .identity = o.identity,
            .keyring = o.keyring,
            .server_url = o.server_url,
            .host = ws.hostOf(o.server_url),
            .username = try o.allocator.dupe(u8, o.username),
            .frame_arena = .init(o.allocator),
            .utc_offset_s = o.utc_offset_s,
            .home = o.home,
            .device_token = o.device_token,
            .kitty_hint = o.kitty_hint,
            .image_mode = o.image_mode orelse .blocks,
            .image_mode_forced = o.image_mode != null,
        };
        self.input = zt.InputModel.init(&self.input_storage);
        // The lobby always exists at index 0 so there is always an active conversation.
        _ = try self.upsertRoom(.{ .id = lobby_id, .name = lobby_id });
    }

    pub fn deinit(self: *App) void {
        const a = self.allocator;
        a.free(self.username);
        if (self.incoming_from) |s| a.free(s);
        if (self.popup) |p| a.free(p.message);
        if (self.pending_create) |p| a.free(p.name);
        if (self.pending_join) |p| a.free(p.room_id);
        if (self.pending_invite) |p| a.free(p.room_id);
        for (self.convs.items) |*c| c.deinit(a);
        self.convs.deinit(a);
        for (self.peers.items) |p| p.deinit(a);
        self.peers.deinit(a);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        self.kitty_sent.deinit(a);
        self.frame_arena.deinit();
    }

    // ---- zigtui hooks ----

    pub fn onEvent(self: *App, ev: zt.event.Event) !bool {
        switch (ev) {
            .tick => {
                self.ticks += 1;
                self.cursor_visible = (self.ticks % 14) < 8;
                self.tickPopup();
                try self.processNetwork();
            },
            .resize => {},
            .key => |k| switch (self.mode) {
                .normal => try self.handleKey(k),
                .user_picker => try self.handlePickerKey(k),
                .dm_request => try self.handleDmRequestKey(k),
            },
        }
        return !self.should_quit;
    }

    pub fn render(self: *App, frame: *zt.Frame) !void {
        _ = self.frame_arena.reset(.retain_capacity);
        try ui.render(self, self.frame_arena.allocator(), frame);
    }

    /// Main loop. Replaces zt.Terminal.run, whose pollInput returns only the
    /// first event of each read and drops the rest of the bytes (so pasted
    /// text and invite links got truncated), and which skipped ticks while
    /// keys were arriving.
    pub fn run(self: *App, term: anytype, tick_ms: i64) !void {
        try term.enter();
        defer term.leave() catch {};
        self.detectGraphics(term.writer);
        // Runs before leave(): free our images in the terminal.
        defer if (self.kitty_sent.count() > 0) term.writer.writeAll("\x1b_Ga=d,d=A,q=2\x1b\\") catch {};

        var parser: zt.event.Parser = .{};
        var size = zt.tty.terminalSize();
        var next_tick = nowMs(self.io);
        var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};

        while (!self.should_quit) {
            const now_size = zt.tty.terminalSize();
            if (now_size.width != size.width or now_size.height != size.height) {
                size = now_size;
                try term.resize(size.width, size.height);
                self.updateCellSize();
                _ = try self.onEvent(.{ .resize = size });
            }

            term.buffer.clear();
            var frame = zt.Frame.init(&term.buffer, .{ .x = 0, .y = 0, .width = term.buffer.width, .height = term.buffer.height });
            try self.render(&frame);
            try term.backend.flush(&term.buffer);
            switch (self.image_mode) {
                .sixel => try self.drawSixels(term),
                .kitty => try self.sendKittyImages(term.writer),
                else => {},
            }

            const wait: i32 = @intCast(std.math.clamp(next_tick - nowMs(self.io), 0, tick_ms));
            fds[0].revents = 0;
            if (try std.posix.poll(&fds, wait) > 0) {
                var buf: [4096]u8 = undefined;
                const n = std.posix.read(std.posix.STDIN_FILENO, &buf) catch 0;
                if (n == 0) return; // stdin closed
                for (buf[0..n]) |b| {
                    if (parser.feed(b)) |ev| _ = try self.onEvent(ev);
                }
                // A lone ESC is indistinguishable from the start of a
                // sequence until the terminal stays quiet for a moment.
                if (parser.state != .idle) {
                    fds[0].revents = 0;
                    if (try std.posix.poll(&fds, 25) == 0) {
                        parser = .{};
                        _ = try self.onEvent(.{ .key = .escape });
                    }
                }
            }
            if (nowMs(self.io) >= next_tick) {
                next_tick = nowMs(self.io) + tick_ms;
                _ = try self.onEvent(.tick);
            }
        }
    }

    // ---- graphics ----

    /// Asks the terminal for its cell size and whether it speaks sixel.
    /// Runs once in raw mode before the first frame; waits at most 300ms.
    fn detectGraphics(self: *App, out: anytype) void {
        self.updateCellSize();
        if (self.image_mode_forced) return;
        // Kitty graphics query, cell size, then DA1 (answered last).
        out.writeAll("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[16t\x1b[c") catch return;
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        const deadline = nowMs(self.io) + 300;
        var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        while (n < buf.len) {
            const left = deadline - nowMs(self.io);
            if (left <= 0) break;
            fds[0].revents = 0;
            if ((std.posix.poll(&fds, @intCast(left)) catch break) == 0) break;
            const got = std.posix.read(std.posix.STDIN_FILENO, buf[n..]) catch break;
            if (got == 0) break;
            n += got;
            // DA1 is answered last, so once it is in we have everything.
            if (image.parseTermReplies(buf[0..n]).answered) break;
        }
        const info = image.parseTermReplies(buf[0..n]);
        if (info.cell_w > 0 and info.cell_h > 0) {
            self.cell_w = info.cell_w;
            self.cell_h = info.cell_h;
        }
        // Kitty graphics need Unicode placeholder support too, which the
        // query cannot tell; trust it for kitty and Ghostty (kitty_hint).
        self.image_mode = if (info.kitty and self.kitty_hint) .kitty else if (info.sixel) .sixel else .blocks;
    }

    /// Sends images that became visible (or changed size) to the terminal.
    /// Their placeholder cells are already part of the frame.
    fn sendKittyImages(self: *App, out: anytype) !void {
        const a = self.frame_arena.allocator();
        var buf: std.Io.Writer.Allocating = .init(a);
        for (self.kitty_slots) |s| {
            const size = [2]u16{ s.cols, s.rows };
            if (self.kitty_sent.get(s.id)) |sent| {
                if (sent[0] == size[0] and sent[1] == size[1]) continue;
                try image.writeKittyDelete(&buf.writer, s.id);
            }
            try image.writeKitty(a, &buf.writer, s.img.*, s.id, s.cols, s.rows);
            try self.kitty_sent.put(self.allocator, s.id, size);
        }
        if (buf.written().len > 0) try out.writeAll(buf.written());
    }

    /// Cell size in pixels from the kernel, when the terminal reports it.
    fn updateCellSize(self: *App) void {
        var wsz: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.posix.system.ioctl(std.posix.STDOUT_FILENO, std.posix.T.IOCGWINSZ, @intFromPtr(&wsz));
        if (std.posix.errno(rc) != .SUCCESS or wsz.col == 0 or wsz.row == 0) return;
        if (wsz.xpixel >= wsz.col and wsz.ypixel >= wsz.row) {
            self.cell_w = wsz.xpixel / wsz.col;
            self.cell_h = wsz.ypixel / wsz.row;
        }
    }

    pub fn setImageMode(self: *App, mode: ImageMode) void {
        self.image_mode = mode;
        self.image_mode_forced = true;
        self.sixel_sig = 0;
    }

    /// Draws sixel images over their placeholder rows after a frame is
    /// flushed. The backend only repaints changed cells, so images survive
    /// until their layout changes; then the screen is repainted in full
    /// (clearing old pixels) and the images drawn again.
    fn drawSixels(self: *App, term: anytype) !void {
        const Place = struct { slot: usize, x: u16, y: u16, first: u32, rows: u32 };
        const a = self.frame_arena.allocator();
        const buf = &term.buffer;
        var places: std.ArrayList(Place) = .empty;

        // Popups and pickers are drawn over the log; sixels would cover them.
        if (self.mode == .normal and self.popup == null) {
            for (0..buf.height) |y| {
                for (0..buf.width) |x| {
                    const m = ui.sixelMarker(buf.cells[y * buf.width + x]) orelse continue;
                    if (m.slot >= self.sixel_slots.len) break;
                    const last = if (places.items.len > 0) &places.items[places.items.len - 1] else null;
                    if (last != null and last.?.slot == m.slot) {
                        last.?.rows = m.row + 1 - last.?.first;
                    } else {
                        try places.append(a, .{ .slot = m.slot, .x = @intCast(x), .y = @intCast(y), .first = m.row, .rows = 1 });
                    }
                    break;
                }
            }
        }

        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&.{ buf.width, buf.height, self.cell_w, self.cell_h }));
        for (places.items) |p| {
            const s = self.sixel_slots[p.slot];
            h.update(std.mem.asBytes(&.{ @intFromPtr(s.img.px.ptr), s.fit.dw, s.fit.dh, p.x, p.y, p.first, p.rows }));
        }
        const sig = h.final() | 1;
        if (sig == self.sixel_sig) return;
        self.sixel_sig = sig;

        if (self.sixels_on_screen) {
            term.invalidate();
            try term.backend.flush(&term.buffer);
        }
        self.sixels_on_screen = places.items.len > 0;
        if (places.items.len == 0) return;

        var out: std.Io.Writer.Allocating = .init(a);
        for (places.items) |p| {
            const s = self.sixel_slots[p.slot];
            const y0 = p.first * self.cell_h;
            const y1 = @min(s.fit.dh, (p.first + p.rows) * self.cell_h);
            if (y1 <= y0) continue;
            try out.writer.print("\x1b[{d};{d}H", .{ p.y + 1, p.x + 1 });
            try image.writeSixel(a, &out.writer, s.img.*, s.fit.dw, s.fit.dh, y0, y1);
        }
        try term.writer.writeAll(out.written());
    }

    // ---- conversations ----

    pub fn activeConv(self: *App) *Conv {
        return &self.convs.items[self.active];
    }

    fn roomCount(self: *const App) usize {
        var n: usize = 0;
        for (self.convs.items) |c| n += @intFromBool(c.kind == .room);
        return n;
    }

    pub fn findRoom(self: *const App, id: []const u8) ?usize {
        for (self.convs.items, 0..) |c, i| {
            if (c.kind == .room and std.ascii.eqlIgnoreCase(c.id, id)) return i;
        }
        return null;
    }

    pub fn findDm(self: *const App, name: []const u8) ?usize {
        for (self.convs.items, 0..) |c, i| {
            if (c.kind == .dm and std.ascii.eqlIgnoreCase(c.id, name)) return i;
        }
        return null;
    }

    pub fn findPeer(self: *App, name: []const u8) ?*Peer {
        for (self.peers.items) |*p| {
            if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
        }
        return null;
    }

    /// Rooms are kept before DMs so the sidebar groups them.
    fn insertConv(self: *App, conv: Conv) !usize {
        const at = if (conv.kind == .room) self.roomCount() else self.convs.items.len;
        try self.convs.insert(self.allocator, at, conv);
        if (self.convs.items.len > 1 and at <= self.active) self.active += 1;
        return at;
    }

    pub fn removeConv(self: *App, idx: usize) void {
        if (self.convs.items.len <= 1) return;
        var c = self.convs.orderedRemove(idx);
        c.deinit(self.allocator);
        if (self.active > idx or self.active >= self.convs.items.len) self.active -|= 1;
        self.scroll = 0;
    }

    fn upsertRoom(self: *App, info: proto.RoomInfo) !usize {
        const a = self.allocator;
        const idx = self.findRoom(info.id) orelse try self.insertConv(.{
            .kind = .room,
            .id = try a.dupe(u8, info.id),
            .name = try a.dupe(u8, info.name),
            .color = try a.dupe(u8, "white"),
        });
        const c = &self.convs.items[idx];
        if (!std.mem.eql(u8, c.name, info.name)) {
            a.free(c.name);
            c.name = try a.dupe(u8, info.name);
        }
        c.is_game = info.isGame();
        c.private = info.private;
        c.members = info.members;
        if (c.private and c.secret == null) c.secret = self.keyring.get(self.host, c.id);
        return idx;
    }

    pub fn openDm(self: *App, name: []const u8) !usize {
        if (self.findDm(name)) |i| return i;
        const peer = self.findPeer(name);
        return self.insertConv(.{
            .kind = .dm,
            .id = try self.allocator.dupe(u8, if (peer) |p| p.name else name),
            .name = try self.allocator.dupe(u8, if (peer) |p| p.name else name),
            .color = try self.allocator.dupe(u8, if (peer) |p| p.color else "white"),
            .pubkey = if (peer) |p| p.pubkey else null,
        });
    }

    pub fn focus(self: *App, idx: usize) void {
        if (idx >= self.convs.items.len) return;
        self.active = idx;
        self.scroll = 0;
        self.convs.items[idx].unread = false;
    }

    pub fn cycleConv(self: *App, forward: bool) void {
        const n = self.convs.items.len;
        self.focus(if (forward) (self.active + 1) % n else (self.active + n - 1) % n);
    }

    // ---- message log ----

    pub fn push(self: *App, idx: usize, kind: EntryKind, username: []const u8, color: []const u8, msg: []const u8, ts: i64) !void {
        const a = self.allocator;
        const c = &self.convs.items[idx];
        const entry = Entry{
            .kind = kind,
            .ts_ms = ts,
            .username = try a.dupe(u8, username),
            .message = try a.dupe(u8, msg),
            .color = try a.dupe(u8, color),
        };
        try c.messages.append(a, entry);
        if (c.messages.items.len > max_entries) c.messages.orderedRemove(0).deinit(a);

        if (idx == self.active) {
            if (self.scroll > 0) self.scroll += 1;
        } else if (kind == .chat or kind == .emote or kind == .image) {
            c.unread = true;
        }
    }

    /// Adds an image entry; takes ownership of img.
    fn pushImage(self: *App, idx: usize, username: []const u8, color: []const u8, img: image.Image, ts: i64) !void {
        errdefer img.deinit(self.allocator);
        const caption = try std.fmt.allocPrint(self.allocator, "image {d}x{d}", .{ img.w, img.h });
        defer self.allocator.free(caption);
        try self.push(idx, .image, username, color, caption, ts);
        const c = &self.convs.items[idx];
        self.next_gfx_id = if (self.next_gfx_id >= 0xffffff) 1 else self.next_gfx_id + 1;
        const e = &c.messages.items[c.messages.items.len - 1];
        e.image = img;
        e.gfx_id = self.next_gfx_id;
    }

    /// Pushes a decoded image, or a note saying why there is none.
    fn pushImageOr(self: *App, idx: usize, username: []const u8, color: []const u8, img: ?image.Image, why: []const u8, ts: i64) !void {
        if (img) |i| return self.pushImage(idx, username, color, i, ts);
        try self.push(idx, .chat, username, color, why, ts);
    }

    fn pushFmt(self: *App, idx: usize, kind: EntryKind, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(text);
        try self.push(idx, kind, "", "", text, nowMs(self.io));
    }

    /// System line in the active conversation.
    pub fn system(self: *App, comptime fmt: []const u8, args: anytype) !void {
        try self.pushFmt(self.active, .system, fmt, args);
    }

    pub fn fail(self: *App, comptime fmt: []const u8, args: anytype) !void {
        try self.pushFmt(self.active, .err, fmt, args);
    }

    pub fn showPopup(self: *App, title: []const u8, msg: []const u8, seconds: i64) !void {
        if (self.popup) |p| self.allocator.free(p.message);
        self.popup = .{ .title = title, .message = try self.allocator.dupe(u8, msg), .until_ms = nowMs(self.io) + seconds * 1000 };
    }

    fn tickPopup(self: *App) void {
        const p = self.popup orelse return;
        if (nowMs(self.io) >= p.until_ms) {
            self.allocator.free(p.message);
            self.popup = null;
        }
    }

    // ---- outbound ----

    pub fn send(self: *App, ev: proto.Out) !void {
        if (!self.connected) return error.NotConnected;
        try self.conn.sendJson(ev);
    }

    /// Sends user text to the active conversation, encrypting where needed.
    pub fn sendText(self: *App, text: []const u8) !void {
        const c = self.activeConv();
        switch (c.kind) {
            .room => {
                if (!c.private) return self.send(.{ .type = "chat_message", .room = c.id, .message = text });
                const secret = c.secret orelse
                    return self.fail("No key for this private room on this device - rejoin with an invite link", .{});
                const ct = try crypto.encryptRoom(self.allocator, self.io, secret.messageKey(), c.id, text);
                defer self.allocator.free(ct);
                try self.send(.{ .type = "chat_message", .room = c.id, .message = ct, .encrypted = true });
            },
            .dm => {
                const pk = c.pubkey orelse
                    return self.fail("{s} has no encryption key yet (they need to be online)", .{c.name});
                const ct = try crypto.encryptDm(self.allocator, self.io, pk, text);
                defer self.allocator.free(ct);
                try self.send(.{ .type = "dm_message", .to = c.id, .payload = ct });
                try self.push(self.active, entryKindFor(text), self.username, "white", stripEmote(text), nowMs(self.io));
            },
        }
    }

    /// Loads, shrinks and sends an image file to the active conversation.
    pub fn sendImageFile(self: *App, raw_path: []const u8) !void {
        const a = self.allocator;
        const c = self.activeConv();
        switch (c.kind) {
            .room => if (c.private and c.secret == null)
                return self.fail("No key for this private room on this device - rejoin with an invite link", .{}),
            .dm => if (c.pubkey == null)
                return self.fail("{s} has no encryption key yet (they need to be online)", .{c.name}),
        }
        const path = try expandPath(a, raw_path, self.home);
        defer a.free(path);

        const src = image.loadFile(a, self.io, path) catch |err| return self.fail("Could not load {s}: {s}", .{ path, describeImageError(err) });
        defer src.deinit(a);
        const prepared = image.prepare(a, src) catch |err| return self.fail("Could not prepare {s}: {s}", .{ path, describeImageError(err) });
        defer a.free(prepared.blob);
        var keep: ?image.Image = prepared.image;
        defer if (keep) |img| img.deinit(a);

        const c2 = self.activeConv();
        switch (c2.kind) {
            .room => {
                const body = if (c2.private)
                    try crypto.encryptRoom(a, self.io, c2.secret.?.messageKey(), c2.id, prepared.blob)
                else
                    try crypto.encodeAlloc(a, prepared.blob);
                defer a.free(body);
                // The server echoes room messages back, so no local copy.
                try self.send(.{ .type = "chat_message", .room = c2.id, .message = body, .encrypted = if (c2.private) true else null, .image = true });
            },
            .dm => {
                const ct = try crypto.encryptDm(a, self.io, c2.pubkey.?, prepared.blob);
                defer a.free(ct);
                try self.send(.{ .type = "dm_message", .to = c2.id, .payload = ct, .image = true });
                keep = null;
                try self.pushImage(self.active, self.username, "white", prepared.image, nowMs(self.io));
            },
        }
    }

    pub fn createRoom(self: *App, name: []const u8, game: bool, private: bool) !void {
        const kind: []const u8 = if (game) "game" else "chat";
        const secret: ?crypto.RoomSecret = if (private) crypto.RoomSecret.generate(self.io) else null;
        if (self.pending_create) |p| self.allocator.free(p.name);
        self.pending_create = .{ .name = try self.allocator.dupe(u8, std.mem.trimStart(u8, name, "#")), .secret = secret };
        try self.send(.{ .type = "room_create", .name = name, .kind = kind, .private = if (private) true else null });
    }

    /// Mints a fresh invite token and asks the server to register it with a
    /// lifetime; the link is printed when invite_created comes back.
    pub fn createInvite(self: *App, ttl_s: ?i64, uses: ?u32) !void {
        const c = self.activeConv();
        var token: crypto.InviteToken = undefined;
        self.io.random(&token);
        const hex = crypto.tokenHex(token);
        if (self.pending_invite) |p| self.allocator.free(p.room_id);
        self.pending_invite = .{ .room_id = try self.allocator.dupe(u8, c.id), .token = token };
        try self.send(.{ .type = "invite_create", .room = c.id, .access = &hex, .ttl = ttl_s, .uses = uses });
    }

    pub fn joinRoom(self: *App, target: []const u8) !void {
        var room_id = std.mem.trimStart(u8, target, "#");
        var secret: ?crypto.RoomSecret = null;
        var access: ?[64]u8 = null;
        if (std.mem.startsWith(u8, target, "clichat://")) {
            const inv = crypto.parseInvite(target) catch return self.fail("That invite link is malformed", .{});
            if (!std.ascii.eqlIgnoreCase(inv.host, self.host))
                return self.fail("That invite is for {s}, but you are connected to {s}", .{ inv.host, self.host });
            room_id = inv.room_id;
            secret = inv.secret;
            access = inv.accessHex();
        }
        if (self.findRoom(room_id)) |idx| {
            if (secret) |s| self.convs.items[idx].secret = s;
            self.focus(idx);
            return;
        }
        if (self.pending_join) |p| self.allocator.free(p.room_id);
        self.pending_join = .{ .room_id = try self.allocator.dupe(u8, room_id), .secret = secret };
        try self.send(.{ .type = "room_join", .room = room_id, .access = if (access) |*h| h else null });
    }

    // ---- inbound ----

    fn processNetwork(self: *App) !void {
        while (self.queue.pop()) |msg| {
            defer self.queue.allocator.free(msg);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const ev = proto.parse(arena.allocator(), msg) catch continue;
            self.handleIncoming(ev) catch |err| try self.fail("failed to handle {s}: {t}", .{ ev.type, err });
        }
        if (self.connected and !self.conn.running.load(.monotonic)) {
            self.connected = false;
            try self.showPopup(" disconnected ", "Connection to the server was lost.\nRestart clichat to reconnect.", 3600);
            try self.pushFmt(0, .err, "Connection lost", .{});
        }
    }

    fn roomIdx(self: *const App, ev: proto.In) ?usize {
        return self.findRoom(ev.room orelse lobby_id);
    }

    /// Decodes a room message body: decrypts private-room ciphertext with the
    /// locally stored key. Caller owns the result.
    fn roomText(self: *App, c: *const Conv, text: []const u8, encrypted: bool) ![]u8 {
        if (!encrypted) return self.allocator.dupe(u8, text);
        const secret = c.secret orelse return self.allocator.dupe(u8, "[encrypted - no key for this room on this device]");
        return crypto.decryptRoom(self.allocator, secret.messageKey(), c.id, text) catch
            self.allocator.dupe(u8, "[could not decrypt message]");
    }

    /// Decodes a room image body (base64, or ciphertext in private rooms).
    fn roomImage(self: *App, c: *const Conv, text: []const u8, encrypted: bool) ?image.Image {
        const a = self.allocator;
        const blob = if (encrypted) blk: {
            const secret = c.secret orelse return null;
            break :blk crypto.decryptRoom(a, secret.messageKey(), c.id, text) catch return null;
        } else crypto.decodeAlloc(a, text) catch return null;
        defer a.free(blob);
        return image.decode(a, blob) catch null;
    }

    fn pushChat(self: *App, idx: usize, user: []const u8, color: []const u8, text: []const u8, encrypted: bool, is_image: bool, ts: i64) !void {
        if (is_image) {
            if (text.len == 0) return self.push(idx, .chat, user, color, "[image - too old, no longer kept in history]", ts);
            const c = &self.convs.items[idx];
            const why = if (encrypted and c.secret == null) "[encrypted image - no key for this room on this device]" else "[image could not be decoded]";
            return self.pushImageOr(idx, user, color, self.roomImage(c, text, encrypted), why, ts);
        }
        const body = try self.roomText(&self.convs.items[idx], text, encrypted);
        defer self.allocator.free(body);
        try self.push(idx, entryKindFor(body), user, color, stripEmote(body), ts);
    }

    fn handleIncoming(self: *App, ev: proto.In) !void {
        const now = nowMs(self.io);
        const kind = ev.kind() orelse return;
        switch (kind) {
            .auth_result => {},
            .user_list => {
                for (self.peers.items) |p| p.deinit(self.allocator);
                self.peers.clearRetainingCapacity();
                for (ev.users orelse &.{}) |u| try self.upsertPeer(u.username, u.color, crypto.decodePubkey(u.pubkey));
            },
            .user_joined => {
                const name = ev.username orelse return;
                try self.upsertPeer(name, ev.color orelse "white", crypto.decodePubkey(ev.pubkey));
                if (!std.ascii.eqlIgnoreCase(name, self.username)) try self.pushFmt(0, .notice, "{s} is online", .{name});
            },
            .user_left => {
                const name = ev.username orelse return;
                for (self.peers.items, 0..) |p, i| {
                    if (!std.ascii.eqlIgnoreCase(p.name, name)) continue;
                    p.deinit(self.allocator);
                    _ = self.peers.orderedRemove(i);
                    break;
                }
                try self.pushFmt(0, .notice, "{s} went offline", .{name});
            },
            .pubkey_update => {
                const name = ev.username orelse return;
                const pk = crypto.decodePubkey(ev.pubkey);
                if (self.findPeer(name)) |p| p.pubkey = pk;
                if (self.findDm(name)) |i| self.convs.items[i].pubkey = pk;
            },
            .chat_message => {
                const idx = self.roomIdx(ev) orelse return;
                try self.pushChat(idx, ev.username orelse "?", ev.color orelse "white", ev.message orelse "", ev.encrypted orelse false, ev.image orelse false, ev.timestamp orelse now);
            },
            .room_joined => try self.onRoomJoined(ev),
            .room_update => _ = try self.upsertRoom(ev.info orelse return),
            .room_left => {
                const id = ev.room orelse return;
                const idx = self.findRoom(id) orelse return;
                const c = &self.convs.items[idx];
                if (c.private) self.keyring.remove(self.host, c.id) catch {};
                try self.pushFmt(0, .system, "You left {s}", .{c.name});
                self.removeConv(idx);
            },
            .room_list => try self.printRoomList(ev.rooms orelse &.{}),
            .room_members => {
                const idx = self.roomIdx(ev) orelse self.active;
                var out: std.Io.Writer.Allocating = .init(self.allocator);
                defer out.deinit();
                const members = ev.members orelse &.{};
                try out.writer.print("{d} members: ", .{members.len});
                for (members, 0..) |m, i| {
                    if (i > 0) try out.writer.writeAll(", ");
                    try out.writer.print("{s}{s}{s}", .{ m.username, if (m.owner) " (owner)" else "", if (m.online) " ●" else "" });
                }
                try self.push(idx, .system, "", "", out.written(), now);
            },
            .room_notice => {
                const idx = self.roomIdx(ev) orelse return;
                try self.push(idx, .notice, "", "", ev.message orelse "", ev.timestamp orelse now);
            },
            .game_state => {
                const idx = self.roomIdx(ev) orelse return;
                try self.convs.items[idx].setGame(self.allocator, ev.game);
            },
            .scores => try self.printScores(ev.message orelse "", ev.scores orelse &.{}),
            .invite_created => try self.onInviteCreated(ev),
            .invite_list => try self.printInvites(ev.invites orelse &.{}),
            .device_list => try self.printDevices(ev.message, ev.devices orelse &.{}),
            .rate_limited => try self.showPopup(" slow down ", ev.message orelse "rate limited", ev.retry_after orelse 60),
            .@"error" => {
                const idx = (if (ev.room) |r| self.findRoom(r) else null) orelse self.active;
                try self.push(idx, .err, "", "", ev.message orelse "unknown error", now);
                // A failed join/create should not leave a stale focus target behind.
                self.clearPending();
            },
            .dm_request => {
                const from = ev.from orelse return;
                if (self.incoming_from) |old| self.allocator.free(old);
                self.incoming_from = try self.allocator.dupe(u8, from);
                self.mode = .dm_request;
            },
            .dm_accept => {
                const from = ev.from orelse return;
                const idx = try self.openDm(from);
                self.focus(idx);
                try self.system("{s} accepted your DM request", .{from});
            },
            .dm_decline => try self.system("{s} declined your DM request", .{ev.from orelse "?"}),
            .dm_message => {
                const from = ev.from orelse return;
                const idx = try self.openDm(from);
                const payload = ev.payload orelse return;
                if (ev.image orelse false) {
                    const img: ?image.Image = blk: {
                        const blob = crypto.decryptDm(self.allocator, self.identity, payload) catch break :blk null;
                        defer self.allocator.free(blob);
                        break :blk image.decode(self.allocator, blob) catch null;
                    };
                    return self.pushImageOr(idx, from, ev.color orelse "white", img, "[image could not be decrypted]", ev.timestamp orelse now);
                }
                const body = crypto.decryptDm(self.allocator, self.identity, payload) catch
                    try self.allocator.dupe(u8, "[could not decrypt DM - sender may use an older client]");
                defer self.allocator.free(body);
                try self.push(idx, entryKindFor(body), from, ev.color orelse "white", stripEmote(body), ev.timestamp orelse now);
            },
        }
    }

    fn clearPending(self: *App) void {
        if (self.pending_create) |p| self.allocator.free(p.name);
        if (self.pending_join) |p| self.allocator.free(p.room_id);
        self.pending_create = null;
        self.pending_join = null;
    }

    fn onRoomJoined(self: *App, ev: proto.In) !void {
        const info = ev.info orelse return;
        const idx = try self.upsertRoom(info);
        var c = &self.convs.items[idx];
        var focus_it = false;

        if (self.pending_join) |p| {
            if (std.ascii.eqlIgnoreCase(p.room_id, info.id)) {
                if (p.secret) |s| {
                    c.secret = s;
                    try self.keyring.put(self.host, info.id, s);
                }
                self.allocator.free(p.room_id);
                self.pending_join = null;
                focus_it = true;
            }
        }
        // Match a room we asked to create. A brand-new private room has no
        // key yet, which also keeps us from grabbing an older same-name room.
        if (self.pending_create) |p| {
            const fresh = if (info.private) c.secret == null and p.secret != null else p.secret == null;
            if (fresh and std.ascii.eqlIgnoreCase(p.name, info.name)) {
                if (p.secret) |s| {
                    c.secret = s;
                    try self.keyring.put(self.host, info.id, s);
                }
                self.allocator.free(p.name);
                self.pending_create = null;
                focus_it = true;
            }
        }

        c.clearMessages(self.allocator);
        for (ev.messages orelse &.{}) |m| try self.pushChat(idx, m.username, m.color, m.message, m.encrypted, m.image, m.timestamp);
        c = &self.convs.items[idx];
        try c.setGame(self.allocator, ev.game);
        c.unread = false;

        // The lobby arrives first after login; greet below its history.
        if (!self.welcomed and c.isLobby()) {
            self.welcomed = true;
            try self.pushFmt(idx, .system, "Connected to {s} as {s}. Type /help for commands, Tab to complete.", .{ self.host, self.username });
        }

        if (focus_it) {
            self.focus(idx);
            const what = if (c.is_game) "game room" else "room";
            if (c.private) {
                try self.system("Joined private {s} {s} (end-to-end encrypted). /invite [lifetime] makes a link to share.", .{ what, c.name });
            } else {
                try self.system("Joined {s} #{s} ({d} member{s})", .{ what, c.name, c.members, plural(c.members) });
            }
            if (c.is_game and c.game == null) try self.system("Start a game: /game <ttt|c4|rps|guess>", .{});
        }
    }

    fn upsertPeer(self: *App, name: []const u8, color: []const u8, pubkey: ?[32]u8) !void {
        if (std.ascii.eqlIgnoreCase(name, self.username)) return;
        if (self.findPeer(name)) |p| {
            p.pubkey = pubkey orelse p.pubkey;
        } else {
            try self.peers.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .color = try self.allocator.dupe(u8, color),
                .pubkey = pubkey,
            });
        }
        if (self.findDm(name)) |i| {
            if (pubkey) |pk| self.convs.items[i].pubkey = pk;
        }
    }

    fn printRoomList(self: *App, rooms: []const proto.RoomInfo) !void {
        try self.system("{d} rooms (join with /join <name>):", .{rooms.len});
        for (rooms) |r| {
            try self.system("  {s} {s}{s}  {d} member{s}{s}", .{
                if (r.isGame()) "♟" else if (r.private) "◆" else "#",
                r.name,
                if (r.private) " (private)" else "",
                r.members,
                plural(r.members),
                if (r.member) "  · joined" else "",
            });
        }
    }

    fn onInviteCreated(self: *App, ev: proto.In) !void {
        const p = self.pending_invite orelse return;
        defer {
            self.allocator.free(p.room_id);
            self.pending_invite = null;
        }
        const info = ev.invite orelse return;
        const idx = self.findRoom(ev.room orelse p.room_id) orelse return;
        const c = &self.convs.items[idx];
        const secret = c.secret orelse return self.fail("This device has no key for {s}", .{c.name});
        const link = try crypto.formatInvite(self.allocator, self.host, c.id, secret, p.token);
        defer self.allocator.free(link);
        var left: [32]u8 = undefined;
        try self.pushFmt(idx, .system, "Invite {s} for {s}: expires in {s}{s}. Anyone with it can join and read the room:", .{
            info.id,
            c.name,
            fmtDuration(&left, @divTrunc(info.expires_at - nowMs(self.io), 1000)),
            if (info.max_uses == 1) ", single use" else if (info.max_uses > 1) ", limited uses" else "",
        });
        try self.pushFmt(idx, .system, "  {s}", .{link});
    }

    fn printInvites(self: *App, invites: []const proto.InviteInfo) !void {
        if (invites.len == 0) return self.system("No live invites. Make one with /invite [lifetime] [uses].", .{});
        try self.system("Live invites (revoke with /revoke <id|all>):", .{});
        const now = nowMs(self.io);
        for (invites) |i| {
            var left: [32]u8 = undefined;
            var uses: [32]u8 = undefined;
            try self.system("  {s}  by {s:<12} expires in {s:<8} used {s}", .{
                i.id,
                i.created_by,
                fmtDuration(&left, @divTrunc(i.expires_at - now, 1000)),
                if (i.max_uses > 0)
                    std.fmt.bufPrint(&uses, "{d}/{d}", .{ i.uses, i.max_uses }) catch "?"
                else
                    std.fmt.bufPrint(&uses, "{d}", .{i.uses}) catch "?",
            });
        }
    }

    fn printDevices(self: *App, msg: ?[]const u8, devices: []const proto.DeviceInfo) !void {
        if (msg) |m| try self.system("{s}", .{m});
        if (devices.len == 0) return self.system("No devices can recover {s}. Log in again on a device to add it.", .{self.username});
        try self.system("Devices that can reset {s}'s password (remove with /devices forget <id|all>):", .{self.username});
        const now = nowMs(self.io);
        for (devices) |d| {
            var added: [32]u8 = undefined;
            var used: [32]u8 = undefined;
            try self.system("  {s}  added {s} ago, last used {s} ago{s}", .{
                d.id,
                fmtDuration(&added, @divTrunc(now - d.created_at, 1000)),
                fmtDuration(&used, @divTrunc(now - d.last_used, 1000)),
                if (d.current) "  (this device)" else "",
            });
        }
    }

    fn printScores(self: *App, game: []const u8, rows: []const proto.Score) !void {
        if (rows.len == 0) return self.system("No games recorded yet{s}{s}", .{ if (game.len > 0) " for " else "", game });
        try self.system("Leaderboard{s}{s}:", .{ if (game.len > 0) " - " else "", game });
        for (rows, 1..) |r, i| {
            try self.system("  {d:>2}. {s:<16} {s:<5}  {d}W {d}L {d}D", .{ i, r.username, r.game, r.wins, r.losses, r.draws });
        }
    }

    // ---- input ----

    fn handleKey(self: *App, key: zt.event.Key) !void {
        self.cursor_visible = true;
        if (key != .up and key != .down) self.history_pos = null;
        switch (key) {
            .enter => try self.submit(),
            .tab => if (self.input.len == 0) self.cycleConv(true) else try commands.complete(self),
            .escape => if (self.input.len > 0) self.input.clear() else {
                self.scroll = 0;
            },
            .up => self.historyStep(true),
            .down => self.historyStep(false),
            .page_up => self.scrollBy(10, true),
            .page_down => self.scrollBy(10, false),
            .ctrl_up => self.scrollBy(1, true),
            .ctrl_down => self.scrollBy(1, false),
            .home => self.scrollBy(std.math.maxInt(usize), true),
            .end => self.scroll = 0,
            .left => self.input.moveLeft(),
            .right => self.input.moveRight(),
            .ctrl_left => self.wordMove(false),
            .ctrl_right => self.wordMove(true),
            .backspace => self.input.backspace(),
            .delete => self.input.delete(),
            .char => |c| _ = self.input.insertUtf8(c),
            .ctrl_char => |c| switch (c) {
                'c', 'q' => self.should_quit = true,
                'd' => if (self.input.len == 0) {
                    self.should_quit = true;
                } else self.input.delete(),
                'n' => self.cycleConv(true),
                'p' => self.cycleConv(false),
                's' => self.openPicker(),
                'a' => self.input.moveHome(),
                'e' => self.input.moveEnd(),
                'b' => self.input.moveLeft(),
                'f' => self.input.moveRight(),
                'u' => while (self.input.cursor > 0) self.input.backspace(),
                'k' => while (self.input.cursor < self.input.len) self.input.delete(),
                'w' => self.deleteWordBack(),
                else => {},
            },
        }
    }

    fn scrollBy(self: *App, amount: usize, up: bool) void {
        if (up) {
            const max = @max(self.log_lines, self.activeConv().messages.items.len) -| 1;
            self.scroll = @min(self.scroll +| amount, max);
        } else {
            self.scroll -|= amount;
        }
    }

    fn deleteWordBack(self: *App) void {
        const s = self.input.slice();
        while (self.input.cursor > 0 and s[self.input.cursor - 1] == ' ') self.input.backspace();
        while (self.input.cursor > 0 and self.input.slice()[self.input.cursor - 1] != ' ') self.input.backspace();
    }

    fn wordMove(self: *App, forward: bool) void {
        const s = self.input.slice();
        if (forward) {
            while (self.input.cursor < s.len and s[self.input.cursor] == ' ') self.input.moveRight();
            while (self.input.cursor < s.len and s[self.input.cursor] != ' ') self.input.moveRight();
        } else {
            while (self.input.cursor > 0 and s[self.input.cursor - 1] == ' ') self.input.moveLeft();
            while (self.input.cursor > 0 and s[self.input.cursor - 1] != ' ') self.input.moveLeft();
        }
    }

    pub fn setInput(self: *App, text: []const u8) void {
        self.input.clear();
        const n = @min(text.len, self.input_storage.len);
        @memcpy(self.input_storage[0..n], text[0..n]);
        self.input.len = n;
        self.input.cursor = n;
    }

    fn historyStep(self: *App, older: bool) void {
        const n = self.history.items.len;
        if (n == 0) return;
        if (older) {
            self.history_pos = if (self.history_pos) |p| p -| 1 else n - 1;
        } else {
            const p = self.history_pos orelse return;
            if (p + 1 >= n) {
                self.history_pos = null;
                self.input.clear();
                return;
            }
            self.history_pos = p + 1;
        }
        self.setInput(self.history.items[self.history_pos.?]);
    }

    fn remember(self: *App, line: []const u8) !void {
        if (self.history.items.len > 0 and std.mem.eql(u8, self.history.getLast(), line)) return;
        try self.history.append(self.allocator, try self.allocator.dupe(u8, line));
        if (self.history.items.len > max_history) self.allocator.free(self.history.orderedRemove(0));
    }

    fn submit(self: *App) !void {
        const line = std.mem.trim(u8, self.input.slice(), " \r\n\t");
        if (line.len == 0) return;
        // Copy out: commands may rewrite the input buffer.
        const owned = try self.allocator.dupe(u8, line);
        defer self.allocator.free(owned);
        self.input.clear();
        try self.remember(owned);
        self.scroll = 0;

        if (std.mem.startsWith(u8, owned, "//")) {
            // "//text" sends a message that starts with a literal slash.
            return self.sendText(owned[1..]) catch |err| try self.fail("send failed: {t}", .{err});
        }
        if (owned[0] == '/') return commands.run(self, owned[1..]);
        self.sendText(owned) catch |err| try self.fail("send failed: {t}", .{err});
    }

    // ---- user picker (Ctrl+S) ----

    fn openPicker(self: *App) void {
        self.mode = .user_picker;
        self.picker_len = 0;
        self.picker_sel = 0;
    }

    pub fn pickerQuery(self: *const App) []const u8 {
        return self.picker_query[0..self.picker_len];
    }

    /// Index into `peers` of the n-th peer matching the picker query.
    pub fn pickerMatch(self: *const App, n: usize) ?usize {
        var seen: usize = 0;
        for (self.peers.items, 0..) |p, i| {
            if (!fuzzyMatch(self.pickerQuery(), p.name)) continue;
            if (seen == n) return i;
            seen += 1;
        }
        return null;
    }

    fn handlePickerKey(self: *App, key: zt.event.Key) !void {
        switch (key) {
            .escape => self.mode = .normal,
            .up => self.picker_sel -|= 1,
            .down => if (self.pickerMatch(self.picker_sel + 1) != null) {
                self.picker_sel += 1;
            },
            .backspace => {
                self.picker_len -|= 1;
                self.picker_sel = 0;
            },
            .char => |c| if (c >= 32 and c < 127 and self.picker_len < self.picker_query.len) {
                self.picker_query[self.picker_len] = @intCast(c);
                self.picker_len += 1;
                self.picker_sel = 0;
            },
            .enter => {
                self.mode = .normal;
                const pi = self.pickerMatch(self.picker_sel) orelse return;
                const name = try self.allocator.dupe(u8, self.peers.items[pi].name);
                defer self.allocator.free(name);
                try commands.requestDm(self, name);
            },
            else => {},
        }
    }

    fn handleDmRequestKey(self: *App, key: zt.event.Key) !void {
        const from = self.incoming_from orelse {
            self.mode = .normal;
            return;
        };
        const accept = switch (key) {
            .escape => false,
            .enter => true,
            .char => |c| switch (c) {
                'y', 'Y' => true,
                'n', 'N' => false,
                else => return,
            },
            else => return,
        };
        defer {
            self.allocator.free(from);
            self.incoming_from = null;
            self.mode = .normal;
        }
        try self.send(.{ .type = if (accept) "dm_accept" else "dm_decline", .to = from });
        if (accept) self.focus(try self.openDm(from));
    }
};

// ---- helpers ----

/// Formats seconds as a short human duration like "23h59m" or "6d4h".
pub fn fmtDuration(buf: []u8, secs: i64) []const u8 {
    const s: u64 = @intCast(@max(secs, 0));
    return (if (s >= 86400)
        std.fmt.bufPrint(buf, "{d}d{d}h", .{ s / 86400, s % 86400 / 3600 })
    else if (s >= 3600)
        std.fmt.bufPrint(buf, "{d}h{d}m", .{ s / 3600, s % 3600 / 60 })
    else
        std.fmt.bufPrint(buf, "{d}m", .{(s + 59) / 60})) catch "?";
}

/// Parses "90s", "30m", "12h", "7d", "2w" (bare numbers are minutes) into seconds.
pub fn parseDuration(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    const last = text[text.len - 1];
    const mult: i64 = switch (last) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        'w' => 7 * 86400,
        '0'...'9' => 60,
        else => return null,
    };
    const digits = if (std.ascii.isDigit(last)) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(i64, digits, 10) catch return null;
    return std.math.mul(i64, n, mult) catch null;
}

test parseDuration {
    try std.testing.expectEqual(@as(?i64, 1800), parseDuration("30m"));
    try std.testing.expectEqual(@as(?i64, 7 * 86400), parseDuration("7d"));
    try std.testing.expectEqual(@as(?i64, 600), parseDuration("10"));
    try std.testing.expectEqual(@as(?i64, null), parseDuration("soon"));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("23h59m", fmtDuration(&buf, 86399));
}

/// Cleans up a path typed or dropped into the terminal: surrounding quotes,
/// file:// URLs, backslash-escaped spaces and a leading ~/.
pub fn expandPath(a: Allocator, raw: []const u8, home: []const u8) ![]u8 {
    var p = std.mem.trim(u8, raw, " \t");
    if (p.len >= 2 and (p[0] == '\'' or p[0] == '"') and p[p.len - 1] == p[0]) p = p[1 .. p.len - 1];
    if (std.mem.startsWith(u8, p, "file://")) p = p["file://".len..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (std.mem.startsWith(u8, p, "~/") and home.len > 0) {
        try out.appendSlice(a, home);
        p = p[1..];
    }
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\\' and i + 1 < p.len) i += 1;
        try out.append(a, p[i]);
    }
    return out.toOwnedSlice(a);
}

test expandPath {
    const a = std.testing.allocator;
    const p = try expandPath(a, "'~/my\\ pics/cat.png'", "/home/x");
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/x/my pics/cat.png", p);
}

fn describeImageError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "file not found",
        error.AccessDenied => "permission denied",
        error.IsDir => "that is a directory",
        error.UnsupportedFormat => "unsupported format (PNG, JPEG, GIF, BMP, TIFF, TGA, QOI and PNM work; WebP, AVIF and HEIC do not)",
        error.ImageTooLarge => "image is too large",
        error.BadImage => "the file is corrupt or not an image",
        error.StreamTooLong, error.FileTooBig => "file is too large",
        else => @errorName(err),
    };
}

pub fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn entryKindFor(text: []const u8) EntryKind {
    return if (std.mem.startsWith(u8, text, "/me ")) .emote else .chat;
}

fn stripEmote(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "/me ")) text[4..] else text;
}

pub fn fuzzyMatch(query: []const u8, target: []const u8) bool {
    var qi: usize = 0;
    for (target) |ch| {
        if (qi == query.len) break;
        if (std.ascii.toLower(query[qi]) == std.ascii.toLower(ch)) qi += 1;
    }
    return qi == query.len;
}

test fuzzyMatch {
    try std.testing.expect(fuzzyMatch("", "alice"));
    try std.testing.expect(fuzzyMatch("ae", "Alice"));
    try std.testing.expect(!fuzzyMatch("bob", "alice"));
}
