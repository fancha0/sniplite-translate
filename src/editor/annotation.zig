//
// annotation.zig
//
// Full 12-tool annotation model, styles, hit-testing, endpoint grabbing,
// and operation-based undo/redo history matching original sniplite.
//

const std = @import("std");
const text_draw = @import("../graphics/text.zig");
const types = @import("../platform/platform.zig");
const draw = @import("../graphics/draw.zig");

const Point = types.Point;
const Rect = types.Rect;

const primitives = @import("tools.zig");
pub const ToolKind = primitives.ToolKind;
pub const FillStyle = primitives.FillStyle;
pub const LineStyle = primitives.LineStyle;
pub const TEXT_BOLD = primitives.TEXT_BOLD;
pub const TEXT_ITALIC = primitives.TEXT_ITALIC;
pub const TEXT_SHADOW = primitives.TEXT_SHADOW;
pub const TEXT_OUTLINE = primitives.TEXT_OUTLINE;
pub const DEFAULT_PALETTE = primitives.DEFAULT_PALETTE;
pub const STROKE_SIZES = primitives.STROKE_SIZES;
pub const MARKER_SIZES = primitives.MARKER_SIZES;
pub const MOSAIC_BLOCKS = primitives.MOSAIC_BLOCKS;
pub const FONT_SIZES = primitives.FONT_SIZES;
pub const NUMBER_RADII = primitives.NUMBER_RADII;
pub const GrabPart = primitives.GrabPart;

// Shared positions for the selection and picked shape handles.
pub fn box_handles(r: Rect) [8]Point {
    const x = @divTrunc(r.left + r.right, 2);
    const y = @divTrunc(r.top + r.bottom, 2);
    return .{ .{ .x = r.left, .y = r.top }, .{ .x = x, .y = r.top }, .{ .x = r.right, .y = r.top }, .{ .x = r.left, .y = y }, .{ .x = r.right, .y = y }, .{ .x = r.left, .y = r.bottom }, .{ .x = x, .y = r.bottom }, .{ .x = r.right, .y = r.bottom } };
}

