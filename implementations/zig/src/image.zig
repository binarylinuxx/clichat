//! Images: loading (PNG, PPM, anything else through ImageMagick), shrinking
//! to a fixed 256-colour palette, the wire blob, and rendering as sixel.
//!
//! Wire blob (before base64 / encryption):
//!   "CIM1" | width u16le | height u16le | zlib(width*height palette indices)
//! Index 255 is transparent. Receivers render from these pixels themselves,
//! so a peer can never smuggle terminal escape sequences in an image.

const std = @import("std");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;

pub const transparent: u8 = 255;
const magic = "CIM1";
/// Largest image accepted off the wire, per side.
pub const max_wire_side = 1024;
/// Sent images are shrunk to fit this box first...
pub const send_max_w = 320;
pub const send_max_h = 240;
/// ...and then further until the blob fits. 36000 bytes stays under the
/// server's 48 KiB limit after encryption overhead and base64.
pub const max_blob = 36_000;
/// Refuse to decode anything larger than this many pixels.
const max_source_pixels = 40 * 1024 * 1024;

// ---- palette: 6x6x6 colour cube + 24 greys ----

const cube_levels = [6]u8{ 0, 51, 102, 153, 204, 255 };

pub fn paletteRgb(i: u8) [3]u8 {
    if (i < 216) return .{ cube_levels[i / 36], cube_levels[(i / 6) % 6], cube_levels[i % 6] };
    if (i < 240) {
        const v: u8 = 8 + 10 * (i - 216);
        return .{ v, v, v };
    }
    return .{ 0, 0, 0 };
}

fn nearestLevel(v: i32) u8 {
    const c = std.math.clamp(v, 0, 255);
    return @intCast(@divTrunc(c + 25, 51));
}

fn dist2(a: [3]i32, b: [3]u8) i32 {
    const dr = a[0] - b[0];
    const dg = a[1] - b[1];
    const db = a[2] - b[2];
    return dr * dr + dg * dg + db * db;
}

/// Nearest palette entry to an (unclamped) colour.
pub fn nearest(rgb: [3]i32) u8 {
    const cube: u8 = nearestLevel(rgb[0]) * 36 + nearestLevel(rgb[1]) * 6 + nearestLevel(rgb[2]);
    const avg = std.math.clamp(@divTrunc(rgb[0] + rgb[1] + rgb[2], 3), 0, 255);
    const g: u8 = @intCast(std.math.clamp(@divTrunc(avg - 8 + 5, 10), 0, 23));
    const grey: u8 = 216 + g;
    return if (dist2(rgb, paletteRgb(grey)) < dist2(rgb, paletteRgb(cube))) grey else cube;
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

/// Palette indices, row major. This is what gets sent and displayed.
pub const Image = struct {
    w: u16,
    h: u16,
    px: []u8,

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
    ConverterFailed,
};

/// Reads an image file. PNG and PPM are decoded here; anything else goes
/// through ImageMagick (`magick` or `convert`) if it is installed.
pub fn loadFile(a: Allocator, io: std.Io, path: []const u8) !Rgba {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20));
    defer a.free(data);
    if (std.mem.startsWith(u8, data, png_signature)) return decodePng(a, data);
    if (std.mem.startsWith(u8, data, "P6")) return decodePpm(a, data);
    return convertExternal(a, io, path);
}

