//! Images: loading (decoding is zigimg's: PNG, JPEG, GIF, BMP, TIFF, TGA,
//! QOI, PNM...), shrinking to a palette chosen for each image, the wire
//! blob, and rendering as sixel.
//!
//! Wire blob (before base64 / encryption):
//!   "CIM2" | width u16le | height u16le | n u8 | n*3 palette bytes (RGB)
//!          | zlib(width*height palette indices)
//! Index 255 is transparent (as is any index >= n). The older "CIM1" has no
//! palette and uses the fixed 6x6x6 cube + greys below; it still decodes.
//! Receivers render from these pixels themselves, so a peer can never
//! smuggle terminal escape sequences in an image.

const std = @import("std");
const flate = std.compress.flate;
const zigimg = @import("zigimg");
const Allocator = std.mem.Allocator;

pub const transparent: u8 = 255;
const magic_v1 = "CIM1";
const magic = "CIM2";
/// Largest image accepted off the wire, per side.
pub const max_wire_side = 2048;
/// Sent images are shrunk to fit this box first...
pub const send_max_w = 640;
pub const send_max_h = 480;
/// ...and then further until the blob fits. 400000 bytes stays under the
/// server's 576 KiB image limit after encryption overhead and base64.
pub const max_blob = 400_000;
/// Colours per image; index 255 is reserved for transparency.
pub const max_colors = 255;
/// Refuse to decode anything larger than this many pixels.
pub const max_source_pixels = 40 * 1024 * 1024;

// ---- legacy CIM1 palette: 6x6x6 colour cube + 24 greys ----

const cube_levels = [6]u8{ 0, 51, 102, 153, 204, 255 };

pub fn paletteRgb(i: u8) [3]u8 {
    if (i < 216) return .{ cube_levels[i / 36], cube_levels[(i / 6) % 6], cube_levels[i % 6] };
    if (i < 240) {
        const v: u8 = 8 + 10 * (i - 216);
        return .{ v, v, v };
    }
    return .{ 0, 0, 0 };
}

fn dist2(a: [3]i32, b: [3]u8) i32 {
    const dr = a[0] - b[0];
    const dg = a[1] - b[1];
    const db = a[2] - b[2];
    return dr * dr + dg * dg + db * db;
}

// ---- pixel containers ----

/// 8-bit RGBA, row major.
pub const Rgba = struct {
    w: u32,
    h: u32,
    px: []u8,

    pub fn deinit(self: Rgba, a: Allocator) void {
        a.free(self.px);
    }
};

/// Palette indices, row major, plus the image's own palette. This is what
/// gets sent and displayed.
pub const Image = struct {
    w: u16,
    h: u16,
    px: []u8,
    palette: [256][3]u8 = @splat(.{ 0, 0, 0 }),
    ncolors: u16 = 0,

    pub fn rgb(self: *const Image, i: u8) [3]u8 {
        return self.palette[i];
    }

    pub fn deinit(self: Image, a: Allocator) void {
        a.free(self.px);
    }

    pub fn at(self: Image, x: u32, y: u32) u8 {
        return self.px[@as(usize, y) * self.w + x];
    }

    /// Pixel of the image scaled (nearest neighbour) to dw x dh.
    pub fn sample(self: Image, x: u32, y: u32, dw: u32, dh: u32) u8 {
        const sx = @min(self.w - 1, @as(u64, x) * self.w / dw);
        const sy = @min(self.h - 1, @as(u64, y) * self.h / dh);
        return self.at(@intCast(sx), @intCast(sy));
    }
};

// ---- loading ----

pub const LoadError = error{
    UnsupportedFormat,
    ImageTooLarge,
    BadImage,
};

/// Reads and decodes an image file.
pub fn loadFile(a: Allocator, io: std.Io, path: []const u8) !Rgba {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20));
    defer a.free(data);
    return decodeAny(a, data);
}