// Single editable annotation stored in the capture canvas.
pub const Annotation = struct {
    tool: ToolKind,
    color_rgb: u32,
    stroke_color_rgb: u32 = 0x000000,
    size_index: u8 = 1,
    custom_size: i32 = 0,
    alpha: u8 = 255,
    fill_style: FillStyle = .outline,
    line_style: LineStyle = .solid,
    uniform_arrow: bool = false,
    text_style: u8 = 0,
    lens_zoom_milli: i32 = 3000,
    lens_at: ?Point = null,
    start: Point = .{},
    end: Point = .{},
    number_value: u32 = 0,
    number_at: ?Point = null,
    caption_moved: bool = false,
    caption_frame: bool = false,
    caption_tail: bool = true,
    family: ?[*:0]const u8 = null,
    mosaic_seed: u32 = 0,
    stroke_points: std.ArrayList(f32) = .empty,
    text_utf8: std.ArrayList(u8) = .empty,
    line_height: i32 = 0,

    // Release owned dynamic buffers for this annotation.
    pub fn deinit(self: *Annotation, allocator: std.mem.Allocator) void {
        self.stroke_points.deinit(allocator);
        self.text_utf8.deinit(allocator);
    }

    // Create a deep copy suitable for undo/redo snapshots.
    pub fn clone(self: *const Annotation, allocator: std.mem.Allocator) !Annotation {
        var copy = self.*;
        copy.stroke_points = .empty;
        copy.text_utf8 = .empty;
        errdefer copy.deinit(allocator);
        if (self.stroke_points.items.len > 0) {
            try copy.stroke_points.appendSlice(allocator, self.stroke_points.items);
        }
        if (self.text_utf8.items.len > 0) {
            try copy.text_utf8.appendSlice(allocator, self.text_utf8.items);
        }
        return copy;
    }

    // Compute effective stroke/pixel size accounting for custom wheel sizes and DPI.
    pub fn effective_stroke_px(self: *const Annotation, scale: f32) f32 {
        if (self.custom_size > 0) {
            return @as(f32, @floatFromInt(self.custom_size)) * scale;
        }
        const idx = @min(self.size_index, 2);
        return switch (self.tool) {
            .marker => MARKER_SIZES[idx] * scale,
            .text => FONT_SIZES[idx] * scale,
            .number => NUMBER_RADII[idx] * scale,
            .mosaic => @as(f32, @floatFromInt(MOSAIC_BLOCKS[idx])) * scale,
            else => STROKE_SIZES[idx] * scale,
        };
    }

    fn text_font(self: *const Annotation, scale: f32) types.Font {
        return .{
            .pixel_size = self.effective_stroke_px(scale) * (if (self.tool == .number) @as(f32, 1.5) else 1),
            .family = self.family,
            .bold = self.text_style & TEXT_BOLD != 0,
            .italic = self.text_style & TEXT_ITALIC != 0,
        };
    }

    // Text uses end as its exclusive bottom-right corner. Measure on edits,
    // so hover, dragging, shadow and undo all share the same native extent.
    pub fn measure_text(self: *Annotation, platform: *const types.Platform, scale: f32) void {
        if (!self.has_text()) return;
        self.end = self.start;
        const measure = platform.text_measure orelse return;
        const font = self.text_font(scale);
        var lines = std.mem.splitScalar(u8, self.text_utf8.items, '\n');
        var count: i32 = 0;
        self.line_height = 0;
        while (lines.next()) |line| {
            count += 1;
            if (line.len == 0) continue;
            const size = measure(platform.context, &font, line.ptr, line.len);
            self.end.x = @max(self.end.x, self.start.x + size.width);
            self.line_height = @max(self.line_height, size.height);
        }
        if (self.line_height == 0) self.line_height = measure(platform.context, &font, "M", 1).height;
        self.end.y += self.line_height * count;
    }

    pub fn has_text(self: *const Annotation) bool {
        return self.tool == .text or self.tool == .number;
    }

    // The note stays horizontal on screen even when the selection rotates.
    // Slide it along each side of the number in order of preference.
    pub fn place_caption(self: *Annotation, selection: Rect, rot: @import("../graphics/transform.zig").Rotation, display: *const types.Display) void {
        const p = self.number_at orelse return;
        if (self.caption_moved or self.line_height == 0) return;
        const scale = display.scale_factor;
        const area = rot.bounds(selection, .{ .right = display.pixel_width, .bottom = display.pixel_height });
        const frame = self.caption_box(scale);
        const badge = self.number_box(scale);
        const gap: i32 = @intFromFloat(@round(9 * scale));
        const w = frame.width();
        const h = frame.height();
        const x = p.x - @divTrunc(w, 2);
        const y = p.y - @divTrunc(h, 2);
        const positions = [_]Point{
            .{ .x = badge.right + gap, .y = y },
            .{ .x = badge.left - gap - w, .y = y },
            .{ .x = x, .y = badge.bottom + gap },
            .{ .x = x, .y = badge.top - gap - h },
        };
        for (positions, 0..) |pos, i| {
            const side = i < 2;
            if (side) {
                if (pos.x < area.left or pos.x + w > area.right) continue;
            } else if (pos.y < area.top or pos.y + h > area.bottom) continue;
            var lo: f32 = @floatFromInt(if (side) area.top - pos.y else area.left - pos.x);
            var hi: f32 = @floatFromInt(if (side) area.bottom - pos.y - h else area.right - pos.x - w);
            if (rot.s != 0 and rot.c != 0) {
                // On each selection axis the projected center must leave
                // room for the entire frame. Intersect both allowed ranges.
                const dx = @as(f32, @floatFromInt(2 * pos.x + w - selection.left - selection.right)) * 0.5;
                const dy = @as(f32, @floatFromInt(2 * pos.y + h - selection.top - selection.bottom)) * 0.5;
                for ([_]f32{ rot.c, -rot.s }, [_]f32{ rot.s, rot.c }, [_]i32{ selection.width(), selection.height() }) |u, v, length| {
                    const step = if (side) v else u;
                    const center = -(u * dx + v * dy) / step;
                    const room = @as(f32, @floatFromInt(length)) - @abs(u) * @as(f32, @floatFromInt(w)) - @abs(v) * @as(f32, @floatFromInt(h));
                    const span = room * 0.5 / @abs(step);
                    lo = @max(lo, @ceil(center - span));
                    hi = @min(hi, @floor(center + span));
                }
            }
            if (lo > hi) continue;
            const shift: i32 = @intFromFloat(std.math.clamp(0, lo, hi));
            return self.move_caption(pos.x - frame.left + if (side) 0 else shift, pos.y - frame.top + if (side) shift else 0);
        }
        // A note larger than the available space cannot fit on any side.
        const fallback = if (p.y - area.top < area.bottom - p.y) positions[2] else positions[3];
        self.move_caption(@max(area.left, @min(area.right - w, x)) - frame.left, @max(area.top, @min(area.bottom - h, fallback.y)) - frame.top);
    }

    // A circle suffices for two digits. Grow only the horizontal span for
    // longer step numbers instead of shrinking the type into illegibility.
    pub fn number_box(self: *const Annotation, scale: f32) Rect {
        const p = self.number_at orelse self.start;
        const r: i32 = @intFromFloat(@ceil(self.effective_stroke_px(scale)));
        var half = r;
        var n = self.number_value;
        while (n >= 100) : (n /= 10) half += @divTrunc(r + 1, 2);
        return .{ .left = p.x - half, .top = p.y - r, .right = p.x + half, .bottom = p.y + r };
    }

    fn dark_ink(rgb: u32) bool {
        return ((rgb >> 16) * 3 + ((rgb >> 8) & 255) * 6 + (rgb & 255)) < 1400;
    }

    // Attach the base to a straight edge, never to the rounded corner.
    // A clipped or manually moved note may sit on any side of its number.
    fn render_background(self: *const Annotation, dst: *const draw.Surface, scale: f32) void {
        const r = self.caption_box(scale);
        const gray: u32 = if (self.tool == .text and dark_ink(self.color_rgb)) 0xd6d6d6 else 0x505050;
        const alpha = 216;
        draw.fill_rounded_rect(dst, r, 7 * scale, gray, alpha);
        const p = self.number_at orelse return;
        if (!self.caption_tail) return;
        const dx = p.x - std.math.clamp(p.x, r.left, r.right);
        const dy = p.y - std.math.clamp(p.y, r.top, r.bottom);
        const horizontal = @abs(dx) > @abs(dy);
        const distance = if (horizontal) dx else dy;
        const gap = if (horizontal) self.number_box(scale).width() else self.number_box(scale).height();
        const room = @as(i32, @intCast(@abs(distance))) - @divTrunc(gap, 2);
        if (room < 2) return;
        const edge: f32 = @floatFromInt(if (horizontal) (if (dx < 0) r.left else r.right) else (if (dy < 0) r.top else r.bottom));
        const lo: f32 = @floatFromInt(if (horizontal) r.top else r.left);
        const hi: f32 = @floatFromInt(if (horizontal) r.bottom else r.right);
        const len = @min(6 * scale, @as(f32, @floatFromInt(room - 1)));
        const half = @min(len, (hi - lo) * 0.25);
        const mid = @min(hi - 2 * half, @max(lo + 2 * half, @as(f32, @floatFromInt(if (horizontal) p.y else p.x))));
        const tip = edge + (if (distance < 0) -len else len);
        const shift = (@as(f32, @floatFromInt(if (horizontal) p.y else p.x)) - mid) * len / @as(f32, @floatFromInt(@abs(distance)));
        const aim = mid + std.math.clamp(shift, -half, half);
        const points: [6]f32 = if (horizontal) .{ edge, mid - half, tip, aim, edge, mid + half } else .{ mid - half, edge, aim, tip, mid + half, edge };
        draw.draw_convex_polygon(dst, &points, gray, alpha);
    }

    pub fn caption_box(self: *const Annotation, scale: f32) Rect {
        return self.text_box().inflate(@intFromFloat(@ceil(6 * scale)));
    }

    pub fn row_height(self: *const Annotation, scale: f32) i32 {
        if (self.line_height > 0) return self.line_height;
        return @max(1, @as(i32, @intFromFloat(@ceil(self.effective_stroke_px(scale) * 1.25))));
    }

    pub fn line_start(self: *const Annotation, at: usize) usize {
        var start = at;
        while (start != 0 and self.text_utf8.items[start - 1] != '\n') start -= 1;
        return start;
    }

    pub fn line_end(self: *const Annotation, at: usize) usize {
        const text = self.text_utf8.items;
        return if (std.mem.indexOfScalar(u8, text[at..], '\n')) |n| at + n else text.len;
    }

    pub fn line_y(self: *const Annotation, scale: f32, at: usize) i32 {
        var y = self.start.y;
        const height = self.row_height(scale);
        for (self.text_utf8.items[0..at]) |ch| {
            if (ch == '\n') y += height;
        }
        return y;
    }

    fn text_box(self: *const Annotation) Rect {
        return .{ .left = self.start.x, .top = self.start.y, .right = self.end.x, .bottom = self.end.y };
    }

    // Keep the middle of even a very short label available for caret placement.
    pub fn text_interior(self: *const Annotation, p: Point, scale: f32) bool {
        const box = self.text_box();
        const inset = @min(@as(i32, @intFromFloat(@round(2 * scale))), @divTrunc(@min(box.width(), box.height()), 4));
        return box.inflate(-inset).contains(p.x, p.y);
    }

    // Measure the prefix in the same face, weight and scale as the annotation.
    pub fn text_x(self: *const Annotation, platform: *const types.Platform, scale: f32, offset: usize) i32 {
        const start = self.line_start(offset);
        if (start == offset) return self.start.x;
        if (start == 0 and offset == self.text_utf8.items.len) return self.end.x;
        const measure = platform.text_measure orelse return self.start.x;
        const font = self.text_font(scale);
        return self.start.x + measure(platform.context, &font, self.text_utf8.items[start..].ptr, offset - start).width;
    }

    // Keep freehand bounds as points arrive. Hovering outside a long stroke
    // can then skip all its segments, even with no drawing tool selected.
    pub fn append_point(self: *Annotation, allocator: std.mem.Allocator, p: Point) void {
        self.stroke_points.appendSlice(allocator, &.{ @floatFromInt(p.x), @floatFromInt(p.y) }) catch return;
        self.start.x = @min(self.start.x, p.x);
        self.start.y = @min(self.start.y, p.y);
        self.end.x = @max(self.end.x, p.x);
        self.end.y = @max(self.end.y, p.y);
    }

    // Compute the tight pixel bounding box used for hit-testing and selection outline.
    pub fn bounds(self: *const Annotation, scale: f32) Rect {
        const sw = self.effective_stroke_px(scale);
        const pad: i32 = @intFromFloat(@ceil(sw * 1.5) + 4.0);

        switch (self.tool) {
            // Tapered wings extend farther than the shaft on heavy arrows.
            .arrow => return Rect.from_corners(self.start, self.end).inflate(pad + @as(i32, @intFromFloat(@ceil(sw)))),
            .pen, .marker => {
                if (self.stroke_points.items.len < 2) return .{};
                return Rect.from_corners(self.start, self.end).inflate(pad);
            },
            .number => {
                const circle = self.number_box(scale).inflate(2);
                return if (self.number_at != null) circle.unite(self.caption_box(scale)) else circle;
            },
            .text => {
                var box = self.text_box();
                if (box.is_empty()) {
                    box.right = box.left + 1;
                    box.bottom = @max(box.bottom, box.top + @as(i32, @intFromFloat(@ceil(sw * 1.25))));
                }
                return box.inflate(@intFromFloat(@round((if (self.caption_frame) @as(f32, 6) else 3) * scale)));
            },
            else => {
                return Rect.from_corners(self.start, self.end).inflate(pad);
            },
        }
    }

    pub const Lens = struct {
        sample: Rect,
        display: Rect = .{},
        limit: i32 = 1000,

        fn fit(space: Rect, sample: Rect) i32 {
            return @min(@divTrunc(space.width() * 1000, sample.width()), @divTrunc(space.height() * 1000, sample.height()));
        }

        fn place(space: Rect, x: i32, y: i32, w: i32, h: i32) Rect {
            const l = std.math.clamp(x, space.left, space.right - w);
            const t = std.math.clamp(y, space.top, space.bottom - h);
            return .{ .left = l, .top = t, .right = l + w, .bottom = t + h };
        }
    };

    // Share one layout between zoom limits, hit tests, preview and export.
    // Only an explicit drag may cover the sampled rectangle.
    pub fn lens(self: *const Annotation, area: Rect) Lens {
        const src = Rect.from_corners(self.start, self.end).intersect(area);
        var result = Lens{ .sample = src };
        if (src.is_empty()) return result;
        var spaces: [4]Rect = undefined;
        var best = area;
        if (self.lens_at == null) {
            for ([_]i32{ 6, 0 }) |gap| {
                spaces = @splat(area);
                spaces[0].left = src.right + gap;
                spaces[1].right = src.left - gap;
                spaces[2].top = src.bottom + gap;
                spaces[3].bottom = src.top - gap;
                best = .{};
                for (spaces) |r| {
                    if (Lens.fit(r, src) > Lens.fit(best, src)) best = r;
                }
                if (Lens.fit(best, src) >= 1000) break;
            }
        }
        const limit = Lens.fit(best, src);
        if (limit < 1000) return result;
        result.limit = limit;
        const zoom = std.math.clamp(self.lens_zoom_milli, 1000, limit);
        var w = @divTrunc(src.width() * zoom + 500, 1000);
        var h = @divTrunc(src.height() * zoom + 500, 1000);
        if (zoom == limit and zoom > 1000) {
            if (best.width() * src.height() <= best.height() * src.width()) {
                w = best.width();
                h = @divTrunc(src.height() * w + @divTrunc(src.width(), 2), src.width());
            } else {
                h = best.height();
                w = @divTrunc(src.width() * h + @divTrunc(src.height(), 2), src.height());
            }
        }
        if (self.lens_at) |pt| {
            result.display = Lens.place(area, pt.x, pt.y, w, h);
        } else {
            for (spaces, 0..) |space, i| {
                if (w > space.width() or h > space.height()) continue;
                result.display = Lens.place(space, if (i == 1) space.right - w else src.left, if (i == 3) space.bottom - h else src.top, w, h);
                break;
            }
        }
        return result;
    }

    pub fn drag_lens(self: *Annotation, origin: *const Annotation, area: Rect, anchor: Point, cursor: Point) void {
        const layout = origin.lens(area);
        const dst = layout.display;
        const move_copy = dst.contains(anchor.x, anchor.y) and !layout.sample.contains(anchor.x, anchor.y);
        const part = if (move_copy) dst else layout.sample;
        if (part.is_empty()) return;
        const dx = std.math.clamp(cursor.x - anchor.x, area.left - part.left, area.right - part.right);
        const dy = std.math.clamp(cursor.y - anchor.y, area.top - part.top, area.bottom - part.bottom);
        self.start = origin.start;
        self.end = origin.end;
        self.lens_at = origin.lens_at;
        self.lens_zoom_milli = origin.lens_zoom_milli;
        if (dx == 0 and dy == 0) return;
        if (!move_copy) self.translate(dx, dy);
        if (!dst.is_empty()) {
            self.lens_at = .{ .x = dst.left + if (move_copy) dx else 0, .y = dst.top + if (move_copy) dy else 0 };
            self.lens_zoom_milli = @min(self.lens_zoom_milli, layout.limit);
        }
    }

    // Offset all coordinates of this annotation by (dx, dy) pixels.
    pub fn move_caption(self: *Annotation, dx: i32, dy: i32) void {
        self.start.x += dx;
        self.start.y += dy;
        self.end.x += dx;
        self.end.y += dy;
    }

    pub fn translate(self: *Annotation, dx: i32, dy: i32) void {
        self.move_caption(dx, dy);
        if (self.number_at) |*p| {
            p.x += dx;
            p.y += dy;
        }
        const dxf: f32 = @floatFromInt(dx);
        const dyf: f32 = @floatFromInt(dy);
        var i: usize = 0;
        while (i + 1 < self.stroke_points.items.len) : (i += 2) {
            self.stroke_points.items[i] += dxf;
            self.stroke_points.items[i + 1] += dyf;
        }
    }

    // Leave room to grab the body of a small shape or a short line.
    pub fn grab_radius(self: *const Annotation, limit: u32) u32 {
        const w = @abs(self.end.x - self.start.x);
        const h = @abs(self.end.y - self.start.y);
        const span = if (self.tool == .line or self.tool == .arrow) @max(w, h) else @min(w, h);
        return @min(limit, @max(1, span / 6));
    }

    // Test whether (px, py) grabs the start or end handle of a picked line/arrow.
    pub fn hit_endpoint(self: *const Annotation, px: i32, py: i32, limit: u32) GrabPart {
        if (self.tool != .line and self.tool != .arrow) return .body;
        const tol = self.grab_radius(limit);
        if (@abs(px - self.start.x) <= tol and @abs(py - self.start.y) <= tol) return .start_point;
        if (@abs(px - self.end.x) <= tol and @abs(py - self.end.y) <= tol) return .end_point;
        return .body;
    }

    // Return true if (px, py) hits this annotation within hit tolerance pixels.
    pub fn hit_test(self: *const Annotation, px: i32, py: i32, scale: f32) bool {
        const tol: f32 = @max(6.0 * scale, 6.0);
        const tol_i: i32 = @intFromFloat(@ceil(tol));
        const box = self.bounds(scale).inflate(tol_i);
        if (!box.contains(px, py)) return false;

        const pxf: f32 = @floatFromInt(px);
        const pyf: f32 = @floatFromInt(py);

        switch (self.tool) {
            .rect => {
                const r = Rect.from_corners(self.start, self.end);
                // The border is painted inwards. Keep the inclusive tolerance
                // on thin outlines and cover the entire border on thick ones.
                const width: i32 = @intFromFloat(@round(self.effective_stroke_px(scale)));
                const inset = @max(tol_i + 1, width);
                return r.inflate(tol_i).contains(px, py) and
                    (self.fill_style != .outline or !r.inflate(-inset).contains(px, py));
            },
            .mosaic, .spot, .lens, .star => {
                return Rect.from_corners(self.start, self.end).inflate(tol_i).contains(px, py);
            },
            .ellipse => {
                const r = Rect.from_corners(self.start, self.end);
                const rx = @as(f32, @floatFromInt(r.width())) * 0.5;
                const ry = @as(f32, @floatFromInt(r.height())) * 0.5;
                if (rx < 1.0 or ry < 1.0) return false;
                const cx = @as(f32, @floatFromInt(r.left)) + rx;
                const cy = @as(f32, @floatFromInt(r.top)) + ry;
                // Match draw_ellipse's distance at the center of this pixel.
                const dx = pxf + 0.5 - cx;
                const dy = pyf + 0.5 - cy;
                const ix = 1 / (rx * rx);
                const iy = 1 / (ry * ry);
                const f = dx * dx * ix + dy * dy * iy - 1;
                if (self.fill_style == .solid) return f <= 1.05 * 1.05 - 1;
                if (f <= 0 and (self.fill_style == .bordered or @min(rx, ry) <= tol)) return true;
                const half = @max(0.5, self.effective_stroke_px(scale) * 0.5);
                const pad: i32 = @intFromFloat(@ceil(@max(tol, half + 1.5)));
                if (!r.inflate(pad).contains(px, py)) return false;
                const gx = 2 * dx * ix;
                const gy = 2 * dy * iy;
                return @abs(f) <= @max(tol, half + 0.5) * @sqrt(gx * gx + gy * gy);
            },
            .arrow => {
                const dx: f32 = @floatFromInt(self.end.x - self.start.x);
                const dy: f32 = @floatFromInt(self.end.y - self.start.y);
                const len = @sqrt(dx * dx + dy * dy);
                if (len < 1) return false;
                const shape = draw.ArrowShape.init(len, self.effective_stroke_px(scale), self.uniform_arrow, @backingInt(self.line_style));
                const rx = pxf + 0.5 - @as(f32, @floatFromInt(self.start.x));
                const ry = pyf + 0.5 - @as(f32, @floatFromInt(self.start.y));
                const along = (dx * rx + dy * ry) / len;
                const side = @abs(dx * ry - dy * rx) / len;
                return side <= shape.pad + tol and shape.coverage_px(along, side) >= -tol;
            },
            .line => {
                const d2 = draw.point_to_segment_dist_sq(
                    pxf,
                    pyf,
                    @floatFromInt(self.start.x),
                    @floatFromInt(self.start.y),
                    @floatFromInt(self.end.x),
                    @floatFromInt(self.end.y),
                );
                const reach = tol + self.effective_stroke_px(scale) * 0.5;
                return d2 <= reach * reach;
            },
            .pen, .marker => {
                const pts = self.stroke_points.items;
                if (pts.len < 2) return false;
                const thresh = tol + self.effective_stroke_px(scale) * 0.6;
                const thresh2 = thresh * thresh;
                if (pts.len == 2) {
                    const dx = pxf - pts[0];
                    const dy = pyf - pts[1];
                    return dx * dx + dy * dy <= thresh2;
                }
                var i: usize = 0;
                while (i + 3 < pts.len) : (i += 2) {
                    const ax = pts[i];
                    const ay = pts[i + 1];
                    const bx = pts[i + 2];
                    const by = pts[i + 3];
                    if (pxf < @min(ax, bx) - thresh or pxf > @max(ax, bx) + thresh) continue;
                    if (pyf < @min(ay, by) - thresh or pyf > @max(ay, by) + thresh) continue;
                    if (draw.point_to_segment_dist_sq(pxf, pyf, ax, ay, bx, by) <= thresh2) {
                        return true;
                    }
                }
                return false;
            },
            .number => {
                if (self.text_utf8.items.len != 0 and self.caption_box(scale).contains(px, py)) return true;
                if (self.number_value >= 100) return self.number_box(scale).inflate(2).contains(px, py);
                const p = self.number_at orelse self.start;
                const dx = pxf - @as(f32, @floatFromInt(p.x));
                const dy = pyf - @as(f32, @floatFromInt(p.y));
                const r = self.effective_stroke_px(scale) + tol * 0.5;
                return dx * dx + dy * dy <= r * r;
            },
            .text => {
                // Allow a grab just outside all four sides of the visible frame.
                const frame = self.handle_box(scale) orelse return false;
                return frame.inflate(@intFromFloat(@round(3 * scale))).contains(px, py);
            },
            .none => return false,
        }
    }

    // Rasterize this annotation onto dst (with optional src_bg for mosaic & lens).
    pub fn render(
        self: *const Annotation,
        dst: *const draw.Surface,
        src_bg: ?*const draw.Surface,
        scale: f32,
        platform: ?*const types.Platform,
    ) void {
        // Wide strokes still use the bounded scanline buffer. Split the
        // destination clip, never the source path or the layer's opacity.
        if (dst.clip.width() > draw.MAX_SCAN_WIDTH) switch (self.tool) {
            .pen, .marker, .line, .ellipse, .star => {
                var tile = dst.*;
                while (tile.clip.left < dst.clip.right) {
                    tile.clip.right = @min(dst.clip.right, tile.clip.left + draw.MAX_SCAN_WIDTH);
                    self.render_clipped(&tile, src_bg, scale, platform);
                    tile.clip.left = tile.clip.right;
                }
                return;
            },
            else => {},
        };
        self.render_clipped(dst, src_bg, scale, platform);
    }

    fn render_clipped(self: *const Annotation, dst: *const draw.Surface, src_bg: ?*const draw.Surface, scale: f32, platform: ?*const types.Platform) void {
        const sw = self.effective_stroke_px(scale);
        const stroke_col = if (self.fill_style == .bordered) self.stroke_color_rgb else self.color_rgb;

        switch (self.tool) {
            .rect => {
                const r = Rect.from_corners(self.start, self.end);
                const t: i32 = @max(@as(i32, @intFromFloat(@round(sw))), 1);
                switch (self.fill_style) {
                    .outline => draw.draw_frame(dst, r, t, self.color_rgb, self.alpha),
                    .solid => draw.fill_rect_alpha(dst, r, self.color_rgb, self.alpha),
                    .bordered => {
                        draw.fill_rect_alpha(dst, r, self.color_rgb, self.alpha);
                        draw.draw_frame(dst, r, t, stroke_col, self.alpha);
                    },
                }
            },
            .ellipse => {
                const r = Rect.from_corners(self.start, self.end);
                const rx = @as(f32, @floatFromInt(r.width())) * 0.5;
                const ry = @as(f32, @floatFromInt(r.height())) * 0.5;
                const cx = @as(f32, @floatFromInt(r.left)) + rx;
                const cy = @as(f32, @floatFromInt(r.top)) + ry;
                switch (self.fill_style) {
                    .outline => draw.draw_ellipse(dst, cx, cy, rx, ry, sw, self.color_rgb, self.alpha),
                    .solid => draw.fill_ellipse(dst, cx, cy, rx, ry, self.color_rgb, self.alpha),
                    .bordered => {
                        draw.fill_ellipse(dst, cx, cy, rx, ry, self.color_rgb, self.alpha);
                        draw.draw_ellipse(dst, cx, cy, rx, ry, sw, stroke_col, self.alpha);
                    },
                }
            },
            .star => {
                const r = Rect.from_corners(self.start, self.end);
                draw.draw_star(dst, r, sw, self.color_rgb, stroke_col, self.alpha, @backingInt(self.fill_style));
            },
            .line => {
                draw.draw_styled_line(
                    dst,
                    @floatFromInt(self.start.x),
                    @floatFromInt(self.start.y),
                    @floatFromInt(self.end.x),
                    @floatFromInt(self.end.y),
                    sw,
                    self.color_rgb,
                    self.alpha,
                    @backingInt(self.line_style),
                );
            },
            .arrow => {
                draw.draw_arrow(
                    dst,
                    @floatFromInt(self.start.x),
                    @floatFromInt(self.start.y),
                    @floatFromInt(self.end.x),
                    @floatFromInt(self.end.y),
                    sw,
                    self.color_rgb,
                    self.alpha,
                    self.uniform_arrow,
                    @backingInt(self.line_style),
                );
            },
            .pen => {
                draw.draw_polyline(dst, self.stroke_points.items, sw, self.color_rgb, self.alpha, false);
            },
            .marker => {
                const marker_a = self.alpha;
                draw.draw_polyline(dst, self.stroke_points.items, sw, self.color_rgb, marker_a, true);
            },
            .mosaic => {
                const r = Rect.from_corners(self.start, self.end);
                const block: i32 = @max(@as(i32, @intFromFloat(@round(sw))), 2);
                if (self.mosaic_seed != 0) {
                    draw.draw_random_mosaic(dst, r, block, self.mosaic_seed);
                } else if (src_bg) |bg| {
                    draw.draw_mosaic(dst, bg, r, block);
                } else {
                    draw.draw_mosaic(dst, dst, r, block);
                }
            },
            .lens => {
                const layout = self.lens(dst.extent());
                draw.draw_lens(dst, src_bg orelse return, layout.sample, layout.display, @max(@as(i32, @intFromFloat(@round(2.0 * scale))), 2), self.color_rgb);
            },
            .number, .text => {
                if (self.tool == .number) {
                    const p = self.number_at orelse self.start;
                    if (self.number_value < 100)
                        draw.draw_disc(dst, @floatFromInt(p.x), @floatFromInt(p.y), sw, self.color_rgb, self.alpha)
                    else
                        draw.fill_rounded_rect(dst, self.number_box(scale), sw, self.color_rgb, self.alpha);
                    var num_buf: [16]u8 = undefined;
                    const label = std.fmt.bufPrint(&num_buf, "{d}", .{self.number_value}) catch return;
                    text_draw.render_native_text(dst, platform, p.x, p.y, sw * 1.15, true, label, if (dark_ink(self.color_rgb)) 0xffffff else 0x171717, self.alpha, true);
                }
                if (self.text_utf8.items.len == 0) return;
                const framed = self.tool == .number and self.caption_frame;
                if (self.caption_frame) self.render_background(dst, scale);
                const font = self.text_font(scale);
                const box = self.text_box();
                const size = types.Size{ .width = box.width(), .height = if (self.line_height > 0) self.line_height else box.height() };
                const effects = text_draw.TextEffects{
                    .shadow = if (!framed and self.text_style & TEXT_SHADOW != 0) @max(@as(i32, @intFromFloat(@round(1.5 * scale))), 1) else 0,
                    .radius = if (self.text_style & TEXT_OUTLINE != 0) std.math.clamp(@as(i32, @intFromFloat(@round(font.pixel_size / 18))), 1, 6) else 0,
                    .color = self.stroke_color_rgb,
                };
                var lines = std.mem.splitScalar(u8, self.text_utf8.items, '\n');
                var y = self.start.y;
                const pad = effects.radius + effects.shadow;
                while (lines.next()) |line| : (y += size.height) {
                    if (y - pad >= dst.clip.bottom) break;
                    if (size.height > 0 and y + size.height + pad <= dst.clip.top) continue;
                    text_draw.render_styled_text(dst, platform, self.start.x, y, &font, size, line, if (framed) 0xffffff else self.color_rgb, self.alpha, false, effects);
                }
            },
            .spot, .none => {},
        }
    }

    // The text frame sits just outside the caret. Its opposite corners
    // scale a single font size, so it has no independent edge handles.
    pub fn handle_box(self: *const Annotation, scale: f32) ?Rect {
        return switch (self.tool) {
            .rect, .ellipse, .star, .spot, .lens, .mosaic => Rect.from_corners(self.start, self.end),
            .text => if (self.text_box().is_empty()) null else self.bounds(scale),
            else => null,
        };
    }

    // Draw picked annotation selection handles (endpoint circles or corner box).
    pub fn render_pick_handles(self: *const Annotation, dst: *const draw.Surface, scale: f32) void {
        const rad = @max(4.0 * scale, 4.0);
        if (self.tool == .line or self.tool == .arrow) {
            draw.draw_disc(dst, @floatFromInt(self.start.x), @floatFromInt(self.start.y), rad + 1.0, 0xFFFFFF, 255);
            draw.draw_disc(dst, @floatFromInt(self.start.x), @floatFromInt(self.start.y), rad - 1.0, 0x1A8CFF, 255);
            draw.draw_disc(dst, @floatFromInt(self.end.x), @floatFromInt(self.end.y), rad + 1.0, 0xFFFFFF, 255);
            draw.draw_disc(dst, @floatFromInt(self.end.x), @floatFromInt(self.end.y), rad - 1.0, 0x1A8CFF, 255);
        } else if (self.handle_box(scale)) |box| {
            if (self.tool == .text) draw.draw_frame(dst, box, 1, 0x1A8CFF, 200);
            for (box_handles(box), 0..) |p, i| {
                if (self.tool == .text and (i == 1 or i == 3 or i == 4 or i == 6)) continue;
                draw.draw_disc(dst, @floatFromInt(p.x), @floatFromInt(p.y), rad, 0xffffff, 255);
                draw.draw_disc(dst, @floatFromInt(p.x), @floatFromInt(p.y), rad - 1, 0x1a8cff, 255);
            }
        } else if (self.tool != .number) {
            draw.draw_frame(dst, self.bounds(scale), 1, 0x1A8CFF, 200);
        }
    }
};
