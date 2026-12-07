//! JSON shapes exchanged with clichatd. See implementations/go/cmd/clichatd/protocol.go.

const std = @import("std");

pub const ChatMessage = struct {
    username: []const u8,
    message: []const u8,
    color: []const u8 = "white",
    timestamp: i64 = 0,
    encrypted: bool = false,
    /// message is an image blob (base64, or encrypted). Empty when the
    /// server dropped an old image from history.
    image: bool = false,
};

pub const OnlineUser = struct {
    username: []const u8,
    color: []const u8 = "white",
    pubkey: ?[]const u8 = null,
};

pub const RoomInfo = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8 = "chat",
    private: bool = false,
    owner: ?[]const u8 = null,
    members: u32 = 0,
    member: bool = false,

    pub fn isGame(self: RoomInfo) bool {
        return std.mem.eql(u8, self.kind, "game");
    }
};

pub const Member = struct {
    username: []const u8,
    online: bool = false,
    owner: bool = false,
};

pub const GameInfo = struct {
    name: []const u8,
    board: []const u8 = "",
    players: []const []const u8 = &.{},
    turn: ?[]const u8 = null,
    status: []const u8 = "",
    over: bool = false,
};

pub const InviteInfo = struct {
    id: []const u8,
    created_by: []const u8 = "",
    expires_at: i64 = 0,
    max_uses: u32 = 0,
    uses: u32 = 0,
};

pub const DeviceInfo = struct {
    id: []const u8,
    created_at: i64 = 0,
    last_used: i64 = 0,
    current: bool = false,
};

pub const Score = struct {
    username: []const u8,
    game: []const u8,
    wins: u32 = 0,
    losses: u32 = 0,
    draws: u32 = 0,
};

pub const In = struct {
    type: []const u8,
    success: ?bool = null,
    message: ?[]const u8 = null,
    username: ?[]const u8 = null,
    color: ?[]const u8 = null,
    timestamp: ?i64 = null,
    messages: ?[]const ChatMessage = null,
    users: ?[]const OnlineUser = null,
    from: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
    room: ?[]const u8 = null,
    info: ?RoomInfo = null,
    rooms: ?[]const RoomInfo = null,
    members: ?[]const Member = null,
    game: ?GameInfo = null,
    scores: ?[]const Score = null,
    invite: ?InviteInfo = null,
    invites: ?[]const InviteInfo = null,
    devices: ?[]const DeviceInfo = null,
    encrypted: ?bool = null,
    image: ?bool = null,
    retry_after: ?i64 = null,

    pub const Kind = enum {
        auth_result,
        user_list,
        user_joined,
        user_left,
        pubkey_update,
        chat_message,
        dm_request,
        dm_accept,
        dm_decline,
        dm_message,
        room_joined,
        room_update,
        room_left,
        room_list,
        room_members,
        room_notice,
        game_state,
        scores,
        invite_created,
        invite_list,
        device_list,
        rate_limited,
        @"error",
    };

    pub fn kind(self: In) ?Kind {
        return std.meta.stringToEnum(Kind, self.type);
    }
};

/// Outbound event; null fields are omitted when serialised.
pub const Out = struct {
    type: []const u8,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    message: ?[]const u8 = null,
    to: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    pubkey: ?[]const u8 = null,
    room: ?[]const u8 = null,
    name: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    access: ?[]const u8 = null,
    game: ?[]const u8 = null,
    private: ?bool = null,
    ttl: ?i64 = null,
    uses: ?u32 = null,
    invite: ?[]const u8 = null,
    move: ?[]const u8 = null,
    encrypted: ?bool = null,
    image: ?bool = null,
    device: ?[]const u8 = null,
};

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !In {
    return std.json.parseFromSliceLeaky(In, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

test "parse room_joined" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ev = try parse(arena.allocator(),
        \\{"type":"room_joined","room":"abc","info":{"id":"abc","name":"Secret","kind":"game","private":true,"members":2},
        \\ "messages":[{"username":"a","message":"hi","color":"red","timestamp":5}],
        \\ "game":{"name":"ttt","board":"x","players":["a","b"],"status":"a to move"}}
    );
    try std.testing.expectEqual(In.Kind.room_joined, ev.kind().?);
    try std.testing.expect(ev.info.?.private and ev.info.?.isGame());
    try std.testing.expectEqualStrings("b", ev.game.?.players[1]);
}

test "serialise omits nulls" {
    const a = std.testing.allocator;
    const json = try std.json.Stringify.valueAlloc(a, Out{ .type = "chat_message", .room = "x", .message = "a\"b" }, .{ .emit_null_optional_fields = false });
    defer a.free(json);
    try std.testing.expectEqualStrings("{\"type\":\"chat_message\",\"message\":\"a\\\"b\",\"room\":\"x\"}", json);
}
