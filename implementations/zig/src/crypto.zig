//! Client-side crypto.
//!
//! DMs: X25519 with a fresh ephemeral key per message; the AEAD key is a
//! BLAKE3 KDF over (shared || ephemeral_pk || recipient_pk) so both sides
//! derive the same key from public values plus their own secret.
//!
//! Private rooms: a random 32-byte invite secret lives only in invite links
//! and in ~/.config/clichat/rooms. Two independent keys are derived from it:
//!   - an access token sent to the server, which stores only
//!     BLAKE3_keyed(salt, access) and so can check invites but never decrypt;
//!   - a message key for XChaCha20-Poly1305, which never leaves the client.

const std = @import("std");

const X25519 = std.crypto.dh.X25519;
const Blake3 = std.crypto.hash.Blake3;
const ChaCha = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const XChaCha = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const b64 = std.base64.standard;
const b64url = std.base64.url_safe_no_pad;

const kdf_dm = "clichat 2026-10 dm message key";
const kdf_room_access = "clichat 2026-10 private room access token";
const kdf_room_key = "clichat 2026-10 private room message key";
const kdf_device = "clichat 2026-12 device recovery token";

pub const Identity = struct {
    secret_key: [32]u8,
    public_key: [32]u8,

    pub fn loadOrGenerate(allocator: std.mem.Allocator, io: std.Io, config_dir: []const u8) !Identity {
        const path = try std.Io.Dir.path.join(allocator, &.{ config_dir, "identity" });
        defer allocator.free(path);

        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                const kp = X25519.KeyPair.generate(io);
                const f = try std.Io.Dir.createFileAbsolute(io, path, .{ .permissions = .fromMode(0o600) });
                defer f.close(io);
                try f.writeStreamingAll(io, &kp.secret_key);
                return .{ .secret_key = kp.secret_key, .public_key = kp.public_key };
            },
            else => return err,
        };
        defer file.close(io);
        var buf: [32]u8 = undefined;
        if (try file.readPositionalAll(io, &buf, 0) != 32) return error.CorruptIdentity;
        return .{ .secret_key = buf, .public_key = X25519.recoverPublicKey(buf) };
    }

    pub fn publicB64(self: Identity, buf: *[44]u8) []const u8 {
        return b64.Encoder.encode(buf, &self.public_key);
    }
};

pub fn decodePubkey(text: ?[]const u8) ?[32]u8 {
    const s = text orelse return null;
    var out: [32]u8 = undefined;
    const n = b64.Decoder.calcSizeForSlice(s) catch return null;
    if (n != 32) return null;
    b64.Decoder.decode(&out, s) catch return null;
    return out;
}

fn kdf(context: []const u8, parts: []const []const u8) [32]u8 {
    var h = Blake3.initKdf(context, .{});
    for (parts) |p| h.update(p);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// The recovery token this device presents for one account on one server.
/// Derived from the device secret, so the secret itself never leaves the
/// device, and a token given to one server is useless on another.
pub fn deviceToken(secret: [32]u8, host: []const u8, username: []const u8) [32]u8 {
    var h = Blake3.initKdf(kdf_device, .{});
    h.update(&secret);
    for (host) |c| h.update(&.{std.ascii.toLower(c)});
    h.update(&.{0});
    for (username) |c| h.update(&.{std.ascii.toLower(c)});
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

test deviceToken {
    const s: [32]u8 = @splat(7);
    try std.testing.expectEqual(deviceToken(s, "Chat.Example", "Alice"), deviceToken(s, "chat.example", "alice"));
    try std.testing.expect(!std.mem.eql(u8, &deviceToken(s, "a", "bc"), &deviceToken(s, "ab", "c")));
}

pub fn encodeAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, b64.Encoder.calcSize(raw.len));
    _ = b64.Encoder.encode(out, raw);
    return out;
}

pub fn decodeAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const len = try b64.Decoder.calcSizeForSlice(text);
    const out = try allocator.alloc(u8, len);
    errdefer allocator.free(out);
    try b64.Decoder.decode(out, text);
    return out;
}

// ---- DMs ----

