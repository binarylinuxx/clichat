const std = @import("std");
const zt = @import("zigtui");

const Identity = struct {
    secret_key: [32]u8,
    public_key: [32]u8,

    fn loadOrGenerate(allocator: std.mem.Allocator) !Identity {
        const home = std.posix.getenv("HOME") orelse ".";
        const dir = try std.fs.path.join(allocator, &.{ home, ".config", "clichat" });
        defer allocator.free(dir);
        std.fs.makeDirAbsolute(dir) catch {};

        const path = try std.fs.path.join(allocator, &.{ dir, "identity" });
        defer allocator.free(path);

        const kp = blk: {
            var file = std.fs.openFileAbsolute(path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    const keypair = std.crypto.dh.X25519.KeyPair.generate();
                    var f = try std.fs.createFileAbsolute(path, .{});
                    defer f.close();
                    f.writeAll(&keypair.secret_key) catch {};
                    break :blk keypair;
                },
                else => return err,
            };
            defer file.close();
            var buf: [32]u8 = undefined;
            const n = try file.readAll(&buf);
            if (n != 32) return error.CorruptIdentity;
            const public_key = try std.crypto.dh.X25519.recoverPublicKey(buf);
            break :blk std.crypto.dh.X25519.KeyPair{ .secret_key = buf, .public_key = public_key };
        };

        return .{ .secret_key = kp.secret_key, .public_key = kp.public_key };
    }

    fn publicB64(self: Identity, buf: *[64]u8) []const u8 {
        return std.base64.standard.Encoder.encode(buf, &self.public_key);
    }
};

fn encryptDm(allocator: std.mem.Allocator, their_pubkey: [32]u8, my_secret: [32]u8, plaintext: []const u8) ![]const u8 {
    const ephemeral = std.crypto.dh.X25519.KeyPair.generate();
    const shared = try std.crypto.dh.X25519.scalarmult(ephemeral.secret_key, their_pubkey);

    var key_input: [64]u8 = undefined;
    @memcpy(key_input[0..32], &shared);
    @memcpy(key_input[32..64], &my_secret);
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key_input[0..], &key, .{});

    var nonce: [12]u8 = undefined;
    std.crypto.random.bytes(&nonce);

    const ChaCha = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
    const ciphertext = try allocator.alloc(u8, plaintext.len);
    errdefer allocator.free(ciphertext);
    var tag: [16]u8 = undefined;

    ChaCha.encrypt(ciphertext, &tag, plaintext, "", nonce, key);

    const out_len = 32 + 12 + ciphertext.len + 16;
    const out = try allocator.alloc(u8, out_len);
    errdefer allocator.free(out);

    @memcpy(out[0..32], &ephemeral.public_key);
    @memcpy(out[32..44], &nonce);
    @memcpy(out[44 .. 44 + ciphertext.len], ciphertext);
    @memcpy(out[44 + ciphertext.len ..], &tag);

    allocator.free(ciphertext);

    const enc_buf = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(out_len));
    errdefer allocator.free(enc_buf);
    const encoded = std.base64.standard.Encoder.encode(enc_buf, out);
    allocator.free(out);

    return encoded;
}

fn decryptDm(allocator: std.mem.Allocator, identity: Identity, payload_b64: []const u8) ![]const u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \n\r\t");
    const data_len = decoder.calcSizeUpperBound(payload_b64.len) catch return error.InvalidBase64;
    var data_buf = try allocator.alloc(u8, data_len);
    defer allocator.free(data_buf);
    const actual_len = try decoder.decode(data_buf, payload_b64);
    const data = data_buf[0..actual_len];

    if (data.len < 32 + 12 + 16) return error.PayloadTooShort;

    var eph_pk: [32]u8 = undefined;
    @memcpy(&eph_pk, data[0..32]);
    var nonce: [12]u8 = undefined;
    @memcpy(&nonce, data[32..44]);
    const ciphertext = data[44 .. data.len - 16];
    var tag: [16]u8 = undefined;
    @memcpy(&tag, data[data.len - 16 ..]);

    const shared = try std.crypto.dh.X25519.scalarmult(identity.secret_key, eph_pk);

    var key_input: [64]u8 = undefined;
    @memcpy(key_input[0..32], &shared);
    @memcpy(key_input[32..64], &identity.secret_key);
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key_input[0..], &key, .{});

    const ChaCha = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
    const plaintext = try allocator.alloc(u8, ciphertext.len);
    errdefer allocator.free(plaintext);

    try ChaCha.decrypt(plaintext, ciphertext, tag, "", nonce, key);
    return plaintext;
}

const InEvent = struct {
    type: []const u8,
    success: ?bool = null,
    message: ?[]const u8 = null,
    username: ?[]const u8 = null,
    color: ?[]const u8 = null,
    timestamp: ?i64 = null,
    messages: ?[]ChatMessage = null,
    users: ?[]OnlineUserInfo = null,
    from: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
};

const ChatMessage = struct {
    username: []const u8,
    message: []const u8,
    color: []const u8,
    timestamp: i64,
};

const OnlineUserInfo = struct {
    username: []const u8,
    color: []const u8,
    pubkey: ?[]const u8 = null,
};

const OutEvent = struct {
    type: []const u8,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    message: ?[]const u8 = null,
    to: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
};

const WsConn = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    http_conn: *std.http.Client.Connection,
    allocator: std.mem.Allocator,
    write_mutex: std.Thread.Mutex = .{},
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
};

const Frame = struct {
    opcode: u8,
    payload: []u8,
};

const NetQueue = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    items: std.array_list.Managed([]u8),

    fn init(allocator: std.mem.Allocator) NetQueue {
        return .{ .allocator = allocator, .items = std.array_list.Managed([]u8).init(allocator) };
    }

    fn deinit(self: *NetQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.items.items) |b| self.allocator.free(b);
        self.items.deinit();
    }

    fn push(self: *NetQueue, payload: []const u8) void {
        const dup = self.allocator.dupe(u8, payload) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.items.append(dup) catch self.allocator.free(dup);
    }

    fn pop(self: *NetQueue) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }
};

const EntryKind = enum { chat, system, @"error" };

const ChatEntry = struct {
    kind: EntryKind,
    ts_ms: i64,
    username: []u8,
    message: []u8,
    color_name: []u8,
};

const DmConv = struct {
    username: []u8,
    color_name: []u8,
    has_key: bool,
    pubkey: ?[32]u8 = null,
    unread: bool,
    messages: std.array_list.Managed(ChatEntry),
};