/// Decodes any format zigimg knows (first frame of animations) to RGBA,
/// upright according to the JPEG EXIF orientation.
pub fn decodeAny(a: Allocator, data: []const u8) !Rgba {
    var img = zigimg.Image.fromMemory(a, data) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => error.UnsupportedFormat,
        else => error.BadImage,
    };
    defer img.deinit(a);
    if (img.width == 0 or img.height == 0) return error.BadImage;
    if (@as(u64, img.width) * img.height > max_source_pixels) return error.ImageTooLarge;
    img.convert(a, .rgba32) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.UnsupportedFormat,
    };
    const rgba: Rgba = .{
        .w = @intCast(img.width),
        .h = @intCast(img.height),
        .px = try a.dupe(u8, std.mem.sliceAsBytes(img.pixels.rgba32)),
    };
    const o = exifOrientation(data);
    if (o == 1) return rgba;
    defer rgba.deinit(a);
    return orient(a, rgba, o);
}

/// The EXIF orientation (1-8) of a JPEG, 1 when absent.
pub fn exifOrientation(data: []const u8) u8 {
    if (!std.mem.startsWith(u8, data, "\xff\xd8")) return 1;
    var pos: usize = 2;
    while (pos + 4 <= data.len and data[pos] == 0xff) {
        const marker = data[pos + 1];
        if (marker == 0xda or marker == 0xd9) return 1; // image data: no EXIF
        const len = std.mem.readInt(u16, data[pos + 2 ..][0..2], .big);
        if (len < 2 or pos + 2 + len > data.len) return 1;
        const seg = data[pos + 4 .. pos + 2 + len];
        pos += 2 + len;
        if (marker != 0xe1 or seg.len < 14 or !std.mem.startsWith(u8, seg, "Exif\x00\x00")) continue;
        const t = seg[6..];
        const endian: std.builtin.Endian = if (t[0] == 'I' and t[1] == 'I') .little else if (t[0] == 'M' and t[1] == 'M') .big else return 1;
        const ifd = std.mem.readInt(u32, t[4..8], endian);
        if (@as(usize, ifd) + 2 > t.len) return 1;
        const count = std.mem.readInt(u16, t[ifd..][0..2], endian);
        for (0..count) |i| {
            const e = ifd + 2 + i * 12;
            if (e + 12 > t.len) return 1;
            if (std.mem.readInt(u16, t[e..][0..2], endian) != 0x0112) continue;
            const v = std.mem.readInt(u16, t[e + 8 ..][0..2], endian);
            return if (v >= 1 and v <= 8) @intCast(v) else 1;
        }
        return 1;
    }
    return 1;
}

/// Applies an EXIF orientation (2-8) by flipping / rotating into a new image.
pub fn orient(a: Allocator, src: Rgba, o: u8) !Rgba {
    const swap = o >= 5;
    const w = if (swap) src.h else src.w;
    const h = if (swap) src.w else src.h;
    const px = try a.alloc(u8, src.px.len);
    for (0..h) |y| for (0..w) |x| {
        const sx: usize, const sy: usize = switch (o) {
            2 => .{ src.w - 1 - x, y },
            3 => .{ src.w - 1 - x, src.h - 1 - y },
            4 => .{ x, src.h - 1 - y },
            5 => .{ y, x },
            6 => .{ y, src.h - 1 - x },
            7 => .{ src.w - 1 - y, src.h - 1 - x },
            8 => .{ src.w - 1 - y, x },
            else => .{ x, y },
        };
        @memcpy(px[(y * w + x) * 4 ..][0..4], src.px[(sy * src.w + sx) * 4 ..][0..4]);
    };
    return .{ .w = w, .h = h, .px = px };
}

// ---- zlib ----

pub fn inflate(a: Allocator, data: []const u8, limit: usize) ![]u8 {
    var in: std.Io.Reader = .fixed(data);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var d: flate.Decompress = .init(&in, .zlib, window);
    return d.reader.allocRemaining(a, .limited(limit + 1));
}