pub fn encryptDm(allocator: std.mem.Allocator, io: std.Io, their_pk: [32]u8, plaintext: []const u8) ![]u8 {
    const eph = X25519.KeyPair.generate(io);
    const shared = try X25519.scalarmult(eph.secret_key, their_pk);
    const key = kdf(kdf_dm, &.{ &shared, &eph.public_key, &their_pk });

    // eph_pk(32) || nonce(12) || ciphertext || tag(16)
    const raw = try allocator.alloc(u8, 32 + ChaCha.nonce_length + plaintext.len + ChaCha.tag_length);
    defer allocator.free(raw);
    @memcpy(raw[0..32], &eph.public_key);
    const nonce = raw[32..][0..ChaCha.nonce_length];
    io.random(nonce);
    const ct = raw[32 + ChaCha.nonce_length ..][0..plaintext.len];
    const tag = raw[raw.len - ChaCha.tag_length ..][0..ChaCha.tag_length];
    ChaCha.encrypt(ct, tag, plaintext, "", nonce.*, key);
    return encodeAlloc(allocator, raw);
}

pub fn decryptDm(allocator: std.mem.Allocator, id: Identity, payload: []const u8) ![]u8 {
    const raw = try decodeAlloc(allocator, payload);
    defer allocator.free(raw);
    if (raw.len < 32 + ChaCha.nonce_length + ChaCha.tag_length) return error.PayloadTooShort;

    const eph_pk = raw[0..32].*;
    const shared = try X25519.scalarmult(id.secret_key, eph_pk);
    const key = kdf(kdf_dm, &.{ &shared, &eph_pk, &id.public_key });

    const nonce = raw[32..][0..ChaCha.nonce_length].*;
    const ct = raw[32 + ChaCha.nonce_length .. raw.len - ChaCha.tag_length];
    const tag = raw[raw.len - ChaCha.tag_length ..][0..ChaCha.tag_length].*;
    const out = try allocator.alloc(u8, ct.len);
    errdefer allocator.free(out);
    try ChaCha.decrypt(out, ct, tag, "", nonce, key);
    return out;
}

// ---- private rooms ----

pub const RoomSecret = struct {
    secret: [32]u8,

    pub fn generate(io: std.Io) RoomSecret {
        var s: RoomSecret = undefined;
        io.random(&s.secret);
        return s;
    }

    pub fn fromText(encoded: []const u8) !RoomSecret {
        var s: RoomSecret = undefined;
        if ((b64url.Decoder.calcSizeForSlice(encoded) catch return error.InvalidSecret) != 32) return error.InvalidSecret;
        b64url.Decoder.decode(&s.secret, encoded) catch return error.InvalidSecret;
        return s;
    }

    pub fn toText(self: RoomSecret, buf: *[43]u8) []const u8 {
        return b64url.Encoder.encode(buf, &self.secret);
    }

    /// Hex access token for the server's salted BLAKE3 check.
    pub fn accessHex(self: RoomSecret) [64]u8 {
        return std.fmt.bytesToHex(kdf(kdf_room_access, &.{&self.secret}), .lower);
    }

    pub fn messageKey(self: RoomSecret) [32]u8 {
        return kdf(kdf_room_key, &.{&self.secret});
    }
};

/// Encrypts a room message; the room id is bound as associated data so a
/// ciphertext cannot be replayed into another room.
pub fn encryptRoom(allocator: std.mem.Allocator, io: std.Io, key: [32]u8, room_id: []const u8, plaintext: []const u8) ![]u8 {
    const raw = try allocator.alloc(u8, XChaCha.nonce_length + plaintext.len + XChaCha.tag_length);
    defer allocator.free(raw);
    const nonce = raw[0..XChaCha.nonce_length];
    io.random(nonce);
    const ct = raw[XChaCha.nonce_length..][0..plaintext.len];
    const tag = raw[raw.len - XChaCha.tag_length ..][0..XChaCha.tag_length];
    XChaCha.encrypt(ct, tag, plaintext, room_id, nonce.*, key);
    return encodeAlloc(allocator, raw);
}

pub fn decryptRoom(allocator: std.mem.Allocator, key: [32]u8, room_id: []const u8, payload: []const u8) ![]u8 {
    const raw = try decodeAlloc(allocator, payload);
    defer allocator.free(raw);
    if (raw.len < XChaCha.nonce_length + XChaCha.tag_length) return error.PayloadTooShort;
    const nonce = raw[0..XChaCha.nonce_length].*;
    const ct = raw[XChaCha.nonce_length .. raw.len - XChaCha.tag_length];
    const tag = raw[raw.len - XChaCha.tag_length ..][0..XChaCha.tag_length].*;
    const out = try allocator.alloc(u8, ct.len);
    errdefer allocator.free(out);
    try XChaCha.decrypt(out, ct, tag, room_id, nonce, key);
    return out;
}

