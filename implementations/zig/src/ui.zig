//! Rendering. Everything here is read-only over App and allocates from a
//! per-frame arena that is reset before each draw.

const std = @import("std");
const zt = @import("zigtui");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Conv = app_mod.Conv;
const image = @import("image.zig");

const Allocator = std.mem.Allocator;
const Span = zt.text.Span;
const Line = zt.text.Line;

const bg = rgb(0, 0, 0);
const panel = rgb(10, 10, 10);
const sidebar_bg = rgb(8, 8, 8);
const log_bg = rgb(20, 18, 16);
const border = rgb(50, 50, 50);
const dim = rgb(90, 90, 90);
const rounded = zt.widgets.BorderSet.rounded();

pub fn render(app: *App, a: Allocator, frame: *zt.Frame) !void {
    fillArea(frame, frame.area, .{ .bg = bg });

    // Built by hand: zt.split under-sizes a .fill that sits between fixed rows.
    const area = frame.area;
    const header_h: u16 = @min(3, area.height);
    const footer_h: u16 = @min(4, area.height - header_h);
    const outer = [3]zt.Rect{
        .{ .x = area.x, .y = area.y, .width = area.width, .height = header_h },
        .{ .x = area.x, .y = area.y + header_h, .width = area.width, .height = area.height - header_h - footer_h },
        .{ .x = area.x, .y = area.y + area.height - footer_h, .width = area.width, .height = footer_h },
    };
    const middle = try zt.split(a, outer[1], .horizontal, &.{ .{ .length = 24 }, .{ .fill = 1 } });

    try renderHeader(app, a, frame, outer[0]);
    try renderSidebar(app, a, frame, middle[0]);
    try renderMain(app, a, frame, middle[1]);
    try renderFooter(app, a, frame, outer[2]);

    switch (app.mode) {
        .normal => {},
        .user_picker => try renderPicker(app, a, frame),
        .dm_request => try renderDmRequest(app, a, frame),
    }
    if (app.popup) |p| {
        const rem = @max(0, @divTrunc(p.until_ms - app_mod.nowMs(app.io), 1000));
        const txt = try std.fmt.allocPrint(a, "{s}\n\n(closes in {d}s)", .{ p.message, rem });
        frame.renderWidget(zt.widgets.Popup{
            .title = p.title,
            .text = txt,
            .width = @min(frame.area.width -| 4, 64),
            .height = 7,
            .style = .{ .fg = .black, .bg = rgb(255, 140, 0) },
            .block_style = .{ .fg = .black, .bg = rgb(255, 140, 0) },
            .border_set = rounded,
        }, frame.area);
    }
}

fn convPrefix(c: *const Conv) []const u8 {
    return switch (c.kind) {
        .dm => "@",
        .room => if (c.is_game) "♟" else if (c.private) "◆" else "#",
    };
}

fn describeConv(a: Allocator, c: *const Conv) ![]const u8 {
    return switch (c.kind) {
        .dm => std.fmt.allocPrint(a, "@{s} · {s}", .{
            c.name,
            if (c.pubkey != null) "end-to-end encrypted DM" else "waiting for their key",
        }),
        .room => std.fmt.allocPrint(a, "{s} {s} · {s}{s}{d} member{s}", .{
            convPrefix(c),
            c.name,
            if (c.is_game) "game room · " else "",
            if (!c.private) "" else if (c.secret != null) "private · e2e · " else "private · NO KEY · ",
            c.members,
            app_mod.plural(c.members),
        }),
    };
}

fn renderHeader(app: *App, a: Allocator, frame: *zt.Frame, area: zt.Rect) !void {
    const c = app.activeConv();
    const body = try std.fmt.allocPrint(a, " {s}  {s}  {s}   │  {s}", .{
        app.username,
        if (app.connected) "● online" else "○ OFFLINE",
        app.host,
        try describeConv(a, c),
    });
    frame.renderWidget(zt.widgets.Paragraph{
        .text = body,
        .style = .{ .fg = if (app.connected) .white else .bright_red, .bg = panel },
        .block = .{ .title = " ◈ clichat ◈ ", .border_set = rounded, .style = .{ .fg = border, .bg = panel } },
        .wrap = false,
    }, area);
}