fn convertExternal(a: Allocator, io: std.Io, path: []const u8) !Rgba {
    // "[0]" takes the first frame of animations; the resize keeps the pipe small.
    const first = try std.fmt.allocPrint(a, "{s}[0]", .{path});
    defer a.free(first);
    for ([_][]const u8{ "magick", "convert" }) |tool| {
        const res = std.process.run(a, io, .{
            .argv = &.{ tool, first, "-auto-orient", "-resize", "1024x1024>", "-depth", "8", "ppm:-" },
            .stdout_limit = .limited(16 << 20),
            .stderr_limit = .limited(64 << 10),
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer a.free(res.stderr);
        defer a.free(res.stdout);
        if (res.term != .exited or res.term.exited != 0) return error.ConverterFailed;
        return decodePpm(a, res.stdout);
    }
    return error.UnsupportedFormat;
}

/// Binary PPM (P6), 8 or 16 bits per sample.
pub fn decodePpm(a: Allocator, data: []const u8) !Rgba {
    var pos: usize = 2;
    var vals: [3]u32 = undefined;
    for (&vals) |*v| {
        while (pos < data.len) {
            if (std.ascii.isWhitespace(data[pos])) {
                pos += 1;
            } else if (data[pos] == '#') {
                while (pos < data.len and data[pos] != '\n') pos += 1;
            } else break;
        }
        const start = pos;
        while (pos < data.len and std.ascii.isDigit(data[pos])) pos += 1;
        v.* = std.fmt.parseInt(u32, data[start..pos], 10) catch return error.BadImage;
    }
    pos += 1; // the single whitespace byte before the raster
    const w, const h, const maxval = vals;
    if (w == 0 or h == 0 or maxval == 0 or maxval > 65535) return error.BadImage;
    if (@as(u64, w) * h > max_source_pixels) return error.ImageTooLarge;
    const bps: usize = if (maxval > 255) 2 else 1;
    const n: usize = @as(usize, w) * h;
    if (pos > data.len or data.len - pos < n * 3 * bps) return error.BadImage;
    const px = try a.alloc(u8, n * 4);
    for (0..n) |i| {
        for (0..3) |c| {
            const off = pos + (i * 3 + c) * bps;
            const v: u32 = if (bps == 2) std.mem.readInt(u16, data[off..][0..2], .big) else data[off];
            px[i * 4 + c] = @intCast(v * 255 / maxval);
        }
        px[i * 4 + 3] = 255;
    }
    return .{ .w = w, .h = h, .px = px };
}

const png_signature = "\x89PNG\r\n\x1a\n";

/// PNG decoder: all colour types and bit depths, Adam7 interlacing.
/// Chunk CRCs are not checked (zlib's own checksum still is).
pub fn decodePng(a: Allocator, data: []const u8) !Rgba {
    var w: u32 = 0;
    var h: u32 = 0;
    var depth: u8 = 0;
    var ctype: u8 = 0;
    var interlaced = false;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var palette_len: usize = 0;
    var trns_key: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(a);

    var pos: usize = png_signature.len;
    while (pos + 8 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const kind = data[pos + 4 ..][0..4];
        pos += 8;
        if (len > data.len - pos) return error.BadImage;
        const body = data[pos..][0..len];
        pos += @as(usize, len) + 4; // skip CRC
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len < 13) return error.BadImage;
            w = std.mem.readInt(u32, body[0..4], .big);
            h = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            ctype = body[9];
            interlaced = body[12] == 1;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            palette_len = @min(256, len / 3);
            for (0..palette_len) |i| palette[i] = .{ body[i * 3], body[i * 3 + 1], body[i * 3 + 2], 255 };
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            switch (ctype) {
                3 => for (body[0..@min(len, 256)], 0..) |alpha, i| {
                    palette[i][3] = alpha;
                },
                0 => if (len >= 2) {
                    const g = std.mem.readInt(u16, body[0..2], .big);
                    trns_key = .{ g, g, g };
                },
                2 => if (len >= 6) {
                    trns_key = .{
                        std.mem.readInt(u16, body[0..2], .big),
                        std.mem.readInt(u16, body[2..4], .big),
                        std.mem.readInt(u16, body[4..6], .big),
                    };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(a, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }

    if (w == 0 or h == 0) return error.BadImage;
    if (@as(u64, w) * h > max_source_pixels) return error.ImageTooLarge;
    const channels: u32 = switch (ctype) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.BadImage,
    };
    const depth_ok = switch (ctype) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => depth == 8 or depth == 16,
    };
    if (!depth_ok) return error.BadImage;
    if (ctype == 3 and palette_len == 0) return error.BadImage;

    const bits_pp: u32 = channels * depth;
    const bpp: usize = @max(1, bits_pp / 8);
    const passes: []const [4]u32 = if (interlaced) &adam7 else &.{.{ 0, 0, 1, 1 }};

    var raw_len: usize = 0;
    for (passes) |p| {
        const pw = passDim(w, p[0], p[2]);
        const ph = passDim(h, p[1], p[3]);
        if (pw > 0 and ph > 0) raw_len += @as(usize, ph) * (1 + (@as(usize, pw) * bits_pp + 7) / 8);
    }
    const raw = inflate(a, idat.items, raw_len) catch return error.BadImage;
    defer a.free(raw);
    if (raw.len != raw_len) return error.BadImage;

    const px = try a.alloc(u8, @as(usize, w) * h * 4);
    errdefer a.free(px);
    var off: usize = 0;
    for (passes) |p| {
        const pw = passDim(w, p[0], p[2]);
        const ph = passDim(h, p[1], p[3]);
        if (pw == 0 or ph == 0) continue;
        const stride = (@as(usize, pw) * bits_pp + 7) / 8;
        var prev: ?[]const u8 = null;
        for (0..ph) |py| {
            const filter = raw[off];
            const row = raw[off + 1 ..][0..stride];
            off += 1 + stride;
            try unfilter(filter, row, prev, bpp);
            prev = row;
            for (0..pw) |pxi| {
                const x = p[0] + @as(u32, @intCast(pxi)) * p[2];
                const y = p[1] + @as(u32, @intCast(py)) * p[3];
                const dst = px[(@as(usize, y) * w + x) * 4 ..][0..4];
                dst.* = pngPixel(row, pxi, ctype, depth, channels, &palette, trns_key);
            }
        }
    }
    return .{ .w = w, .h = h, .px = px };
}

const adam7 = [7][4]u32{
    .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 },
    .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 },
};

