const std = @import("std");
const zt = @import("zigtui");
const ws = @import("ws.zig");
const crypto = @import("crypto.zig");
const proto = @import("protocol.zig");
const config = @import("config.zig");
const app_mod = @import("app.zig");

const default_server = "https://chat.zapzig.org";

const usage =
    \\usage: zig-clichat [options] [server]
    \\
    \\  -s, --server URL   server to connect to (default: last used, else chat.zapzig.org)
    \\  -u, --user NAME    username (default: last used)
    \\  -r, --register     create a new account instead of logging in
    \\      --recover      forgot your password: set a new one, proving ownership
    \\                     with this device (works on any device you logged in on)
    \\  -h, --help         show this help
    \\
    \\Set CLICHAT_PASSWORD to skip the password prompt.
    \\Set CLICHAT_IMAGES=kitty|sixel|blocks|off to override image display detection.
    \\
;

const Options = struct {
    server: ?[]const u8 = null,
    user: ?[]const u8 = null,
    register: bool = false,
    recover: bool = false,
};

fn parseArgs(args: std.process.Args, stdout: *std.Io.Writer) !?Options {
    var opts: Options = .{};
    var it = args.iterate();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(usage);
            return null;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--register")) {
            opts.register = true;
        } else if (std.mem.eql(u8, arg, "--recover")) {
            opts.recover = true;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--server")) {
            opts.server = it.next() orelse return error.MissingServer;
        } else if (std.mem.eql(u8, arg, "-u") or std.mem.eql(u8, arg, "--user")) {
            opts.user = it.next() orelse return error.MissingUser;
        } else if (arg.len > 0 and arg[0] != '-') {
            opts.server = arg;
        } else {
            try stdout.print("unknown option {s}\n\n{s}", .{ arg, usage });
            return null;
        }
    }
    return opts;
}

const Prompter = struct {
    allocator: std.mem.Allocator,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,

    /// Asks for a line; an empty answer yields `default` (if any). Caller owns the result.
    fn ask(self: Prompter, label: []const u8, default: ?[]const u8) ![]u8 {
        if (default) |d| try self.stdout.print("{s} [{s}]: ", .{ label, d }) else try self.stdout.print("{s}: ", .{label});
        try self.stdout.flush();
        const line = (try self.stdin.takeDelimiter('\n')) orelse return error.EndOfInput;
        const answer = std.mem.trim(u8, line, " \r\n\t");
        return self.allocator.dupe(u8, if (answer.len == 0) default orelse "" else answer);
    }

    fn askHidden(self: Prompter, label: []const u8) ![]u8 {
        const fd = std.Io.File.stdin().handle;
        const saved = std.posix.tcgetattr(fd) catch null;
        if (saved) |t| {
            var quiet = t;
            quiet.lflag.ECHO = false;
            std.posix.tcsetattr(fd, .NOW, quiet) catch {};
        }
        defer if (saved) |t| std.posix.tcsetattr(fd, .NOW, t) catch {};
        const out = try self.ask(label, null);
        try self.stdout.writeAll("\n");
        return out;
    }

    fn yes(self: Prompter, label: []const u8, default: bool) !bool {
        const ans = try self.ask(label, if (default) "Y/n" else "y/N");
        defer self.allocator.free(ans);
        if (ans.len == 0 or std.mem.eql(u8, ans, "Y/n") or std.mem.eql(u8, ans, "y/N")) return default;
        return ans[0] == 'y' or ans[0] == 'Y';
    }
};

const AuthResult = union(enum) { ok: []u8, failed: []u8 };

fn waitAuth(allocator: std.mem.Allocator, conn: *ws.Conn) !AuthResult {
    while (true) {
        const msg = (try conn.readMessage()) orelse return error.ConnectionClosed;
        defer allocator.free(msg);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const ev = proto.parse(arena.allocator(), msg) catch continue;
        if (ev.kind() != .auth_result) continue;
        if (ev.success orelse false) return .{ .ok = try allocator.dupe(u8, ev.username orelse "unknown") };
        return .{ .failed = try allocator.dupe(u8, ev.message orelse "authentication failed") };
    }
}