fn renderSidebar(app: *App, a: Allocator, frame: *zt.Frame, area: zt.Rect) !void {
    var entries: std.ArrayList(zt.widgets.NavEntry) = .empty;
    const heading: zt.Style = .{ .fg = dim, .bg = sidebar_bg };

    try entries.append(a, .{ .label = "rooms", .style = heading });
    var shown_dm_heading = false;
    for (app.convs.items, 0..) |*c, i| {
        if (c.kind == .dm and !shown_dm_heading) {
            shown_dm_heading = true;
            try entries.append(a, .{ .label = "", .style = heading });
            try entries.append(a, .{ .label = "direct", .style = heading });
        }
        const online = c.kind == .dm and app.findPeer(c.id) != null;
        try entries.append(a, .{
            .label = try std.fmt.allocPrint(a, "{s} {s}", .{ convPrefix(c), c.name }),
            .style = .{ .fg = if (c.kind == .dm) colorFromName(c.color) else .bright_white, .bg = sidebar_bg },
            .active = i == app.active,
            .unread = c.unread,
            .online = online,
            .no_key = (c.kind == .room and c.private and c.secret == null) or (c.kind == .dm and c.pubkey == null),
        });
    }

    frame.renderWidget(zt.widgets.NavList{
        .entries = entries.items,
        .style = .{ .fg = .bright_black, .bg = sidebar_bg },
        .block = .{ .title = " nav ", .title_bottom = " Ctrl+N/P ", .border_set = rounded, .style = .{ .fg = rgb(40, 40, 40), .bg = sidebar_bg } },
    }, area);
}

fn renderMain(app: *App, a: Allocator, frame: *zt.Frame, area: zt.Rect) !void {
    const c = app.activeConv();
    var log_area = area;

    if (c.game) |g| {
        const board_lines = std.mem.count(u8, g.board, "\n") + 1;
        const want: u16 = @intCast(@min(board_lines + 4, area.height / 2));
        const parts = try zt.split(a, area, .vertical, &.{ .{ .length = want }, .{ .fill = 1 } });
        log_area = parts[1];

        var lines: std.ArrayList(Line) = .empty;
        var it = std.mem.splitScalar(u8, g.board, '\n');
        while (it.next()) |l| try lines.append(a, .{ .spans = try boardSpans(a, l) });
        try lines.append(a, .{ .spans = &.{} });
        const status_style: zt.Style = if (g.over)
            .{ .fg = .bright_green, .modifier = .{ .bold = true } }
        else if (std.ascii.eqlIgnoreCase(g.turn, app.username))
            .{ .fg = .bright_yellow, .modifier = .{ .bold = true } }
        else
            .{ .fg = .white };
        const status = if (!g.over and std.ascii.eqlIgnoreCase(g.turn, app.username))
            try std.fmt.allocPrint(a, " ▶ your move · {s}", .{g.status})
        else
            try std.fmt.allocPrint(a, " {s}", .{g.status});
        try lines.append(a, .{ .spans = try a.dupe(Span, &.{.{ .content = status, .style = status_style }}) });

        frame.renderWidget(zt.widgets.LogView{
            .lines = lines.items,
            .base_style = .{ .bg = panel },
            .show_scrollbar = false,
            .block = .{
                .title = try std.fmt.allocPrint(a, " ♟ {s} ", .{g.name}),
                .title_bottom = try std.fmt.allocPrint(a, " {s} ", .{g.players}),
                .border_set = rounded,
                .style = .{ .fg = rgb(90, 70, 40), .bg = panel },
            },
        }, parts[0]);
    }

    const hint = if (app.scroll > 0)
        try std.fmt.allocPrint(a, " ↑{d}  End=latest ", .{app.scroll})
    else
        " PgUp/PgDn ";
    // Room for images: inside the border, minus scrollbar and indent.
    const box: ImageBox = .{
        .cols = @intCast(std.math.clamp(@as(i32, log_area.width) - 5, 1, 160)),
        .rows = @intCast(std.math.clamp(@divTrunc(@as(i32, log_area.height) - 2, 3) * 2, 3, 24)),
    };
    const lines = try messageLines(app, a, c, box);
    app.log_lines = lines.len;
    frame.renderWidget(zt.widgets.LogView{
        .lines = lines,
        .scroll_offset = app.scroll,
        .base_style = .{ .bg = log_bg },
        .block = .{
            .title = try std.fmt.allocPrint(a, " {s} {s} ", .{ convPrefix(c), c.name }),
            .title_bottom = hint,
            .border_set = rounded,
            .style = .{ .fg = rgb(40, 40, 40), .bg = log_bg },
        },
        .show_scrollbar = true,
    }, log_area);
    if (app.image_mode == .kitty and log_area.width > 2 and log_area.height > 2) placeKitty(app.kitty_slots, frame, .{
        .x = log_area.x + 1,
        .y = log_area.y + 1,
        .width = log_area.width - 2,
        .height = log_area.height - 2,
    });
}