pub fn deflate(a: Allocator, data: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(a, data.len / 2 + 64);
    defer out.deinit();
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    const c = try a.create(flate.Compress); // ~224 KiB, keep it off the stack
    defer a.destroy(c);
    c.* = try flate.Compress.init(&out.writer, window, .zlib, .level_9);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

// ---- shrinking and palette conversion ----

/// Area-average downscale (never upscales). Colours are alpha weighted so
/// transparent edges do not turn dark.
pub fn resize(a: Allocator, src: Rgba, dw: u32, dh: u32) !Rgba {
    const px = try a.alloc(u8, @as(usize, dw) * dh * 4);
    for (0..dh) |dy| {
        const y0 = dy * src.h / dh;
        const y1 = @max(y0 + 1, (dy + 1) * src.h / dh);
        for (0..dw) |dx| {
            const x0 = dx * src.w / dw;
            const x1 = @max(x0 + 1, (dx + 1) * src.w / dw);
            var sum: [4]u64 = @splat(0);
            for (y0..y1) |y| for (x0..x1) |x| {
                const s = src.px[(y * src.w + x) * 4 ..][0..4];
                const al: u64 = s[3];
                sum[0] += s[0] * al;
                sum[1] += s[1] * al;
                sum[2] += s[2] * al;
                sum[3] += al;
            };
            const n: u64 = (y1 - y0) * (x1 - x0);
            const d = px[(dy * dw + dx) * 4 ..][0..4];
            if (sum[3] == 0) {
                d.* = .{ 0, 0, 0, 0 };
            } else {
                d.* = .{ @intCast(sum[0] / sum[3]), @intCast(sum[1] / sum[3]), @intCast(sum[2] / sum[3]), @intCast(sum[3] / n) };
            }
        }
    }
    return .{ .w = dw, .h = dh, .px = px };
}

/// Picks up to 255 colours for this image (zigimg's octree quantizer) and
/// Floyd-Steinberg dithers onto them; alpha < 128 becomes transparent.
pub fn quantize(a: Allocator, src: Rgba) !Image {
    if (src.w > std.math.maxInt(u16) or src.h > std.math.maxInt(u16)) return error.ImageTooLarge;
    const w: usize = src.w;
    const n = w * src.h;

    var img: Image = .{ .w = @intCast(src.w), .h = @intCast(src.h), .px = try a.alloc(u8, n) };
    errdefer a.free(img.px);
    {
        var q = zigimg.OctTreeQuantizer.init(a);
        defer q.deinit();
        for (0..n) |i| {
            const p = src.px[i * 4 ..][0..4];
            if (p[3] >= 128) try q.addColor(zigimg.color.Rgba32{ .r = p[0], .g = p[1], .b = p[2], .a = 255 });
        }
        var buf: [max_colors]zigimg.color.Rgba32 = undefined;
        const pal = q.makePalette(max_colors, &buf);
        for (pal, 0..) |c, i| img.palette[i] = .{ c.r, c.g, c.b };
        img.ncolors = @intCast(pal.len);
    }

    // Nearest-colour lookups, cached per 5-bit-per-channel bucket.
    const cache = try a.alloc(u16, 1 << 15);
    defer a.free(cache);
    @memset(cache, 0xffff);
    const Lookup = struct {
        fn nearest(im: *const Image, c: *[1 << 15]u16, want: [3]i32) u8 {
            const r: u32 = @intCast(std.math.clamp(want[0], 0, 255));
            const g: u32 = @intCast(std.math.clamp(want[1], 0, 255));
            const b: u32 = @intCast(std.math.clamp(want[2], 0, 255));
            const key = (r >> 3) << 10 | (g >> 3) << 5 | (b >> 3);
            if (c[key] != 0xffff) return @intCast(c[key]);
            var best: u8 = 0;
            var best_d: i32 = std.math.maxInt(i32);
            for (0..im.ncolors) |i| {
                const d = dist2(.{ @intCast(r), @intCast(g), @intCast(b) }, im.palette[i]);
                if (d < best_d) {
                    best_d = d;
                    best = @intCast(i);
                }
            }
            c[key] = best;
            return best;
        }
    };

    // Error rows, padded by one on each side.
    const cur = try a.alloc([3]i32, w + 2);
    defer a.free(cur);
    const next = try a.alloc([3]i32, w + 2);
    defer a.free(next);
    @memset(cur, .{ 0, 0, 0 });
    @memset(next, .{ 0, 0, 0 });

    for (0..src.h) |y| {
        for (0..w) |x| {
            const s = src.px[(y * w + x) * 4 ..][0..4];
            if (s[3] < 128 or img.ncolors == 0) {
                img.px[y * w + x] = transparent;
                continue;
            }
            const e = cur[x + 1];
            const want = [3]i32{
                @as(i32, s[0]) + @divTrunc(e[0], 16),
                @as(i32, s[1]) + @divTrunc(e[1], 16),
                @as(i32, s[2]) + @divTrunc(e[2], 16),
            };
            const idx = Lookup.nearest(&img, cache[0 .. 1 << 15], want);
            img.px[y * w + x] = idx;
            const got = img.palette[idx];
            for (0..3) |c| {
                const err = std.math.clamp(want[c] - got[c], -255, 255);
                cur[x + 2][c] += err * 7;
                next[x][c] += err * 3;
                next[x + 1][c] += err * 5;
                next[x + 2][c] += err * 1;
            }
        }
        @memcpy(cur, next);
        @memset(next, .{ 0, 0, 0 });
    }
    return img;
}

/// Fits w x h inside max_w x max_h keeping the aspect ratio, never growing.
pub fn fitBox(w: u32, h: u32, max_w: u32, max_h: u32) [2]u32 {
    if (w <= max_w and h <= max_h) return .{ w, h };
    const sx = @as(f64, @floatFromInt(max_w)) / @as(f64, @floatFromInt(w));
    const sy = @as(f64, @floatFromInt(max_h)) / @as(f64, @floatFromInt(h));
    const s = @min(sx, sy);
    return .{
        @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(w)) * s))),
        @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(h)) * s))),
    };
}

