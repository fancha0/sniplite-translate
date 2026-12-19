//
// rotation.zig
//
// A selection is a rectangle in output coordinates. The desktop and all
// annotations stay fixed. Only the final crop samples the original image.
//

const std = @import("std");
const types = @import("../platform/platform.zig");
const draw = @import("../graphics/draw.zig");
const pixel = @import("../graphics/pixel.zig");
const Rect = types.Rect;
const Point = types.Point;
const tau = std.math.tau;
const quarter = std.math.pi / 2.0;

const transform = @import("../graphics/transform.zig");
pub const Rotation = transform.Rotation;

pub fn from_angle(raw: f32, mods: u32) Rotation {
    return Rotation.from_angle(raw, .{ .diagonal = mods & types.MOD_SHIFT != 0, .precise = mods & types.MOD_ALT != 0 });
}

fn f(x: i32) f32 {
    return @floatFromInt(x);
}

fn rounded(x: f32) i32 {
    return @intFromFloat(@round(x));
}

// Rotate the small premultiplied label independently of the selection pixels.
pub fn rotate_label(rot: Rotation, src: []const u32, w: i32, h: i32, dst: []u32, width: i32, height: i32) void {
    const stride: usize = @intCast(w);
    var y: i32 = 0;
    while (y < height) : (y += 1) {
        const dy = f(2 * y + 1 - height) * 0.5;
        var x: i32 = 0;
        while (x < width) : (x += 1) {
            const dx = f(2 * x + 1 - width) * 0.5;
            const sx = f(w - 1) * 0.5 + rot.c * dx + rot.s * dy;
            const sy = f(h - 1) * 0.5 - rot.s * dx + rot.c * dy;
            const out = &dst[@intCast(y * width + x)];
            if (sx < -1 or sy < -1 or sx >= f(w) or sy >= f(h)) {
                out.* = 0;
                continue;
            }
            const ix: i32 = @intFromFloat(@floor(sx));
            const iy: i32 = @intFromFloat(@floor(sy));
            var col: @Vector(4, f32) = @splat(0);
            const fx = sx - f(ix);
            const fy = sy - f(iy);
            inline for (0..4) |k| {
                const u = ix + @as(i32, k % 2);
                const v = iy + @as(i32, k / 2);
                if (u >= 0 and v >= 0 and u < w and v < h) {
                    const alpha = (if (k % 2 == 0) 1 - fx else fx) * (if (k < 2) 1 - fy else fy);
                    const px: @Vector(4, u8) = @bitCast(src[@as(usize, @intCast(v)) * stride + @as(usize, @intCast(u))]);
                    col += @as(@Vector(4, f32), @floatFromInt(px)) * @as(@Vector(4, f32), @splat(alpha));
                }
            }
            out.* = @bitCast(@as(@Vector(4, u8), @intFromFloat(@round(col))));
        }
    }
}

// Keep the exact pivot, including half-pixel centers of odd selections.
// The direction is transformed, never the rounded center of the bitmap.
pub const Compass = struct {
    frame: Rect,
    cx: f32,
    cy: f32,
    radius: f32,
    moving: bool,

    pub fn layout(rot: Rotation, sel: Rect, scale: f32, moving: bool) Compass {
        const least = f(@min(sel.width(), sel.height()));
        const r = @min(least * 0.45, if (moving) std.math.clamp(least * 0.24, 10 * scale, 24 * scale) else std.math.clamp(least * 0.16, 8 * scale, 14 * scale));
        const offset = if (moving) 0 else @max(0, f(sel.height()) * 0.5 - r - @round(6 * scale));
        const x = f(sel.left + sel.right) * 0.5 + offset * rot.s;
        const y = f(sel.top + sel.bottom) * 0.5 - offset * rot.c;
        const half: i32 = @intFromFloat(@ceil(r) + 2);
        const l = rounded(x) - half;
        const t = rounded(y) - half;
        return .{ .frame = .{ .left = l, .top = t, .right = l + 2 * half, .bottom = t + 2 * half }, .cx = x - f(l), .cy = y - f(t), .radius = r, .moving = moving };
    }

    pub fn paint(self: Compass, rot: Rotation, buf: []u32) void {
        const side = self.frame.width();
        const r = self.radius;
        const inv = 1 / r;
        const bg: f32 = if (self.moving) 0.65 else 0.53;
        const fg: f32 = if (self.moving) 0.96 else 0.88;
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const dy = f(y) + 0.5 - self.cy;
            var x: i32 = 0;
            while (x < side) : (x += 1) {
                const dx = f(x) + 0.5 - self.cx;
                const dist = @sqrt(dx * dx + dy * dy) - r;
                const u = @abs(dx * rot.c + dy * rot.s) * inv;
                const v = (dy * rot.c - dx * rot.s) * inv;
                const head = @max(u - (v + 0.48) * 0.92, -0.48 - v, v - 0.02);
                const shaft = @max(u - 0.15, -v, v - 0.46);
                const ring = std.math.clamp(1.4 - @abs(dist + 0.5), 0, 1) * 0.25;
                const ink = @min(1, std.math.clamp(0.5 - @min(head, shaft) * r, 0, 1) * fg + ring);
                const base = std.math.clamp(0.5 - dist, 0, 1) * bg * (1 - ink);
                const a: u32 = @intFromFloat((ink + base) * 255 + 0.5);
                const c: u32 = @intFromFloat(ink * 255 + base * 24 + 0.5);
                buf[@intCast(y * side + x)] = a << 24 | c * 0x010101;
            }
        }
    }
};

// Dim the composited band in place so marks and background share the same mask.
pub fn shade(points: *const [4]Point, band: Rect, output: [*]u32, dst_pitch: usize, stroke: f32, color: u32) void {
    const width: usize = @intCast(band.width());
    var y = band.top;
    while (y < band.bottom) : (y += 1) {
        const dst = output + @as(usize, @intCast(y - band.top)) * dst_pitch;
        var l = band.right;
        var r = band.left;
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % 4];
            if ((p.y > y) == (q.y > y)) continue;
            const ix = p.x + rounded((f(y - p.y) + 0.5) * f(q.x - p.x) / f(q.y - p.y));
            l = @min(l, ix);
            r = @max(r, ix);
        }
        if (r <= band.left or l >= band.right or l >= r) {
            pixel.dim_row(dst, dst, width);
        } else {
            if (l > band.left) pixel.dim_row(dst, dst, @intCast(l - band.left));
            if (r < band.right) {
                const off: usize = @intCast(r - band.left);
                pixel.dim_row(dst + off, dst + off, width - off);
            }
        }
    }
    const surf = draw.Surface{ .pixels = output, .stride = @intCast(dst_pitch), .origin_x = band.left, .origin_y = band.top, .clip = band };
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % 4];
        draw.draw_line(&surf, f(p.x), f(p.y), f(q.x), f(q.y), stroke, color, 255);
    }
}
