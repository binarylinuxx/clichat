//! Slash commands. Each entry documents itself; /help is generated from this table.

const std = @import("std");
const app_mod = @import("app.zig");
const App = app_mod.App;

pub const Command = struct {
    name: []const u8,
    aliases: []const []const u8 = &.{},
    usage: []const u8 = "",
    help: []const u8,
    run: *const fn (app: *App, args: []const u8) anyerror!void,
};

pub const table = [_]Command{
    .{ .name = "help", .aliases = &.{ "h", "?" }, .usage = "[command]", .help = "list commands, or explain one", .run = help },
    .{ .name = "join", .aliases = &.{"j"}, .usage = "<room | invite-link>", .help = "join a public room or accept a private invite", .run = join },
    .{ .name = "create", .aliases = &.{"new"}, .usage = "[private] [game] <name>", .help = "create a room, e.g. /create private game friday-poker", .run = create },
    .{ .name = "leave", .aliases = &.{"part"}, .usage = "", .help = "leave the current room (or close the DM)", .run = leave },
    .{ .name = "rooms", .aliases = &.{"list"}, .usage = "", .help = "list public rooms and the rooms you are in", .run = rooms },
    .{ .name = "invite", .usage = "[lifetime] [max-uses]", .help = "new invite link for this private room, e.g. /invite 2h 1 (default 24h; 5m-30d)", .run = invite },
    .{ .name = "invites", .usage = "", .help = "list live invites for this private room", .run = invites },
    .{ .name = "revoke", .usage = "<invite-id | all>", .help = "revoke an invite (owner: any; members: their own)", .run = revoke },
    .{ .name = "devices", .usage = "[forget <id|all>]", .help = "devices that can reset your password (--recover); forget lost ones", .run = devices },
    .{ .name = "who", .aliases = &.{ "members", "names" }, .usage = "", .help = "members of the current room", .run = who },
    .{ .name = "online", .usage = "", .help = "everyone online right now", .run = online },
    .{ .name = "msg", .aliases = &.{ "w", "tell" }, .usage = "<user> <text>", .help = "send an encrypted DM", .run = msg },
    .{ .name = "dm", .aliases = &.{"query"}, .usage = "<user>", .help = "ask someone to open a DM (Ctrl+S to pick)", .run = dm },
    .{ .name = "image", .aliases = &.{ "img", "pic" }, .usage = "<path>", .help = "send an image (PNG, JPEG, GIF, BMP, TIFF...)", .run = sendImage },
    .{ .name = "images", .usage = "[kitty|sixel|blocks|off]", .help = "how images are shown; no argument shows the current mode", .run = images },
    .{ .name = "me", .usage = "<action>", .help = "emote, e.g. /me waves", .run = me },
    .{ .name = "game", .usage = "<ttt|c4|rps|guess>", .help = "start a game in a game room", .run = game },
    .{ .name = "play", .usage = "", .help = "join the game in this room", .run = play },
    .{ .name = "move", .aliases = &.{"mv"}, .usage = "<move>", .help = "make a move: a square, a column, r/p/s or a number", .run = move },
    .{ .name = "board", .usage = "", .help = "refresh the game board", .run = board },
    .{ .name = "forfeit", .aliases = &.{"ff"}, .usage = "", .help = "give up (or cancel) the current game", .run = forfeit },
    .{ .name = "roll", .usage = "[NdM]", .help = "roll dice for everyone in the room, e.g. /roll 2d6", .run = roll },
    .{ .name = "scores", .aliases = &.{"top"}, .usage = "[game]", .help = "game leaderboard", .run = scores },
    .{ .name = "clear", .usage = "", .help = "clear this conversation's scrollback", .run = clear },
    .{ .name = "server", .usage = "", .help = "show connection info", .run = server },
    .{ .name = "quit", .aliases = &.{ "exit", "q" }, .usage = "", .help = "exit clichat (also Ctrl+C)", .run = quit },
};