const OnlineUser = struct {
    username: []u8,
    color_name: []u8,
    has_key: bool,
    pubkey: ?[32]u8 = null,
};

const ActiveConv = union(enum) {
    worldwide,
    dm: usize,
};

const Mode = enum {
    normal,
    search_popup,
    incoming_request,
};

const PopupState = struct {
    message: []u8,
    expires_at_ms: i64,
};

const App = struct {
    allocator: std.mem.Allocator,
    ws: *WsConn,
    queue: *NetQueue,
    prng: std.Random.DefaultPrng,

    username: []u8,
    server: []u8,
    connected: bool = true,
    should_quit: bool = false,

    worldwide: std.array_list.Managed(ChatEntry),
    dms: std.array_list.Managed(DmConv),
    online_users: std.array_list.Managed(OnlineUser),

    active_conv: ActiveConv = .worldwide,
    scroll_offset: usize = 0,

    input_storage: [1024]u8 = undefined,
    input: zt.InputModel,
    cursor_visible: bool = true,
    ticks: u64 = 0,

    mode: Mode = .normal,
    search_query: [128]u8 = undefined,
    search_len: usize = 0,
    search_selected: usize = 0,
    incoming_from: ?[]u8 = null,
    popup: ?PopupState = null,
    identity: Identity,

    fn init(allocator: std.mem.Allocator, ws: *WsConn, queue: *NetQueue, username: []const u8, server: []const u8) !App {
        const identity = try Identity.loadOrGenerate(allocator);
        var app = App{
            .allocator = allocator,
            .ws = ws,
            .queue = queue,
            .prng = std.Random.DefaultPrng.init(@intCast(std.time.nanoTimestamp())),
            .username = try allocator.dupe(u8, username),
            .server = try allocator.dupe(u8, server),
            .worldwide = std.array_list.Managed(ChatEntry).init(allocator),
            .dms = std.array_list.Managed(DmConv).init(allocator),
            .online_users = std.array_list.Managed(OnlineUser).init(allocator),
            .input = zt.InputModel.init(undefined),
            .identity = identity,
        };
        app.input = zt.InputModel.init(&app.input_storage);
        try app.addSystem("Connected");
        return app;
    }

    fn deinit(self: *App) void {
        self.allocator.free(self.username);
        self.allocator.free(self.server);
        if (self.incoming_from) |s| self.allocator.free(s);
        if (self.popup) |p| self.allocator.free(p.message);

        freeEntries(self.allocator, &self.worldwide);
        self.worldwide.deinit();

        for (self.dms.items) |*dm| {
            self.allocator.free(dm.username);
            self.allocator.free(dm.color_name);
            freeEntries(self.allocator, &dm.messages);
            dm.messages.deinit();
        }
        self.dms.deinit();

        for (self.online_users.items) |u| {
            self.allocator.free(u.username);
            self.allocator.free(u.color_name);
        }
        self.online_users.deinit();
    }

    pub fn onEvent(self: *App, ev: zt.event.Event) !bool {
        switch (ev) {
            .tick => {
                self.ticks += 1;
                self.cursor_visible = (self.ticks % 7) < 4;
                self.tickPopup();
                try self.processNetworkQueue();
            },
            .resize => {},
            .key => |k| switch (self.mode) {
                .normal => try self.handleNormal(k),
                .search_popup => try self.handleSearchPopup(k),
                .incoming_request => try self.handleIncomingRequest(k),
            },
        }
        return !self.should_quit;
    }

    fn handleNormal(self: *App, key: zt.event.Key) !void {
        switch (key) {
            .escape => self.should_quit = true,
            .tab => self.nextConv(),
            .page_up => self.scrollUp(10),
            .page_down => self.scrollDown(10),
            .home => self.scrollUp(std.math.maxInt(usize)),
            .end => self.scrollBottom(),
            .ctrl_up => self.scrollUp(1),
            .ctrl_down => self.scrollDown(1),
            .ctrl_char => |c| switch (c) {
                's' => self.openSearchPopup(),
                'a' => self.input.moveHome(),
                'e' => self.input.moveEnd(),
                'b' => self.input.moveLeft(),
                'f' => self.input.moveRight(),
                else => {},
            },
            .left => self.input.moveLeft(),
            .right => self.input.moveRight(),
            .backspace => self.input.backspace(),
            .delete => self.input.delete(),
            .char => |c| {
                _ = self.input.insertUtf8(c);
            },
            .enter => try self.submitInput(),
            else => {},
        }
        self.cursor_visible = true;
    }

    fn handleSearchPopup(self: *App, key: zt.event.Key) !void {
        switch (key) {
            .escape => self.mode = .normal,
            .up => self.search_selected = self.search_selected -| 1,
            .down => self.search_selected += 1,
            .backspace => {
                if (self.search_len > 0) self.search_len -= 1;
            },
            .char => |c| if (c >= 32 and c <= 126 and self.search_len < self.search_query.len) {
                self.search_query[self.search_len] = @intCast(c);
                self.search_len += 1;
            },
            .enter => {
                if (self.filteredOnlineAt(self.search_selected)) |idx| {
                    if (self.incoming_from) |s| self.allocator.free(s);
                    self.incoming_from = try self.allocator.dupe(u8, self.online_users.items[idx].username);
                    self.mode = .incoming_request;
                } else {
                    self.mode = .normal;
                }
            },
            else => {},
        }
    }

    fn handleIncomingRequest(self: *App, key: zt.event.Key) !void {
        const from = self.incoming_from orelse {
            self.mode = .normal;
            return;
        };

        switch (key) {
            .escape => {
                try self.sendEvent(.{ .type = "dm_decline", .to = from });
                self.allocator.free(from);
                self.incoming_from = null;
                self.mode = .normal;
            },
            .char => |c| switch (c) {
                'y', 'Y' => {
                    try self.sendEvent(.{ .type = "dm_accept", .to = from });
                    try self.activateDm(from);
                    self.allocator.free(from);
                    self.incoming_from = null;
                    self.mode = .normal;
                },
                'n', 'N' => {
                    try self.sendEvent(.{ .type = "dm_decline", .to = from });
                    self.allocator.free(from);
                    self.incoming_from = null;
                    self.mode = .normal;
                },
                else => {},
            },
            else => {},
        }
    }

    fn submitInput(self: *App) !void {
        const line = std.mem.trim(u8, self.input.slice(), " \r\n");
        if (line.len == 0) {
            self.input.clear();
            return;
        }

        if (std.mem.eql(u8, line, "/quit") or std.mem.eql(u8, line, "/exit")) {
            self.should_quit = true;
            return;
        }
        if (std.mem.eql(u8, line, "/help")) {
            try self.addSystem("Commands: /help /clear /server /quit  |  Tab=switch  Ctrl+S=DM");
            self.input.clear();
            return;
        }
        if (std.mem.eql(u8, line, "/clear")) {
            const target = self.activeMessages();
            freeEntries(self.allocator, target);
            target.clearRetainingCapacity();
            self.scrollBottom();
            try self.addSystem("Chat cleared");
            self.input.clear();
            return;
        }
        if (std.mem.eql(u8, line, "/server")) {
            const msg = try std.fmt.allocPrint(self.allocator, "Server: {s}", .{self.server});
            defer self.allocator.free(msg);
            try self.addSystem(msg);
            self.input.clear();
            return;
        }

        switch (self.active_conv) {
            .worldwide => {
                try self.sendEvent(.{ .type = "chat_message", .message = line });
                // We rely on the server to broadcast the message back to us.
            },
            .dm => |idx| {
                const to = self.dms.items[idx].username;
                if (self.dms.items[idx].pubkey) |their_pk| {
                    const encrypted = encryptDm(self.allocator, their_pk, self.identity.secret_key, line) catch |err| {
                        try self.addSystem(try std.fmt.allocPrint(self.allocator, "encrypt failed: {}", .{err}));
                        return;
                    };
                    defer self.allocator.free(encrypted);
                    try self.sendEvent(.{ .type = "dm_message", .to = to, .payload = encrypted });
                } else {
                    try self.sendEvent(.{ .type = "dm_message", .to = to, .payload = line });
                }
                try self.pushEntry(.{ .dm = idx }, .chat, self.username, "white", line);
                self.dms.items[idx].unread = false;
            },
        }

        self.scrollBottom();
        self.input.clear();
    }

    fn sendEvent(self: *App, ev: OutEvent) !void {
        try sendJson(self.ws, self.prng.random(), ev);
    }

    fn processNetworkQueue(self: *App) !void {
        while (self.queue.pop()) |msg| {
            defer self.allocator.free(msg);

            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const parsed = std.json.parseFromSlice(InEvent, arena.allocator(), msg, .{ .ignore_unknown_fields = true }) catch continue;
            try self.handleIncoming(parsed.value);
        }
    }

    fn handleIncoming(self: *App, ev: InEvent) !void {
        if (std.mem.eql(u8, ev.type, "history")) {
            if (ev.messages) |items| {
                for (items) |m| {
                    try self.pushEntryWithTs(.worldwide, .chat, m.username, m.color, m.message, m.timestamp);
                }
            }
            try self.addSystem("Chat history restored");
            return;
        }

        if (std.mem.eql(u8, ev.type, "user_list")) {
            try self.replaceOnlineUsers(ev.users orelse &[_]OnlineUserInfo{});
            return;
        }

        if (std.mem.eql(u8, ev.type, "chat_message")) {
            try self.pushEntryWithTs(
                .worldwide,
                .chat,
                ev.username orelse "unknown",
                ev.color orelse "white",
                ev.message orelse "",
                ev.timestamp orelse std.time.milliTimestamp(),
            );
            return;
        }

        if (std.mem.eql(u8, ev.type, "pubkey_update")) {
            const uname = ev.username orelse return;
            var pubkey: ?[32]u8 = null;
            if (ev.pubkey) |pk_b64| {
                var pk_buf: [32]u8 = undefined;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(pk_b64) catch 0;
                if (decoded_len == 32) {
                    _ = std.base64.standard.Decoder.decode(&pk_buf, pk_b64) catch {};
                    pubkey = pk_buf;
                }
            }
            for (self.online_users.items) |*u| {
                if (std.ascii.eqlIgnoreCase(u.username, uname)) {
                    u.has_key = pubkey != null;
                    u.pubkey = pubkey;
                    break;
                }
            }
            for (self.dms.items) |*dm| {
                if (std.ascii.eqlIgnoreCase(dm.username, uname)) {
                    dm.has_key = pubkey != null;
                    dm.pubkey = pubkey;
                    break;
                }
            }
            return;
        }

        if (std.mem.eql(u8, ev.type, "user_joined")) {
            const uname = ev.username orelse "unknown";
            const color = ev.color orelse "white";
            var pubkey: ?[32]u8 = null;
            if (ev.pubkey) |pk_b64| {
                var pk_buf: [32]u8 = undefined;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(pk_b64) catch 0;
                if (decoded_len == 32) {
                    _ = std.base64.standard.Decoder.decode(&pk_buf, pk_b64) catch {};
                    pubkey = pk_buf;
                }
            }
            try self.upsertOnlineUser(uname, color, pubkey != null, pubkey);
            const text = try std.fmt.allocPrint(self.allocator, "{s} joined", .{uname});
            defer self.allocator.free(text);
            try self.addSystem(text);
            return;
        }

        if (std.mem.eql(u8, ev.type, "user_left")) {
            const uname = ev.username orelse "unknown";
            self.removeOnlineUser(uname);
            const text = try std.fmt.allocPrint(self.allocator, "{s} left", .{uname});
            defer self.allocator.free(text);
            try self.addSystem(text);
            return;
        }

        if (std.mem.eql(u8, ev.type, "dm_request")) {
            if (ev.from) |from| {
                if (self.incoming_from) |old| self.allocator.free(old);
                self.incoming_from = try self.allocator.dupe(u8, from);
                self.mode = .incoming_request;
            }
            return;
        }

        if (std.mem.eql(u8, ev.type, "dm_accept")) {
            if (ev.from) |from| {
                try self.activateDm(from);
                const text = try std.fmt.allocPrint(self.allocator, "{s} accepted your DM request", .{from});
                defer self.allocator.free(text);
                try self.addSystem(text);
            }
            return;
        }

        if (std.mem.eql(u8, ev.type, "dm_decline")) {
            if (ev.from) |from| {
                const text = try std.fmt.allocPrint(self.allocator, "{s} declined your DM request", .{from});
                defer self.allocator.free(text);
                try self.addSystem(text);
            }
            return;
        }

        if (std.mem.eql(u8, ev.type, "dm_message")) {
            const from = ev.from orelse ev.username orelse "unknown";
            var pubkey: ?[32]u8 = null;
            if (ev.pubkey) |pk_b64| {
                var pk_buf: [32]u8 = undefined;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(pk_b64) catch 0;
                if (decoded_len == 32) {
                    _ = std.base64.standard.Decoder.decode(&pk_buf, pk_b64) catch {};
                    pubkey = pk_buf;
                }
            }
            const idx = try self.ensureDm(from, ev.color orelse "white", pubkey != null, pubkey);

            if (ev.payload) |payload_b64| {
                const plaintext = decryptDm(self.allocator, self.identity, payload_b64) catch |err| blk: {
                    const dbg = try std.fmt.allocPrint(self.allocator, "[decrypt failed: {} payload_len={}]", .{ err, payload_b64.len });
                    break :blk try self.allocator.dupe(u8, dbg);
                };
                defer self.allocator.free(plaintext);
                try self.pushEntryWithTs(.{ .dm = idx }, .chat, from, ev.color orelse "white", plaintext, ev.timestamp orelse std.time.milliTimestamp());
            } else if (ev.message) |msg| {
                try self.pushEntryWithTs(.{ .dm = idx }, .chat, from, ev.color orelse "white", msg, ev.timestamp orelse std.time.milliTimestamp());
            } else {
                try self.pushEntryWithTs(.{ .dm = idx }, .chat, from, ev.color orelse "white", "[empty message]", ev.timestamp orelse std.time.milliTimestamp());
            }
            return;
        }

        if (std.mem.eql(u8, ev.type, "error")) {
            const msg = ev.message orelse "unknown error";
            if (containsRateText(msg)) {
                try self.showPopup(msg, 60);
            } else {
                try self.pushEntry(.worldwide, .@"error", "error", "red", msg);
            }
            return;
        }
    }

    fn addSystem(self: *App, msg: []const u8) !void {
        try self.pushEntry(.worldwide, .system, "system", "cyan", msg);
    }

    fn pushEntry(self: *App, conv: ActiveConv, kind: EntryKind, username: []const u8, color: []const u8, msg: []const u8) !void {
        try self.pushEntryWithTs(conv, kind, username, color, msg, std.time.milliTimestamp());
    }

    fn pushEntryWithTs(self: *App, conv: ActiveConv, kind: EntryKind, username: []const u8, color: []const u8, msg: []const u8, ts: i64) !void {
        const entry = ChatEntry{
            .kind = kind,
            .ts_ms = ts,
            .username = try self.allocator.dupe(u8, username),
            .message = try self.allocator.dupe(u8, msg),
            .color_name = try self.allocator.dupe(u8, color),
        };

        const target = switch (conv) {
            .worldwide => &self.worldwide,
            .dm => |idx| &self.dms.items[idx].messages,
        };
        try target.append(entry);
        trimEntries(self.allocator, target, 500);

        switch (conv) {
            .worldwide => {
                if (self.active_conv == .worldwide and self.scroll_offset > 0) self.scroll_offset += 1;
            },
            .dm => |idx| {
                const active = switch (self.active_conv) {
                    .dm => |a| a == idx,
                    else => false,
                };
                if (active and self.scroll_offset > 0) self.scroll_offset += 1 else self.dms.items[idx].unread = true;
            },
        }
    }

    fn activeMessages(self: *App) *std.array_list.Managed(ChatEntry) {
        return switch (self.active_conv) {
            .worldwide => &self.worldwide,
            .dm => |idx| &self.dms.items[idx].messages,
        };
    }

    fn scrollUp(self: *App, amount: usize) void {
        const max = self.activeMessages().items.len -| 1;
        self.scroll_offset = @min(self.scroll_offset +| amount, max);
    }

    fn scrollDown(self: *App, amount: usize) void {
        self.scroll_offset = self.scroll_offset -| amount;
    }

    fn scrollBottom(self: *App) void {
        self.scroll_offset = 0;
    }

    fn nextConv(self: *App) void {
        self.scrollBottom();
        self.active_conv = switch (self.active_conv) {
            .worldwide => if (self.dms.items.len > 0) .{ .dm = 0 } else .worldwide,
            .dm => |idx| if (idx + 1 < self.dms.items.len) .{ .dm = idx + 1 } else .worldwide,
        };
        switch (self.active_conv) {
            .dm => |idx| self.dms.items[idx].unread = false,
            else => {},
        }
    }

    fn ensureDm(self: *App, name: []const u8, color: []const u8, has_key: bool, pubkey: ?[32]u8) !usize {
        if (std.ascii.eqlIgnoreCase(name, self.username)) return self.dms.items.len;
        for (self.dms.items, 0..) |*dm, i| {
            if (std.ascii.eqlIgnoreCase(dm.username, name)) {
                dm.has_key = dm.has_key or has_key;
                self.allocator.free(dm.color_name);
                dm.color_name = try self.allocator.dupe(u8, color);
                if (pubkey) |pk| dm.pubkey = pk;
                return i;
            }
        }

        try self.dms.append(.{
            .username = try self.allocator.dupe(u8, name),
            .color_name = try self.allocator.dupe(u8, color),
            .has_key = has_key,
            .pubkey = pubkey,
            .unread = false,
            .messages = std.array_list.Managed(ChatEntry).init(self.allocator),
        });
        return self.dms.items.len - 1;
    }

    fn activateDm(self: *App, name: []const u8) !void {
        const idx = try self.ensureDm(name, "white", false, null);
        self.active_conv = .{ .dm = idx };
        self.dms.items[idx].unread = false;
        self.scrollBottom();
    }

    fn openSearchPopup(self: *App) void {
        self.mode = .search_popup;
        self.search_len = 0;
        self.search_selected = 0;
    }

    fn filteredOnlineAt(self: *App, selected: usize) ?usize {
        var seen: usize = 0;
        for (self.online_users.items, 0..) |u, i| {
            if (std.ascii.eqlIgnoreCase(u.username, self.username)) continue;
            if (!fuzzyMatch(self.search_query[0..self.search_len], u.username)) continue;
            if (seen == selected) return i;
            seen += 1;
        }
        return null;
    }

    fn replaceOnlineUsers(self: *App, users: []const OnlineUserInfo) !void {
        for (self.online_users.items) |u| {
            self.allocator.free(u.username);
            self.allocator.free(u.color_name);
        }
        self.online_users.clearRetainingCapacity();

        for (users) |u| {
            if (std.ascii.eqlIgnoreCase(u.username, self.username)) continue;
            var pubkey: ?[32]u8 = null;
            if (u.pubkey) |pk_b64| {
                var pk_buf: [32]u8 = undefined;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(pk_b64) catch 0;
                if (decoded_len == 32) {
                    _ = std.base64.standard.Decoder.decode(&pk_buf, pk_b64) catch {};
                    pubkey = pk_buf;
                }
            }
            try self.online_users.append(.{
                .username = try self.allocator.dupe(u8, u.username),
                .color_name = try self.allocator.dupe(u8, u.color),
                .has_key = pubkey != null,
                .pubkey = pubkey,
            });
            _ = try self.ensureDm(u.username, u.color, pubkey != null, pubkey);
        }
    }

    fn upsertOnlineUser(self: *App, username: []const u8, color: []const u8, has_key: bool, pubkey: ?[32]u8) !void {
        if (std.ascii.eqlIgnoreCase(username, self.username)) return;
        for (self.online_users.items) |*u| {
            if (std.ascii.eqlIgnoreCase(u.username, username)) {
                self.allocator.free(u.color_name);
                u.color_name = try self.allocator.dupe(u8, color);
                u.has_key = has_key;
                u.pubkey = pubkey;
                _ = try self.ensureDm(username, color, has_key, pubkey);
                return;
            }
        }

        try self.online_users.append(.{
            .username = try self.allocator.dupe(u8, username),
            .color_name = try self.allocator.dupe(u8, color),
            .has_key = has_key,
            .pubkey = pubkey,
        });
        _ = try self.ensureDm(username, color, has_key, pubkey);
    }

    fn removeOnlineUser(self: *App, username: []const u8) void {
        var i: usize = 0;
        while (i < self.online_users.items.len) : (i += 1) {
            if (!std.ascii.eqlIgnoreCase(self.online_users.items[i].username, username)) continue;
            self.allocator.free(self.online_users.items[i].username);
            self.allocator.free(self.online_users.items[i].color_name);
            _ = self.online_users.orderedRemove(i);
            break;
        }
    }

    fn showPopup(self: *App, msg: []const u8, seconds: i64) !void {
        if (self.popup) |p| self.allocator.free(p.message);
        self.popup = .{
            .message = try self.allocator.dupe(u8, msg),
            .expires_at_ms = std.time.milliTimestamp() + seconds * 1000,
        };
    }

    fn tickPopup(self: *App) void {
        if (self.popup) |p| {
            if (std.time.milliTimestamp() >= p.expires_at_ms) {
                self.allocator.free(p.message);
                self.popup = null;
            }
        }
    }

    pub fn render(self: *App, frame: *zt.Frame) !void {
        fillArea(frame, frame.area, .{ .bg = rgb(0, 0, 0) });

        const allocator = std.heap.page_allocator;
        const outer = try zt.split(allocator, frame.area, .vertical, &[_]zt.Constraint{ .{ .length = 5 }, .{ .fill = 1 }, .{ .length = 4 } });
        defer allocator.free(outer);
        const middle = try zt.split(allocator, outer[1], .horizontal, &[_]zt.Constraint{ .{ .length = 22 }, .{ .fill = 1 } });
        defer allocator.free(middle);

        try self.renderHeader(frame, outer[0]);
        try self.renderSidebar(frame, middle[0]);
        try self.renderMessages(frame, middle[1]);
        try self.renderFooter(frame, outer[2]);

        if (self.mode == .search_popup) try self.renderSearchPopup(frame, frame.area);
        if (self.mode == .incoming_request) try self.renderIncomingPopup(frame, frame.area);
        if (self.popup != null) try self.renderRatePopup(frame, frame.area);
    }

    fn renderHeader(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        var buf: [320]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, " ◆ CLI CHAT\n  user: {s}   {s}\n  server: {s}", .{ self.username, if (self.connected) "ONLINE" else "OFFLINE", self.server });

        const p = zt.widgets.Paragraph{
            .text = body,
            .style = .{ .fg = .white, .bg = rgb(10, 10, 10) },
            .block = .{ .title = " ◈ zig-clichat ◈ ", .border_set = zt.widgets.BorderSet.rounded(), .style = .{ .fg = rgb(50, 50, 50), .bg = rgb(10, 10, 10) } },
            .wrap = true,
        };
        frame.renderWidget(p, area);
    }

    fn renderSidebar(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        var entries = try std.heap.page_allocator.alloc(zt.widgets.NavEntry, self.dms.items.len + 1);
        defer std.heap.page_allocator.free(entries);

        entries[0] = .{ .label = "#worldwide", .active = self.active_conv == .worldwide, .style = .{ .fg = .bright_white, .bg = rgb(8, 8, 8) } };
        for (self.dms.items, 0..) |dm, i| {
            const active = switch (self.active_conv) {
                .dm => |idx| idx == i,
                else => false,
            };
            var is_online = false;
            for (self.online_users.items) |u| {
                if (std.ascii.eqlIgnoreCase(u.username, dm.username)) {
                    is_online = true;
                    break;
                }
            }
            entries[i + 1] = .{
                .label = dm.username,
                .style = .{ .fg = colorFromName(dm.color_name), .bg = rgb(8, 8, 8) },
                .active = active,
                .unread = dm.unread,
                .online = is_online,
            };
        }

        const nav = zt.widgets.NavList{
            .title = " channels",
            .entries = entries,
            .style = .{ .fg = .bright_black, .bg = rgb(8, 8, 8) },
            .block = .{ .title = " nav ", .border_set = zt.widgets.BorderSet.rounded(), .style = .{ .fg = rgb(40, 40, 40), .bg = rgb(8, 8, 8) } },
        };
        frame.renderWidget(nav, area);
    }

    fn renderMessages(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        var scratch: [128 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const a = fba.allocator();
        const lines = self.buildStyledLines(a) catch &[_]zt.text.Line{};

        var hint_buf: [64]u8 = undefined;
        const hint = if (self.scroll_offset > 0)
            std.fmt.bufPrint(&hint_buf, " ↑{d}  PgUp/PgDn ", .{self.scroll_offset}) catch " PgUp/PgDn "
        else
            " end  PgUp/PgDn ";

        const title = switch (self.active_conv) {
            .worldwide => " #worldwide ",
            .dm => |idx| self.dms.items[idx].username,
        };

        const log = zt.widgets.LogView{
            .lines = lines,
            .scroll_offset = self.scroll_offset,
            .base_style = .{ .bg = rgb(20, 18, 16) },
            .block = .{ .title = title, .title_bottom = hint, .border_set = zt.widgets.BorderSet.rounded(), .style = .{ .fg = rgb(40, 40, 40), .bg = rgb(20, 18, 16) } },
            .show_scrollbar = true,
        };
        frame.renderWidget(log, area);
    }

    fn renderFooter(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        const hints = switch (self.active_conv) {
            .worldwide => " /help /clear /server /quit    Tab=switch",
            .dm => " [DM mode] Tab=switch Esc=quit",
        };
        const split = zt.split(std.heap.page_allocator, area, .vertical, &[_]zt.Constraint{ .{ .length = 1 }, .{ .fill = 1 } }) catch return;
        defer std.heap.page_allocator.free(split);

        frame.renderWidget(zt.widgets.Paragraph{ .text = hints, .style = .{ .fg = rgb(80, 80, 80), .bg = rgb(10, 10, 10) } }, split[0]);
        frame.renderWidget(zt.widgets.Input{
            .value = self.input.slice(),
            .cursor = self.input.cursor,
            .show_cursor = self.cursor_visible,
            .prompt = "chat> ",
            .placeholder = "enter message...",
            .style = .{ .fg = .white, .bg = rgb(10, 10, 10) },
            .placeholder_style = .{ .fg = rgb(80, 80, 80), .bg = rgb(10, 10, 10) },
            .block = .{ .title = " input ", .border_set = zt.widgets.BorderSet.rounded(), .style = .{ .fg = rgb(50, 50, 50), .bg = rgb(10, 10, 10) } },
        }, split[1]);
    }

    fn renderSearchPopup(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        var buf: [2048]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        const w = fbs.writer();
        try w.print("$ {s}\n\n", .{self.search_query[0..self.search_len]});

        var shown: usize = 0;
        for (self.online_users.items) |u| {
            if (std.ascii.eqlIgnoreCase(u.username, self.username)) continue;
            if (!fuzzyMatch(self.search_query[0..self.search_len], u.username)) continue;
            const marker = if (shown == self.search_selected) "▶" else " ";
            try w.print(" {s} {s}\n", .{ marker, u.username });
            shown += 1;
            if (shown >= 8) break;
        }
        if (shown == 0) try w.writeAll("  no users found\n");

        frame.renderWidget(zt.widgets.Popup{
            .title = " find user  Esc=cancel  Enter=request ",
            .text = fbs.getWritten(),
            .width = 44,
            .height = 12,
            .style = .{ .fg = .white, .bg = rgb(15, 15, 15) },
            .block_style = .{ .fg = rgb(80, 80, 80), .bg = rgb(15, 15, 15) },
            .border_set = zt.widgets.BorderSet.rounded(),
        }, area);
    }

    fn renderIncomingPopup(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        const from = self.incoming_from orelse return;
        var buf: [256]u8 = undefined;
        const txt = std.fmt.bufPrint(&buf, "{s} wants to DM you\n\n [Y] accept    [N] decline", .{from}) catch return;
        frame.renderWidget(zt.widgets.Popup{
            .title = " incoming DM request ",
            .text = txt,
            .width = 48,
            .height = 7,
            .style = .{ .fg = .white, .bg = rgb(15, 15, 15) },
            .block_style = .{ .fg = rgb(80, 80, 80), .bg = rgb(15, 15, 15) },
            .border_set = zt.widgets.BorderSet.rounded(),
        }, area);
    }

    fn renderRatePopup(self: *App, frame: *zt.Frame, area: zt.Rect) !void {
        const p = self.popup orelse return;
        const rem = @max(@as(i64, 0), @divTrunc(p.expires_at_ms - std.time.milliTimestamp(), 1000));
        var buf: [512]u8 = undefined;
        const txt = std.fmt.bufPrint(&buf, "{s}\n\nresets in {d}s", .{ p.message, rem }) catch return;
        frame.renderWidget(zt.widgets.Popup{
            .title = " rate limit ",
            .text = txt,
            .width = area.width -| 4,
            .height = 7,
            .style = .{ .fg = .black, .bg = rgb(255, 140, 0) },
            .block_style = .{ .fg = .black, .bg = rgb(255, 140, 0) },
            .border_set = zt.widgets.BorderSet.rounded(),
        }, area);
    }

    fn buildStyledLines(self: *App, allocator: std.mem.Allocator) ![]zt.text.Line {
        const src = self.activeMessages().items;
        var out = try allocator.alloc(zt.text.Line, src.len);
        for (src, 0..) |e, i| {
            switch (e.kind) {
                .chat => {
                    const ts = try std.fmt.allocPrint(allocator, " {f} ", .{fmtTime(e.ts_ms)});
                    const tail = try std.fmt.allocPrint(allocator, " › {s}", .{e.message});
                    var spans = try allocator.alloc(zt.text.Span, 4);
                    spans[0] = .{ .content = ts, .style = .{ .fg = rgb(80, 80, 80), .bg = rgb(18, 18, 18) } };
                    spans[1] = .{ .content = " ", .style = .{} };
                    spans[2] = .{ .content = e.username, .style = .{ .fg = colorFromName(e.color_name), .modifier = .{ .bold = true } } };
                    spans[3] = .{ .content = tail, .style = .{} };
                    out[i] = .{ .spans = spans };
                },
                .system => {
                    var spans = try allocator.alloc(zt.text.Span, 2);
                    spans[0] = .{ .content = " ◆ ", .style = .{ .fg = .black, .bg = .cyan } };
                    spans[1] = .{ .content = e.message, .style = .{ .fg = .cyan } };
                    out[i] = .{ .spans = spans };
                },
                .@"error" => {
                    var spans = try allocator.alloc(zt.text.Span, 2);
                    spans[0] = .{ .content = " ✕ ", .style = .{ .fg = .white, .bg = .red } };
                    spans[1] = .{ .content = e.message, .style = .{ .fg = .bright_red } };
                    out[i] = .{ .spans = spans };
                },
            }
        }
        return out;
    }
};