pub const Prepared = struct {
    image: Image,
    blob: []u8,

    pub fn deinit(self: Prepared, a: Allocator) void {
        self.image.deinit(a);
        a.free(self.blob);
    }
};

/// Shrinks, dithers and encodes until the blob fits in max_blob.
pub fn prepare(a: Allocator, src: Rgba) !Prepared {
    var box = [2]u32{ send_max_w, send_max_h };
    while (true) {
        const size = fitBox(src.w, src.h, box[0], box[1]);
        const small = try resize(a, src, size[0], size[1]);
        defer small.deinit(a);
        const img = try quantize(a, small);
        errdefer img.deinit(a);
        const blob = try encode(a, img);
        if (blob.len <= max_blob) return .{ .image = img, .blob = blob };
        a.free(blob);
        img.deinit(a);
        if (box[0] <= 32) return error.ImageTooLarge;
        box = .{ box[0] * 3 / 4, box[1] * 3 / 4 };
    }
}

// ---- wire format ----

pub fn encode(a: Allocator, img: Image) ![]u8 {
    const z = try deflate(a, img.px);
    defer a.free(z);
    const n: usize = @min(img.ncolors, max_colors);
    const out = try a.alloc(u8, 9 + n * 3 + z.len);
    @memcpy(out[0..4], magic);
    std.mem.writeInt(u16, out[4..6], img.w, .little);
    std.mem.writeInt(u16, out[6..8], img.h, .little);
    out[8] = @intCast(n);
    for (0..n) |i| @memcpy(out[9 + i * 3 ..][0..3], &img.palette[i]);
    @memcpy(out[9 + n * 3 ..], z);
    return out;
}

/// Parses a blob from the network. Anything malformed is rejected.
pub fn decode(a: Allocator, blob: []const u8) !Image {
    if (blob.len < 8) return error.BadImage;
    const v1 = std.mem.eql(u8, blob[0..4], magic_v1);
    if (!v1 and !std.mem.eql(u8, blob[0..4], magic)) return error.BadImage;
    const w = std.mem.readInt(u16, blob[4..6], .little);
    const h = std.mem.readInt(u16, blob[6..8], .little);
    if (w == 0 or h == 0 or w > max_wire_side or h > max_wire_side) return error.BadImage;

    var img: Image = .{ .w = w, .h = h, .px = &.{} };
    var body: []const u8 = undefined;
    if (v1) {
        for (0..240) |i| img.palette[i] = paletteRgb(@intCast(i));
        img.ncolors = 240;
        body = blob[8..];
    } else {
        if (blob.len < 9) return error.BadImage;
        const n: usize = blob[8];
        if (n > max_colors or blob.len < 9 + n * 3) return error.BadImage;
        for (0..n) |i| img.palette[i] = blob[9 + i * 3 ..][0..3].*;
        img.ncolors = @intCast(n);
        body = blob[9 + n * 3 ..];
    }

    const count = @as(usize, w) * h;
    img.px = inflate(a, body, count) catch return error.BadImage;
    errdefer a.free(img.px);
    if (img.px.len != count) return error.BadImage;
    for (img.px) |*p| {
        if (p.* >= img.ncolors) p.* = transparent;
    }
    return img;
}

