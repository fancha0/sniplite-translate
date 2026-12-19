const std = @import("std");
const types = @import("../platform/platform.zig");
const draw = @import("../graphics/draw.zig");
const Rect = types.Rect;
const Annotation = @import("annotation.zig").Annotation;

// Operation types recorded on the full undo/redo history stack.
const OpKind = enum(u8) {
    add,
    delete,
    edit,
    reorder,
};

const HistoryOp = struct {
    kind: OpKind,
    index: usize,
    target_index: usize = 0,
    caret: ?usize = null,
    sequence: u32 = 0,
    snapshot: ?Annotation = null,

    fn deinit(self: *HistoryOp, allocator: std.mem.Allocator) void {
        if (self.snapshot) |*s| s.deinit(allocator);
    }
};

// Ordered annotation list with complete operation-based undo/redo (add, del, edit, z-order).
pub const AnnotationList = struct {
    items: std.ArrayList(Annotation) = .empty,
    undo_ops: std.ArrayList(HistoryOp) = .empty,
    redo_ops: std.ArrayList(HistoryOp) = .empty,
    next_number: u32 = 1,
    draft: bool = false,
    undone_text: bool = false,

    // Release all annotations and undo/redo history snapshots.
    pub fn deinit(self: *AnnotationList, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.items.deinit(allocator);
        self.undo_ops.deinit(allocator);
        self.redo_ops.deinit(allocator);
    }

    // Remove all annotations and clear history.
    pub fn clear(self: *AnnotationList, allocator: std.mem.Allocator) void {
        for (self.items.items) |*item| item.deinit(allocator);
        self.items.clearRetainingCapacity();
        for (self.undo_ops.items) |*op| op.deinit(allocator);
        self.undo_ops.clearRetainingCapacity();
        self.clear_redo(allocator);
        self.next_number = 1;
        self.draft = false;
    }

    // Clear redo history when a new edit happens.
    fn clear_redo(self: *AnnotationList, allocator: std.mem.Allocator) void {
        for (self.redo_ops.items) |*op| op.deinit(allocator);
        self.redo_ops.clearRetainingCapacity();
    }

    // A new text caret participates in layout, not history. Keep redo
    // until the first character is actually inserted.
    pub fn begin_text(self: *AnnotationList, allocator: std.mem.Allocator, a: Annotation) !void {
        std.debug.assert(!self.draft and a.tool == .text);
        try self.undo_ops.ensureUnusedCapacity(allocator, 1);
        try self.items.append(allocator, a);
        self.draft = true;
        self.undone_text = false;
    }

    pub fn finish_text(self: *AnnotationList, allocator: std.mem.Allocator, keep: bool) void {
        if (!self.draft) return;
        self.draft = false;
        if (keep) {
            self.clear_redo(allocator);
            self.undo_ops.appendAssumeCapacity(.{ .kind = .add, .index = self.items.items.len - 1 });
        } else {
            var empty = self.items.pop().?;
            empty.deinit(allocator);
        }
    }

    // Leaving a cleared text box is a deletion. Reuse the pre-edit snapshot
    // so one undo restores the text and no empty layer survives a redo.
    pub fn discard_empty(self: *AnnotationList, allocator: std.mem.Allocator, selected: ?usize) bool {
        if (self.draft) {
            self.finish_text(allocator, false);
            return true;
        }
        const idx = selected orelse return false;
        if (idx >= self.items.items.len or self.undo_ops.items.len == 0) return false;
        const item = &self.items.items[idx];
        if (item.tool != .text or item.text_utf8.items.len != 0) return false;
        const last = &self.undo_ops.items[self.undo_ops.items.len - 1];
        if (last.kind != .edit or last.index != idx) return false;
        last.kind = .delete;
        var empty = self.items.orderedRemove(idx);
        empty.deinit(allocator);
        return true;
    }

    // Reserve before mutating either stack. If memory is tight a failed
    // operation must not consume a snapshot or destroy the redo history.
    pub fn push(self: *AnnotationList, allocator: std.mem.Allocator, anno: Annotation) !void {
        try self.undo_ops.ensureUnusedCapacity(allocator, 1);
        try self.items.ensureUnusedCapacity(allocator, 1);
        self.clear_redo(allocator);
        const numbered = anno.tool == .number;
        self.undo_ops.appendAssumeCapacity(.{ .kind = .add, .index = self.items.items.len, .sequence = if (numbered) self.next_number else 0 });
        if (numbered) self.next_number = anno.number_value +| 1;
        self.items.appendAssumeCapacity(anno);
    }

    pub fn remove_at(self: *AnnotationList, allocator: std.mem.Allocator, idx: usize) !void {
        if (idx >= self.items.items.len) return;
        try self.undo_ops.ensureUnusedCapacity(allocator, 1);
        self.clear_redo(allocator);
        self.undo_ops.appendAssumeCapacity(.{ .kind = .delete, .index = idx, .snapshot = self.items.orderedRemove(idx) });
    }

    // Takes ownership of before, restoring it if the edit cannot be committed.
    pub fn record_edit(self: *AnnotationList, allocator: std.mem.Allocator, idx: usize, before: Annotation) !void {
        if (idx >= self.items.items.len or (before.tool == .text and before.text_utf8.items.len == 0)) {
            var unused = before;
            unused.deinit(allocator);
            return;
        }
        errdefer {
            self.items.items[idx].deinit(allocator);
            self.items.items[idx] = before;
        }
        try self.undo_ops.ensureUnusedCapacity(allocator, 1);
        self.clear_redo(allocator);
        const value = self.items.items[idx].number_value;
        const renumber = before.tool == .number and value != before.number_value;
        self.undo_ops.appendAssumeCapacity(.{ .kind = .edit, .index = idx, .snapshot = before, .sequence = if (renumber) self.next_number else 0 });
        if (renumber) self.next_number = value +| 1;
    }

    pub fn reorder(self: *AnnotationList, allocator: std.mem.Allocator, idx: usize, to_front: bool) !usize {
        if (self.items.items.len <= 1 or idx >= self.items.items.len) return idx;
        const target: usize = if (to_front) self.items.items.len - 1 else 0;
        if (idx == target) return idx;
        try self.undo_ops.ensureUnusedCapacity(allocator, 1);
        self.clear_redo(allocator);
        self.move_layer(idx, target);
        self.undo_ops.appendAssumeCapacity(.{ .kind = .reorder, .index = idx, .target_index = target });
        return target;
    }

    // Keep the list length stable. Only the layers between the two positions
    // need to shift, including when undo restores a layer to the middle.
    fn move_layer(self: *AnnotationList, from: usize, to: usize) void {
        const items = self.items.items;
        const moved = items[from];
        if (from < to) {
            @memmove(items[from..to], items[from + 1 .. to + 1]);
        } else {
            @memmove(items[to + 1 .. from + 1], items[to..from]);
        }
        items[to] = moved;
    }

    pub fn can_undo(self: *const AnnotationList) bool {
        return self.undo_ops.items.len > 0;
    }

    pub fn can_redo(self: *const AnnotationList) bool {
        return self.redo_ops.items.len > 0;
    }

    pub fn undo(self: *AnnotationList, allocator: std.mem.Allocator) bool {
        return self.transfer(allocator, &self.undo_ops, &self.redo_ops, true);
    }

    pub fn redo(self: *AnnotationList, allocator: std.mem.Allocator) bool {
        if (!self.transfer(allocator, &self.redo_ops, &self.undo_ops, false)) return false;
        // Outside the editor a redone clear must remove the layer.
        _ = self.discard_empty(allocator, self.undo_ops.items[self.undo_ops.items.len - 1].index);
        return true;
    }

    // A typing shortcut cannot move another layer or dismiss the editor.
    // Undoing the first insertion leaves an empty caret over the redo entry.
    pub fn text_history(self: *AnnotationList, allocator: std.mem.Allocator, idx: usize, forward: bool, offset: usize) ?usize {
        const stack = if (forward) &self.redo_ops else &self.undo_ops;
        if (stack.items.len == 0) return null;
        const op = &stack.items[stack.items.len - 1];
        if (op.index != idx) return null;
        var caret = op.caret;
        if (self.draft) {
            if (!forward or !self.undone_text or op.kind != .add) return null;
            self.finish_text(allocator, false);
            // Undo already reserved the item and operation slots.
            if (!self.redo(allocator)) unreachable;
        } else if (op.kind == .edit) {
            // Style changes keep the current insertion point in either direction.
            if (std.mem.eql(u8, op.snapshot.?.text_utf8.items, self.items.items[idx].text_utf8.items)) caret = offset;
            const dest = if (forward) &self.undo_ops else &self.redo_ops;
            if (!self.transfer(allocator, stack, dest, !forward)) return null;
            dest.items[dest.items.len - 1].caret = offset;
        } else if (op.kind == .add and !forward and self.items.items[idx].tool == .text) {
            if (!self.undo(allocator)) return null;
            var blank = self.redo_ops.getLast().snapshot.?;
            blank.text_utf8 = .empty;
            blank.stroke_points = .empty;
            blank.end = blank.start;
            self.items.appendAssumeCapacity(blank);
            self.draft = true;
            self.undone_text = true;
            return 0;
        } else return null;
        return caret orelse self.items.items[idx].text_utf8.items.len;
    }

    // The same reversible operation moves between stacks without a deep copy.
    fn transfer(self: *AnnotationList, allocator: std.mem.Allocator, src: *std.ArrayList(HistoryOp), dst: *std.ArrayList(HistoryOp), reverse: bool) bool {
        if (src.items.len == 0) return false;
        dst.ensureUnusedCapacity(allocator, 1) catch return false;
        var op = src.pop().?;
        // A caret belongs to the outgoing snapshot only. Toolbar history
        // has no cursor to save for the opposite direction.
        op.caret = null;
        if (op.sequence != 0) std.mem.swap(u32, &op.sequence, &self.next_number);
        switch (op.kind) {
            .add, .delete => {
                if (op.snapshot) |item| {
                    // orderedRemove retained the original storage.
                    self.items.insertAssumeCapacity(op.index, item);
                    op.snapshot = null;
                } else op.snapshot = self.items.orderedRemove(op.index);
            },
            .edit => std.mem.swap(Annotation, &op.snapshot.?, &self.items.items[op.index]),
            .reorder => if (reverse) self.move_layer(op.target_index, op.index) else self.move_layer(op.index, op.target_index),
        }
        dst.appendAssumeCapacity(op);
        return true;
    }

    // Most previews only paint the transparent annotation layer. Multiply,
    // mosaic and lens also sample the original display behind it.
    pub fn needs_background(self: *const AnnotationList, live: ?*const Annotation) bool {
        for (0..self.items.items.len + @as(usize, @intFromBool(live != null))) |i| {
            const a = if (i < self.items.items.len) &self.items.items[i] else live.?;
            switch (a.tool) {
                .marker, .mosaic, .lens => return true,
                else => {},
            }
        }
        return false;
    }

    const Preview = struct { bounds: Rect = .{}, tracks_selection: bool = false };

    // The preview can cross the crop. Only spotlights and lenses need
    // the crop itself as part of their drawing geometry.
    pub fn preview_bounds(self: *const AnnotationList, live: ?*const Annotation, selection: Rect, limit: Rect, scale: f32) Preview {
        var area = Rect{};
        var tracks_selection = false;
        const extra: i32 = @intFromFloat(@ceil(8 * scale));
        for (0..self.items.items.len + @as(usize, @intFromBool(live != null))) |i| {
            const a = if (i < self.items.items.len) &self.items.items[i] else live.?;
            if (a.tool == .spot or a.tool == .lens) {
                area = area.unite(selection);
                tracks_selection = true;
            }
            var bounds = a.bounds(scale);
            if (a.tool == .text and a.text_utf8.items.len != 0 and a.line_height == 0) {
                // Unmeasured text falls back to the native rasterizer.
                bounds.right = limit.right;
                bounds.bottom = @max(bounds.bottom, a.start.y + @as(i32, @intFromFloat(@ceil(a.effective_stroke_px(scale) * 2))));
            }
            area = area.unite(bounds.inflate(extra));
        }
        if (area.is_empty()) return .{};
        // Round outward to avoid reallocating on every one-pixel drag.
        area.left &= ~@as(i32, 31);
        area.top &= ~@as(i32, 31);
        area.right = (area.right + 31) & ~@as(i32, 31);
        area.bottom = (area.bottom + 31) & ~@as(i32, 31);
        return .{ .bounds = area.intersect(limit), .tracks_selection = tracks_selection };
    }

    // Pick from the front, including older strokes. The text tool ignores non-text layers.
    pub fn pick(self: *const AnnotationList, px: i32, py: i32, scale: f32, area: Rect, text_only: bool) ?usize {
        var spot: ?usize = null;
        var idx = self.items.items.len;
        while (idx > 0) {
            idx -= 1;
            const a = &self.items.items[idx];
            if (text_only and a.tool != .text) continue;
            if (a.tool == .lens and a.lens(area).display.contains(px, py)) return idx;
            if (!a.hit_test(px, py, scale)) continue;
            // A spotlight is transparent inside. Leave the annotations there editable.
            if (a.tool == .spot and Rect.from_corners(a.start, a.end).inflate(-4).contains(px, py)) {
                if (spot == null) spot = idx;
            } else return idx;
        }
        return spot;
    }

    const Spotlights = struct {
        items: []const Annotation,
        live: ?*const Annotation,

        pub fn next(self: *Spotlights) ?Rect {
            while (self.items.len > 0) {
                const a = &self.items[0];
                self.items = self.items[1..];
                if (a.tool == .spot) return Rect.from_corners(a.start, a.end);
            }
            const live = self.live orelse return null;
            self.live = null;
            return if (live.tool == .spot) Rect.from_corners(live.start, live.end) else null;
        }
    };

    // Sample the scene, never the retained preview. It can contain handles,
    // stale pixels from another patch or the lens itself after a drag.
    noinline fn render_lens(
        self: *const AnnotationList,
        lens: *const Annotation,
        holes: Spotlights,
        masked: bool,
        dst: *const draw.Surface,
        bg: *const draw.Surface,
        scale: f32,
        platform: ?*const types.Platform,
    ) void {
        const layout = lens.lens(dst.extent());
        const r = layout.sample;
        if (layout.display.intersect(dst.clip).is_empty() or !r.intersect(bg.clip).equals(r) or
            (self.items.items.len == 1 and holes.live == null))
            return lens.render(dst, bg, scale, platform);

        // Only the sampled rectangle needs storage. Keep the full extent
        // for mosaic cell boundaries, text layout and off-center selections.
        const width: usize = @intCast(r.width());
        const count = width * @as(usize, @intCast(r.height()));
        var local: [4096]u32 = undefined;
        const buf = if (count <= local.len) local[0..count] else std.heap.c_allocator.alloc(u32, count) catch return;
        defer if (count > local.len) std.heap.c_allocator.free(buf);
        const sample = draw.Surface{
            .pixels = buf.ptr,
            .stride = r.width(),
            .origin_x = r.left,
            .origin_y = r.top,
            .clip = r,
            .viewport = dst.extent(),
        };
        var y = r.top;
        while (y < r.bottom) : (y += 1)
            @memcpy(sample.pixel_ptr(r.left, y)[0..width], bg.pixel_ptr(r.left, y)[0..width]);
        if (masked) draw.draw_spotlight(&sample, holes);
        for (self.items.items) |*a| {
            if (a.tool != .lens and a.tool != .spot) a.render(&sample, bg, scale, platform);
        }
        if (holes.live) |live| {
            if (live.tool != .lens and live.tool != .spot) live.render(&sample, bg, scale, platform);
        }
        lens.render(dst, &sample, scale, platform);
    }

    // Render all annotations (applying spotlight holes first if any exist) onto dst.
    pub fn render_all(
        self: *const AnnotationList,
        live_anno: ?*const Annotation,
        dst: *const draw.Surface,
        src_bg: ?*const draw.Surface,
        scale: f32,
        platform: ?*const types.Platform,
        selection: Rect,
    ) void {
        self.render_scene(live_anno, dst, src_bg, scale, platform, selection, null);
    }

    pub fn render_scene(
        self: *const AnnotationList,
        live_anno: ?*const Annotation,
        dst: *const draw.Surface,
        src_bg: ?*const draw.Surface,
        scale: f32,
        platform: ?*const types.Platform,
        selection: Rect,
        translation: ?*const @import("../capture/translate.zig").Translation,
    ) void {
        const holes = Spotlights{ .items = self.items.items, .live = live_anno };
        var scan = holes;
        const masked = scan.next() != null;
        if (dst.viewport != null) {
            // The preview starts transparent. Write the premultiplied mask
            // directly instead of blending it over millions of zeroes.
            const mask = @as(u32, draw.spotlight_alpha) << 24;
            const inside = masked and dst.clip.intersect(selection).equals(dst.clip);
            dst.clear(dst.clip, if (inside) mask else 0);
            if (masked and !inside) dst.clear(selection, mask);
            if (translation) |tr| tr.render(dst, platform);
            var it = holes;
            while (it.next()) |hole| dst.clear(hole, 0);
        } else {
            if (translation) |tr| tr.render(dst, platform);
            if (masked) draw.draw_spotlight(dst, holes);
        }

        for (self.items.items) |*anno| {
            if (anno.tool == .lens) {
                var lens_dst = dst.*;
                lens_dst.viewport = selection;
                self.render_lens(anno, holes, masked, &lens_dst, src_bg orelse continue, scale, platform);
            } else if (anno.tool != .spot) {
                anno.render(dst, src_bg, scale, platform);
            }
        }
        if (live_anno) |live| {
            if (live.tool == .lens) {
                draw.draw_frame(dst, Rect.from_corners(live.start, live.end), @intFromFloat(@max(2, @round(2 * scale))), live.color_rgb, 255);
            } else if (live.tool != .spot) {
                live.render(dst, src_bg, scale, platform);
            }
        }
    }
};