/// Colours X and O pieces on a game board line.
fn boardSpans(a: Allocator, line: []const u8) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    var start: usize = 0;
    for (line, 0..) |ch, i| {
        const style: ?zt.Style = switch (ch) {
            'X' => .{ .fg = .bright_red, .modifier = .{ .bold = true } },
            'O' => .{ .fg = .bright_cyan, .modifier = .{ .bold = true } },
            else => null,
        };
        if (style) |s| {
            if (i > start) try spans.append(a, .{ .content = line[start..i], .style = .{ .fg = rgb(150, 150, 150) } });
            try spans.append(a, .{ .content = line[i .. i + 1], .style = s });
            start = i + 1;
        }
    }
    if (start < line.len) try spans.append(a, .{ .content = line[start..], .style = .{ .fg = rgb(150, 150, 150) } });
    const out = try a.alloc(Span, spans.items.len + 1);
    out[0] = .{ .content = " " };
    @memcpy(out[1..], spans.items);
    return out;
}

fn mentions(text: []const u8, name: []const u8) bool {
    if (name.len == 0 or text.len < name.len) return false;
    var i: usize = 0;
    while (i + name.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + name.len], name)) return true;
    }
    return false;
}

const ImageBox = struct { cols: u16, rows: u16 };

const image_indent = "   ";
const max_sixel_slots = 2048;

/// Placeholder rows for sixel images carry the image slot and row in an
/// otherwise invisible foreground colour on a blank cell; drawSixels reads
/// them back from the screen buffer to learn where each image landed.
fn markerStyle(slot: usize, row: usize) zt.Style {
    return .{ .fg = rgb(0xF0 | @as(u8, @intCast(slot >> 8)), @truncate(slot), @intCast(row)) };
}

pub fn sixelMarker(cell: zt.Cell) ?struct { slot: usize, row: u32 } {
    const c = switch (cell.style.fg) {
        .rgb => |v| v,
        else => return null,
    };
    if (c.r & 0xF8 != 0xF0) return null;
    return .{ .slot = (@as(usize, c.r & 0x07) << 8) | c.g, .row = c.b };
}

fn paletteColor(img: *const image.Image, i: u8) zt.Color {
    const v = img.rgb(i);
    return rgb(v[0], v[1], v[2]);
}

/// Replaces kitty marker rows in the log with Unicode placeholder cells:
/// U+10EEEE in the image id's colour, with the row and column numbers as
/// combining diacritics on every cell. Written straight into the buffer,
/// because the text widget does not know most of these combining marks.
fn placeKitty(slots: []const app_mod.KittySlot, frame: *zt.Frame, area: zt.Rect) void {
    const buf = frame.buffer;
    const right = area.x + area.width;
    var y = area.y;
    while (y < area.y + area.height) : (y += 1) {
        var x = area.x;
        while (x < right) : (x += 1) {
            const m = sixelMarker(buf.cells[@as(usize, y) * buf.width + x]) orelse continue;
            if (m.slot >= slots.len) break;
            const s = slots[m.slot];
            if (m.row >= image.kitty_diacritics.len) break;
            const style: zt.Style = .{ .fg = rgb(@truncate(s.id >> 16), @truncate(s.id >> 8), @truncate(s.id)), .bg = log_bg };
            var col: u16 = 0;
            while (col < s.cols and col < image.kitty_diacritics.len and x + col < right) : (col += 1) {
                var cell: [12]u8 = undefined;
                // usize: utf8Encode returns u3, and a cell is up to 12 bytes.
                var n: usize = std.unicode.utf8Encode(image.kitty_placeholder, cell[0..]) catch break;
                n += std.unicode.utf8Encode(image.kitty_diacritics[m.row], cell[n..]) catch break;
                n += std.unicode.utf8Encode(image.kitty_diacritics[col], cell[n..]) catch break;
                buf.setText(x + col, y, cell[0..n], 1, style);
            }
            break;
        }
    }
}

