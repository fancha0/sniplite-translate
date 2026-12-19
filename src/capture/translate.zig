//
// translate.zig
//
// Screenshot translation state: OCR line boxes -> OpenAI-compatible
// /chat/completions batches -> in-place translated text overlays.
//

const std = @import("std");
const types = @import("../platform/platform.zig");
const config = @import("../core/config.zig");
const i18n = @import("../core/i18n.zig");
const draw = @import("../graphics/draw.zig");
const text_draw = @import("../graphics/text.zig");

const Rect = types.Rect;
const Locale = i18n.Locale;

pub const MAX_BATCH_LINES: usize = 40;
pub const MAX_BATCH_CHARS: usize = 6000;

pub const Status = enum { idle, ocr, translating, done, failed };

pub const Geometry = struct {
    session: u64 = 0,
    display: i32 = 0,
    selection: Rect = .{},
    rotation: f32 = 0,
    stitch_len: usize = 0,

    pub fn equals(a: Geometry, b: Geometry) bool {
        return a.session == b.session and a.display == b.display and a.selection.equals(b.selection) and
            a.rotation == b.rotation and a.stitch_len == b.stitch_len;
    }
};

pub const SourceLine = struct {
    rect: Rect,
    original: []u8,
    translated: []u8 = &.{},
};

pub const RenderLine = struct {
    cover: Rect,
    bg_color: u32,
    text_color: u32,
    font_size: f32,
    line_height: i32,
    pad: i32,
    text: []u8,
};

const JobToken = struct {
    tr: *Translation,
    generation: u32,
};