pub fn find(name: []const u8) ?*const Command {
    for (&table) |*c| {
        if (std.ascii.eqlIgnoreCase(c.name, name)) return c;
        for (c.aliases) |a| if (std.ascii.eqlIgnoreCase(a, name)) return c;
    }
    return null;
}

/// Runs "name args..." (without the leading slash).
pub fn run(app: *App, line: []const u8) !void {
    var name, var args = splitWord(line);
    // "/image/home/me/a.png": a path pasted right after the command.
    if (find(name) == null) if (std.mem.indexOfScalar(u8, name, '/')) |slash| {
        if (find(name[0..slash]) != null) {
            args = std.mem.trim(u8, line, " ")[slash..];
            name = name[0..slash];
        }
    };
    const cmd = find(name) orelse return app.fail("Unknown command /{s} - try /help", .{name});
    cmd.run(app, args) catch |err| switch (err) {
        error.Usage => try app.fail("usage: /{s} {s}", .{ cmd.name, cmd.usage }),
        error.NotConnected => try app.fail("Not connected", .{}),
        else => try app.fail("/{s} failed: {t}", .{ cmd.name, err }),
    };
}

fn splitWord(s: []const u8) struct { []const u8, []const u8 } {
    const t = std.mem.trim(u8, s, " ");
    const sp = std.mem.indexOfScalar(u8, t, ' ') orelse return .{ t, "" };
    return .{ t[0..sp], std.mem.trim(u8, t[sp + 1 ..], " ") };
}

fn required(args: []const u8) ![]const u8 {
    if (args.len == 0) return error.Usage;
    return args;
}

// ---- tab completion ----

/// Completes the word under the cursor: command names after a leading "/",
/// otherwise names of online users and room members.
pub fn complete(app: *App) !void {
    const text = app.input.slice()[0..app.input.cursor];
    const start = if (std.mem.lastIndexOfScalar(u8, text, ' ')) |i| i + 1 else 0;
    const word = text[start..];
    if (word.len == 0) return;

    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(app.allocator);

    const is_cmd = start == 0 and word[0] == '/';
    if (is_cmd) {
        for (table) |c| if (std.ascii.startsWithIgnoreCase(c.name, word[1..])) try candidates.append(app.allocator, c.name);
    } else {
        for (app.peers.items) |p| if (std.ascii.startsWithIgnoreCase(p.name, word)) try candidates.append(app.allocator, p.name);
        if (std.ascii.startsWithIgnoreCase(app.username, word)) try candidates.append(app.allocator, app.username);
    }
    if (candidates.items.len == 0) return;

    const prefix = if (is_cmd) word[1..] else word;
    var common = candidates.items[0];
    for (candidates.items[1..]) |c| {
        var n: usize = 0;
        while (n < common.len and n < c.len and std.ascii.toLower(common[n]) == std.ascii.toLower(c[n])) n += 1;
        common = common[0..n];
    }

    if (candidates.items.len == 1 or common.len > prefix.len) {
        for (prefix) |_| app.input.backspace();
        for (common) |ch| _ = app.input.insertAscii(ch);
        if (candidates.items.len == 1) {
            // IRC style: a name at the start of a message becomes "name: ".
            const suffix = if (!is_cmd and start == 0) ": " else " ";
            for (suffix) |ch| _ = app.input.insertAscii(ch);
        }
        return;
    }
    const list = try std.mem.join(app.allocator, "  ", candidates.items);
    defer app.allocator.free(list);
    try app.system("{s}", .{list});
}

// ---- handlers ----

fn help(app: *App, args: []const u8) !void {
    if (args.len > 0) {
        const cmd = find(std.mem.trimStart(u8, args, "/")) orelse return app.fail("No command /{s}", .{args});
        try app.system("/{s} {s} - {s}", .{ cmd.name, cmd.usage, cmd.help });
        if (cmd.aliases.len > 0) {
            const al = try std.mem.join(app.allocator, ", /", cmd.aliases);
            defer app.allocator.free(al);
            try app.system("  aliases: /{s}", .{al});
        }
        return;
    }
    try app.system("Commands (Tab completes, //text sends a literal slash):", .{});
    for (table) |c| try app.system("  /{s} {s}  - {s}", .{ c.name, c.usage, c.help });
    try app.system("Keys: Tab/Ctrl+N/Ctrl+P switch · Up/Down history · PgUp/PgDn scroll · Ctrl+S find user · Ctrl+W delete word · Ctrl+C quit", .{});
}