// ---- display ----

/// How an image is laid out in the log: cols x rows cells holding a
/// dw x dh pixel rendering.
pub const Fit = struct { cols: u16, rows: u16, dw: u32, dh: u32 };

/// Sixel: real pixels, cell_w x cell_h per cell.
pub fn fitSixel(img: Image, cell_w: u16, cell_h: u16, max_cols: u16, max_rows: u16) Fit {
    const d = fitBox(img.w, img.h, @as(u32, max_cols) * cell_w, @as(u32, max_rows) * cell_h);
    return .{
        .dw = d[0],
        .dh = d[1],
        .cols = @intCast((d[0] + cell_w - 1) / cell_w),
        .rows = @intCast((d[1] + cell_h - 1) / cell_h),
    };
}

/// Half blocks: one pixel wide, two tall per cell.
pub fn fitBlocks(img: Image, max_cols: u16, max_rows: u16) Fit {
    const d = fitBox(img.w, img.h, max_cols, @as(u32, max_rows) * 2);
    return .{ .dw = d[0], .dh = d[1], .cols = @intCast(d[0]), .rows = @intCast((d[1] + 1) / 2) };
}

/// Writes the image, scaled to dw x dh, as a sixel sequence. Only pixel rows
/// y0..y1 are drawn, so an image half scrolled out of view can be clipped.
/// Uses a transparent background (P2=1), so undrawn pixels stay untouched.
pub fn writeSixel(a: Allocator, out: *std.Io.Writer, img: Image, dw: u32, dh: u32, y0: u32, y1: u32) !void {
    if (dw == 0 or y1 <= y0) return;
    const sx = try a.alloc(u32, dw);
    defer a.free(sx);
    for (sx, 0..) |*s, x| s.* = @intCast(@min(img.w - 1, @as(u64, x) * img.w / dw));
    const srow = struct {
        fn f(im: Image, y: u32, h: u32) usize {
            return @as(usize, @min(im.h - 1, @as(u64, y) * im.h / h)) * im.w;
        }
    }.f;

    var used = std.StaticBitSet(256).empty;
    for (y0..y1) |y| {
        const r = srow(img, @intCast(y), dh);
        for (sx) |s| used.set(img.px[r + s]);
    }
    used.unset(transparent);

    try out.print("\x1bP0;1;0q\"1;1;{d};{d}", .{ dw, y1 - y0 });
    var it = used.iterator(.{});
    while (it.next()) |c| {
        const rgb = img.palette[c];
        try out.print("#{d};2;{d};{d};{d}", .{ c, pct(rgb[0]), pct(rgb[1]), pct(rgb[2]) });
    }

    // bits[c * dw + x]: the six-pixel column for colour c in this band.
    const bits = try a.alloc(u8, 256 * @as(usize, dw));
    defer a.free(bits);
    @memset(bits, 0);
    var y = y0;
    while (y < y1) : (y += 6) {
        var band = std.StaticBitSet(256).empty;
        for (0..6) |r| {
            if (y + r >= y1) break;
            const row = srow(img, @intCast(y + r), dh);
            for (sx, 0..) |s, x| {
                const c = img.px[row + s];
                if (c == transparent) continue;
                band.set(c);
                bits[@as(usize, c) * dw + x] |= @as(u8, 1) << @intCast(r);
            }
        }
        var first = true;
        var bit = band.iterator(.{});
        while (bit.next()) |c| {
            if (!first) try out.writeByte('$');
            first = false;
            try out.print("#{d}", .{c});
            const cols = bits[c * dw ..][0..dw];
            var run: usize = 0;
            var prev: u8 = 0;
            for (cols) |v| {
                if (v == prev) {
                    run += 1;
                    continue;
                }
                try writeRun(out, prev, run);
                prev = v;
                run = 1;
            }
            if (prev != 0) try writeRun(out, prev, run); // trailing blanks are implied
            @memset(cols, 0);
        }
        try out.writeByte('-');
    }
    try out.writeAll("\x1b\\");
}