// ---- invite links: clichat://<host>/<room_id>#<secret>.<token> ----
//
// <secret> is the room secret (message key material, same for every invite).
// <token> is random per invite; the server keeps a salted BLAKE3 of it with an
// expiry and use limit, so each link can expire or be revoked on its own.
// Links without ".<token>" are the older permanent form, whose access token is
// derived from the secret (RoomSecret.accessHex).

pub const InviteToken = [32]u8;

pub fn tokenHex(t: InviteToken) [64]u8 {
    return std.fmt.bytesToHex(t, .lower);
}

pub const Invite = struct {
    host: []const u8,
    room_id: []const u8,
    secret: RoomSecret,
    token: ?InviteToken,

    /// Hex token to present to the server on room_join.
    pub fn accessHex(self: Invite) [64]u8 {
        return if (self.token) |t| tokenHex(t) else self.secret.accessHex();
    }
};

pub fn parseInvite(link: []const u8) !Invite {
    const prefix = "clichat://";
    if (!std.mem.startsWith(u8, link, prefix)) return error.NotAnInvite;
    const rest = link[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.NotAnInvite;
    const hash = std.mem.indexOfScalarPos(u8, rest, slash, '#') orelse return error.NotAnInvite;
    const room_id = rest[slash + 1 .. hash];
    if (slash == 0 or room_id.len == 0) return error.NotAnInvite;

    const frag = rest[hash + 1 ..];
    var token: ?InviteToken = null;
    const secret_text = if (std.mem.indexOfScalar(u8, frag, '.')) |dot| blk: {
        const t = frag[dot + 1 ..];
        if ((b64url.Decoder.calcSizeForSlice(t) catch return error.InvalidSecret) != 32) return error.InvalidSecret;
        var raw: InviteToken = undefined;
        b64url.Decoder.decode(&raw, t) catch return error.InvalidSecret;
        token = raw;
        break :blk frag[0..dot];
    } else frag;
    return .{ .host = rest[0..slash], .room_id = room_id, .secret = try RoomSecret.fromText(secret_text), .token = token };
}

pub fn formatInvite(allocator: std.mem.Allocator, host: []const u8, room_id: []const u8, secret: RoomSecret, token: InviteToken) ![]u8 {
    var sbuf: [43]u8 = undefined;
    var tbuf: [43]u8 = undefined;
    return std.fmt.allocPrint(allocator, "clichat://{s}/{s}#{s}.{s}", .{
        host, room_id, secret.toText(&sbuf), b64url.Encoder.encode(&tbuf, &token),
    });
}

test "dm roundtrip" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const kp = X25519.KeyPair.generate(io);
    const id = Identity{ .secret_key = kp.secret_key, .public_key = kp.public_key };
    const enc = try encryptDm(a, io, id.public_key, "hello there");
    defer a.free(enc);
    const dec = try decryptDm(a, id, enc);
    defer a.free(dec);
    try std.testing.expectEqualStrings("hello there", dec);
}

test "room roundtrip and AD binding" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const key = RoomSecret.generate(io).messageKey();
    const enc = try encryptRoom(a, io, key, "abc123", "secret plans");
    defer a.free(enc);
    const dec = try decryptRoom(a, key, "abc123", enc);
    defer a.free(dec);
    try std.testing.expectEqualStrings("secret plans", dec);
    try std.testing.expectError(error.AuthenticationFailed, decryptRoom(a, key, "other", enc));
}

test "invite link roundtrip" {
    const a = std.testing.allocator;
    const s = RoomSecret.generate(std.testing.io);
    var token: InviteToken = undefined;
    std.testing.io.random(&token);
    const link = try formatInvite(a, "chat.example.org:3000", "a1b2c3", s, token);
    defer a.free(link);
    const inv = try parseInvite(link);
    try std.testing.expectEqualStrings("chat.example.org:3000", inv.host);
    try std.testing.expectEqualStrings("a1b2c3", inv.room_id);
    try std.testing.expectEqualSlices(u8, &s.secret, &inv.secret.secret);
    try std.testing.expectEqualSlices(u8, &tokenHex(token), &inv.accessHex());
    try std.testing.expectError(error.NotAnInvite, parseInvite("lobby"));

    // Older single-part links still parse and fall back to the derived token.
    var sbuf: [43]u8 = undefined;
    const legacy = try std.fmt.allocPrint(a, "clichat://h/r#{s}", .{s.toText(&sbuf)});
    defer a.free(legacy);
    const old = try parseInvite(legacy);
    try std.testing.expect(old.token == null);
    try std.testing.expectEqualSlices(u8, &s.accessHex(), &old.accessHex());
}