/// One row of an image drawn with half blocks: each cell shows two pixels.
fn blockRow(a: Allocator, img: image.Image, fit: image.Fit, row: u32) ![]Span {
    const spans = try a.alloc(Span, fit.cols + 1);
    spans[0] = .{ .content = image_indent };
    for (spans[1..], 0..) |*s, x| {
        const xx: u32 = @intCast(x);
        const top = img.sample(xx, row * 2, fit.dw, fit.dh);
        const bot = if (row * 2 + 1 < fit.dh) img.sample(xx, row * 2 + 1, fit.dw, fit.dh) else image.transparent;
        s.* = if (top != image.transparent)
            .{ .content = "▀", .style = .{ .fg = paletteColor(&img, top), .bg = if (bot != image.transparent) paletteColor(&img, bot) else log_bg } }
        else if (bot != image.transparent)
            .{ .content = "▄", .style = .{ .fg = paletteColor(&img, bot), .bg = log_bg } }
        else
            .{ .content = " " };
    }
    return spans;
}

fn messageLines(app: *App, a: Allocator, c: *const Conv, box: ImageBox) ![]Line {
    const src = c.messages.items;
    var out: std.ArrayList(Line) = try .initCapacity(a, src.len);
    var slots: std.ArrayList(app_mod.SixelSlot) = .empty;
    var kitty_slots: std.ArrayList(app_mod.KittySlot) = .empty;
    const ts_style: zt.Style = .{ .fg = rgb(80, 80, 80), .bg = rgb(18, 18, 18) };
    for (src) |*e| {
        const ts = try std.fmt.allocPrint(a, " {f} ", .{fmtTime(e.ts_ms + app.utc_offset_s * 1000)});
        const line = try out.addOne(a);
        line.* = .{ .spans = switch (e.kind) {
            .image => try a.dupe(Span, &.{
                .{ .content = ts, .style = ts_style },
                .{ .content = " " },
                .{ .content = e.username, .style = .{ .fg = colorFromName(e.color), .modifier = .{ .bold = true } } },
                .{ .content = " › ", .style = .{ .fg = dim } },
                .{ .content = "▣ ", .style = .{ .fg = .bright_cyan } },
                .{ .content = e.message, .style = .{ .fg = dim } },
                .{ .content = if (app.image_mode == .off) "  (/images blocks to show)" else "", .style = .{ .fg = dim } },
            }),
            .chat => blk: {
                const mine = std.ascii.eqlIgnoreCase(e.username, app.username);
                const ping = !mine and mentions(e.message, app.username);
                break :blk try a.dupe(Span, &.{
                    .{ .content = ts, .style = ts_style },
                    .{ .content = " " },
                    .{ .content = e.username, .style = .{ .fg = colorFromName(e.color), .modifier = .{ .bold = true } } },
                    .{ .content = " › ", .style = .{ .fg = dim } },
                    .{ .content = e.message, .style = if (ping) .{ .fg = .bright_yellow, .modifier = .{ .bold = true } } else .{} },
                });
            },
            .emote => try a.dupe(Span, &.{
                .{ .content = ts, .style = ts_style },
                .{ .content = " * ", .style = .{ .fg = .magenta } },
                .{ .content = e.username, .style = .{ .fg = colorFromName(e.color), .modifier = .{ .bold = true } } },
                .{ .content = " " },
                .{ .content = e.message, .style = .{ .fg = .magenta } },
            }),
            .notice => try a.dupe(Span, &.{
                .{ .content = ts, .style = ts_style },
                .{ .content = " » ", .style = .{ .fg = .yellow } },
                .{ .content = e.message, .style = .{ .fg = .yellow } },
            }),
            .system => try a.dupe(Span, &.{
                .{ .content = " ◆ ", .style = .{ .fg = .black, .bg = .cyan } },
                .{ .content = " " },
                .{ .content = e.message, .style = .{ .fg = .cyan } },
            }),
            .err => try a.dupe(Span, &.{
                .{ .content = " ✕ ", .style = .{ .fg = .white, .bg = .red } },
                .{ .content = " " },
                .{ .content = e.message, .style = .{ .fg = .bright_red } },
            }),
        } };

        const img = if (e.image) |*i| i else continue;
        switch (app.image_mode) {
            .off => {},
            .kitty => {
                if (kitty_slots.items.len >= max_sixel_slots) continue;
                const fit = image.fitSixel(img.*, app.cell_w, app.cell_h, box.cols, box.rows);
                const slot = kitty_slots.items.len;
                try kitty_slots.append(a, .{ .id = e.gfx_id, .img = img, .cols = fit.cols, .rows = fit.rows });
                for (0..@min(fit.rows, 255)) |r| try out.append(a, .{ .spans = try a.dupe(Span, &.{
                    .{ .content = image_indent },
                    .{ .content = " ", .style = markerStyle(slot, r) },
                }) });
            },
            .blocks => {
                const fit = image.fitBlocks(img.*, @min(box.cols, 80), box.rows);
                for (0..fit.rows) |r| try out.append(a, .{ .spans = try blockRow(a, img.*, fit, @intCast(r)) });
            },
            .sixel => {
                if (slots.items.len >= max_sixel_slots) continue;
                const fit = image.fitSixel(img.*, app.cell_w, app.cell_h, box.cols, box.rows);
                const slot = slots.items.len;
                try slots.append(a, .{ .img = img, .fit = fit });
                for (0..@min(fit.rows, 255)) |r| try out.append(a, .{ .spans = try a.dupe(Span, &.{
                    .{ .content = image_indent },
                    .{ .content = " ", .style = markerStyle(slot, r) },
                }) });
            },
        }
    }
    app.sixel_slots = slots.items;
    app.kitty_slots = kitty_slots.items;
    return out.items;
}

