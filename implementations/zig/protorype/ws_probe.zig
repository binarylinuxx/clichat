const std = @import("std");

const InEvent = struct {
    type: []const u8,
    success: ?bool = null,
    message: ?[]const u8 = null,
    username: ?[]const u8 = null,
};

const OutEvent = struct {
    type: []const u8,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

const WsConn = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    http_conn: *std.http.Client.Connection,
    allocator: std.mem.Allocator,
};

const Frame = struct {
    opcode: u8,
    payload: []u8,
};

fn toWsUrl(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var base = raw;
    if (base.len == 0) base = "https://chat.zapzig.org";

    var normalized = std.array_list.Managed(u8).init(allocator);
    defer normalized.deinit();

    if (std.mem.indexOf(u8, base, "://") == null) {
        try normalized.appendSlice("https://");
    }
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
    for (value) |c| {
        switch (c) {
            '"' => try list.appendSlice("\\\""),
            '\\' => try list.appendSlice("\\\\"),
            '\n' => try list.appendSlice("\\n"),
            '\r' => try list.appendSlice("\\r"),
            '\t' => try list.appendSlice("\\t"),
            else => try list.append(c),
        }
    }
}

fn writeClientFrame(conn: *WsConn, opcode: u8, payload: []const u8, random: std.Random) !void {
    const writer = conn.writer;
    try writer.writeByte(0x80 | (opcode & 0x0f));

    if (payload.len <= 125) {
        try writer.writeByte(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 65535) {
        try writer.writeByte(0x80 | 126);
        try writer.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try writer.writeByte(0x80 | 127);
        try writer.writeInt(u64, @intCast(payload.len), .big);
    }

    var mask: [4]u8 = undefined;
    random.bytes(&mask);
    try writer.writeAll(&mask);

    var masked = try conn.allocator.alloc(u8, payload.len);
    defer conn.allocator.free(masked);
    for (payload, 0..) |b, i| masked[i] = b ^ mask[i % 4];
    try writer.writeAll(masked);
    try conn.http_conn.flush();
}

fn sendJson(conn: *WsConn, random: std.Random, out_event: OutEvent) !void {
    var list = std.array_list.Managed(u8).init(conn.allocator);
    defer list.deinit();

    try list.appendSlice("{\"type\":\"");
    try appendJsonEscaped(&list, out_event.type);
    try list.appendSlice("\"");

    if (out_event.username) |username| {
        try list.appendSlice(",\"username\":\"");
        try appendJsonEscaped(&list, username);
        try list.appendSlice("\"");
    }
    if (out_event.password) |password| {
        try list.appendSlice(",\"password\":\"");
        try appendJsonEscaped(&list, password);
        try list.appendSlice("\"");
    }
    if (out_event.message) |message| {
        try list.appendSlice(",\"message\":\"");
        try appendJsonEscaped(&list, message);
        try list.appendSlice("\"");
    }

    try list.appendSlice("}");
    try writeClientFrame(conn, 0x1, list.items, random);
}

fn readServerFrame(conn: *WsConn) !Frame {
    const h = try conn.reader.takeArray(2);
    const b0 = h[0];
    const b1 = h[1];

    const opcode = b0 & 0x0f;
    const masked = (b1 & 0x80) != 0;

    var len: usize = b1 & 0x7f;
    if (len == 126) {
        len = try conn.reader.takeInt(u16, .big);
    } else if (len == 127) {
        len = @intCast(try conn.reader.takeInt(u64, .big));
    }

    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        mask = (try conn.reader.takeArray(4)).*;
    }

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
            .user_agent = .{ .override = "zig-clichat-prototype/0.1" },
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

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    var prng = std.Random.DefaultPrng.init(@intCast(std.time.nanoTimestamp()));
    const random = prng.random();

    const ws_url = try toWsUrl(allocator, "https://chat.zapzig.org");
    defer allocator.free(ws_url);

    std.debug.print("[probe] connecting to {s}\n", .{ws_url});
    var ws = try connectWebSocket(allocator, ws_url, random);
    // NOTE: In Zig 0.15.2 this upgraded websocket request can panic on teardown
    // inside std.http.Client deinit paths. Keep this prototype process-scoped and
    // let process exit reclaim resources.

    var uname_buf: [64]u8 = undefined;
    const username = try std.fmt.bufPrint(&uname_buf, "zig_probe_{d}", .{std.time.timestamp()});

    try sendJson(&ws.conn, random, .{
        .type = "auth_register",
        .username = username,
        .password = "probe-pass",
    });
    std.debug.print("[probe] sent auth_register as {s}\n", .{username});

    var received: usize = 0;
    while (received < 6) : (received += 1) {
        const frame = try readServerFrame(&ws.conn);
        defer allocator.free(frame.payload);

        if (frame.opcode == 0x8) {
            std.debug.print("[probe] close frame received\n", .{});
            break;
        }
        if (frame.opcode != 0x1) continue;

        std.debug.print("[probe] text: {s}\n", .{frame.payload});

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(InEvent, arena.allocator(), frame.payload, .{ .ignore_unknown_fields = true }) catch continue;
        const ev = parsed.value;
        std.debug.print("[probe] event type={s}\n", .{ev.type});

        if (std.mem.eql(u8, ev.type, "auth_result") and (ev.success orelse false)) {
            try sendJson(&ws.conn, random, .{
                .type = "chat_message",
                .message = "zig websocket prototype message",
            });
            std.debug.print("[probe] sent chat_message\n", .{});
        } else if (std.mem.eql(u8, ev.type, "chat_message")) {
            break;
        }
    }

    _ = writeClientFrame(&ws.conn, 0x8, "", random) catch {};
    std.debug.print("[probe] done\n", .{});
}