fn join(app: *App, args: []const u8) !void {
    try app.joinRoom(try required(args));
}

fn create(app: *App, args: []const u8) !void {
    var private = false;
    var is_game = false;
    var rest = args;
    while (true) {
        const word, const tail = splitWord(rest);
        if (std.ascii.eqlIgnoreCase(word, "private") or std.ascii.eqlIgnoreCase(word, "-p")) {
            private = true;
        } else if (std.ascii.eqlIgnoreCase(word, "game") or std.ascii.eqlIgnoreCase(word, "-g")) {
            is_game = true;
        } else break;
        rest = tail;
    }
    try app.createRoom(try required(rest), is_game, private);
}

fn leave(app: *App, _: []const u8) !void {
    const c = app.activeConv();
    switch (c.kind) {
        .dm => app.removeConv(app.active),
        .room => {
            if (c.isLobby()) return app.fail("You can't leave #{s}", .{c.name});
            try app.send(.{ .type = "room_leave", .room = c.id });
        },
    }
}

fn rooms(app: *App, _: []const u8) !void {
    try app.send(.{ .type = "room_list" });
}

/// Returns the active conversation if it is a private room we hold the key for.
fn privateRoom(app: *App) ?*app_mod.Conv {
    const c = app.activeConv();
    if (c.kind != .room or !c.private) {
        if (c.kind == .room) app.system("#{s} is public - anyone can /join {s}", .{ c.name, c.id }) catch {};
        if (c.kind == .dm) app.fail("Invites are for private rooms", .{}) catch {};
        return null;
    }
    if (c.secret == null) {
        app.fail("This device has no key for {s}", .{c.name}) catch {};
        return null;
    }
    return c;
}

fn invite(app: *App, args: []const u8) !void {
    _ = privateRoom(app) orelse return;
    const life, const rest = splitWord(args);
    const ttl: ?i64 = if (life.len == 0) null else app_mod.parseDuration(life) orelse
        return app.fail("Lifetime looks like 30m, 12h, 7d or 2w", .{});
    const uses: ?u32 = if (rest.len == 0) null else std.fmt.parseInt(u32, rest, 10) catch return error.Usage;
    try app.createInvite(ttl, uses);
}

fn invites(app: *App, _: []const u8) !void {
    const c = privateRoom(app) orelse return;
    try app.send(.{ .type = "invite_list", .room = c.id });
}

fn revoke(app: *App, args: []const u8) !void {
    const c = privateRoom(app) orelse return;
    try app.send(.{ .type = "invite_revoke", .room = c.id, .invite = try required(args) });
}

fn who(app: *App, _: []const u8) !void {
    const c = app.activeConv();
    if (c.kind == .dm) return app.system("Direct conversation with {s}", .{c.name});
    try app.send(.{ .type = "room_members", .room = c.id });
}

fn online(app: *App, _: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(app.allocator);
    defer out.deinit();
    try out.writer.print("{d} online: {s} (you)", .{ app.peers.items.len + 1, app.username });
    for (app.peers.items) |p| try out.writer.print(", {s}", .{p.name});
    try app.system("{s}", .{out.written()});
}

fn msg(app: *App, args: []const u8) !void {
    const user, const text = splitWord(args);
    if (user.len == 0 or text.len == 0) return error.Usage;
    app.focus(try app.openDm(user));
    try app.sendText(text);
}

pub fn requestDm(app: *App, user: []const u8) !void {
    if (std.ascii.eqlIgnoreCase(user, app.username)) return app.fail("That's you!", .{});
    if (app.findPeer(user) == null) return app.fail("{s} is not online", .{user});
    try app.send(.{ .type = "dm_request", .to = user });
    app.focus(try app.openDm(user));
    try app.system("DM request sent to {s}. You can already write - messages are end-to-end encrypted.", .{user});
}