fn writeRun(out: *std.Io.Writer, v: u8, n: usize) !void {
    if (n == 0) return;
    const ch: u8 = 63 + v;
    if (n > 3) return out.print("!{d}{c}", .{ n, ch });
    for (0..n) |_| try out.writeByte(ch);
}

fn pct(v: u8) u32 {
    return (@as(u32, v) * 100 + 127) / 255;
}

// ---- kitty graphics protocol ----
//
// The image is sent once with a virtual placement (U=1) of cols x rows
// cells; the chat log then shows Unicode placeholder cells (U+10EEEE, the
// image id in the foreground colour, row/column as combining diacritics)
// and the terminal draws the image in their place, scrolling with the text.

/// Row/column numbers as combining diacritics: kitty's full
/// rowcolumn-diacritics list (index = row or column number).
pub const kitty_diacritics = [_]u21{
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A,
    0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357, 0x035B, 0x0363, 0x0364, 0x0365,
    0x0366, 0x0367, 0x0368, 0x0369, 0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F,
    0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
    0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1, 0x05A8, 0x05A9,
    0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615,
    0x0616, 0x0617, 0x0657, 0x0658, 0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6,
    0x06D7, 0x06D8, 0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
    0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736,
    0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743, 0x0745, 0x0747, 0x0749, 0x074A,
    0x07EB, 0x07EC, 0x07ED, 0x07EE, 0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817,
    0x0818, 0x0819, 0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822,
    0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C, 0x082D, 0x0951,
    0x0953, 0x0954, 0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD,
    0x193A, 0x1A17, 0x1A75, 0x1A76, 0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C,
    0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71, 0x1B72, 0x1B73, 0x1CD0, 0x1CD1,
    0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4, 0x1DC5, 0x1DC6,
    0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1, 0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5,
    0x1DD6, 0x1DD7, 0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF,
    0x1DE0, 0x1DE1, 0x1DE2, 0x1DE3, 0x1DE4, 0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1,
    0x20D4, 0x20D5, 0x20D6, 0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0,
    0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2, 0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6,
    0x2DE7, 0x2DE8, 0x2DE9, 0x2DEA, 0x2DEB, 0x2DEC, 0x2DED, 0x2DEE, 0x2DEF, 0x2DF0,
    0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4, 0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA,
    0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C, 0xA67D, 0xA6F0, 0xA6F1,
    0xA8E0, 0xA8E1, 0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5, 0xA8E6, 0xA8E7, 0xA8E8, 0xA8E9,
    0xA8EA, 0xA8EB, 0xA8EC, 0xA8ED, 0xA8EE, 0xA8EF, 0xA8F0, 0xA8F1, 0xAAB0, 0xAAB2,
    0xAAB3, 0xAAB7, 0xAAB8, 0xAABE, 0xAABF, 0xAAC1, 0xFE20, 0xFE21, 0xFE22, 0xFE23,
    0xFE24, 0xFE25, 0xFE26, 0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187, 0x1D188, 0x1D189,
    0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
};
pub const kitty_placeholder: u21 = 0x10EEEE;

/// Transmits the image (RGBA, zlib, base64 in 4096-byte chunks) with a
/// virtual placement of cols x rows cells. q=2 keeps the terminal silent.
pub fn writeKitty(a: Allocator, out: *std.Io.Writer, img: Image, id: u32, cols: u16, rows: u16) !void {
    const n = @as(usize, img.w) * img.h;
    const rgba = try a.alloc(u8, n * 4);
    defer a.free(rgba);
    for (img.px, 0..) |p, i| {
        const o = rgba[i * 4 ..][0..4];
        if (p == transparent) {
            o.* = .{ 0, 0, 0, 0 };
        } else {
            const c = img.palette[p];
            o.* = .{ c[0], c[1], c[2], 255 };
        }
    }
    const z = try deflate(a, rgba);
    defer a.free(z);
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(z.len));
    defer a.free(b64);
    _ = enc.encode(b64, z);

    var off: usize = 0;
    while (true) {
        const end = @min(off + 4096, b64.len);
        const more: u8 = @intFromBool(end < b64.len);
        if (off == 0) {
            try out.print("\x1b_Ga=T,U=1,q=2,i={d},f=32,s={d},v={d},c={d},r={d},o=z,m={d};", .{ id, img.w, img.h, cols, rows, more });
        } else {
            try out.print("\x1b_Gm={d};", .{more});
        }
        try out.writeAll(b64[off..end]);
        try out.writeAll("\x1b\\");
        off = end;
        if (more == 0) break;
    }
}