fn passDim(full: u32, start: u32, step: u32) u32 {
    return if (full > start) (full - start + step - 1) / step else 0;
}

fn unfilter(filter: u8, row: []u8, prev: ?[]const u8, bpp: usize) !void {
    for (row, 0..) |*b, i| {
        const left: u8 = if (i >= bpp) row[i - bpp] else 0;
        const up: u8 = if (prev) |p| p[i] else 0;
        const ul: u8 = if (prev != null and i >= bpp) prev.?[i - bpp] else 0;
        b.* +%= switch (filter) {
            0 => 0,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, ul),
            else => return error.BadImage,
        };
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn pngPixel(row: []const u8, x: usize, ctype: u8, depth: u8, channels: u32, palette: *const [256][4]u8, key: ?[3]u16) [4]u8 {
    var s: [4]u16 = undefined;
    for (0..channels) |c| {
        const i = x * channels + c;
        s[c] = switch (depth) {
            16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
            8 => row[i],
            else => blk: {
                const bit = i * depth;
                const shift: u3 = @intCast(8 - depth - bit % 8);
                const mask: u8 = @intCast((@as(u16, 1) << @intCast(depth)) - 1);
                break :blk (row[bit / 8] >> shift) & mask;
            },
        };
    }
    const max: u32 = (@as(u32, 1) << @intCast(depth)) - 1;
    const to8 = struct {
        fn f(v: u16, m: u32) u8 {
            return @intCast(@as(u32, v) * 255 / m);
        }
    }.f;
    return switch (ctype) {
        3 => palette[s[0]],
        0 => .{ to8(s[0], max), to8(s[0], max), to8(s[0], max), if (key != null and key.?[0] == s[0]) 0 else 255 },
        4 => .{ to8(s[0], max), to8(s[0], max), to8(s[0], max), to8(s[1], max) },
        2 => .{ to8(s[0], max), to8(s[1], max), to8(s[2], max), if (key != null and key.?[0] == s[0] and key.?[1] == s[1] and key.?[2] == s[2]) 0 else 255 },
        else => .{ to8(s[0], max), to8(s[1], max), to8(s[2], max), to8(s[3], max) },
    };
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

/// Floyd-Steinberg dithering onto the fixed palette; alpha < 128 becomes
/// transparent.
pub fn quantize(a: Allocator, src: Rgba) !Image {
    if (src.w > std.math.maxInt(u16) or src.h > std.math.maxInt(u16)) return error.ImageTooLarge;
    const w: usize = src.w;
    const out = try a.alloc(u8, w * src.h);
    errdefer a.free(out);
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
            if (s[3] < 128) {
                out[y * w + x] = transparent;
                continue;
            }
            const e = cur[x + 1];
            const want = [3]i32{
                @as(i32, s[0]) + @divTrunc(e[0], 16),
                @as(i32, s[1]) + @divTrunc(e[1], 16),
                @as(i32, s[2]) + @divTrunc(e[2], 16),
            };
            const idx = nearest(want);
            out[y * w + x] = idx;
            const got = paletteRgb(idx);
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
    return .{ .w = @intCast(src.w), .h = @intCast(src.h), .px = out };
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
    const out = try a.alloc(u8, 8 + z.len);
    @memcpy(out[0..4], magic);
    std.mem.writeInt(u16, out[4..6], img.w, .little);
    std.mem.writeInt(u16, out[6..8], img.h, .little);
    @memcpy(out[8..], z);
    return out;
}

/// Parses a blob from the network. Anything malformed is rejected.
pub fn decode(a: Allocator, blob: []const u8) !Image {
    if (blob.len < 8 or !std.mem.eql(u8, blob[0..4], magic)) return error.BadImage;
    const w = std.mem.readInt(u16, blob[4..6], .little);
    const h = std.mem.readInt(u16, blob[6..8], .little);
    if (w == 0 or h == 0 or w > max_wire_side or h > max_wire_side) return error.BadImage;
    const n = @as(usize, w) * h;
    const px = inflate(a, blob[8..], n) catch return error.BadImage;
    errdefer a.free(px);
    if (px.len != n) return error.BadImage;
    for (px) |*p| {
        if (p.* >= 240) p.* = transparent;
    }
    return .{ .w = w, .h = h, .px = px };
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
        const rgb = paletteRgb(@intCast(c));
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

// ---- terminal capability replies ----

pub const TermInfo = struct {
    sixel: bool = false,
    answered: bool = false,
    cell_w: u16 = 0,
    cell_h: u16 = 0,
};

/// Parses the replies to "CSI 16 t" (cell size: CSI 6;h;w t) and
/// "CSI c" (DA1: CSI ? params c, where param 4 means sixel).
pub fn parseTermReplies(buf: []const u8) TermInfo {
    var info: TermInfo = .{};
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

test "palette lookup" {
    try testing.expectEqual(@as(u8, 5 * 36), nearest(.{ 255, 0, 0 }));
    try testing.expectEqual(@as(u8, 215), nearest(.{ 255, 255, 255 }));
    const g = nearest(.{ 120, 120, 120 });
    try testing.expect(g >= 216 and g < 240);
}

test "blob round trip" {
    const a = testing.allocator;
    var px: [6]u8 = .{ 1, 2, 3, transparent, 216, 239 };
    const img: Image = .{ .w = 3, .h = 2, .px = &px };
    const blob = try encode(a, img);
    defer a.free(blob);
    const back = try decode(a, blob);
    defer back.deinit(a);
    try testing.expectEqualSlices(u8, &px, back.px);
    try testing.expectError(error.BadImage, decode(a, blob[0 .. blob.len - 3]));
    try testing.expectError(error.BadImage, decode(a, "CIM1\x00\x00\x01\x00"));
}

test "png decode, rgba and palette" {
    const a = testing.allocator;
    // 2x1 RGBA: red opaque, transparent; filter byte 0.
    const raw = [_]u8{ 0, 255, 0, 0, 255, 0, 0, 0, 0 };
    const z = try deflate(a, &raw);
    defer a.free(z);
    var png: std.Io.Writer.Allocating = .init(a);
    defer png.deinit();
    const w = &png.writer;
    try w.writeAll(png_signature);
    try w.writeInt(u32, 13, .big);
    try w.writeAll("IHDR\x00\x00\x00\x02\x00\x00\x00\x01\x08\x06\x00\x00\x00");
    try w.writeInt(u32, 0, .big);
    try w.writeInt(u32, @intCast(z.len), .big);
    try w.writeAll("IDAT");
    try w.writeAll(z);
    try w.writeInt(u32, 0, .big);
    try w.writeAll("\x00\x00\x00\x00IEND\x00\x00\x00\x00");
    const img = try decodePng(a, png.written());
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 2), img.w);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 0, 0 }, img.px);
}

test "ppm decode" {
    const a = testing.allocator;
    const img = try decodePpm(a, "P6\n# hi\n1 1\n255\n\x0a\x14\x1e");
    defer img.deinit(a);
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, img.px);
}

test "prepare fits the budget" {
    const a = testing.allocator;
    const src: Rgba = .{ .w = 640, .h = 480, .px = try a.alloc(u8, 640 * 480 * 4) };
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
    const img: Image = .{ .w = 2, .h = 2, .px = &px };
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
}