fn trimEntries(allocator: std.mem.Allocator, list: *std.array_list.Managed(ChatEntry), max_len: usize) void {
    while (list.items.len > max_len) {
        const old = list.orderedRemove(0);
        allocator.free(old.username);
        allocator.free(old.message);
        allocator.free(old.color_name);
    }
}

fn freeEntries(allocator: std.mem.Allocator, list: *std.array_list.Managed(ChatEntry)) void {
    for (list.items) |e| {
        allocator.free(e.username);
        allocator.free(e.message);
        allocator.free(e.color_name);
    }
}

fn containsRateText(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "calm down") != null or std.mem.indexOf(u8, s, "60") != null;
}

fn colorFromName(name: []const u8) zt.Color {
    if (std.ascii.eqlIgnoreCase(name, "red")) return .red;
    if (std.ascii.eqlIgnoreCase(name, "green")) return .green;
    if (std.ascii.eqlIgnoreCase(name, "yellow")) return .yellow;
    if (std.ascii.eqlIgnoreCase(name, "blue")) return .blue;
    if (std.ascii.eqlIgnoreCase(name, "magenta")) return .magenta;
    if (std.ascii.eqlIgnoreCase(name, "cyan")) return .cyan;
    if (std.ascii.eqlIgnoreCase(name, "brightRed")) return .bright_red;
    if (std.ascii.eqlIgnoreCase(name, "brightGreen")) return .bright_green;
    if (std.ascii.eqlIgnoreCase(name, "brightYellow")) return .bright_yellow;
    if (std.ascii.eqlIgnoreCase(name, "brightBlue")) return .bright_blue;
    if (std.ascii.eqlIgnoreCase(name, "brightMagenta")) return .bright_magenta;
    if (std.ascii.eqlIgnoreCase(name, "brightCyan")) return .bright_cyan;
    return .white;
}