fn dm(app: *App, args: []const u8) !void {
    try requestDm(app, try required(args));
}

fn me(app: *App, args: []const u8) !void {
    const text = try std.fmt.allocPrint(app.allocator, "/me {s}", .{try required(args)});
    defer app.allocator.free(text);
    try app.sendText(text);
}

fn sendImage(app: *App, args: []const u8) !void {
    try app.sendImageFile(try required(args));
}

fn images(app: *App, args: []const u8) !void {
    if (args.len == 0) {
        return app.system("Images are shown as {t} (cell {d}x{d}px). /images sixel|blocks|off to change.", .{ app.image_mode, app.cell_w, app.cell_h });
    }
    const mode = std.meta.stringToEnum(app_mod.ImageMode, args) orelse return error.Usage;
    app.setImageMode(mode);
    try app.system("Images are now shown as {t}", .{mode});
}

fn gameRoom(app: *App) ![]const u8 {
    const c = app.activeConv();
    if (c.kind != .room or !c.is_game) {
        try app.fail("Games live in game rooms - make one with /create game <name>", .{});
        return error.Reported;
    }
    return c.id;
}

fn game(app: *App, args: []const u8) !void {
    const room = gameRoom(app) catch return;
    try app.send(.{ .type = "game_new", .room = room, .game = try required(args) });
}

fn play(app: *App, _: []const u8) !void {
    const room = gameRoom(app) catch return;
    try app.send(.{ .type = "game_join", .room = room });
}

fn move(app: *App, args: []const u8) !void {
    const room = gameRoom(app) catch return;
    try app.send(.{ .type = "game_move", .room = room, .move = try required(args) });
}

fn board(app: *App, _: []const u8) !void {
    const room = gameRoom(app) catch return;
    try app.send(.{ .type = "game_state", .room = room });
}

fn forfeit(app: *App, _: []const u8) !void {
    const room = gameRoom(app) catch return;
    try app.send(.{ .type = "game_quit", .room = room });
}

fn roll(app: *App, args: []const u8) !void {
    const c = app.activeConv();
    if (c.kind != .room) return app.fail("/roll works in rooms, so everyone sees the result", .{});
    try app.send(.{ .type = "roll", .room = c.id, .message = args });
}

fn scores(app: *App, args: []const u8) !void {
    try app.send(.{ .type = "scores", .game = if (args.len > 0) args else null });
}

fn clear(app: *App, _: []const u8) !void {
    app.activeConv().clearMessages(app.allocator);
    app.scroll = 0;
}

fn server(app: *App, _: []const u8) !void {
    try app.system("Server: {s} ({s}) · logged in as {s} · {d} conversations", .{
        app.server_url, if (app.connected) "connected" else "disconnected", app.username, app.convs.items.len,
    });
}

fn quit(app: *App, _: []const u8) !void {
    app.should_quit = true;
}

test "every command and alias is unique" {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (table) |c| {
        try std.testing.expect(!seen.contains(c.name));
        try seen.put(std.testing.allocator, c.name, {});
        for (c.aliases) |a| {
            try std.testing.expect(!seen.contains(a));
            try seen.put(std.testing.allocator, a, {});
        }
    }
}

test splitWord {
    const a, const b = splitWord("  msg   alice hi there ");
    try std.testing.expectEqualStrings("msg", a);
    try std.testing.expectEqualStrings("alice hi there", b);
}

fn devices(app: *App, args: []const u8) !void {
    if (args.len == 0) return app.send(.{ .type = "device_list", .access = &app.device_token });
    const sub_cmd, const rest = splitWord(args);
    if (!std.ascii.eqlIgnoreCase(sub_cmd, "forget") or rest.len == 0) return error.Usage;
    try app.send(.{ .type = "device_forget", .device = rest, .access = &app.device_token });
}