/// Frees one image (and its placements) in the terminal.
pub fn writeKittyDelete(out: *std.Io.Writer, id: u32) !void {
    try out.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{id});
}

// ---- terminal capability replies ----

pub const TermInfo = struct {
    sixel: bool = false,
    /// Answered the kitty graphics query (a=q, i=31) with OK.
    kitty: bool = false,
    answered: bool = false,
    cell_w: u16 = 0,
    cell_h: u16 = 0,
};

/// Parses the replies to "CSI 16 t" (cell size: CSI 6;h;w t) and
/// "CSI c" (DA1: CSI ? params c, where param 4 means sixel).
pub fn parseTermReplies(buf: []const u8) TermInfo {
    var info: TermInfo = .{};
    if (std.mem.indexOf(u8, buf, "\x1b_Gi=31;OK") != null) info.kitty = true;
    if (std.mem.indexOf(u8, buf, "\x1b[6;")) |i| {
        const rest = buf[i + 4 ..];
        if (std.mem.indexOfScalar(u8, rest, 't')) |end| {
            var parts = std.mem.splitScalar(u8, rest[0..end], ';');
            const hh = std.fmt.parseInt(u16, parts.next() orelse "", 10) catch 0;
            const ww = std.fmt.parseInt(u16, parts.next() orelse "", 10) catch 0;
            if (hh > 0 and ww > 0) {
                info.cell_h = hh;
                info.cell_w = ww;
            }
        }
    }
    if (std.mem.indexOf(u8, buf, "\x1b[?")) |i| {
        const rest = buf[i + 3 ..];
        if (std.mem.indexOfScalar(u8, rest, 'c')) |end| {
            info.answered = true;
            var parts = std.mem.splitScalar(u8, rest[0..end], ';');
            while (parts.next()) |p| {
                if (std.mem.eql(u8, p, "4")) info.sixel = true;
            }
        }
    }
    return info;
}

// ---- tests ----

const testing = std.testing;

test "quantize keeps an image's own colours" {
    const a = testing.allocator;
    var px = [_]u8{ 200, 10, 30, 255, 20, 40, 220, 255, 0, 0, 0, 0 };
    const img = try quantize(a, .{ .w = 3, .h = 1, .px = &px });
    defer img.deinit(a);
    try testing.expectEqual(transparent, img.px[2]);
    try testing.expectEqual([3]u8{ 200, 10, 30 }, img.rgb(img.px[0]));
    try testing.expectEqual([3]u8{ 20, 40, 220 }, img.rgb(img.px[1]));
}

test "blob round trip" {
    const a = testing.allocator;
    var px: [6]u8 = .{ 0, 1, 2, transparent, 1, 0 };
    var img: Image = .{ .w = 3, .h = 2, .px = &px, .ncolors = 3 };
    img.palette[0] = .{ 1, 2, 3 };
    img.palette[1] = .{ 250, 0, 9 };
    img.palette[2] = .{ 7, 7, 7 };
    const blob = try encode(a, img);
    defer a.free(blob);
    const back = try decode(a, blob);
    defer back.deinit(a);
    try testing.expectEqualSlices(u8, &px, back.px);
    try testing.expectEqual(@as(u16, 3), back.ncolors);
    try testing.expectEqual([3]u8{ 250, 0, 9 }, back.palette[1]);
    try testing.expectError(error.BadImage, decode(a, blob[0 .. blob.len - 3]));
    try testing.expectError(error.BadImage, decode(a, "CIM2\x00\x00\x01\x00\x00"));
}

test "legacy CIM1 still decodes with the fixed palette" {
    const a = testing.allocator;
    const z = try deflate(a, &.{ 215, 0 });
    defer a.free(z);
    const blob = try std.mem.concat(a, u8, &.{ "CIM1\x02\x00\x01\x00", z });
    defer a.free(blob);
    const img = try decode(a, blob);
    defer img.deinit(a);
    try testing.expectEqual([3]u8{ 255, 255, 255 }, img.rgb(img.px[0]));
}