fn renderFooter(app: *App, a: Allocator, frame: *zt.Frame, area: zt.Rect) !void {
    const c = app.activeConv();
    const hints: []const u8 = switch (c.kind) {
        .dm => " /leave closes · /help · Tab complete · Ctrl+N/P switch · Ctrl+C quit",
        .room => if (c.is_game)
            " /game ttt|c4|rps|guess · /play · /mv <n> · /ff · /roll · /scores"
        else if (c.private)
            " /invite share link · /who · /leave · /help · Ctrl+C quit"
        else
            " /help · /rooms · /join · /create · Tab complete · Ctrl+S find user · Ctrl+C quit",
    };
    const rows = try zt.split(a, area, .vertical, &.{ .{ .length = 1 }, .{ .fill = 1 } });
    frame.renderWidget(zt.widgets.Paragraph{ .text = hints, .style = .{ .fg = rgb(80, 80, 80), .bg = panel }, .wrap = false }, rows[0]);
    frame.renderWidget(zt.widgets.Input{
        .value = app.input.slice(),
        .cursor = app.input.cursor,
        .show_cursor = app.cursor_visible,
        .prompt = try std.fmt.allocPrint(a, "{s}{s}> ", .{ convPrefix(c), c.name }),
        .placeholder = if (c.kind == .dm) "encrypted message..." else "message, or /command...",
        .style = .{ .fg = .white, .bg = panel },
        .placeholder_style = .{ .fg = rgb(80, 80, 80), .bg = panel },
        .block = .{ .title = " input ", .border_set = rounded, .style = .{ .fg = border, .bg = panel } },
    }, rows[1]);
}

fn renderPicker(app: *App, a: Allocator, frame: *zt.Frame) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("$ {s}\n\n", .{app.pickerQuery()});
    var n: usize = 0;
    while (app.pickerMatch(n)) |pi| : (n += 1) {
        if (n >= 8) break;
        try w.print(" {s} {s}\n", .{ if (n == app.picker_sel) "▶" else " ", app.peers.items[pi].name });
    }
    if (n == 0) try w.writeAll("  nobody online matches\n");
    frame.renderWidget(zt.widgets.Popup{
        .title = " find user · Enter=DM · Esc=cancel ",
        .text = out.written(),
        .width = 44,
        .height = 13,
        .style = .{ .fg = .white, .bg = rgb(15, 15, 15) },
        .block_style = .{ .fg = rgb(80, 80, 80), .bg = rgb(15, 15, 15) },
        .border_set = rounded,
    }, frame.area);
}