// The terminal shows wall-clock times, so fetch the local UTC offset once from libc.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

fn utcOffsetSeconds(io: std.Io) i64 {
    const now: c_long = @intCast(@divFloor(app_mod.nowMs(io), 1000));
    var tm: Tm = undefined;
    return if (localtime_r(&now, &tm) != null) tm.gmtoff else 0;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const io = init.io;

    var stdin_buffer: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});
    const stdout = &stdout_writer.interface;
    const p: Prompter = .{ .allocator = allocator, .stdin = &stdin_reader.interface, .stdout = stdout };

    const opts = (parseArgs(init.minimal.args, stdout) catch |err| {
        try stdout.print("{t}\n\n{s}", .{ err, usage });
        return;
    }) orelse return;

    const cfg_dir = try config.configDir(allocator, io, init.environ_map.get("HOME") orelse ".");
    defer allocator.free(cfg_dir);
    var settings = try config.Settings.load(allocator, io, cfg_dir);
    defer settings.deinit(allocator);

    // With saved settings and no flags, connect straight away.
    const use_saved = opts.server == null and opts.user == null and !opts.register and !opts.recover and
        settings.server != null and settings.user != null;
    if (use_saved) try stdout.print("Using saved server and user (pass --server/--user to change).\n", .{});

    const server_in = if (opts.server) |s|
        try allocator.dupe(u8, s)
    else if (use_saved)
        try allocator.dupe(u8, settings.server.?)
    else
        try p.ask("Server", settings.server orelse default_server);
    defer allocator.free(server_in);
    const ws_url = try ws.toWsUrl(allocator, server_in);
    defer allocator.free(ws_url);

    // Connect before asking anything else, so a dead server fails right away.
    try stdout.print("Connecting to {s}...\n", .{ws_url});
    try stdout.flush();
    const session = try allocator.create(ws.Session);
    session.status = 0;
    // The session stays alive for the whole process; see ws.Session.
    ws.connect(session, allocator, io, ws_url) catch |err| {
        if (err == error.WebSocketUpgradeFailed) {
            try stdout.print("Could not connect to {s}: server answered HTTP {d} instead of a websocket upgrade\n", .{ ws_url, session.status });
        } else {
            try stdout.print("Could not connect to {s}: {t}\n", .{ ws_url, err });
        }
        return;
    };
    const conn = &session.conn;

    const known_user = if (settings.user) |saved| if (opts.user) |u| std.ascii.eqlIgnoreCase(saved, u) else true else false;
    var register = !opts.recover and (opts.register or (!use_saved and !known_user and !try p.yes("Do you have an account?", true)));

    const username = if (opts.user) |u|
        try allocator.dupe(u8, u)
    else if (use_saved)
        try allocator.dupe(u8, settings.user.?)
    else if (register)
        try p.ask("Choose a username", null)
    else
        try p.ask("Username", settings.user);
    defer allocator.free(username);
    if (username.len == 0) {
        try stdout.writeAll("A username is required.\n");
        return;
    }

    // This device's recovery token for this account on this server.
    const device_secret = try config.deviceSecret(allocator, io, cfg_dir);
    const device_hex = std.fmt.bytesToHex(crypto.deviceToken(device_secret, ws.hostOf(ws_url), username), .lower);

    var env_password = init.environ_map.get("CLICHAT_PASSWORD");
    var attempts: usize = 0;
    const authed_user = if (opts.recover) recover: {
        try stdout.print("Recovering {s}: this works only on a device you have logged in with before.\n", .{username});
        while (attempts < 3) : (attempts += 1) {
            const pw = try p.askHidden("New password");
            defer {
                @memset(pw, 0);
                allocator.free(pw);
            }
            const again = try p.askHidden("Repeat new password");
            defer {
                @memset(again, 0);
                allocator.free(again);
            }
            if (!std.mem.eql(u8, pw, again)) {
                try stdout.writeAll("Passwords do not match.\n");
                continue;
            }
            try conn.sendJson(proto.Out{ .type = "auth_recover", .username = username, .password = pw, .access = &device_hex });
            switch (try waitAuth(allocator, conn)) {
                .ok => |name| {
                    try stdout.writeAll("Password changed.\n");
                    break :recover name;
                },
                .failed => |msg| {
                    defer allocator.free(msg);
                    try stdout.print("{s}\n", .{msg});
                    return;
                },
            }
        }
        try stdout.writeAll("Too many attempts.\n");
        return;
    } else while (attempts < 3) : (attempts += 1) {
        const password = if (env_password) |pw| try allocator.dupe(u8, pw) else try p.askHidden("Password");
        env_password = null;
        defer {
            @memset(password, 0);
            allocator.free(password);
        }

        try conn.sendJson(proto.Out{ .type = if (register) "auth_register" else "auth_login", .username = username, .password = password });
        switch (try waitAuth(allocator, conn)) {
            .ok => |name| break name,
            .failed => |msg| {
                defer allocator.free(msg);
                if (register and std.mem.eql(u8, msg, "Username already exists")) {
                    // Maybe they do have an account: try the same credentials as a login.
                    try conn.sendJson(proto.Out{ .type = "auth_login", .username = username, .password = password });
                    switch (try waitAuth(allocator, conn)) {
                        .ok => |name| break name,
                        .failed => |m2| allocator.free(m2),
                    }
                    register = false;
                }
                try stdout.print("{s}\n", .{msg});
                if (!register) try stdout.print("Forgot it? Run: zig-clichat --recover -u {s} (on a device you used before)\n", .{username});
            },
        }
    } else {
        try stdout.writeAll("Too many failed attempts.\n");
        return;
    };
    defer allocator.free(authed_user);

    config.Settings.save(allocator, io, cfg_dir, server_in, authed_user) catch {};

    const identity = try crypto.Identity.loadOrGenerate(allocator, io, cfg_dir);
    var pk_buf: [44]u8 = undefined;
    try conn.sendJson(proto.Out{ .type = "pubkey_announce", .pubkey = identity.publicB64(&pk_buf) });
    // Let this device recover the account later (server keeps a salted hash).
    try conn.sendJson(proto.Out{ .type = "device_enroll", .access = &device_hex });

    var keyring = try config.Keyring.load(allocator, io, cfg_dir);
    defer keyring.deinit();

    var queue: app_mod.NetQueue = .{ .allocator = allocator, .io = io };
    defer queue.deinit();
    const thread = try std.Thread.spawn(.{}, app_mod.readerThread, .{ conn, &queue });
    defer thread.join();
    defer conn.close();

    var term = try zt.Terminal(@TypeOf(stdout)).init(allocator, stdout, 100, 34);
    defer term.deinit();

    var app: app_mod.App = undefined;
    try app.init(.{
        .allocator = allocator,
        .io = io,
        .conn = conn,
        .queue = &queue,
        .identity = identity,
        .keyring = &keyring,
        .server_url = ws_url,
        .username = authed_user,
        .utc_offset_s = utcOffsetSeconds(io),
        .home = init.environ_map.get("HOME") orelse "",
        .device_token = device_hex,
        .kitty_hint = kittyTerminal(init.environ_map),
        .image_mode = if (init.environ_map.get("CLICHAT_IMAGES")) |v| std.meta.stringToEnum(app_mod.ImageMode, v) else null,
    });
    defer app.deinit();

    try app.run(&term, 50);
}

test {
    _ = @import("crypto.zig");
    _ = @import("ws.zig");
    _ = @import("protocol.zig");
    _ = @import("commands.zig");
    _ = @import("app.zig");
    _ = @import("ui.zig");
    _ = @import("image.zig");
}

/// kitty and Ghostty support kitty graphics with Unicode placeholders.
fn kittyTerminal(env: anytype) bool {
    const term = env.get("TERM") orelse "";
    const program = env.get("TERM_PROGRAM") orelse "";
    return env.get("KITTY_WINDOW_ID") != null or
        std.mem.indexOf(u8, term, "kitty") != null or
        std.mem.indexOf(u8, term, "ghostty") != null or
        std.ascii.eqlIgnoreCase(program, "ghostty");
}