fn fuzzyMatch(query: []const u8, target: []const u8) bool {
    if (query.len == 0) return true;
    var qi: usize = 0;
    var ti: usize = 0;
    while (ti < target.len and qi < query.len) : (ti += 1) {
        if (std.ascii.toLower(query[qi]) == std.ascii.toLower(target[ti])) qi += 1;
    }
    return qi == query.len;
}

const TimeFmt = struct {
    ts_ms: i64,
    pub fn format(self: TimeFmt, writer: anytype) !void {
        const seconds = @divTrunc(self.ts_ms, 1000);
        const day_seconds: u32 = @intCast(@mod(seconds, 86400));
        const hours = day_seconds / 3600;
        const minutes = (day_seconds % 3600) / 60;
        const secs = day_seconds % 60;
        try writer.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs });
    }
};

fn fmtTime(ts_ms: i64) TimeFmt {
    return .{ .ts_ms = ts_ms };
}

fn fillArea(frame: *zt.Frame, area: zt.Rect, style: zt.Style) void {
    var y = area.y;
    while (y < area.y + area.height) : (y += 1) {
        var x = area.x;
        while (x < area.x + area.width) : (x += 1) {
            frame.buffer.setSymbol(x, y, ' ', style);
        }
    }
}

fn rgb(r: u8, g: u8, b: u8) zt.Color {
    return .{ .rgb = .{ .r = r, .g = g, .b = b } };
}

