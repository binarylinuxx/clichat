const std = @import("std");

const InEvent = struct {
    type: []const u8,
    success: ?bool = null,
    message: ?[]const u8 = null,
    username: ?[]const u8 = null,
    color: ?[]const u8 = null,
    timestamp: ?i64 = null,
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
    write_mutex: std.Thread.Mutex = .{},
    allocator: std.mem.Allocator,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
};

const Frame = struct {
    opcode: u8,
    payload: []u8,
};

const UiState = struct {
    allocator: std.mem.Allocator,
    username: []const u8,
    server: []const u8,
    connected: bool = true,
    messages: std.array_list.Managed([]u8),
    mutex: std.Thread.Mutex = .{},

    fn init(allocator: std.mem.Allocator, username: []const u8, server: []const u8) UiState {
        return .{
            .allocator = allocator,
            .username = username,
            .server = server,
            .messages = std.array_list.Managed([]u8).init(allocator),
        };
    }

    fn deinit(self: *UiState) void {
        for (self.messages.items) |msg| self.allocator.free(msg);
        self.messages.deinit();
    }

    fn clearMessages(self: *UiState) void {
        for (self.messages.items) |msg| self.allocator.free(msg);
        self.messages.clearRetainingCapacity();
    }

    fn addOwnedLine(self: *UiState, line: []u8) void {
        self.messages.append(line) catch {
            self.allocator.free(line);
            return;
        };
        while (self.messages.items.len > 500) {
            const old = self.messages.orderedRemove(0);
            self.allocator.free(old);
        }
    }

    fn addLine(self: *UiState, line: []const u8) void {
        const dup = self.allocator.dupe(u8, line) catch return;
        self.addOwnedLine(dup);
    }

    fn addSystem(self: *UiState, text: []const u8) void {
        const line = std.fmt.allocPrint(self.allocator, "[SYSTEM] {s}", .{text}) catch return;
        self.addOwnedLine(line);
    }

    fn addError(self: *UiState, text: []const u8) void {
        const line = std.fmt.allocPrint(self.allocator, "[ERROR] {s}", .{text}) catch return;
        self.addOwnedLine(line);
    }
};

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