test orient {
    const a = testing.allocator;
    // 2x1: A B  -> orientation 6 (rotate 90 cw) gives 1x2: A over B
    var px = [_]u8{ 1, 1, 1, 1, 2, 2, 2, 2 };
    const r = try orient(a, .{ .w = 2, .h = 1, .px = &px }, 6);
    defer r.deinit(a);
    try testing.expectEqual(@as(u32, 1), r.w);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 2, 2, 2, 2 }, r.px);
    const r8 = try orient(a, .{ .w = 2, .h = 1, .px = &px }, 8);
    defer r8.deinit(a);
    try testing.expectEqualSlices(u8, &.{ 2, 2, 2, 2, 1, 1, 1, 1 }, r8.px);
}

test "decode ppm through zigimg" {
    const a = testing.allocator;
    const img = try decodeAny(a, "P6\n# hi\n1 1\n255\n\x0a\x14\x1e");
    defer img.deinit(a);
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, img.px);
    if (decodeAny(a, "not an image at all")) |img2| {
        img2.deinit(a);
        return error.TestExpectedError;
    } else |_| {}
}

test exifOrientation {
    // SOI, APP1 "Exif" with a big-endian TIFF IFD holding orientation 6.
    const app1 = "Exif\x00\x00" ++ "MM\x00\x2a\x00\x00\x00\x08" ++ "\x00\x01" ++
        "\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00";
    const jpg = "\xff\xd8\xff\xe1" ++ [_]u8{ 0, app1.len + 2 } ++ app1 ++ "\xff\xd9";
    try testing.expectEqual(@as(u8, 6), exifOrientation(jpg));
    try testing.expectEqual(@as(u8, 1), exifOrientation("\xff\xd8\xff\xd9"));
}

test "prepare fits the budget" {
    const a = testing.allocator;
    const src: Rgba = .{ .w = 1280, .h = 960, .px = try a.alloc(u8, 1280 * 960 * 4) };
    defer src.deinit(a);
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(src.px); // noise: worst case for compression
    const p = try prepare(a, src);
    defer p.deinit(a);
    try testing.expect(p.blob.len <= max_blob);
    try testing.expect(p.image.w <= send_max_w and p.image.h <= send_max_h);
}

test "sixel output" {
    const a = testing.allocator;
    var px = [_]u8{ 0, 215, transparent, 0 };
    var img: Image = .{ .w = 2, .h = 2, .px = &px, .ncolors = 216 };
    img.palette[215] = .{ 255, 255, 255 };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeSixel(a, &out.writer, img, 2, 2, 0, 2);
    const s = out.written();
    try testing.expect(std.mem.startsWith(u8, s, "\x1bP0;1;0q\"1;1;2;2#0;2;0;0;0#215;2;100;100;100"));
    try testing.expect(std.mem.endsWith(u8, s, "-\x1b\\"));
    // colour 0: column 0 has rows 0 only (row 1 transparent) -> '@', column 1 row 1 -> 'A'
    try testing.expect(std.mem.indexOf(u8, s, "#0@A") != null);
    for (s) |ch| try testing.expect(ch != 0);
}

test parseTermReplies {
    const r = parseTermReplies("\x1b[6;20;10t\x1b[?62;4;22c");
    try testing.expect(r.sixel and r.answered);
    try testing.expectEqual(@as(u16, 10), r.cell_w);
    try testing.expectEqual(@as(u16, 20), r.cell_h);
    try testing.expect(!parseTermReplies("\x1b[?62;22c").sixel);
    const k = parseTermReplies("\x1b_Gi=31;OK\x1b\\\x1b[?62;22c");
    try testing.expect(k.kitty and !k.sixel);
}

test "kitty transmission" {
    const a = testing.allocator;
    var px = [_]u8{ 0, transparent };
    var img: Image = .{ .w = 2, .h = 1, .px = &px, .ncolors = 1 };
    img.palette[0] = .{ 9, 8, 7 };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeKitty(a, &out.writer, img, 42, 3, 1);
    const s = out.written();
    try testing.expect(std.mem.startsWith(u8, s, "\x1b_Ga=T,U=1,q=2,i=42,f=32,s=2,v=1,c=3,r=1,o=z,m=0;"));
    try testing.expect(std.mem.endsWith(u8, s, "\x1b\\"));
}