pub const Translation = struct {
    allocator: std.mem.Allocator,
    platform: *const types.Platform,
    cfg: *const config.Config,
    owner: ?*anyopaque = null,
    on_change: ?*const fn (ctx: ?*anyopaque) callconv(.c) void = null,

    active: bool = false,
    vision_job: bool = false,
    fast_unsupported: bool = false,
    fast_attempted: bool = false,
    status: Status = .idle,
    geometry: Geometry = .{},
    generation: u32 = 0,
    busy: bool = false,
    lines: []SourceLine = &.{},
    rendered: []RenderLine = &.{},
    batch_start: usize = 0,
    batch_end: usize = 0,
    source: []u32 = &.{},
    source_width: i32 = 0,
    source_height: i32 = 0,
    error_buf: [160]u8 = @splat(0),

    pub fn init(allocator: std.mem.Allocator, platform: *const types.Platform, cfg: *const config.Config) Translation {
        return .{ .allocator = allocator, .platform = platform, .cfg = cfg };
    }

    pub fn deinit(self: *Translation) void {
        self.freeLines();
        self.allocator.free(self.source);
        self.source = &.{};
    }

    fn freeLines(self: *Translation) void {
        for (self.lines) |line| {
            self.allocator.free(line.original);
            self.allocator.free(line.translated);
        }
        self.allocator.free(self.lines);
        self.lines = &.{};
        for (self.rendered) |line| self.allocator.free(line.text);
        self.allocator.free(self.rendered);
        self.rendered = &.{};
    }

    fn freeSource(self: *Translation) void {
        self.allocator.free(self.source);
        self.source = &.{};
        self.source_width = 0;
        self.source_height = 0;
    }

    pub fn visible(self: *const Translation) bool {
        return self.active and self.rendered.len != 0;
    }

    pub fn cancel(self: *Translation) void {
        self.generation +%= 1;
        self.busy = false;
        self.vision_job = false;
        self.fast_attempted = false;
        self.status = .idle;
        self.freeLines();
        self.freeSource();
    }

    pub fn hide(self: *Translation) void {
        self.active = false;
        self.cancel();
    }

    pub fn sameGeometry(self: *const Translation, g: Geometry) bool {
        return self.geometry.equals(g);
    }

    fn changed(self: *Translation) void {
        if (self.on_change) |cb| cb(self.owner);
    }

    fn makeToken(self: *Translation) ?*JobToken {
        const token = self.allocator.create(JobToken) catch return null;
        token.* = .{ .tr = self, .generation = self.generation };
        return token;
    }

    // Start one vision request or one OCR request on a copy of the
    // selection-local pixels. Takes ownership of source pixels so text can be
    // laid out after recognition finishes.
    pub fn begin(self: *Translation, geometry: Geometry, source_pixels: []u32, width: i32, height: i32) bool {
        self.generation +%= 1;
        self.freeLines();
        self.freeSource();
        self.source = source_pixels;
        self.source_width = width;
        self.source_height = height;
        self.geometry = geometry;
        self.status = .ocr;
        self.busy = true;
        self.error_buf[0] = 0;
        self.vision_job = self.cfg.translate_multimodal and !self.cfg.translate_is_deepl();
        if (self.vision_job) {
            self.status = .translating;
            self.notify(self.locale().tr(.translate_translating));
            if (self.startVision()) return true;
            self.busy = false;
            self.status = .failed;
            self.freeSource();
            return false;
        }
        const run = self.platform.ocr_recognize_lines_async orelse {
            self.busy = false;
            self.status = .failed;
            self.freeSource();
            return false;
        };
        const token = self.makeToken() orelse {
            self.busy = false;
            self.status = .failed;
            self.freeSource();
            return false;
        };
        if (run(self.platform.context, source_pixels.ptr, width, height, width, ocrLinesCb, token)) return true;
        self.allocator.destroy(token);
        self.busy = false;
        self.status = .failed;
        self.freeSource();
        return false;
    }

    fn startVision(self: *Translation) bool {
        const run = self.platform.translate_request orelse return false;
        const encode = self.platform.translate_image_base64 orelse return false;
        const release = self.platform.translate_image_free orelse return false;
        var encoded_len: usize = 0;
        const encoded = encode(self.platform.context, self.source.ptr, self.source_width, self.source_height,
            self.source_width, self.cfg.translate_vision_max_side(), &encoded_len) orelse return false;
        defer release(self.platform.context, encoded);
        if (encoded_len == 0) return false;
        const alloc = self.allocator;
        var url: std.ArrayList(u8) = .empty;
        defer url.deinit(alloc);
        const raw_base = std.mem.trim(u8, self.cfg.translate_base(), " \t\r\n");
        const has_suffix = std.mem.endsWith(u8, raw_base, "/chat/completions");
        url.appendSlice(alloc, std.mem.trimEnd(u8, raw_base, "/")) catch return false;
        if (!has_suffix) url.appendSlice(alloc, "/chat/completions") catch return false;

        var target_buf: [128]u8 = undefined;
        const target = self.cfg.translate_target_prompt(&target_buf);
        const system = "You are an OCR and translation engine. Translate every text line in the screenshot into the target language and report its bounding box. Coordinates are normalized 0-1000 on the full image: x0,y0 top-left, x1,y1 bottom-right. Keep line order, numbers, names, placeholders and formatting. Respond immediately with JSON only, no explanation or markdown: {\"lines\":[{\"text\":\"translated text\",\"box\":[x0,y0,x1,y1]}]}.";
        var user: std.ArrayList(u8) = .empty;
        defer user.deinit(alloc);
        user.appendSlice(alloc, "Target language: ") catch return false;
        user.appendSlice(alloc, target) catch return false;
        user.appendSlice(alloc, "\nReturn translated lines with 0-1000 boxes. Reply with JSON only.") catch return false;

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(alloc);
        body.appendSlice(alloc, "{\"model\":") catch return false;
        if (!appendJsonString(&body, alloc, self.cfg.translate_model_name())) return false;
        body.appendSlice(alloc, ",\"temperature\":0") catch return false;
        if (!self.fast_unsupported) body.appendSlice(alloc, ",\"reasoning_effort\":\"none\"") catch return false;
        self.fast_attempted = !self.fast_unsupported;
        body.appendSlice(alloc, ",\"messages\":[{\"role\":\"system\",\"content\":") catch return false;
        if (!appendJsonString(&body, alloc, system)) return false;
        body.appendSlice(alloc, "},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":") catch return false;
        if (!appendJsonString(&body, alloc, user.items)) return false;
        body.appendSlice(alloc, "},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/jpeg;base64,") catch return false;
        body.appendSlice(alloc, encoded[0..encoded_len]) catch return false;
        body.appendSlice(alloc, "\"}}]}]}") catch return false;

        const token = self.makeToken() orelse return false;
        self.busy = true;
        if (!run(self.platform.context, url.items.ptr, url.items.len, body.items.ptr, body.items.len, "", 0, translateCb, token)) {
            self.allocator.destroy(token);
            self.busy = false;
            return false;
        }
        return true;
    }

    fn locale(self: *const Translation) Locale {
        return .{ .language = self.cfg.active_language() };
    }

    fn notify(self: *const Translation, msg: []const u8) void {
        if (self.platform.notify) |show| show(self.platform.context, msg.ptr, msg.len);
    }

    fn fail(self: *Translation, msg: []const u8, detail: []const u8) void {
        self.busy = false;
        self.status = .failed;
        self.freeLines();
        var buf: [320]u8 = undefined;
        var text = msg;
        if (detail.len != 0) {
            const clean = detail[0..@min(detail.len, 140)];
            if (std.fmt.bufPrint(&buf, "{s}: {s}", .{ msg, clean })) |joined| {
                text = joined;
            } else |_| {}
        }
        self.notify(text);
    }

    fn ocrLinesCb(lines: ?[*]const types.OcrLine, count: usize, ok: bool, user_data: ?*anyopaque) callconv(.c) void {
        const token: *JobToken = @ptrCast(@alignCast(user_data orelse return));
        const self = token.tr;
        const valid = token.generation == self.generation;
        self.allocator.destroy(token);
        if (!valid) return;
        const slice: []const types.OcrLine = if (lines) |ptr| ptr[0..count] else &.{};
        self.handleOcr(slice, ok);
        self.changed();
    }

    fn handleOcr(self: *Translation, lines: []const types.OcrLine, ok: bool) void {
        self.busy = false;
        if (!ok) {
            self.fail(self.locale().tr(.translate_failed), "");
            return;
        }
        var list: std.ArrayList(SourceLine) = .empty;
        for (lines) |line| {
            if (line.text_len == 0) continue;
            const text = std.mem.trim(u8, line.text_utf8[0..line.text_len], " \t\r\n");
            if (text.len == 0) continue;
            const r = line.rect.intersect(.{ .right = self.source_width, .bottom = self.source_height });
            if (r.is_empty()) continue;
            const copy = self.allocator.dupe(u8, text) catch continue;
            list.append(self.allocator, .{ .rect = r, .original = copy }) catch {
                self.allocator.free(copy);
                continue;
            };
        }
        if (list.items.len == 0) {
            self.status = .failed;
            self.notify(self.locale().tr(.translate_no_text));
            return;
        }
        self.lines = list.toOwnedSlice(self.allocator) catch {
            self.status = .failed;
            return;
        };
        self.status = .translating;
        self.notify(self.locale().tr(.translate_translating));
        self.batch_start = 0;
        self.batch_end = 0;
        _ = self.startBatch();
    }

    fn startBatch(self: *Translation) bool {
        const run = self.platform.translate_request orelse {
            self.fail(self.locale().tr(.translate_failed), "");
            return false;
        };
        if (self.batch_end <= self.batch_start) {
            var end = self.batch_start;
            var chars: usize = 0;
            while (end < self.lines.len and end - self.batch_start < MAX_BATCH_LINES) : (end += 1) {
                const n = self.lines[end].original.len;
                if (end > self.batch_start and chars + n > MAX_BATCH_CHARS) break;
                chars += n;
            }
            self.batch_end = end;
        }
        const alloc = self.allocator;
        const deepl = self.cfg.translate_is_deepl();
        var url: std.ArrayList(u8) = .empty;
        defer url.deinit(alloc);
        if (deepl) {
            const raw_base = std.mem.trim(u8, self.cfg.translate_deepl_base(), " \t\r\n");
            if (raw_base.len == 0) {
                self.fail(self.locale().tr(.translate_failed), "");
                return false;
            }
            url.appendSlice(alloc, raw_base) catch return false;
        } else {
            const raw_base = std.mem.trim(u8, self.cfg.translate_base(), " \t\r\n");
            const has_suffix = std.mem.endsWith(u8, raw_base, "/chat/completions");
            url.appendSlice(alloc, std.mem.trimEnd(u8, raw_base, "/")) catch return false;
            if (!has_suffix) url.appendSlice(alloc, "/chat/completions") catch return false;
        }

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(alloc);
        if (deepl) {
            var deepl_target_buf: [64]u8 = undefined;
            const target = self.cfg.translate_deepl_target_code(&deepl_target_buf);
            body.appendSlice(alloc, "{\"text\":[") catch return false;
            for (self.lines[self.batch_start..self.batch_end], 0..) |line, i| {
                if (i != 0) body.append(alloc, ',') catch return false;
                if (!appendJsonString(&body, alloc, line.original)) return false;
            }
            body.appendSlice(alloc, "],\"target_lang\":") catch return false;
            if (!appendJsonString(&body, alloc, target)) return false;
            body.appendSlice(alloc, ",\"split_sentences\":\"0\"}") catch return false;
            self.fast_attempted = false;
        } else {
            var target_buf: [128]u8 = undefined;
            const target = self.cfg.translate_target_prompt(&target_buf);
            const system = "You are a translation engine. Translate every input line into the target language. " ++
                "Use the surrounding lines as context. Keep the same number of output lines and the same order. " ++
                "Preserve numbers, names, placeholders and formatting. " ++
                "Respond immediately with JSON only, no explanation or code fences, in the form {\"translations\":[\"...\", ...]} " ++
                "with exactly one string for each input line.";

            var user: std.ArrayList(u8) = .empty;
            defer user.deinit(alloc);
            user.appendSlice(alloc, "Target language: ") catch return false;
            user.appendSlice(alloc, target) catch return false;
            user.appendSlice(alloc, "\nLines:\n[") catch return false;
            for (self.lines[self.batch_start..self.batch_end], 0..) |line, i| {
                if (i != 0) user.appendSlice(alloc, ",") catch return false;
                if (!appendJsonString(&user, alloc, line.original)) return false;
            }
            user.appendSlice(alloc, "]") catch return false;

            body.appendSlice(alloc, "{\"model\":") catch return false;
            if (!appendJsonString(&body, alloc, self.cfg.translate_model_name())) return false;
            body.appendSlice(alloc, ",\"temperature\":0") catch return false;
            if (!self.fast_unsupported) body.appendSlice(alloc, ",\"reasoning_effort\":\"none\"") catch return false;
            self.fast_attempted = !self.fast_unsupported;
            body.appendSlice(alloc, ",\"messages\":[{\"role\":\"system\",\"content\":") catch return false;
            if (!appendJsonString(&body, alloc, system)) return false;
            body.appendSlice(alloc, "},{\"role\":\"user\",\"content\":") catch return false;
            if (!appendJsonString(&body, alloc, user.items)) return false;
            body.appendSlice(alloc, "}]}") catch return false;
        }

        const token = self.makeToken() orelse return false;
        self.busy = true;
        if (!run(self.platform.context, url.items.ptr, url.items.len, body.items.ptr, body.items.len, "", 0, translateCb, token)) {
            self.allocator.destroy(token);
            self.fail(self.locale().tr(.translate_failed), "");
            return false;
        }
        return true;
    }

    fn fastParamRejected(detail: []const u8) bool {
        return std.mem.startsWith(u8, detail, "HTTP 400") or std.mem.startsWith(u8, detail, "HTTP 422");
    }

    fn translateCb(ok: bool, response_utf8: [*]const u8, response_len: usize, error_utf8: [*]const u8, error_len: usize, user_data: ?*anyopaque) callconv(.c) void {
        const token: *JobToken = @ptrCast(@alignCast(user_data orelse return));
        const self = token.tr;
        const valid = token.generation == self.generation;
        self.allocator.destroy(token);
        if (!valid) return;
        const response = if (response_len != 0) response_utf8[0..response_len] else "";
        const err = if (error_len != 0) error_utf8[0..error_len] else "";
        self.handleResponse(ok, response, err);
        self.changed();
    }

    fn appendJsonString(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) bool {
        out.append(alloc, '"') catch return false;
        for (text) |c| {
            switch (c) {
                '"' => out.appendSlice(alloc, "\\\"") catch return false,
                '\\' => out.appendSlice(alloc, "\\\\") catch return false,
                '\n' => out.appendSlice(alloc, "\\n") catch return false,
                '\r' => out.appendSlice(alloc, "\\r") catch return false,
                '\t' => out.appendSlice(alloc, "\\t") catch return false,
                0...8, 11, 12, 14...31 => {
                    var esc: [6]u8 = undefined;
                    const s = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch return false;
                    out.appendSlice(alloc, s) catch return false;
                },
                else => out.append(alloc, c) catch return false,
            }
        }
        out.append(alloc, '"') catch return false;
        return true;
    }

    fn handleResponse(self: *Translation, ok: bool, response: []const u8, err: []const u8) void {
        self.busy = false;
        if (!ok) {
            if (self.fast_attempted and fastParamRejected(err)) {
                self.fast_unsupported = true;
                self.fast_attempted = false;
                const retried = if (self.vision_job) self.startVision() else self.startBatch();
                if (retried) return;
            }
            self.fail(self.locale().tr(.translate_failed), err);
            return;
        }
        if (self.vision_job) {
            self.handleVisionResponse(response);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = parseTranslations(arena.allocator(), response) catch {
            self.fail(self.locale().tr(.translate_failed), "invalid response");
            return;
        };
        const need = self.batch_end - self.batch_start;
        if (parsed.len != need) {
            self.fail(self.locale().tr(.translate_failed), "line count mismatch");
            return;
        }
        for (parsed, 0..) |translated, i| {
            const line = &self.lines[self.batch_start + i];
            self.allocator.free(line.translated);
            line.translated = self.allocator.dupe(u8, translated) catch {
                self.fail(self.locale().tr(.translate_failed), "");
                return;
            };
        }
        if (self.batch_end < self.lines.len) {
            self.batch_start = self.batch_end;
            self.batch_end = 0;
            _ = self.startBatch();
            return;
        }
        self.layoutAll();
        self.status = .done;
        self.busy = false;
    }

    fn handleVisionResponse(self: *Translation, response: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = self.parseVisionLines(arena.allocator(), response) catch |err| {
            if (err == error.NoText) {
                self.status = .failed;
                self.notify(self.locale().tr(.translate_no_text));
            } else {
                self.fail(self.locale().tr(.translate_failed), "invalid response");
            }
            return;
        };
        self.freeLines();
        self.lines = parsed;
        self.layoutAll();
        self.status = .done;
        self.busy = false;
    }

    fn jsonNumber(value: std.json.Value) ?f32 {
        return switch (value) {
            .integer => |n| @floatFromInt(n),
            .float => |f| @floatCast(f),
            else => null,
        };
    }

    fn responseContent(root: std.json.Value, raw: []const u8) []const u8 {
        if (root == .object) {
            if (root.object.get("choices")) |choices| {
                if (choices == .array and choices.array.items.len > 0) {
                    const first = choices.array.items[0];
                    if (first == .object) {
                        if (first.object.get("message")) |msg| {
                            if (msg == .object) {
                                if (msg.object.get("content")) |content| {
                                    if (content == .string) return content.string;
                                }
                            }
                        }
                    }
                }
            }
        }
        return raw;
    }

    fn parseVisionLines(self: *Translation, alloc: std.mem.Allocator, response: []const u8) ![]SourceLine {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, response, .{ .ignore_unknown_fields = true });
        const content = responseContent(root, response);
        const inner = stripFences(content);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, inner, .{ .ignore_unknown_fields = true });
        if (value != .object) return error.InvalidResponse;
        const lines_value = value.object.get("lines") orelse value.object.get("translations") orelse return error.InvalidResponse;
        if (lines_value != .array) return error.InvalidResponse;
        const bounds = Rect{ .right = self.source_width, .bottom = self.source_height };
        const fw: f32 = @floatFromInt(@max(1, self.source_width));
        const fh: f32 = @floatFromInt(@max(1, self.source_height));
        var out: std.ArrayList(SourceLine) = .empty;
        errdefer {
            for (out.items) |line| {
                self.allocator.free(line.original);
                self.allocator.free(line.translated);
            }
            out.deinit(self.allocator);
        }
        for (lines_value.array.items) |item| {
            if (out.items.len >= 256) break;
            if (item != .object) continue;
            const obj = item.object;
            const text_value = obj.get("text") orelse obj.get("translation") orelse obj.get("translated") orelse continue;
            if (text_value != .string) continue;
            const text = std.mem.trim(u8, text_value.string, " \t\r\n");
            if (text.len == 0) continue;
            const box_value = obj.get("box") orelse obj.get("bbox") orelse continue;
            if (box_value != .array or box_value.array.items.len < 4) continue;
            var coords: [4]f32 = undefined;
            var valid = true;
            for (0..4) |k| {
                coords[k] = jsonNumber(box_value.array.items[k]) orelse {
                    valid = false;
                    break;
                };
            }
            if (!valid) continue;
            var max_coord: f32 = 0;
            for (coords) |c| max_coord = @max(max_coord, c);
            if (max_coord <= 1.5) {
                for (&coords) |*c| c.* *= 1000;
            }
            for (&coords) |*c| c.* = std.math.clamp(c.*, 0, 1000);
            const x0 = @min(coords[0], coords[2]) / 1000.0 * fw;
            const x1 = @max(coords[0], coords[2]) / 1000.0 * fw;
            const y0 = @min(coords[1], coords[3]) / 1000.0 * fh;
            const y1 = @max(coords[1], coords[3]) / 1000.0 * fh;
            const rect = (Rect{
                .left = @intFromFloat(@floor(x0)),
                .top = @intFromFloat(@floor(y0)),
                .right = @intFromFloat(@ceil(x1)),
                .bottom = @intFromFloat(@ceil(y1)),
            }).intersect(bounds);
            if (rect.is_empty() or rect.width() < 1 or rect.height() < 1) continue;
            const original = try self.allocator.dupe(u8, "");
            const translated = self.allocator.dupe(u8, text) catch |err| {
                self.allocator.free(original);
                return err;
            };
            out.append(self.allocator, .{ .rect = rect, .original = original, .translated = translated }) catch |err| {
                self.allocator.free(original);
                self.allocator.free(translated);
                return err;
            };
        }
        if (out.items.len == 0) return error.NoText;
        return try out.toOwnedSlice(self.allocator);
    }

    // Accept OpenAI chat completions or a bare translation JSON body.
    fn parseTranslations(alloc: std.mem.Allocator, response: []const u8) ![]const []const u8 {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, response, .{ .ignore_unknown_fields = true });
        var content: []const u8 = response;
        if (root == .object) {
            if (root.object.get("choices")) |choices| {
                if (choices == .array and choices.array.items.len > 0) {
                    const first = choices.array.items[0];
                    if (first == .object) {
                        if (first.object.get("message")) |msg| {
                            if (msg == .object) {
                                if (msg.object.get("content")) |c| {
                                    if (c == .string) content = c.string;
                                }
                            }
                        }
                    }
                }
            } else if (root.object.get("translations")) |val| {
                return parseTranslationList(alloc, val);
            }
        }
        const inner = stripFences(content);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, inner, .{ .ignore_unknown_fields = true });
        if (value == .array) return parseTranslationList(alloc, value);
        if (value == .object) {
            if (value.object.get("translations")) |tr| return parseTranslationList(alloc, tr);
        }
        return error.InvalidResponse;
    }

    fn parseTranslationList(alloc: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
        if (value != .array) return error.InvalidResponse;
        const items = value.array.items;
        const out = try alloc.alloc([]const u8, items.len);
        for (items, 0..) |item, i| {
            if (item == .string) {
                out[i] = item.string;
            } else if (item == .object) {
                const text = item.object.get("text") orelse return error.InvalidResponse;
                if (text != .string) return error.InvalidResponse;
                out[i] = text.string;
            } else return error.InvalidResponse;
        }
        return out;
    }

    fn stripFences(text: []const u8) []const u8 {
        var s = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.startsWith(u8, s, "```")) {
            if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[nl + 1 ..];
            if (std.mem.endsWith(u8, s, "```")) s = s[0 .. s.len - 3];
            s = std.mem.trim(u8, s, " \t\r\n");
        }
        return s;
    }

    fn sampleBackground(self: *const Translation, rect: Rect) u32 {
        var r: u64 = 0;
        var g: u64 = 0;
        var b: u64 = 0;
        var n: u64 = 0;
        const w = self.source_width;
        const h = self.source_height;
        if (w <= 0 or h <= 0 or self.source.len == 0) return 0xffffff;
        const coords = [_][2]i32{
            .{ rect.left - 1, rect.top - 1 }, .{ rect.right, rect.top - 1 },
            .{ rect.left - 1, rect.bottom },     .{ rect.right, rect.bottom },
            .{ rect.left, rect.top - 1 },        .{ rect.right - 1, rect.top - 1 },
            .{ rect.left, rect.bottom },         .{ rect.right - 1, rect.bottom },
            .{ rect.left - 1, rect.top },        .{ rect.left - 1, rect.bottom - 1 },
            .{ rect.right, rect.top },           .{ rect.right, rect.bottom - 1 },
        };
        for (coords) |pt| {
            if (pt[0] < 0 or pt[1] < 0 or pt[0] >= w or pt[1] >= h) continue;
            const p = self.source[@as(usize, @intCast(pt[1])) * @as(usize, @intCast(w)) + @as(usize, @intCast(pt[0]))];
            b += p & 0xff;
            g += (p >> 8) & 0xff;
            r += (p >> 16) & 0xff;
            n += 1;
        }
        if (n == 0) return 0xffffff;
        const rr: u32 = @intCast(r / n);
        const gg: u32 = @intCast(g / n);
        const bb: u32 = @intCast(b / n);
        return (rr << 16) | (gg << 8) | bb;
    }

    fn measure(platform: *const types.Platform, font: *const types.Font, text: []const u8) types.Size {
        if (platform.text_measure) |fn_m| return fn_m(platform.context, font, text.ptr, text.len);
        return .{
            .width = @intFromFloat(@as(f32, @floatFromInt(text.len)) * font.pixel_size * 0.55),
            .height = @intFromFloat(@ceil(font.pixel_size * 1.2)),
        };
    }

    fn isCjk(c: u21) bool {
        return (c >= 0x2e80 and c <= 0x9fff) or (c >= 0xac00 and c <= 0xd7af) or (c >= 0xf900 and c <= 0xfaff) or (c >= 0xff00 and c <= 0xffef);
    }

    fn wrapText(self: *Translation, text: []const u8, font: *const types.Font, max_width: i32) ?[]u8 {
        if (max_width <= 4 or text.len == 0) return null;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.allocator);
        var prev_space = false;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |c| {
            if (c == '\n' or c == '\r' or c == '\t' or c == ' ') {
                if (!prev_space) clean.append(self.allocator, ' ') catch return null;
                prev_space = true;
            } else {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch 0;
                if (n == 0) continue;
                clean.appendSlice(self.allocator, buf[0..n]) catch return null;
                prev_space = false;
            }
        }
        const src = std.mem.trim(u8, clean.items, " ");
        if (src.len == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        var line_start: usize = 0;
        var break_at: ?usize = null;
        var i: usize = 0;
        var guard: usize = 0;
        while (i < src.len and guard < 8192) : (guard += 1) {
            var next_it = std.unicode.Utf8View.initUnchecked(src[i..]).iterator();
            const c = next_it.nextCodepoint() orelse break;
            const next = i + next_it.i;
            const sz = measure(self.platform, font, src[line_start..next]);
            if (sz.width > max_width and i > line_start) {
                const cut = break_at orelse i;
                var seg_end = cut;
                while (seg_end > line_start and src[seg_end - 1] == ' ') seg_end -= 1;
                if (out.items.len != 0) out.append(self.allocator, '\n') catch return null;
                out.appendSlice(self.allocator, src[line_start..seg_end]) catch return null;
                line_start = cut;
                while (line_start < src.len and src[line_start] == ' ') line_start += 1;
                break_at = null;
                i = line_start;
                continue;
            }
            if (c == ' ') {
                break_at = i;
            } else if (isCjk(c)) {
                break_at = next;
            }
            i = next;
        }
        if (line_start < src.len) {
            if (out.items.len != 0) out.append(self.allocator, '\n') catch return null;
            out.appendSlice(self.allocator, src[line_start..]) catch return null;
        }
        return out.toOwnedSlice(self.allocator) catch null;
    }

    fn layoutAll(self: *Translation) void {
        for (self.rendered) |line| self.allocator.free(line.text);
        self.allocator.free(self.rendered);
        self.rendered = &.{};
        var list: std.ArrayList(RenderLine) = .empty;
        defer list.deinit(self.allocator);
        const bounds = Rect{ .right = self.source_width, .bottom = self.source_height };
        for (self.lines) |line| {
            const translated = std.mem.trim(u8, line.translated, " \t\r\n");
            const original = std.mem.trim(u8, line.original, " \t\r\n");
            if (translated.len == 0 or std.mem.eql(u8, original, translated)) continue;
            var cover = line.rect.intersect(bounds);
            if (cover.is_empty()) continue;
            const bg = self.sampleBackground(cover);
            const rr: f32 = @floatFromInt((bg >> 16) & 0xff);
            const gg: f32 = @floatFromInt((bg >> 8) & 0xff);
            const bb: f32 = @floatFromInt(bg & 0xff);
            const lum = (0.299 * rr + 0.587 * gg + 0.114 * bb) / 255.0;
            const ink: u32 = if (lum > 0.55) 0x1a1a1a else 0xffffff;
            const pad: i32 = @max(1, @divTrunc(@min(cover.width(), cover.height()), 14));
            const max_w = @max(4, cover.width() - 2 * pad);
            const start_size: f32 = @max(6.0, @as(f32, @floatFromInt(@max(1, cover.height()))) * 0.74);
            var size = start_size;
            var text: ?[]u8 = null;
            var lines_count: usize = 0;
            var line_h: i32 = 0;
            var attempts: usize = 0;
            while (attempts < 14) : (attempts += 1) {
                const font = types.Font{ .pixel_size = size, .bold = false };
                const wrapped = self.wrapText(translated, &font, max_w) orelse break;
                var count: usize = 1;
                for (wrapped) |ch| {
                    if (ch == '\n') count += 1;
                }
                line_h = @intFromFloat(@ceil(size * 1.16));
                const total_h: i32 = @as(i32, @intCast(count)) * line_h + 2 * pad;
                if (total_h <= cover.height() or size <= 5.5) {
                    text = wrapped;
                    lines_count = count;
                    break;
                }
                self.allocator.free(wrapped);
                size *= 0.9;
            }
            const wrapped = text orelse continue;
            const total_h: i32 = @as(i32, @intCast(lines_count)) * line_h + 2 * pad;
            if (total_h > cover.height()) {
                cover.bottom = @min(bounds.bottom, cover.bottom + (total_h - cover.height()));
                cover.right = @min(bounds.right, @max(cover.right, line.rect.right));
            }
            list.append(self.allocator, .{
                .cover = cover,
                .bg_color = bg,
                .text_color = ink,
                .font_size = size,
                .line_height = line_h,
                .pad = pad,
                .text = wrapped,
            }) catch {
                self.allocator.free(wrapped);
                continue;
            };
        }
        self.rendered = list.toOwnedSlice(self.allocator) catch &.{};
    }

    pub fn render(self: *const Translation, dst: *const draw.Surface, platform: ?*const types.Platform) void {
        if (!self.visible()) return;
        const host = platform orelse return;
        // Layout is selection-local; canvas surfaces use display coordinates.
        const ox = self.geometry.selection.left;
        const oy = self.geometry.selection.top;
        for (self.rendered) |line| {
            const cover = Rect{
                .left = line.cover.left + ox,
                .top = line.cover.top + oy,
                .right = line.cover.right + ox,
                .bottom = line.cover.bottom + oy,
            };
            draw.fill_rect(dst, cover, line.bg_color);
            const font = types.Font{ .pixel_size = line.font_size, .bold = false };
            var y = cover.top + line.pad;
            var it = std.mem.splitScalar(u8, line.text, '\n');
            while (it.next()) |part| {
                if (part.len != 0) {
                    const sz = measure(host, &font, part);
                    const ty = y + @divTrunc(line.line_height - sz.height, 2);
                    text_draw.render_styled_text(dst, host, cover.left + line.pad, ty, &font, sz, part, line.text_color, 255, false, .{});
                }
                y += line.line_height;
            }
        }
    }
};