fn writeClientFrame(conn: *WsConn, opcode: u8, payload: []const u8, random: std.Random) !void {
    conn.write_mutex.lock();
    defer conn.write_mutex.unlock();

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

fn fmtTime(ts_ms: i64) []const u8 {
    _ = ts_ms;
    return "--:--:--";
}

fn renderUi(ui: *UiState) void {
    const stdout = std.fs.File.stdout().deprecatedWriter();
    ui.mutex.lock();
    defer ui.mutex.unlock();

    _ = stdout.writeAll("\x1b[2J\x1b[H") catch {};
    _ = stdout.writeAll("================================================================\n") catch {};
    _ = stdout.writeAll("CLI CHAT\n") catch {};
    _ = stdout.print("user: {s} | status: {s}\n", .{ ui.username, if (ui.connected) "ONLINE" else "OFFLINE" }) catch {};
    _ = stdout.print("server: {s}\n", .{ui.server}) catch {};
    _ = stdout.writeAll("================================================================\n") catch {};
    _ = stdout.writeAll("messages\n") catch {};
    _ = stdout.writeAll("----------------------------------------------------------------\n") catch {};

    const visible_count: usize = 20;
    const start = ui.messages.items.len -| visible_count;
    for (ui.messages.items[start..]) |line| {
        _ = stdout.print("{s}\n", .{line}) catch {};
    }

    _ = stdout.writeAll("----------------------------------------------------------------\n") catch {};
    _ = stdout.writeAll("/help /clear /server /quit\n") catch {};
    _ = stdout.writeAll("chat> ") catch {};
}

fn handleIncomingPayload(ui: *UiState, payload: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const parsed = std.json.parseFromSlice(InEvent, arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch {
        ui.addLine(payload);
        return;
    };

    const ev = parsed.value;
    if (std.mem.eql(u8, ev.type, "chat_message")) {
        const line = std.fmt.allocPrint(ui.allocator, "[{s}] {s}: {s}", .{ fmtTime(ev.timestamp orelse 0), ev.username orelse "unknown", ev.message orelse "" }) catch return;
        ui.addOwnedLine(line);
        return;
    }
    if (std.mem.eql(u8, ev.type, "user_joined")) {
        const line = std.fmt.allocPrint(ui.allocator, "{s} joined", .{ev.username orelse "unknown"}) catch return;
        ui.addSystem(line);
        ui.allocator.free(line);
        return;
    }
    if (std.mem.eql(u8, ev.type, "user_left")) {
        const line = std.fmt.allocPrint(ui.allocator, "{s} left", .{ev.username orelse "unknown"}) catch return;
        ui.addSystem(line);
        ui.allocator.free(line);
        return;
    }
    if (std.mem.eql(u8, ev.type, "history")) {
        ui.addSystem("Chat history restored");
        return;
    }
    if (std.mem.eql(u8, ev.type, "error")) {
        ui.addError(ev.message orelse "unknown error");
        return;
    }
    if (std.mem.eql(u8, ev.type, "auth_result")) {
        ui.addSystem(ev.message orelse "Auth response");
        return;
    }
}

fn readerThread(conn: *WsConn, ui: *UiState, random: std.Random) void {
    while (conn.running.load(.monotonic)) {
        const frame = readServerFrame(conn) catch {
            conn.running.store(false, .monotonic);
            ui.mutex.lock();
            ui.connected = false;
            ui.addSystem("Disconnected from server");
            ui.mutex.unlock();
            renderUi(ui);
            break;
        };
        defer conn.allocator.free(frame.payload);

        switch (frame.opcode) {
            0x1 => {
                ui.mutex.lock();
                handleIncomingPayload(ui, frame.payload);
                ui.mutex.unlock();
                renderUi(ui);
            },
            0x8 => {
                conn.running.store(false, .monotonic);
                ui.mutex.lock();
                ui.connected = false;
                ui.addSystem("Connection closed");
                ui.mutex.unlock();
                renderUi(ui);
                break;
            },
            0x9 => {
                writeClientFrame(conn, 0xA, frame.payload, random) catch {};
            },
            else => {},
        }
    }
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

fn appendJsonEscaped(list: *std.array_list.Managed(u8), value: []const u8) !void {
    for (value) |c| {
        switch (c) {
            '\"' => try list.appendSlice("\\\""),
            '\\' => try list.appendSlice("\\\\"),
            '\n' => try list.appendSlice("\\n"),
            '\r' => try list.appendSlice("\\r"),
            '\t' => try list.appendSlice("\\t"),
            else => try list.append(c),
        }
    }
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
            .user_agent = .{ .override = "zig-clichat/0.1" },
            .accept_encoding = .omit,
        },
        .extra_headers = &extra_headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    });

    try req.sendBodiless();
    const resp = try req.receiveHead(&[_]u8{});
    if (resp.head.status != .switching_protocols) {
        return error.WebSocketUpgradeFailed;
    }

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
        if (std.time.milliTimestamp() - start_ms > 15000) {
            return error.AuthTimeout;
        }

        const frame = try readServerFrame(conn);
        defer conn.allocator.free(frame.payload);
        if (frame.opcode != 0x1) continue;

        var arena = std.heap.ArenaAllocator.init(conn.allocator);
        defer arena.deinit();

        const parsed = std.json.parseFromSlice(InEvent, arena.allocator(), frame.payload, .{ .ignore_unknown_fields = true }) catch continue;
        const ev = parsed.value;

        if (!std.mem.eql(u8, ev.type, "auth_result")) continue;

        if (!(ev.success orelse false)) {
            return error.AuthFailed;
        }

        return conn.allocator.dupe(u8, ev.username orelse "unknown");
    }
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;

    var prng = std.Random.DefaultPrng.init(@intCast(std.time.nanoTimestamp()));
    const random = prng.random();

    const server_input = try prompt(gpa, "Enter server URL (default https://chat.zapzig.org): ");
    defer gpa.free(server_input);
    const ws_url = try toWsUrl(gpa, server_input);
    defer gpa.free(ws_url);

    const has_account_raw = try prompt(gpa, "Do you have an account? (y/n): ");
    defer gpa.free(has_account_raw);
    const has_account = has_account_raw.len > 0 and (has_account_raw[0] == 'y' or has_account_raw[0] == 'Y');

    const username = try prompt(gpa, "Input your Name: ");
    defer gpa.free(username);
    const password = try prompt(gpa, "Input your Password: ");
    defer gpa.free(password);

    var ws = try connectWebSocket(gpa, ws_url, random);
    defer ws.client.deinit();
    defer ws.request.deinit();

    std.debug.print("[SYSTEM] Connected. Sending auth request...\n", .{});
    try sendJson(&ws.conn, random, .{
        .type = if (has_account) "auth_login" else "auth_register",
        .username = username,
        .password = password,
    });

    std.debug.print("[SYSTEM] Waiting for auth response...\n", .{});
    const authed_user = waitAuth(&ws.conn) catch {
        std.debug.print("Authentication failed (timeout or server error)\n", .{});
        return;
    };
    defer gpa.free(authed_user);

    var ui = UiState.init(gpa, authed_user, ws_url);
    defer ui.deinit();
    const connected_line = try std.fmt.allocPrint(gpa, "Connected as {s}", .{authed_user});
    defer gpa.free(connected_line);
    ui.addSystem(connected_line);
    renderUi(&ui);

    var thread = try std.Thread.spawn(.{}, readerThread, .{ &ws.conn, &ui, random });
    defer thread.join();

    const stdin = std.fs.File.stdin().deprecatedReader();
    while (ws.conn.running.load(.monotonic)) {
        const maybe_line = try stdin.readUntilDelimiterOrEofAlloc(gpa, '\n', 4096);
        if (maybe_line == null) break;
        const raw_line = maybe_line.?;
        defer gpa.free(raw_line);

        const line = std.mem.trim(u8, raw_line, " \r\n");
        if (line.len == 0) continue;

        if (std.mem.eql(u8, line, "/quit") or std.mem.eql(u8, line, "/exit")) {
            ws.conn.running.store(false, .monotonic);
            _ = writeClientFrame(&ws.conn, 0x8, "", random) catch {};
            break;
        }
        if (std.mem.eql(u8, line, "/help")) {
            ui.mutex.lock();
            ui.addSystem("Commands: /help /clear /server /quit /exit");
            ui.mutex.unlock();
            renderUi(&ui);
            continue;
        }
        if (std.mem.eql(u8, line, "/clear")) {
            ui.mutex.lock();
            ui.clearMessages();
            ui.addSystem("Chat cleared");
            ui.mutex.unlock();
            renderUi(&ui);
            continue;
        }
        if (std.mem.eql(u8, line, "/server")) {
            const line_out = try std.fmt.allocPrint(gpa, "Connected server: {s}", .{ws_url});
            defer gpa.free(line_out);
            ui.mutex.lock();
            ui.addSystem(line_out);
            ui.mutex.unlock();
            renderUi(&ui);
            continue;
        }

        try sendJson(&ws.conn, random, .{
            .type = "chat_message",
            .message = line,
        });
    }
}
