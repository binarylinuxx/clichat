//! Files under ~/.config/clichat:
//!   identity  - X25519 secret key for DMs (0600)
//!   config    - "key=value" lines: last server and username
//!   rooms     - "<host> <room_id> <secret>" lines: private room secrets (0600)

const std = @import("std");
const crypto = @import("crypto.zig");

pub fn configDir(allocator: std.mem.Allocator, io: std.Io, home: []const u8) ![]u8 {
    const dir = try std.Io.Dir.path.join(allocator, &.{ home, ".config", "clichat" });
    errdefer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

fn readAll(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    const path = try std.Io.Dir.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn writeAll(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, data: []const u8, mode: std.posix.mode_t) !void {
    const path = try std.Io.Dir.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .permissions = .fromMode(mode) } });
}

pub const Settings = struct {
    server: ?[]u8 = null,
    user: ?[]u8 = null,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Settings {
        var s: Settings = .{};
        const data = (try readAll(allocator, io, dir, "config")) orelse return s;
        defer allocator.free(data);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
            if (val.len == 0) continue;
            if (std.mem.eql(u8, key, "server")) s.server = try allocator.dupe(u8, val);
            if (std.mem.eql(u8, key, "user")) s.user = try allocator.dupe(u8, val);
        }
        return s;
    }

    pub fn save(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, server: []const u8, user: []const u8) !void {
        const data = try std.fmt.allocPrint(allocator, "server={s}\nuser={s}\n", .{ server, user });
        defer allocator.free(data);
        try writeAll(allocator, io, dir, "config", data, 0o644);
    }

    pub fn deinit(self: *Settings, allocator: std.mem.Allocator) void {
        if (self.server) |s| allocator.free(s);
        if (self.user) |s| allocator.free(s);
    }
};

/// Private room secrets, keyed by (server host, room id).
pub const Keyring = struct {
    const Entry = struct { host: []u8, room_id: []u8, secret: crypto.RoomSecret };

    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    entries: std.ArrayList(Entry) = .empty,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Keyring {
        var kr: Keyring = .{ .allocator = allocator, .io = io, .dir = dir };
        const data = (try readAll(allocator, io, dir, "rooms")) orelse return kr;
        defer allocator.free(data);
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var it = std.mem.tokenizeAny(u8, line, " \t\r");
            const host = it.next() orelse continue;
            const room = it.next() orelse continue;
            const secret = crypto.RoomSecret.fromText(it.next() orelse continue) catch continue;
            try kr.entries.append(allocator, .{
                .host = try allocator.dupe(u8, host),
                .room_id = try allocator.dupe(u8, room),
                .secret = secret,
            });
        }
        return kr;
    }

    pub fn deinit(self: *Keyring) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.host);
            self.allocator.free(e.room_id);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn get(self: *const Keyring, host: []const u8, room_id: []const u8) ?crypto.RoomSecret {
        for (self.entries.items) |e| {
            if (std.ascii.eqlIgnoreCase(e.host, host) and std.mem.eql(u8, e.room_id, room_id)) return e.secret;
        }
        return null;
    }

    pub fn put(self: *Keyring, host: []const u8, room_id: []const u8, secret: crypto.RoomSecret) !void {
        for (self.entries.items) |*e| {
            if (std.ascii.eqlIgnoreCase(e.host, host) and std.mem.eql(u8, e.room_id, room_id)) {
                e.secret = secret;
                return self.save();
            }
        }
        try self.entries.append(self.allocator, .{
            .host = try self.allocator.dupe(u8, host),
            .room_id = try self.allocator.dupe(u8, room_id),
            .secret = secret,
        });
        try self.save();
    }

    pub fn remove(self: *Keyring, host: []const u8, room_id: []const u8) !void {
        for (self.entries.items, 0..) |e, i| {
            if (std.ascii.eqlIgnoreCase(e.host, host) and std.mem.eql(u8, e.room_id, room_id)) {
                self.allocator.free(e.host);
                self.allocator.free(e.room_id);
                _ = self.entries.orderedRemove(i);
                return self.save();
            }
        }
    }

    fn save(self: *Keyring) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        for (self.entries.items) |e| {
            var buf: [43]u8 = undefined;
            try out.writer.print("{s} {s} {s}\n", .{ e.host, e.room_id, e.secret.toText(&buf) });
        }
        try writeAll(self.allocator, self.io, self.dir, "rooms", out.written(), 0o600);
    }
};

/// This device's recovery secret (32 random bytes, hex in `device`, 0600),
/// created on first use. Lets the device prove it was used with an account.
pub fn deviceSecret(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ![32]u8 {
    var secret: [32]u8 = undefined;
    if (try readAll(allocator, io, dir, "device")) |data| {
        defer allocator.free(data);
        const hex = std.mem.trim(u8, data, " \t\r\n");
        if (hex.len == 64) {
            if (std.fmt.hexToBytes(&secret, hex)) |_| return secret else |_| {}
        }
    }
    io.random(&secret);
    const hex = std.fmt.bytesToHex(secret, .lower);
    try writeAll(allocator, io, dir, "device", &hex, 0o600);
    return secret;
}