fn renderDmRequest(app: *App, a: Allocator, frame: *zt.Frame) !void {
    const from = app.incoming_from orelse return;
    frame.renderWidget(zt.widgets.Popup{
        .title = " incoming DM request ",
        .text = try std.fmt.allocPrint(a, "{s} wants to DM you\n\n [Y/Enter] accept    [N/Esc] decline", .{from}),
        .width = 48,
        .height = 7,
        .style = .{ .fg = .white, .bg = rgb(15, 15, 15) },
        .block_style = .{ .fg = rgb(80, 80, 80), .bg = rgb(15, 15, 15) },
        .border_set = rounded,
    }, frame.area);
}

// ---- small helpers ----

pub fn colorFromName(name: []const u8) zt.Color {
    const map = std.StaticStringMap(zt.Color).initComptime(.{
        .{ "red", .red },                      .{ "green", .green },
        .{ "yellow", .yellow },                .{ "blue", .blue },
        .{ "magenta", .magenta },              .{ "cyan", .cyan },
        .{ "brightRed", .bright_red },         .{ "brightGreen", .bright_green },
        .{ "brightYellow", .bright_yellow },   .{ "brightBlue", .bright_blue },
        .{ "brightMagenta", .bright_magenta }, .{ "brightCyan", .bright_cyan },
    });
    return map.get(name) orelse .white;
}

const TimeFmt = struct {
    ts_ms: i64,
    pub fn format(self: TimeFmt, writer: *std.Io.Writer) !void {
        const day_seconds: u32 = @intCast(@mod(@divFloor(self.ts_ms, 1000), 86400));
        try writer.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ day_seconds / 3600, (day_seconds % 3600) / 60, day_seconds % 60 });
    }
};

fn fmtTime(ts_ms: i64) TimeFmt {
    return .{ .ts_ms = ts_ms };
}

fn fillArea(frame: *zt.Frame, area: zt.Rect, style: zt.Style) void {
    var y = area.y;
    while (y < area.y + area.height) : (y += 1) {
        var x = area.x;
        while (x < area.x + area.width) : (x += 1) frame.buffer.setSymbol(x, y, ' ', style);
    }
}

fn rgb(r: u8, g: u8, b: u8) zt.Color {
    return .{ .rgb = .{ .r = r, .g = g, .b = b } };
}

test placeKitty {
    const a = std.testing.allocator;
    var buf = try zt.Buffer.init(a, 20, 3);
    defer buf.deinit();
    var frame = zt.Frame.init(&buf, .{ .x = 0, .y = 0, .width = 20, .height = 3 });
    // A marker for image slot 0, image row 5, at (2, 1).
    buf.setText(2, 1, " ", 1, markerStyle(0, 5));
    var px = [_]u8{0};
    const img: image.Image = .{ .w = 1, .h = 1, .px = &px };
    const slots = [_]app_mod.KittySlot{.{ .id = 0x010203, .img = &img, .cols = 4, .rows = 6 }};
    placeKitty(&slots, &frame, .{ .x = 0, .y = 0, .width = 20, .height = 3 });

    var want: [12]u8 = undefined;
    for (0..4) |col| {
        var n: usize = try std.unicode.utf8Encode(image.kitty_placeholder, &want);
        n += try std.unicode.utf8Encode(image.kitty_diacritics[5], want[n..]);
        n += try std.unicode.utf8Encode(image.kitty_diacritics[col], want[n..]);
        const cell = buf.cells[1 * 20 + 2 + col];
        try std.testing.expectEqualStrings(want[0..n], cell.symbol[0..cell.symbol_len]);
        try std.testing.expectEqual(zt.Color{ .rgb = .{ .r = 1, .g = 2, .b = 3 } }, cell.style.fg);
    }
    try std.testing.expectEqual(@as(u8, 1), buf.cells[1 * 20 + 6].symbol_len); // untouched after the image
}

test "sixel markers round trip" {
    var cell: zt.Cell = .{};
    cell.style = markerStyle(1234, 17);
    const m = sixelMarker(cell).?;
    try std.testing.expectEqual(@as(usize, 1234), m.slot);
    try std.testing.expectEqual(@as(u32, 17), m.row);
    cell.style = .{ .fg = rgb(255, 140, 0) };
    try std.testing.expect(sixelMarker(cell) == null);
}

test mentions {
    try std.testing.expect(mentions("hey Alice!", "alice"));
    try std.testing.expect(!mentions("hey bob", "alice"));
}