fn prompt(allocator: std.mem.Allocator, label: []const u8) ![]u8 {
    const stdout = std.fs.File.stdout().deprecatedWriter();
    const stdin = std.fs.File.stdin().deprecatedReader();
    try stdout.writeAll(label);
    const maybe = try stdin.readUntilDelimiterOrEofAlloc(allocator, '\n', 4096);
    if (maybe == null) return allocator.dupe(u8, "");
    const line = maybe.?;
    defer allocator.free(line);
    return allocator.dupe(u8, std.mem.trim(u8, line, " \r\n"));
}

fn toWsUrl(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var base = raw;
    if (base.len == 0) base = "https://chat.zapzig.org";

    var normalized = std.array_list.Managed(u8).init(allocator);
    defer normalized.deinit();
    if (std.mem.indexOf(u8, base, "://") == null) try normalized.appendSlice("https://");
    try normalized.appendSlice(base);

    var out = normalized.items;
    if (std.mem.startsWith(u8, out, "https://")) {
        out = try std.mem.concat(allocator, u8, &.{ "wss://", out[8..] });
    } else if (std.mem.startsWith(u8, out, "http://")) {
        out = try std.mem.concat(allocator, u8, &.{ "ws://", out[7..] });
    } else {
        out = try allocator.dupe(u8, out);
    }

    if (!std.mem.endsWith(u8, out, "/ws")) {
        const sep = if (std.mem.endsWith(u8, out, "/")) "ws" else "/ws";
        const with_path = try std.mem.concat(allocator, u8, &.{ out, sep });
        allocator.free(out);
        out = with_path;
    }
    return out;
}

