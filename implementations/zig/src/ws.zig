//! Minimal websocket client on top of std.http.Client (RFC 6455, client side).

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

const max_message_len = 16 * 1024 * 1024;

pub const Conn = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    http_conn: *std.http.Client.Connection,
    write_mutex: std.Io.Mutex = .init,
    prng_mutex: std.Io.Mutex = .init,
    prng: std.Random.DefaultPrng,
    running: std.atomic.Value(bool) = .init(true),

    pub fn writeFrame(self: *Conn, opcode: Opcode, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        {
            self.prng_mutex.lockUncancelable(self.io);
            defer self.prng_mutex.unlock(self.io);
            self.prng.random().bytes(&mask);
        }

        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);

        const w = self.writer;
        try w.writeByte(0x80 | @as(u8, @intFromEnum(opcode)));
        if (payload.len <= 125) {
            try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= 65535) {
            try w.writeByte(0x80 | 126);
            try w.writeInt(u16, @intCast(payload.len), .big);
        } else {
            try w.writeByte(0x80 | 127);
            try w.writeInt(u64, payload.len, .big);
        }
        try w.writeAll(&mask);

        var chunk: [1024]u8 = undefined;
        var off: usize = 0;
        while (off < payload.len) {
            const n = @min(chunk.len, payload.len - off);
            for (payload[off..][0..n], chunk[0..n], off..) |b, *o, i| o.* = b ^ mask[i % 4];
            try w.writeAll(chunk[0..n]);
            off += n;
        }
        try self.http_conn.flush();
    }

    /// Serialises `value` as JSON (null optionals omitted) and sends it as a text frame.
    pub fn sendJson(self: *Conn, value: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, value, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(json);
        try self.writeFrame(.text, json);
    }

    pub fn close(self: *Conn) void {
        self.running.store(false, .monotonic);
        self.writeFrame(.close, "") catch {};
    }

    const Frame = struct { fin: bool, opcode: Opcode, payload: []u8 };

    fn readFrame(self: *Conn) !Frame {
        const h = try self.reader.takeArray(2);
        const fin = (h[0] & 0x80) != 0;
        const opcode: Opcode = @enumFromInt(@as(u4, @truncate(h[0])));
        const masked = (h[1] & 0x80) != 0;

        var len: u64 = h[1] & 0x7f;
        if (len == 126) len = try self.reader.takeInt(u16, .big) else if (len == 127) len = try self.reader.takeInt(u64, .big);
        if (len > max_message_len) return error.FrameTooLarge;

        var mask: [4]u8 = .{ 0, 0, 0, 0 };
        if (masked) mask = (try self.reader.takeArray(4)).*;

        const payload = try self.allocator.alloc(u8, @intCast(len));
        errdefer self.allocator.free(payload);
        try self.reader.readSliceAll(payload);
        if (masked) for (payload, 0..) |*b, i| {
            b.* ^= mask[i % 4];
        };
        return .{ .fin = fin, .opcode = opcode, .payload = payload };
    }

    /// Reads the next complete text message, reassembling fragments and
    /// answering pings along the way. Returns null when the peer closes.
    /// Caller owns the returned slice.
    pub fn readMessage(self: *Conn) !?[]u8 {
        var assembled: std.ArrayList(u8) = .empty;
        defer assembled.deinit(self.allocator);
        var in_message = false;

        while (true) {
            const frame = try self.readFrame();
            defer self.allocator.free(frame.payload);
            switch (frame.opcode) {
                .ping => self.writeFrame(.pong, frame.payload) catch {},
                .pong => {},
                .close => return null,
                .text, .binary, .continuation => {
                    if (frame.opcode == .continuation and !in_message) continue;
                    if (frame.opcode != .continuation) assembled.clearRetainingCapacity();
                    in_message = true;
                    if (assembled.items.len + frame.payload.len > max_message_len) return error.MessageTooLarge;
                    try assembled.appendSlice(self.allocator, frame.payload);
                    if (frame.fin) return try assembled.toOwnedSlice(self.allocator);
                },
                _ => {},
            }
        }
    }
};

/// The upgraded connection is process-scoped: it lives until exit.
pub const Session = struct {
    client: std.http.Client,
    request: std.http.Client.Request,
    conn: Conn,
    /// HTTP status of the upgrade response, for error reporting.
    status: u16 = 0,
};

/// Performs the HTTP upgrade. `session` must stay at a fixed address while
/// `session.conn` is in use, since the connection points into the client.
pub fn connect(session: *Session, allocator: std.mem.Allocator, io: std.Io, ws_url: []const u8) !void {
    var prng = std.Random.DefaultPrng.init(blk: {
        var seed: u64 = undefined;
        io.random(std.mem.asBytes(&seed));
        break :blk seed;
    });

    session.client = .{ .allocator = allocator, .io = io };
    errdefer session.client.deinit();
    const uri = try std.Uri.parse(ws_url);

    var key_raw: [16]u8 = undefined;
    prng.random().bytes(&key_raw);
    var key_b64: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

    const extra_headers = [_]std.http.Header{
        .{ .name = "upgrade", .value = "websocket" },
        .{ .name = "sec-websocket-version", .value = "13" },
        .{ .name = "sec-websocket-key", .value = &key_b64 },
    };

    session.request = try session.client.request(.GET, uri, .{
        .headers = .{
            .connection = .{ .override = "Upgrade" },
            .user_agent = .{ .override = "zig-clichat/0.3" },
            .accept_encoding = .omit,
        },
        .extra_headers = &extra_headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });
    errdefer session.request.deinit();

    try session.request.sendBodiless();
    const resp = try session.request.receiveHead(&.{});
    session.status = @intFromEnum(resp.head.status);
    if (resp.head.status != .switching_protocols) return error.WebSocketUpgradeFailed;
    const c = session.request.connection orelse return error.NoConnection;

    session.conn = .{
        .io = io,
        .allocator = allocator,
        .reader = c.reader(),
        .writer = c.writer(),
        .http_conn = c,
        .prng = prng,
    };
}

/// Turns user input like "chat.example.org", "http://host:3000" or
/// "wss://host/ws" into a websocket URL ending in /ws.
pub fn toWsUrl(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const base = std.mem.trim(u8, raw, " /");
    const rest, const scheme = if (std.mem.startsWith(u8, base, "https://"))
        .{ base[8..], "wss://" }
    else if (std.mem.startsWith(u8, base, "http://"))
        .{ base[7..], "ws://" }
    else if (std.mem.startsWith(u8, base, "wss://"))
        .{ base[6..], "wss://" }
    else if (std.mem.startsWith(u8, base, "ws://"))
        .{ base[5..], "ws://" }
    else
        .{ base, "wss://" };
    const path = if (std.mem.endsWith(u8, rest, "/ws")) "" else "/ws";
    return std.mem.concat(allocator, u8, &.{ scheme, rest, path });
}

/// The "host[:port]" part of a websocket URL, used to tag invite links.
pub fn hostOf(ws_url: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, ws_url, "://")) |i| ws_url[i + 3 ..] else ws_url;
    const end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    return after[0..end];
}

test toWsUrl {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "chat.zapzig.org", "wss://chat.zapzig.org/ws" },
        .{ "http://localhost:3000", "ws://localhost:3000/ws" },
        .{ "https://x.org/", "wss://x.org/ws" },
        .{ "ws://localhost:3000/ws", "ws://localhost:3000/ws" },
    };
    for (cases) |c| {
        const got = try toWsUrl(a, c[0]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
    try std.testing.expectEqualStrings("localhost:3000", hostOf("ws://localhost:3000/ws"));
}
