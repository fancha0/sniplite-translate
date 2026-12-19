const std = @import("std");
const config = @import("core/config.zig");
const ini = @import("core/ini.zig");
const Prefs = @import("ui/views/preferences.zig").PrefsUi;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const record = @backingInt(config.HotkeySlot.record);
const pick = @backingInt(config.HotkeySlot.color_pick);

test "legacy empty record binding wins conflicts and repairs the INI on save" {
    for ([_][]const u8{ "", "record_hotkey=None\n", "record_hotkey=off\n", "record_hotkey=\n", "record_hotkey=invalid\n" }) |line| {
        var text: [256]u8 = undefined;
        const original = try std.fmt.bufPrint(&text, "[sniplite]\npick_hotkey=Shift+Ctrl+R\n{s}custom=keep\n", .{line});
        var cfg = config.Config{};
        ini.parse(&cfg, original);
        try equal("Ctrl+Shift+R", cfg.hotkey_slice(record));
        try equal("None", cfg.hotkey_slice(pick));
        var buf: [4096]u8 = undefined;
        const saved = try ini.merge(&cfg, &cfg, original, &buf);
        try expect(std.mem.indexOf(u8, saved, "pick_hotkey=None") != null);
        try expect(std.mem.indexOf(u8, saved, "record_hotkey=Ctrl+Shift+R") != null);
        try expect(std.mem.indexOf(u8, saved, "custom=keep") != null);
    }
}

test "required hotkeys cancel clearing, optional shortcuts still clear" {
    var cfg = config.Config{};
    ini.parse(&cfg, "[sniplite]\nrecord_hotkey=F9\npick_hotkey=Ctrl+Shift+R\n");
    var ui = Prefs{};
    var changed = false;
    for ([_]u32{ 27, 8 }) |key| {
        ui.recording_hk_slot = record;
        try expect(ui.on_key(&cfg, key, 0, &changed));
        try expect(!changed and ui.recording_hk_slot == -1);
        try equal("F9", cfg.hotkey_slice(record));
    }
    ui.recording_hk_slot = pick;
    try expect(ui.on_key(&cfg, 27, 0, &changed) and changed);
    try equal("None", cfg.hotkey_slice(pick));
    ui.recording_hk_slot = record;
    try expect(ui.on_key(&cfg, 0x79, 0, &changed) and changed);
    try equal("F10", cfg.hotkey_slice(record));
    cfg.restore_page_defaults(6);
    try equal("Ctrl+Shift+R", cfg.hotkey_slice(record));
}

test "recording toolbar is visible and excluded by default, hiding retains the capture choice" {
    var cfg = config.Config{};
    try expect(cfg.rec_toolbar and !cfg.rec_include_toolbar);
    ini.parse(&cfg, "[sniplite]\nrec_toolbar=0\nrec_include_toolbar=1\n");
    try expect(!cfg.rec_toolbar and cfg.rec_include_toolbar);
    var ui = Prefs{ .active_page = 3 };
    ui.layout(&cfg, &.{}, 900, 1200, 1);
    for (ui.widgets[0..ui.widget_count], 0..) |widget, i| {
        if (widget.id != .rec_include_toolbar) continue;
        try expect(!widget.enabled and ui.widgets[i + 1].kind == .help);
        var changed = false;
        _ = ui.on_mouse(&cfg, .down, widget.rect.left + 1, widget.rect.top + 1, 0, 0, &changed);
        try expect(!changed and cfg.rec_include_toolbar);
        cfg.restore_page_defaults(3);
        try expect(cfg.rec_toolbar and !cfg.rec_include_toolbar);
        return;
    }
    return error.MissingCheckbox;
}

test "only required global fields have a nonempty binding hint to the right" {
    var cfg = config.Config{};
    var ui = Prefs{ .active_page = 6 };
    for ([_]f32{ 1, 1.5, 2 }) |scale| {
        ui.layout(&cfg, &.{}, @intFromFloat(714 * scale), @intFromFloat(575 * scale), scale);
        var global: usize = 0;
        for (ui.widgets[0..ui.widget_count], 0..) |widget, i| {
            if (widget.kind != .hotkey) continue;
            if (global >= config.HOTKEY_COUNT) break;
            const next = ui.widgets[i + 1];
            if (config.HotkeySlot.required(global)) {
                try expect(next.kind == .help and next.hint.len > 0);
                try expect(next.rect.left >= widget.rect.right and next.rect.right < ui.last_width);
                var changed = false;
                _ = ui.on_mouse(&cfg, .move, next.rect.left + 1, next.rect.top + 1, 0, 0, &changed);
                try expect(ui.hovered_help_idx == i + 1);
            } else try expect(next.kind != .help or next.rect.top >= widget.rect.bottom);
            global += 1;
        }
        try expect(global == config.HOTKEY_COUNT);
    }
}

test "the capture editor recording key remains optional" {
    var cfg = config.Config{};
    const index = @backingInt(config.EditorAction.record) - 1;
    var ui = Prefs{ .recording_hk_slot = config.HOTKEY_COUNT + index };
    var changed = false;
    try expect(ui.on_key(&cfg, 8, 0, &changed) and changed);
    try expect(cfg.editor_keys[index].key == 0);
    try equal("Ctrl+Shift+R", cfg.hotkey_slice(record));
}