fn appendJsonEscaped(list: *std.array_list.Managed(u8), value: []const u8) !void {
    for (value) |c| switch (c) {
        '"' => try list.appendSlice("\\\""),
        '\\' => try list.appendSlice("\\\\"),
        '\n' => try list.appendSlice("\\n"),
        '\r' => try list.appendSlice("\\r"),
        '\t' => try list.appendSlice("\\t"),
        else => try list.append(c),
    };
}

fn sendJson(conn: *WsConn, random: std.Random, ev: OutEvent) !void {
    var list = std.array_list.Managed(u8).init(conn.allocator);
    defer list.deinit();

    try list.appendSlice("{\"type\":\"");
    try appendJsonEscaped(&list, ev.type);
    try list.appendSlice("\"");

    if (ev.username) |v| {
        try list.appendSlice(",\"username\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    if (ev.password) |v| {
        try list.appendSlice(",\"password\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    if (ev.message) |v| {
        try list.appendSlice(",\"message\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    if (ev.to) |v| {
        try list.appendSlice(",\"to\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    if (ev.payload) |v| {
        try list.appendSlice(",\"payload\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    if (ev.pubkey) |v| {
        try list.appendSlice(",\"pubkey\":\"");
        try appendJsonEscaped(&list, v);
        try list.appendSlice("\"");
    }
    try list.appendSlice("}");
    try writeClientFrame(conn, 0x1, list.items, random);
}

fn writeClientFrame(conn: *WsConn, opcode: u8, payload: []const u8, random: std.Random) !void {
    conn.write_mutex.lock();
    defer conn.write_mutex.unlock();

    try conn.writer.writeByte(0x80 | (opcode & 0x0f));
    if (payload.len <= 125) {
        try conn.writer.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 65535) {
        try conn.writer.writeByte(0x80 | 126);
        try conn.writer.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try conn.writer.writeByte(0x80 | 127);
        try conn.writer.writeInt(u64, @intCast(payload.len), .big);
    }

    var mask: [4]u8 = undefined;
    random.bytes(&mask);
    try conn.writer.writeAll(&mask);

    var masked = try conn.allocator.alloc(u8, payload.len);
    defer conn.allocator.free(masked);
    for (payload, 0..) |b, i| masked[i] = b ^ mask[i % 4];
    try conn.writer.writeAll(masked);
    try conn.http_conn.flush();
}

fn readServerFrame(conn: *WsConn) !Frame {
    const h = try conn.reader.takeArray(2);
    const b0 = h[0];
    const b1 = h[1];
    const opcode = b0 & 0x0f;
    const masked = (b1 & 0x80) != 0;

    var len: usize = b1 & 0x7f;
    if (len == 126) len = try conn.reader.takeInt(u16, .big) else if (len == 127) len = @intCast(try conn.reader.takeInt(u64, .big));

    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) mask = (try conn.reader.takeArray(4)).*;

    const payload = try conn.allocator.alloc(u8, len);
    errdefer conn.allocator.free(payload);
    try conn.reader.readSliceAll(payload);
    if (masked) {
        for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
    }
    return .{ .opcode = opcode, .payload = payload };
}

fn connectWebSocket(allocator: std.mem.Allocator, ws_url: []const u8, random: std.Random) !struct {
    client: std.http.Client,
    request: std.http.Client.Request,
    conn: WsConn,
} {
    var client: std.http.Client = .{ .allocator = allocator };
    const uri = try std.Uri.parse(ws_url);

    var key_raw: [16]u8 = undefined;
    random.bytes(&key_raw);
    var key_b64: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

    const extra_headers = [_]std.http.Header{
        .{ .name = "upgrade", .value = "websocket" },
        .{ .name = "sec-websocket-version", .value = "13" },
        .{ .name = "sec-websocket-key", .value = &key_b64 },
    };

    var req = try client.request(.GET, uri, .{
        .headers = .{
            .connection = .{ .override = "Upgrade" },
            .user_agent = .{ .override = "zig-clichat/0.2" },
            .accept_encoding = .omit,
        },
        .extra_headers = &extra_headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });

    try req.sendBodiless();
    const resp = try req.receiveHead(&[_]u8{});
    if (resp.head.status != .switching_protocols) return error.WebSocketUpgradeFailed;
    const c = req.connection orelse return error.NoConnection;

    return .{
        .client = client,
        .request = req,
        .conn = .{
            .reader = c.reader(),
            .writer = c.writer(),
            .http_conn = c,
            .allocator = allocator,
        },
    };
}

fn waitAuth(conn: *WsConn) ![]u8 {
    const start_ms = std.time.milliTimestamp();
    while (true) {
        if (std.time.milliTimestamp() - start_ms > 15_000) return error.AuthTimeout;
        const frame = try readServerFrame(conn);
        if (frame.opcode != 0x1) {
            conn.allocator.free(frame.payload);
            continue;
        }
        defer conn.allocator.free(frame.payload);

        var arena = std.heap.ArenaAllocator.init(conn.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(InEvent, arena.allocator(), frame.payload, .{ .ignore_unknown_fields = true }) catch continue;
        const ev = parsed.value;
        if (!std.mem.eql(u8, ev.type, "auth_result")) continue;
        if (!(ev.success orelse false)) return error.AuthFailed;
        return conn.allocator.dupe(u8, ev.username orelse "unknown");
    }
}

fn readerThread(conn: *WsConn, queue: *NetQueue) void {
    var prng = std.Random.DefaultPrng.init(@intCast(std.time.nanoTimestamp()));
    const random = prng.random();

    while (conn.running.load(.monotonic)) {
        const frame = readServerFrame(conn) catch {
            conn.running.store(false, .monotonic);
            break;
        };

        switch (frame.opcode) {
            0x1 => {
                queue.push(frame.payload);
                conn.allocator.free(frame.payload);
            },
            0x8 => {
                conn.allocator.free(frame.payload);
                conn.running.store(false, .monotonic);
                break;
            },
            0x9 => {
                writeClientFrame(conn, 0xA, frame.payload, random) catch {};
                conn.allocator.free(frame.payload);
            },
            else => conn.allocator.free(frame.payload),
        }
    }
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const server_input = try prompt(allocator, "Enter server URL (default https://chat.zapzig.org): ");
    defer allocator.free(server_input);
    const ws_url = try toWsUrl(allocator, server_input);
    defer allocator.free(ws_url);

    const has_account_raw = try prompt(allocator, "Do you have an account? (y/n): ");
    defer allocator.free(has_account_raw);
    const has_account = has_account_raw.len > 0 and (has_account_raw[0] == 'y' or has_account_raw[0] == 'Y');

    const username_in = try prompt(allocator, "Input your Name: ");
    defer allocator.free(username_in);
    const password = try prompt(allocator, "Input your Password: ");
    defer allocator.free(password);

    var prng = std.Random.DefaultPrng.init(@intCast(std.time.nanoTimestamp()));
    const random = prng.random();

    var ws = try connectWebSocket(allocator, ws_url, random);
    // Intentionally skip request/client teardown in this process-scoped TUI path
    // due to stdlib websocket-upgrade deinit instability in Zig 0.15.2.
    _ = &ws;

    var identity = try Identity.loadOrGenerate(allocator);
    var pubkey_buf: [64]u8 = undefined;
    const pubkey_b64 = identity.publicB64(&pubkey_buf);

    try sendJson(&ws.conn, random, .{
        .type = if (has_account) "auth_login" else "auth_register",
        .username = username_in,
        .password = password,
    });
    const authed_user = waitAuth(&ws.conn) catch |err| blk: {
        if (!has_account and err == error.AuthFailed) {
            // If registration failed (likely already exists), try login with same creds.
            try sendJson(&ws.conn, random, .{
                .type = "auth_login",
                .username = username_in,
                .password = password,
            });
            break :blk try waitAuth(&ws.conn);
        }
        return err;
    };
    defer allocator.free(authed_user);

    try sendJson(&ws.conn, random, .{
        .type = "pubkey_announce",
        .pubkey = pubkey_b64,
    });

    var queue = NetQueue.init(allocator);
    defer queue.deinit();

    var thread = try std.Thread.spawn(.{}, readerThread, .{ &ws.conn, &queue });
    defer thread.join();

    const writer = std.fs.File.stdout().deprecatedWriter();
    var term = try zt.Terminal(@TypeOf(writer)).init(allocator, writer, 100, 34);
    defer term.deinit();

    var app = try App.init(allocator, &ws.conn, &queue, authed_user, ws_url);
    app.input = zt.InputModel.init(&app.input_storage);
    defer app.deinit();

    const run_res = term.run(&app, .{ .tick_ms = 50 });
    ws.conn.running.store(false, .monotonic);
    _ = writeClientFrame(&ws.conn, 0x8, "", random) catch {};
    try run_res;
}
