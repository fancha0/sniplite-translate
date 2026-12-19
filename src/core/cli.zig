// Borrow native argv until return. Keep path and key indices so native
// file-system conversions never round-trip through a scratch string.
const std = @import("std");
const types = @import("../platform/platform.zig");
const actions = @import("action.zig");

pub const Arg = if (@import("builtin").os.tag == .windows) u16 else u8;
const Verb = enum(u8) { start = 1, status, quit, settings, capture, pin, pick, ocr, copy_ocr, update };
const full = 1;
const region = 2;
const clip = 4;
const pin = 8;
const once = 16;
const wait = 32;
const force_gdi = 128;
const force_dxgi = 256;
const verbs = [_][]const u8{ "start", "status", "quit", "settings", "capture", "pin", "pick", "ocr" };
const pages = [_][]const u8{ "general", "capture", "pin", "record", "picker", "ocr", "hotkeys", "permissions", "update", "about", "ocr-install" };
const keys = [actions.HOTKEY_COUNT][]const u8{
    "--hotkey",          "--copy-hotkey", "--quick-hotkey",  "--pin-hotkey",
    "--toggle-hotkey",   "--pick-hotkey", "--record-hotkey", "--ocr-hotkey",
    "--ocr-copy-hotkey", "--long-hotkey", "--window-hotkey", "--translate-hotkey",
};

pub const Request = extern struct {
    verb: Verb = .start,
    page: u8 = 0,
    flags: u16 = 0,
    path: i32 = 0,
    rect: types.Rect = .{},
    keys: [actions.HOTKEY_COUNT]i32 = @splat(0),
    install: bool = false,
};

fn eq(arg: anytype, name: []const u8) bool {
    for (name, 0..) |c, i| {
        if (arg[i] > 127 or std.ascii.toLower(@intCast(arg[i])) != c) return false;
    }
    return arg[name.len] == 0;
}

fn index(arg: anytype, table: []const []const u8) ?u8 {
    for (table, 0..) |word, i| if (eq(arg, word)) return @intCast(i);
    return null;
}

fn rect(text: anytype) ?types.Rect {
    var v: [4]i32 = undefined;
    var i: usize = 0;
    for (&v, 0..) |*out, k| {
        while (text[i] == ' ' or (text[i] >= 9 and text[i] <= 13)) i += 1;
        const negative = text[i] == '-';
        if (negative or text[i] == '+') i += 1;
        const start = i;
        var n: i32 = 0;
        while (text[i] >= '0' and text[i] <= '9') : (i += 1) {
            n = n * 10 + @as(i32, text[i]) - '0';
            if (n > 1000000) return null;
        }
        if (i == start or text[i] != @as(u8, if (k == 3) 0 else ',')) return null;
        out.* = if (negative) -n else n;
        i += 1;
    }
    if (v[2] < 1 or v[3] < 1 or v[0] + v[2] > 1000000 or v[1] + v[3] > 1000000) return null;
    return .{ .left = v[0], .top = v[1], .right = v[0] + v[2], .bottom = v[1] + v[3] };
}

// Both hosts retain their own IPC representation. Parse the product rules
// once before converting to either wire format.
pub fn parse(comptime windows: bool, args: anytype, req: *Request) bool {
    req.* = .{};
    if (args.len < 2) return false;
    const cmd = args[1];
    var i: usize = 2;
    if (index(cmd, &verbs)) |v| {
        req.verb = @fromBackingInt(v + 1);
    } else if (eq(cmd, "exit")) {
        req.verb = .quit;
    } else if (eq(cmd, "--settings")) {
        req.verb = .settings;
    } else if (eq(cmd, "update")) {
        req.verb = .update;
    } else if (eq(cmd, "--once")) {
        req.verb = .capture;
        req.flags = once;
    } else if (cmd[0] == '-') {
        i = 1;
    } else return false;
    var page = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--json")) continue;
        switch (req.verb) {
            .start => {
                if (windows and eq(a, "--gdi")) {
                    req.flags |= force_gdi;
                } else if (windows and eq(a, "--dxgi")) {
                    req.flags |= force_dxgi;
                } else {
                    const key = index(a, &keys) orelse return false;
                    i += 1;
                    if (i == args.len or args[i][0] == 0) return false;
                    req.keys[key] = @intCast(i);
                }
            },
            .settings => {
                if (page) return false;
                req.page = if (eq(a, "advanced")) 0 else index(a, &pages) orelse return false;
                if (windows and req.page == 7) return false;
                page = true;
            },
            .ocr => if (eq(a, "--copy")) {
                req.verb = .copy_ocr;
            } else return false,
            .update => if (eq(a, "--install")) {
                req.install = true;
            } else return false,
            .capture, .pin => {
                if (req.verb == .pin or eq(a, "--out")) {
                    if (req.verb == .capture) i += 1;
                    if (i == args.len or req.path != 0 or args[i][0] == 0 or
                        (args[i][0] == '-' and args[i][1] == '-')) return false;
                    req.path = @intCast(i);
                } else if (eq(a, "--clip")) {
                    req.flags |= clip;
                } else if (eq(a, "--pin")) {
                    req.flags |= pin;
                } else if (eq(a, "--wait")) {
                    req.flags |= wait;
                } else if (eq(a, "--once")) {
                    req.flags |= once;
                } else if (eq(a, "--full")) {
                    req.flags |= full;
                } else if (eq(a, "--rect")) {
                    i += 1;
                    if (i == args.len or req.flags & region != 0) return false;
                    req.rect = rect(args[i]) orelse return false;
                    req.flags |= region;
                } else return false;
            },
            else => return false,
        }
    }
    if (req.flags & (full | region) == full | region or req.flags & (force_gdi | force_dxgi) == force_gdi | force_dxgi) return false;
    if (req.verb == .capture and req.path == 0 and req.flags & pin == 0) req.flags |= clip;
    return true;
}
