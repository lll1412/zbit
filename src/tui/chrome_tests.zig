//! tui/chrome_tests.zig — tests for welcome screen, pill row, notifications, todo events and the `system` theme.

const std = @import("std");
const vaxis = @import("vaxis");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const rpc = @import("rpc.zig");
const input = @import("input.zig");
const chrome = @import("chrome.zig");
const render = @import("render.zig");
const sidebar = @import("sidebar.zig");
const settings_fields = @FieldType(TuiAppState, "panel").settings_fields;
const ConfigFieldId = @TypeOf(settings_fields[0]);

const TuiAppState = state_mod.TuiAppState;

const Harness = struct {
    alloc: std.mem.Allocator,
    env_map: std.process.Environ.Map,
    vx: vaxis.Vaxis,
    out: std.Io.Writer.Allocating,
    frame_arena: std.heap.ArenaAllocator,
    state: TuiAppState,
    client: serve.Client,

    fn init(alloc: std.mem.Allocator, io: std.Io, cols: u16, rows: u16) !Harness {
        var env_map: std.process.Environ.Map = .init(alloc);
        errdefer env_map.deinit();
        var vx = try vaxis.init(io, alloc, &env_map, .{});
        vx.sgr = .legacy;
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try vx.resize(alloc, &out.writer, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        return .{
            .alloc = alloc,
            .env_map = env_map,
            .vx = vx,
            .out = out,
            .frame_arena = .init(alloc),
            .state = TuiAppState.init(false),
            .client = serve.Client.connectFd(alloc, io, -1),
        };
    }

    fn deinit(self: *Harness) void {
        self.state.deinit(self.alloc);
        self.vx.deinit(self.alloc, &self.out.writer);
        self.frame_arena.deinit();
        self.out.deinit();
        self.env_map.deinit();
    }

    fn render(self: *Harness) !void {
        _ = self.frame_arena.reset(.retain_capacity);
        try render_mod.renderFrameWithArena(self.alloc, self.frame_arena.allocator(), &self.vx, &self.out.writer, &self.state);
    }

    fn screenHas(self: *Harness, needle: []const u8) !bool {
        var r: u16 = 0;
        while (r < self.vx.screen.height) : (r += 1) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.alloc);
            var col: u16 = 0;
            while (col < self.vx.screen.width) {
                const cell = self.vx.screen.readCell(col, r) orelse {
                    col += 1;
                    continue;
                };
                try buf.appendSlice(self.alloc, if (cell.char.grapheme.len > 0) cell.char.grapheme else " ");
                col += @max(@as(u16, 1), cell.char.width);
            }
            if (std.mem.indexOf(u8, buf.items, needle) != null) return true;
        }
        return false;
    }
};

const render_mod = render;

fn event(h: *Harness, json: []const u8) !void {
    try rpc.handleRpcEvent(h.alloc, &h.state, &h.client, json);
}

test "system theme: canvas is terminal default and every foreground clears 4.5:1 on light, dark and mid-gray" {
    const bgs = [_][3]u8{
        .{ 255, 255, 255 },
        .{ 0x0F, 0x0F, 0x10 },
        .{ 0x70, 0x70, 0x70 },
        .{ 0x75, 0x75, 0x75 },
        .{ 0x7A, 0x7A, 0x7A },
        .{ 0x80, 0x80, 0x80 },
        .{ 0xFA, 0xF7, 0xF2 },
        .{ 0x1E, 0x1E, 0x2E },
    };
    for (bgs) |bg| {
        const t = theme.systemTokens(theme.isLightBackground(bg), bg);
        try std.testing.expectEqual(vaxis.Color.default, t.bg_canvas);
        const fgs = [_]vaxis.Color{
            t.fg_primary,
            t.fg_secondary,
            t.fg_muted,
            t.fg_subtle_text,
            t.accent,
            t.accent_alt,
            t.link,
            t.ok,
            t.warn,
            t.err,
            t.code_keyword,
            t.code_string,
            t.code_number,
            t.code_comment,
            t.effort_off,
            t.effort_low,
            t.effort_med,
            t.effort_high,
            t.effort_xhigh,
        };
        for (fgs) |c| {
            try std.testing.expect(theme.contrastRatio(c.rgb, bg) >= theme.min_contrast);
            try std.testing.expect(theme.contrastRatio(c.rgb, t.selection_bg.rgb) >= theme.min_contrast);
            switch (t.bg_surface) {
                .rgb => |surf| try std.testing.expect(theme.contrastRatio(c.rgb, surf) >= theme.min_contrast),
                else => {},
            }
            switch (t.bg_card) {
                .rgb => |card| try std.testing.expect(theme.contrastRatio(c.rgb, card) >= theme.min_contrast),
                else => {},
            }
            switch (t.bg_card_header) {
                .rgb => |hdr| try std.testing.expect(theme.contrastRatio(c.rgb, hdr) >= theme.min_contrast),
                else => {},
            }
        }
    }
    // Before the reply, preserve the terminal foreground and background.
    const unknown = theme.systemTokens(false, null);
    try std.testing.expectEqual(vaxis.Color.default, unknown.fg_primary);
    try std.testing.expect(unknown.selectionStyle().reverse);
    try std.testing.expectEqual(vaxis.Color.default, unknown.bg_canvas);
    try std.testing.expectEqual(vaxis.Color.default, unknown.bg_surface);
    // Explicit dark/light keep painting their Warm Obsidian / Alabaster Ink canvas.
    try std.testing.expectEqual(vaxis.Color.rgbFromUint(0x141312), theme.themeTokens(.dark).bg_canvas);
    try std.testing.expectEqual(vaxis.Color.rgbFromUint(0xF5F2EB), theme.themeTokens(.light).bg_canvas);
}

test "all 7 themes clear 4.5:1 contrast for text, muted, link, and code tokens" {
    const explicit_modes = [_]theme.ThemeMode{ .dark, .light, .tokyonight, .catppuccin, .atom_one_light, .atom_one_dark };
    for (explicit_modes) |m| {
        const t = theme.themeTokens(m);
        const text_bgs = [_][3]u8{ t.bg_canvas.rgb, t.bg_surface.rgb, t.bg_card.rgb };
        const text_fgs = [_][3]u8{ t.fg_primary.rgb, t.fg_secondary.rgb, t.fg_muted.rgb, t.fg_subtle_text.rgb };
        for (text_bgs) |bg| {
            for (text_fgs) |fg| {
                try std.testing.expect(theme.contrastRatio(fg, bg) >= theme.min_contrast);
            }
        }
        try std.testing.expect(theme.contrastRatio(t.link.rgb, t.bg_canvas.rgb) >= theme.min_contrast);
        const card_code_fgs = [_][3]u8{ t.code_keyword.rgb, t.code_string.rgb, t.code_number.rgb, t.code_comment.rgb };
        for (card_code_fgs) |fg| {
            try std.testing.expect(theme.contrastRatio(fg, t.bg_card.rgb) >= theme.min_contrast);
        }
    }
    const mid_bg = [3]u8{ 0x70, 0x70, 0x70 };
    const sys_mid = theme.systemTokens(theme.isLightBackground(mid_bg), mid_bg);
    try std.testing.expect(theme.contrastRatio(sys_mid.fg_primary.rgb, mid_bg) >= theme.min_contrast);
    try std.testing.expect(theme.contrastRatio(sys_mid.link.rgb, mid_bg) >= theme.min_contrast);
    try std.testing.expect(theme.contrastRatio(sys_mid.code_keyword.rgb, sys_mid.bg_card.rgb) >= theme.min_contrast);
    try std.testing.expect(theme.contrastRatio(sys_mid.code_number.rgb, sys_mid.bg_card.rgb) >= theme.min_contrast);
}

test "clampContrast pushes low-contrast gray away from the background" {
    const out = theme.clampContrast(.{ 0x70, 0x70, 0x70 }, .{ 0x80, 0x80, 0x80 });
    try std.testing.expect(theme.contrastRatio(out, .{ 0x80, 0x80, 0x80 }) >= theme.min_contrast);
    const same = theme.clampContrast(.{ 0, 0, 0 }, .{ 255, 255, 255 });
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, same);
}

test "state.tokens follows OSC 11 report for system theme" {
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    try std.testing.expectEqual(theme.ThemeMode.system, st.theme_mode);
    st.chrome.system_bg = .{ 250, 247, 242 };
    st.chrome.system_light = theme.isLightBackground(.{ 250, 247, 242 });
    const t = st.tokens();
    try std.testing.expectEqual(theme.ThemeMode.system, t.mode);
    try std.testing.expect(theme.contrastRatio(t.fg_primary.rgb, .{ 250, 247, 242 }) >= 4.5);
}

test "notifications queue only while unfocused for approval, subagent_approval, question, done and error" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    const approval = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_required\",\"approval_id\":1,\"tool_name\":\"bash\",\"args_summary\":\"ls\"}}";
    try event(&h, approval);
    try std.testing.expect(h.state.chrome.pending_notify == null); // focused
    h.state.chrome.focused = false;
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"approval_resolved\",\"approval_id\":1}}");
    try event(&h, approval);
    try std.testing.expectEqual(@import("chrome_data.zig").NotifyKind.approval, h.state.chrome.pending_notify.?);
    h.state.chrome.pending_notify = null;
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"question_required\",\"question_id\":\"q1\",\"question\":\"?\",\"options\":[\"a\"]}}");
    try std.testing.expectEqual(@import("chrome_data.zig").NotifyKind.question, h.state.chrome.pending_notify.?);
    h.state.chrome.pending_notify = null;
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expectEqual(@import("chrome_data.zig").NotifyKind.turn_done, h.state.chrome.pending_notify.?);
    h.state.chrome.pending_notify = null;
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":false,\"err_msg\":\"boom\"}}");
    try std.testing.expectEqual(@import("chrome_data.zig").NotifyKind.turn_error, h.state.chrome.pending_notify.?);
}

test "todo_updated replaces list and feeds the pill row and status-tab plan" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 30);
    defer h.deinit();
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"todo_updated\",\"items\":[{\"text\":\"write parser\",\"status\":\"done\"},{\"text\":\"wire build\",\"status\":\"in_progress\"},{\"text\":\"ship\",\"status\":\"pending\"},{\"bad\":1}]}}");
    try std.testing.expectEqual(@as(usize, 3), h.state.chrome.todos.items.len);
    try h.render();
    try std.testing.expect(try h.screenHas("≡ 1/3 · wire build"));
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"todo_updated\",\"items\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), h.state.chrome.todos.items.len);
    try h.render();
    try std.testing.expect(!(try h.screenHas("≡")));
}

test "welcome screen shows version, model, mode and tips until the first message" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.chrome.setVersion("9.9.9");
    try h.render();
    try std.testing.expect(try h.screenHas("v9.9.9"));
    try std.testing.expect(try h.screenHas("Workspace"));
    try std.testing.expect(try h.screenHas("Recent & Keys"));
    try std.testing.expect(try h.screenHas("Ctrl+P"));
    try std.testing.expect(!(try h.screenHas("◈ zbit")));
    try h.state.md.appendUserMessage(gpa, "hello there");
    try h.render();
    try std.testing.expect(!(try h.screenHas("v9.9.9")));
    try std.testing.expect(try h.screenHas("◈ zbit"));
}

test "welcome and pill survive narrow 24x8 and 40x10 terminals without crashing" {
    const gpa = std.testing.allocator;
    const sizes = [_][2]u16{ .{ 24, 8 }, .{ 40, 10 }, .{ 60, 24 }, .{ 20, 4 } };
    for (sizes) |sz| {
        var h = try Harness.init(gpa, std.testing.io, sz[0], sz[1]);
        defer h.deinit();
        try h.state.chrome.setTodo(gpa, &.{ "a very long todo item that must truncate", "b" }, &.{ .in_progress, .pending });
        try h.render();
    }
}

test "config/get hydrates tui_notify and version" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.req_config_get = 5;
    try event(&h, "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"tui_notify\":\"bell\",\"version\":\"0.3.1\",\"tui_theme\":\"system\"}}");
    try std.testing.expectEqual(@import("chrome_data.zig").NotifyMode.bell, h.state.chrome.notify_mode);
    try std.testing.expectEqualStrings("0.3.1", h.state.chrome.version());
    try std.testing.expectEqual(theme.ThemeMode.system, h.state.theme_mode);
}

test "help tab documents the new keys" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 40);
    defer h.deinit();
    h.state.panel.open = true;
    h.state.panel.tab = .help;
    h.state.panel.fixed_height = 36;
    try h.render();
    for ([_][]const u8{ "Ctrl+O", "Alt+↑/↓", "Ctrl+G", "Alt+Enter", "Toggle unified / split" }) |needle| {
        try std.testing.expect(try h.screenHas(needle));
    }
}

test "narrow panel keeps all tab numbers and a footer hint" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 40, 16);
    defer h.deinit();
    h.state.panel.open = true;
    h.state.panel.tab = .status;
    try h.render();
    try std.testing.expect(try h.screenHas(" 1 "));
    try std.testing.expect(try h.screenHas(" 5 "));
    try std.testing.expect(try h.screenHas("4 status"));
    try std.testing.expect(try h.screenHas("Esc"));
}

test "status tab shows Plan section first when todos exist" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 30);
    defer h.deinit();
    try h.state.chrome.setTodo(gpa, &.{ "one", "two" }, &.{ .done, .pending });
    h.state.panel.open = true;
    h.state.panel.tab = .status;
    try h.render();
    try std.testing.expect(try h.screenHas("── Plan (1/2) ──"));
    try std.testing.expect(try h.screenHas("✓ one"));
}

test "sidebarWidth respects width breakpoints and sidebar_hidden" {
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 0), sidebar.sidebarWidth(80, 24, &st));
    try std.testing.expectEqual(@as(u16, 0), sidebar.sidebarWidth(119, 40, &st));
    try std.testing.expectEqual(@as(u16, 30), sidebar.sidebarWidth(120, 40, &st));
    try std.testing.expectEqual(@as(u16, 30), sidebar.sidebarWidth(149, 40, &st));
    try std.testing.expectEqual(@as(u16, 34), sidebar.sidebarWidth(150, 40, &st));
    try std.testing.expectEqual(@as(u16, 34), sidebar.sidebarWidth(160, 45, &st));
    st.chrome.sidebar_hidden = true;
    try std.testing.expectEqual(@as(u16, 0), sidebar.sidebarWidth(160, 45, &st));
}

test "wide sidebar renders sections, graphical bars, plan, files, queue and Ctrl+B toggles it" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 40);
    defer h.deinit();
    h.state.chrome.setVersion("0.2.0");
    h.state.prompt_tokens = 63_000;
    h.state.ctx_pct = 24;
    h.state.kv_pct = 98;
    h.state.tok_per_sec = 420;
    try h.state.chrome.setTodo(gpa, &.{ "setup", "build" }, &.{ .done, .in_progress });
    try h.state.queue.enqueue(gpa, "follow-up task", .follow_up);
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"e1\",\"name\":\"edit\",\"args_summary\":\"src/tui/sidebar.zig\",\"is_error\":false,\"content\":\"ok\",\"display\":{\"kind\":\"diff\",\"path\":\"src/tui/sidebar.zig\",\"new_file\":false,\"added\":12,\"removed\":3,\"truncated\":false,\"hunks\":[]}}}");
    try std.testing.expectEqual(@as(usize, 1), h.state.chrome.modified_files.items.len);

    try h.render();
    try std.testing.expect(try h.screenHas("◈ SESSION"));
    try std.testing.expect(try h.screenHas("▎ MODEL & CONTEXT"));
    try std.testing.expect(try h.screenHas("▎ PLAN"));
    try std.testing.expect(try h.screenHas("▎ FILES CHANGED"));
    try std.testing.expect(try h.screenHas("▎ QUEUE & JOBS"));
    try std.testing.expect(try h.screenHas("+12"));
    try std.testing.expect(try h.screenHas("−3"));
    // When sidebar is visible, the redundant pill row is hidden
    try std.testing.expect(!(try h.screenHas("≡ 1/2 · build")));

    // Toggle sidebar off via Ctrl+B -> notice + pill row appears
    try input.handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.chrome.sidebar_hidden);
    try std.testing.expectEqualStrings("sidebar: hidden", h.state.notice());
    try h.render();
    try std.testing.expect(!(try h.screenHas("◈ SESSION")));
    try std.testing.expect(try h.screenHas("≡ 1/2 · build"));

    // Toggle sidebar back on via Ctrl+B
    try input.handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b', .mods = .{ .ctrl = true } });
    try std.testing.expect(!h.state.chrome.sidebar_hidden);
    try std.testing.expectEqualStrings("sidebar: shown", h.state.notice());
}

test "welcome screen renders cleanly across 60x24, 80x24, 120x40 and 160x45" {
    const gpa = std.testing.allocator;
    const sizes = [_][2]u16{ .{ 60, 24 }, .{ 80, 24 }, .{ 120, 40 }, .{ 160, 45 } };
    for (sizes) |sz| {
        var h = try Harness.init(gpa, std.testing.io, sz[0], sz[1]);
        defer h.deinit();
        h.state.chrome.setVersion("0.2.0");
        try h.render();
        try std.testing.expect(try h.screenHas("v0.2.0"));
        try std.testing.expect(try h.screenHas("Workspace"));
        try std.testing.expect(try h.screenHas("╭"));
        try std.testing.expect(try h.screenHas("╰"));
        if (sz[0] >= 120) {
            try std.testing.expect(try h.screenHas("◈ SESSION"));
        } else {
            try std.testing.expect(!(try h.screenHas("◈ SESSION")));
        }
    }
}

test "bg_shadow provides tonal depth contrast across dark, light, and system OSC 11 themes" {
    const dark = theme.themeTokens(.dark);
    const light = theme.themeTokens(.light);
    try std.testing.expect(!std.meta.eql(dark.bg_shadow, dark.bg_canvas));
    try std.testing.expect(!std.meta.eql(light.bg_shadow, light.bg_canvas));
    const sys_dark = theme.systemTokens(false, .{ 0x18, 0x18, 0x20 });
    const sys_light = theme.systemTokens(true, .{ 0xF5, 0xF5, 0xF0 });
    try std.testing.expect(sys_dark.bg_shadow == .rgb);
    try std.testing.expect(sys_light.bg_shadow == .rgb);
    try std.testing.expect(!std.meta.eql(sys_dark.bg_shadow, sys_dark.bg_card));
    try std.testing.expect(!std.meta.eql(sys_light.bg_shadow, sys_light.bg_card));
}

test "welcome recent sessions preserve distinct formatted timestamps without stack corruption" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 26);
    defer h.deinit();
    try h.state.sessions.append(gpa, .{
        .id = try gpa.dupe(u8, "s1"),
        .path = try gpa.dupe(u8, "/tmp/s1.wal"),
        .title = try gpa.dupe(u8, "First"),
        .turns = 2,
        .updated_sec = 1_700_000_000,
        .is_current = false,
    });
    try h.state.sessions.append(gpa, .{
        .id = try gpa.dupe(u8, "s2"),
        .path = try gpa.dupe(u8, "/tmp/s2.wal"),
        .title = try gpa.dupe(u8, "Second"),
        .turns = 3,
        .updated_sec = 1_700_086_400,
        .is_current = false,
    });
    const tz_ptr: ?*const std.Tz = if (h.state.local_tz) |*tz| tz else null;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const ts1 = state_mod.formatEpochLocal(&b1, 1_700_000_000, tz_ptr, h.state.local_tz_fixed_offset);
    const ts2 = state_mod.formatEpochLocal(&b2, 1_700_086_400, tz_ptr, h.state.local_tz_fixed_offset);

    try h.render();
    try std.testing.expect(try h.screenHas("First"));
    try std.testing.expect(try h.screenHas("Second"));
    try std.testing.expect(try h.screenHas(ts1));
    try std.testing.expect(try h.screenHas(ts2));
}

test "formatCompactTokens and formatCompactDuration produce concise human strings" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", chrome.formatCompactTokens(&b, 0));
    try std.testing.expectEqualStrings("420", chrome.formatCompactTokens(&b, 420));
    try std.testing.expectEqualStrings("18.4k", chrome.formatCompactTokens(&b, 18_400));
    try std.testing.expectEqualStrings("1.2M", chrome.formatCompactTokens(&b, 1_240_000));

    try std.testing.expectEqualStrings("<1s", chrome.formatCompactDuration(&b, 500));
    try std.testing.expectEqualStrings("12s", chrome.formatCompactDuration(&b, 12_300));
    try std.testing.expectEqualStrings("3m 12s", chrome.formatCompactDuration(&b, 192_000));
    try std.testing.expectEqualStrings("1h 05m", chrome.formatCompactDuration(&b, 3_900_000));
}

test "formatExitSummary renders 5-line ZBIT logo, transparent SGR, summary files, narrow fallback, empty, and toggle" {
    const gpa = std.testing.allocator;

    // 1. Wide active session with modified files (5-line logo + zero bg SGR + zero :2: SGR)
    {
        var s: chrome.ExitSummary = .{
            .cols = 100,
            .tokens = theme.themeTokens(.dark),
            .session_saved = true,
            .turns = 4,
            .duration_ms = 192_000,
            .total_prompt_tokens = 18_400,
            .total_cached_tokens = 15_100,
            .total_completion_tokens = 2_100,
            .kv_hit_pct = 82,
            .ctx_pct = 14,
            .modified_files_count = 3,
            .modified_added = 48,
            .modified_removed = 12,
        };
        s.setVersion("0.3.0");
        s.setWorkspace("zbit");
        s.setSessionId("s_1796984611_4821");
        s.setTitle("optimize exit card\nsecond line");
        s.setProvider("openai");
        s.setModel("gpt-6.2-astra");

        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try chrome.formatExitSummary(&w.writer, &s);
        const out = w.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1;38;2;") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[48;") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, ";48;") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, ":2:") == null);

        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(gpa);
        var pi: usize = 0;
        while (pi < out.len) {
            if (out[pi] == '\x1b' and pi + 1 < out.len and out[pi + 1] == '[') {
                pi += 2;
                while (pi < out.len and out[pi] != 'm') : (pi += 1) {}
                if (pi < out.len) pi += 1;
                continue;
            }
            try plain.append(gpa, out[pi]);
            pi += 1;
        }
        const p = plain.items;
        try std.testing.expect(std.mem.indexOf(u8, p, "███████  ██████▄  ██  ██████") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "███████  ██████▀  ██    ██  ") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "v0.3.0 · zbit") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "s_1796984611_4821") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "optimize exit card second line") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "openai/gpt-6.2-astra · 4 turns · 3m 12s") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "18.4k in (82% KV cache) · 2.1k out · ctx 14%") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "3 modified (+48 -12)") != null);
        try std.testing.expect(std.mem.indexOf(u8, p, "Resume: zbit --resume s_1796984611_4821") != null);
    }

    // 2. Zero modified files -> Files row omitted, 5th logo line still rendered
    {
        var s: chrome.ExitSummary = .{
            .cols = 90,
            .no_color = true,
            .session_saved = true,
            .turns = 1,
            .duration_ms = 2_000,
            .modified_files_count = 0,
        };
        s.setVersion("0.3.0");
        s.setSessionId("s_99");
        s.setModel("qwen");
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try chrome.formatExitSummary(&w.writer, &s);
        const out = w.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "███████  ██████▀  ██    ██  ") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "Files") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "1 turn") != null);
    }

    // 3. Narrow terminal (< 72 cols) -> compact stacked layout without 5-line ASCII logo
    {
        var s: chrome.ExitSummary = .{
            .cols = 58,
            .no_color = true,
            .session_saved = true,
            .turns = 2,
            .duration_ms = 5_000,
        };
        s.setVersion("0.3.0");
        s.setSessionId("s_narrow_1");
        s.setModel("gpt");
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try chrome.formatExitSummary(&w.writer, &s);
        const out = w.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "███████  ██████▄") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "zbit v0.3.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "zbit --resume s_narrow_1") != null);
    }

    // 4. Empty unsaved session -> concise line, no dead --resume
    {
        var s: chrome.ExitSummary = .{ .no_color = true, .session_saved = false, .turns = 0 };
        s.setVersion("0.3.0");
        s.setSessionId("s_unused");
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try chrome.formatExitSummary(&w.writer, &s);
        const out = w.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "exited (no messages sent)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "Resume:") == null);
    }

    // 5. Disabled via tui.exit_summary = false -> empty output
    {
        var s: chrome.ExitSummary = .{ .enabled = false, .turns = 2, .session_saved = true };
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try chrome.formatExitSummary(&w.writer, &s);
        try std.testing.expectEqual(@as(usize, 0), w.written().len);
    }
}

test "focus layout: exit usage fits alongside the logo at 80 columns" {
    const summary: chrome.ExitSummary = .{
        .focus_layout = true,
        .no_color = true,
        .cols = 80,
        .turns = 2,
        .total_prompt_tokens = 6400,
        .total_completion_tokens = 320,
        .kv_hit_pct = 80,
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try chrome.formatExitSummary(&out.writer, &summary);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "↓6.4k ↑320 命中80% 窗0%") != null);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| try std.testing.expect(theme.utf8DisplayWidth(line) <= 80);
}

test "focus layout: active selector takes precedence over send, keeps saved theme and errors" {
    for ([_]bool{ false, true }) |monochrome| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
        defer h.deinit();
        h.state.no_color = monochrome;
        if (monochrome) h.state.theme_mode = .no_color;
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        try h.state.composer.appendSlice(h.alloc, "/theme ");
        h.state.cursor = h.state.composer.items.len;
        h.state.setFeedback(.transient, "timeline: everything");
        try h.render();
        try std.testing.expect(try h.screenHas("Enter 应用"));
        try std.testing.expect(try h.screenHas("当前"));
        try std.testing.expect(!try h.screenHas("timeline: everything"));
        try std.testing.expect(!try h.screenHas("Enter 发送"));
        h.state.setNotice("config save failed");
        try h.render();
        try std.testing.expect(try h.screenHas("配置保存失败"));
    }
}

test "home shows the effort value alone and the footer meter keeps its column" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.active_supports_reasoning = true;
    h.state.setActiveModelBuf("sample");
    h.state.setEffortIdxByStr("high");
    for ([_]usize{ 0, 1 }) |idx| {
        h.state.panel.fieldPtr(.language).selected_opt = idx;
        state_mod.syncLocalStateFromPanelField(&h.state, .language);
        try h.render();
        try std.testing.expect(!try h.screenHas("Reasoning"));
        try std.testing.expect(!try h.screenHas("思考"));
        try std.testing.expect(try h.screenHas(if (idx == 0) "sample · 高" else "sample · High"));
    }
    try h.state.md.appendUserMessage(gpa, "test");
    var anchor: ?ScreenPoint = null;
    for ([_]u32{ 1, 20, 50, 75, 95 }, [_][]const u8{ "○", "◔", "◑", "◕", "●" }) |pct, icon| {
        const m = h.state.md.currentMetrics().?;
        m.prompt = pct;
        m.window = 100;
        try h.render();
        const point = try locate(&h, icon);
        if (anchor) |a| try std.testing.expectEqual(a, point);
        anchor = point;
    }
}

test "workbench keeps model, effort, rules and meters anchored during feedback" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 36, 42, 52, 80, 89, 90, 100, 120 }) |cols| {
        for ([_]usize{ 0, 1 }) |language| {
            var h = try Harness.init(gpa, std.testing.io, cols, 24);
            defer h.deinit();
            h.state.focus_layout = true;
            h.state.chrome.sidebar_hidden = true;
            h.state.panel.fieldPtr(.language).selected_opt = language;
            state_mod.syncLocalStateFromPanelField(&h.state, .language);
            h.state.active_supports_reasoning = true;
            h.state.setActiveModelBuf("test-model");
            h.state.setEffortIdxByStr("high");
            const group = h.state.language().text("Ask  · test-model · High", "询问 · test-model · 高");
            try h.render();
            try std.testing.expect(try h.screenHas(group));
            const home = h.state.composer_rect;
            try std.testing.expectEqualStrings("›", h.vx.screen.readCell(home.x0, home.y0).?.char.grapheme);
            try std.testing.expectEqual(home.x0 + 2, h.vx.screen.cursor.col);
            for ([_]u16{ home.y0 - 1, home.y1 }) |y| {
                for (home.x0..home.x1) |x| try std.testing.expectEqualStrings("─", h.vx.screen.readCell(@intCast(x), y).?.char.grapheme);
            }
            try h.state.md.appendUserMessage(gpa, "question");
            try h.render();
            try std.testing.expect(try h.screenHas(group));
            try std.testing.expect(!try h.screenHas("Ctrl+O"));
            try std.testing.expect(!try h.screenHas("Ctrl+P"));
            const editor = h.state.composer_rect;
            const model = try locate(&h, "test-model");
            const unit = if (cols < 52) "t/s" else "tok/s";
            const rate = try locate(&h, unit);
            try std.testing.expectEqual(@as(u16, 23), rate.row);
            try std.testing.expectEqual(@as(u16, if (cols < 90) 22 else 23), model.row);
            for ([_][]const u8{ "draft", "/", "@", "" }, 0..) |text, step| {
                h.state.clearComposerDraft(gpa);
                try state_mod.insertSanitizedText(gpa, &h.state, text);
                h.state.panel.fieldPtr(.permission_mode).selected_opt = step % 3;
                h.state.setEffortIdxByStr(if (step % 2 == 0) "off" else "xhigh");
                h.state.ctrl_c_armed = step == 3;
                try h.render();
                try std.testing.expectEqual(model, try locate(&h, "test-model"));
                try std.testing.expectEqual(rate, try locate(&h, unit));
                try std.testing.expectEqual(editor, h.state.composer_rect);
            }
            try std.testing.expect(try h.screenHas(h.state.language().text("Ctrl+C again to quit", "再按 Ctrl+C 退出")));
            h.state.ctrl_c_armed = false;
            h.state.setActiveModelBuf("model-长名称-experimental-large-context-very-long-35B");
            try h.render();
            const head = try locate(&h, "model-");
            const tail = try locate(&h, h.state.language().text("35B · Max", "35B · 极高"));
            try std.testing.expectEqual(head.row, tail.row);
            h.state.setNotice("config save failed");
            try h.render();
            try std.testing.expectEqual(head, try locate(&h, "model-"));
            try std.testing.expectEqual(tail, try locate(&h, "35B ·"));
            try std.testing.expectEqual(rate, try locate(&h, unit));
        }
    }
}

test "home centers the actual composer and restores it across commands, settings and resize" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    h.state.setActiveModelBuf("test-model");
    h.state.setWorkspaceAbs("/home/work/a-very-long-workspace-name/完整的中文目录/worktree/zbit");
    for ([_][2]u16{ .{ 80, 24 }, .{ 120, 32 }, .{ 152, 36 } }) |size| {
        try h.vx.resize(alloc, &h.out.writer, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        const x = (size[0] - 76) / 2;
        const y = size[1] / 2 + 1;
        try std.testing.expectEqual(ScreenPoint{ .col = x + 2, .row = y }, try locate(&h, "问点什么"));
        try std.testing.expectEqual(y, h.vx.screen.cursor.row);
        try std.testing.expectEqual(x + 2, h.vx.screen.cursor.col);
        try std.testing.expectEqual(y + 2, (try locate(&h, "test-model")).row);
        const path = try locate(&h, "worktree/zbit");
        try std.testing.expectEqual(size[1] - 1, path.row);
        try std.testing.expect(!try h.screenHas("tok/s"));
        const editor = h.state.composer_rect;
        const cmd = try locate(&h, "/ 命令");
        try clickAt(&h, cmd.col, cmd.row);
        try h.render();
        try std.testing.expect(h.state.popup_rect.active);
        try std.testing.expectEqual(editor, h.state.composer_rect);
        try std.testing.expectEqual(y, h.vx.screen.cursor.row);
        try std.testing.expectEqual(x + 3, h.vx.screen.cursor.col);
        try std.testing.expectEqual(path, try locate(&h, "worktree/zbit"));
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        for ([_][]const u8{ "/theme ", "/缓存", "@missing", "中文 @文件" }) |query| {
            h.state.clearComposerDraft(alloc);
            try state_mod.insertSanitizedText(alloc, &h.state, query);
            try h.render();
            try std.testing.expectEqual(editor, h.state.composer_rect);
            try std.testing.expectEqual(y, h.vx.screen.cursor.row);
            try std.testing.expectEqual(x, h.state.popup_rect.x0);
            try std.testing.expectEqual(x + 76, h.state.popup_rect.x1);
            try std.testing.expectEqual(y - 1, h.state.popup_rect.y1);
            try std.testing.expectEqual(path, try locate(&h, "worktree/zbit"));
            try std.testing.expectEqual(y + 2, (try locate(&h, "test-model")).row);
        }
        h.state.clearComposerDraft(alloc);
        try state_mod.insertSanitizedText(alloc, &h.state, "中文abc");
        try press(&h, .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } });
        try state_mod.insertSanitizedText(alloc, &h.state, "next");
        try h.render();
        try std.testing.expectEqual(ScreenPoint{ .col = x + 2, .row = y }, try locate(&h, "中文abc"));
        try std.testing.expectEqual(path.col, (try locate(&h, "worktree/zbit")).col);
        try std.testing.expectEqualStrings("·", h.vx.screen.readCell(x, y + 1).?.char.grapheme);
        try std.testing.expectEqual(ScreenPoint{ .col = x + 2, .row = y + 1 }, try locate(&h, "next"));
        try clickAt(&h, x + 6, y);
        try std.testing.expectEqual("中文".len, h.state.cursor);
        const settings = try locate(&h, "Ctrl+P");
        try clickAt(&h, settings.col, settings.row);
        try h.render();
        try std.testing.expect(h.state.panel.open and !h.state.composer_rect.active);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expectEqual(x + 6, h.vx.screen.cursor.col);
        try std.testing.expectEqualStrings("中文abc\nnext", h.state.composer.items);
        h.state.clearComposerDraft(alloc);
    }
    for ([_][2]u16{ .{ 20, 10 }, .{ 36, 12 }, .{ 51, 17 } }) |size| {
        try h.vx.resize(alloc, &h.out.writer, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        try std.testing.expect(try h.screenHas("Ctrl+P"));
        try std.testing.expect(h.state.composer_rect.active);
    }
    try h.state.md.appendUserMessage(alloc, "first prompt");
    try h.render();
    try std.testing.expectEqual(2, h.state.composer_rect.x0);
    try std.testing.expectEqual(h.vx.screen.width - 2, h.state.composer_rect.x1);
}

test "home keeps the project and branch tails visible together on narrow screens" {
    const branch = "feature/long-prefix/issue-中文-layout";
    for ([_][2]u16{ .{ 26, 12 }, .{ 40, 20 }, .{ 80, 24 } }) |size| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, size[0], size[1]);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.setWorkspaceAbs("/home/projects/很长很长的工作目录/应用");
        @memcpy(h.state.workspace_branch_buf[0..branch.len], branch);
        h.state.workspace_branch_len = branch.len;
        try h.render();
        const path = try locate(&h, "应用");
        const git = try locate(&h, "git ");
        const suffix = try locate(&h, "layout");
        try std.testing.expectEqual(path.row, suffix.row);
        try std.testing.expectEqual(path.row, git.row);
        try std.testing.expect(git.col >= path.col + 6);
        try std.testing.expect(h.state.settings_rect.y0 < path.row);
    }
}

test "home reads a branch from a worktree and omits detached HEAD" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "meta");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: meta\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "meta/HEAD", .data = "ref: refs/heads/feat/ui\n" });
    var h = try Harness.init(std.testing.allocator, io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.setWorkspaceAbs("/workspace/relay");
    h.state.loadWorkspaceBranch(io, tmp.dir);
    try h.render();
    const path = try locate(&h, "/workspace/relay");
    const branch = try locate(&h, "git feat/ui");
    try std.testing.expectEqual(path.row, branch.row);
    try std.testing.expect(path.col + "/workspace/relay".len + 2 <= branch.col);
    try std.testing.expect(branch.row > h.state.settings_rect.y0);
    try tmp.dir.writeFile(io, .{ .sub_path = "meta/HEAD", .data = "123abc\n" });
    h.state.loadWorkspaceBranch(io, tmp.dir);
    try h.render();
    try std.testing.expect(!try h.screenHas("feat/ui"));
}

test "focus layout: keep permissions, allow sidebar, preserve exit notice" {
    for ([_]u16{ 36, 80, 120, 152 }) |cols| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, cols, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        try h.render();
        try std.testing.expect(try h.screenHas("询问 ·"));
        try std.testing.expect(!try h.screenHas("当前会话"));
        h.state.chrome.sidebar_hidden = false;
        h.state.setNotice("Press Ctrl+C again to quit");
        try h.render();
        try std.testing.expectEqual(cols >= 120, try h.screenHas("当前会话"));
        try std.testing.expect(try h.screenHas("再按 Ctrl+C 退出"));
    }
}

test "focus layout: timeline files remain independent" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("ZBIT_CONFIG_DIR", root);
    var normal = TuiAppState.init(false);
    defer normal.deinit(gpa);
    normal.io_opt = std.testing.io;
    normal.initPersistentPrefs(gpa, std.testing.io, &env);
    normal.timeline_prefs.detail = theme.TimelineDetail.fromPreset(.everything);
    normal.timeline_prefs.width = .wide;
    normal.timeline_prefs_dirty = true;
    try std.testing.expect(normal.flushTimelinePrefsToDisk(gpa));
    var focus = TuiAppState.init(false);
    defer focus.deinit(gpa);
    focus.io_opt = std.testing.io;
    focus.focus_layout = true;
    focus.initPersistentPrefs(gpa, std.testing.io, &env);
    try std.testing.expectEqual(theme.TimelinePreset.compact, focus.timeline_prefs.detail.matchedPreset().?);
    try std.testing.expectEqual(theme.TimelineWidth.comfortable, focus.timeline_prefs.width);
    focus.timeline_prefs_dirty = true;
    try std.testing.expect(focus.flushTimelinePrefsToDisk(gpa));
    var reload = TuiAppState.init(false);
    defer reload.deinit(gpa);
    reload.initPersistentPrefs(gpa, std.testing.io, &env);
    try std.testing.expectEqual(theme.TimelinePreset.everything, reload.timeline_prefs.detail.matchedPreset().?);
    try std.testing.expectEqual(theme.TimelineWidth.wide, reload.timeline_prefs.width);
}

fn press(h: *Harness, key: vaxis.Key) !void {
    try input.handleKeyPress(h.alloc, &h.vx, &h.out.writer, &h.client, &h.state, key);
}

test "focus timeline: undo preset and width changes, preserve temporary fold, save and retry" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root);
    const good = try std.fs.path.join(gpa, &.{ root, "focus.json" });
    defer gpa.free(good);
    var h = try Harness.init(gpa, std.testing.io, 100, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.io_opt = std.testing.io;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    h.state.setGlobalDetailFold(.expanded);
    h.state.setTimelinePrefsPath(good);
    h.state.panel.openTab(.timeline);
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(theme.TimelinePreset.detailed, h.state.timeline_prefs.detail.matchedPreset().?);
    try std.testing.expectEqual(state_mod.GlobalDetailFold.inherit, h.state.global_detail_fold);
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(theme.TimelineWidth.wide, h.state.timeline_prefs.width);
    try h.render();
    try std.testing.expect(try h.screenHas("u 撤销"));
    try std.testing.expect(try h.screenHas("未保存"));
    try press(&h, .{ .codepoint = 'u' });
    try std.testing.expectEqualDeep(TuiAppState.focus_defaults, h.state.timeline_prefs);
    try std.testing.expectEqual(state_mod.GlobalDetailFold.expanded, h.state.global_detail_fold);
    try std.testing.expect(!h.state.timeline_prefs_dirty);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("Saved", h.state.timelineSource());
    h.state.panel.openTab(.timeline);
    try press(&h, .{ .codepoint = 'r' });
    try std.testing.expectEqualDeep(TuiAppState.focus_defaults, h.state.timeline_prefs);
    try press(&h, .{ .codepoint = 'u' });
    try std.testing.expectEqual(theme.TimelineWidth.wide, h.state.timeline_prefs.width);
    try press(&h, .{ .codepoint = vaxis.Key.escape });

    // A directory in place of the file makes the atomic replace fail.
    h.state.setTimelinePrefsPath(root);
    try h.state.composer.appendSlice(gpa, "/timeline quiet");
    h.state.cursor = h.state.composer.items.len;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("failed to save timeline prefs", h.state.notice());
    try std.testing.expectEqualStrings("Save failed", h.state.timelineSource());
    try std.testing.expect(h.state.timeline_prefs_dirty);
    try std.testing.expectEqual(theme.TimelinePreset.quiet, h.state.timeline_prefs.detail.matchedPreset().?);
    h.state.setFeedback(.routine, "ready");
    try h.render();
    try std.testing.expect(try h.screenHas("时间线设置未保存"));
    h.state.setTimelinePrefsPath(good);
    h.state.panel.openTab(.timeline);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("Saved", h.state.timelineSource());
    try std.testing.expect(!h.state.timeline_prefs_dirty);
}

test "focus queue: show actual selected item, never label a removal as edit" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    h.state.chrome.sidebar_hidden = true;
    try press(&h, .{ .codepoint = 'b', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.chrome.sidebar_hidden);
    try std.testing.expect(std.mem.startsWith(u8, h.state.notice(), "Sidebar needs"));
    try h.state.queue.enqueue(gpa, "first", .follow_up);
    try h.state.queue.enqueue(gpa, "second\nnext line", .follow_up);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    h.state.queue.viewport.selected = 1;
    try h.render();
    try std.testing.expect(try h.screenHas("队列 · "));
    try std.testing.expect(try h.screenHas("2/2"));
    try std.testing.expect(try h.screenHas("second…"));
    try std.testing.expect(try h.screenHas("Enter 编辑"));
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try h.render();
    try std.testing.expect(try h.screenHas("Enter 移除"));
    try std.testing.expect(!try h.screenHas("Enter 编辑"));
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqual(@as(usize, 1), h.state.queue.items.items.len);
    try std.testing.expectEqualStrings("first", h.state.queue.items.items[0].text);
}

test "command UX: completion never arms a hidden step behind the menu" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = false;
    h.state.panel.fieldPtr(.language).selected_opt = 1;
    try h.state.md.appendUserMessage(h.alloc, "inspect");
    try h.state.md.appendToolStartWithId(h.alloc, "a", "read");
    try h.state.md.appendToolEndWithId(h.alloc, "a", "read", false, "one");
    try h.render();
    try press(&h, .{ .codepoint = '/', .text = "/" });
    try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
    try h.render();
    try std.testing.expect(h.vx.screen.cursor_vis);
    try std.testing.expect(!try h.screenHas("▌"));
    try std.testing.expect(!try h.screenHas("Enter Expand"));
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try h.render();
    try std.testing.expect(h.vx.screen.cursor_vis);
    try std.testing.expect(h.state.focus_key == null);
    try std.testing.expectEqualStrings("/compact ", h.state.composer.items);
    try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
    try h.render();
    try std.testing.expect(!h.vx.screen.cursor_vis);
    try std.testing.expect(try h.screenHas("▌"));
    try std.testing.expect(try h.screenHas("Enter Expand"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try h.render();
    try std.testing.expect(h.vx.screen.cursor_vis);
    try std.testing.expectEqualStrings("/compact ", h.state.composer.items);
}

test "command UX: hide successful exit codes and keep failures visible" {
    const gpa = std.testing.allocator;
    for (0..2) |locale| {
        var h = try Harness.init(gpa, std.testing.io, 100, 30);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.panel.fieldPtr(.language).selected_opt = locale;
        h.state.setGlobalDetailFold(.expanded);
        try h.state.md.appendUserMessage(gpa, "run tests");
        try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c1\",\"name\":\"bash\",\"args_summary\":\"zig version\",\"is_error\":false,\"duration_ms\":1234,\"exit_code\":0,\"content\":\"0.17.1\"}}");
        try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"tool_end\",\"call_id\":\"c2\",\"name\":\"bash\",\"args_summary\":\"zig build test\",\"is_error\":true,\"exit_code\":2,\"content\":\"test failed\"}}");
        try h.render();
        const lang = h.state.language();
        try std.testing.expect(try h.screenHas("zig version"));
        try std.testing.expect(try h.screenHas("1.2s"));
        try std.testing.expect(!try h.screenHas(lang.text("exit 0", "退出 0")));
        try std.testing.expect(try h.screenHas(lang.text("exit 2", "退出 2")));
    }
}

test "command UX: only the selected output owns Enter, and the draft survives mouse and keyboard" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "bash", "read" }) |tool| {
        var h = try Harness.init(gpa, std.testing.io, 100, 40);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.setGlobalDetailFold(.expanded);
        try h.state.md.appendUserMessage(gpa, "show output");
        try h.state.md.appendToolStartWithId(gpa, "c1", tool);
        try h.state.md.appendToolEndWithId(gpa, "c1", tool, false, "first\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\nlast");
        try h.state.md.feedText(gpa, "Done.\n");
        try h.render();
        try std.testing.expect(try h.screenHas("Alt+↑↓ 选择"));
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expect(h.state.focus_key == null);
        try h.state.composer.appendSlice(gpa, "draft");
        h.state.cursor = h.state.composer.items.len;
        try h.render();
        const shell = std.mem.eql(u8, tool, "bash");
        const hidden = if (shell) "first" else "last";
        const label = if (shell) "展开上方 3 行" else "展开下方 3 行";
        try std.testing.expect(!try h.screenHas(hidden));
        try std.testing.expect(!try h.screenHas("Enter 展开"));
        try std.testing.expect(h.vx.screen.cursor_vis);
        const more = try locate(&h, label);
        try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try h.render();
        try std.testing.expect(!h.vx.screen.cursor_vis);
        try std.testing.expect(try h.screenHas("Enter 展开"));
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expect(try h.screenHas(hidden));
        try std.testing.expect(try h.screenHas("Enter 收起"));
        try std.testing.expectEqual(more, try locate(&h, "收起输出"));
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expectEqual(more, try locate(&h, label));
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expect(h.vx.screen.cursor_vis);
        try clickAt(&h, more.col, more.row);
        try h.render();
        try std.testing.expect(try h.screenHas(hidden));
        const less = try locate(&h, "收起输出");
        try clickAt(&h, less.col, less.row);
        try h.render();
        try std.testing.expect(!try h.screenHas(hidden));
        try std.testing.expectEqualStrings("draft", h.state.composer.items);
        try std.testing.expectEqual(@as(usize, 5), h.state.cursor);
    }
}

test "command UX: distinguish truncated content from expandable output" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 90, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.setGlobalDetailFold(.expanded);
    try h.state.md.appendUserMessage(gpa, "show partial results");
    try h.state.md.appendToolStartWithId(gpa, "c1", "bash");
    try h.state.md.appendToolEndWithId(gpa, "c1", "bash", false, "01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12");
    for (h.state.md.lines.items) |*ln| {
        if (ln.kind == .tool_ok) ln.output_total = 25;
    }
    try h.render();
    const more = try locate(&h, "展开上方 2 行");
    try clickAt(&h, more.col, more.row);
    try h.render();
    const lost = try locate(&h, "13 行未保留");
    try std.testing.expect(state_mod.mouseTarget(&h.state, @intCast(lost.row), @intCast(lost.col)) == .none);
    try std.testing.expect(!try h.screenHas("展开全部"));
    try std.testing.expect(try h.screenHas("收起输出"));
}

test "focus inspection: return to live only if previously following" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 26);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.md.appendUserMessage(gpa, "检查进度");
    try h.state.md.appendToolStartWithTarget(gpa, "c1", "read", "notes.txt");
    try h.state.md.appendToolEndWithTarget(gpa, "c1", "read", "notes.txt", false, "hello");
    try h.state.md.feedText(gpa, "Done.\n");
    try h.render();
    for ([_]bool{ true, false }) |follow| {
        h.state.auto_scroll = follow;
        try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try std.testing.expect(h.state.focus_key != null);
        try h.render();
        try std.testing.expect(try h.screenHas("Enter 展开"));
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqual(follow, h.state.auto_scroll);
        try std.testing.expect(h.state.focus_key == null);
    }
}

test "focus Ctrl+O: show all after manual collapse and return to hand-picked groups" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 110, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.md.appendUserMessage(gpa, "Review");
    try h.state.md.appendToolStartWithTarget(gpa, "c1", "read", "notes.txt");
    try h.state.md.appendToolEndWithTarget(gpa, "c1", "read", "notes.txt", false, "checked contents");
    try h.state.md.appendToolStartWithTarget(gpa, "c2", "read", "plan.txt");
    try h.state.md.appendToolEndWithTarget(gpa, "c2", "read", "plan.txt", false, "plan details");
    try h.state.md.feedText(gpa, "Done.\n");
    try h.render();
    const cycle: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } };
    try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
    const group = h.state.focus_key.?;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try press(&h, .{ .codepoint = ' ' });
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try h.render();
    try std.testing.expectEqual(true, h.state.foldOverride(group).?);
    try press(&h, cycle);
    try h.render();
    try std.testing.expect(try h.screenHas("checked contents"));
    try h.state.toggleFoldOverride(gpa, group, false);
    try std.testing.expectEqual(true, h.state.foldOverride(group).?);
    try press(&h, cycle);
    try std.testing.expect(h.state.foldOverride(group) == null);
    try press(&h, cycle);
    try std.testing.expectEqual(true, h.state.foldOverride(group).?);
    try h.state.toggleFoldOverride(gpa, group, true);
    try press(&h, cycle);
    try press(&h, cycle);
    try h.render();
    try std.testing.expect(!try h.screenHas("notes.txt"));
    try press(&h, cycle);
    try h.render();
    try std.testing.expect(try h.screenHas("notes.txt"));
    try std.testing.expect(!try h.screenHas("checked contents"));
}

test "focus layout: composer and completions span the terminal, settings stay centered even with a sidebar" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 152, 36);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.theme_mode = .dark;
    try h.state.md.appendUserMessage(gpa, "first turn");
    try h.state.at_candidates.append(gpa, .{
        .kind = .file,
        .name = try gpa.dupe(u8, "notes.txt"),
        .description = try gpa.dupe(u8, ""),
    });
    for ([_]bool{ true, false }) |hidden| {
        h.state.chrome.sidebar_hidden = hidden;
        const dock_w = h.vx.screen.width;
        for ([_]theme.TimelineWidth{ .focused, .comfortable, .wide }) |width| {
            h.state.timeline_prefs.width = width;
            for ([_][]const u8{ "/", "/theme ", "@notes" }) |draft| {
                h.state.composer.clearRetainingCapacity();
                try h.state.composer.appendSlice(gpa, draft);
                h.state.cursor = draft.len;
                try h.render();
                const cursor = h.vx.screen.cursor;
                try std.testing.expect(h.state.composer_rect.active);
                try std.testing.expect(!try h.screenHas("输入命令、用途或快捷键"));
                try std.testing.expectEqualStrings("›", h.vx.screen.readCell(2, cursor.row).?.char.grapheme);
                try std.testing.expectEqualStrings(" ", h.vx.screen.readCell(3, cursor.row).?.char.grapheme);
                try std.testing.expectEqual(4 + draft.len, cursor.col);
                for ([_]u16{ 0, dock_w - 1 }) |x| {
                    try std.testing.expectEqual(h.state.tokens().bg_canvas, h.vx.screen.readCell(x, cursor.row).?.style.bg);
                }
                try std.testing.expect(h.state.popup_rect.active);
                try std.testing.expectEqual(0, h.state.popup_rect.x0);
                try std.testing.expectEqual(dock_w, h.state.popup_rect.x1);
                const t = h.state.tokens();
                try std.testing.expectEqual(t.bg_overlay, h.vx.screen.readCell(0, h.state.popup_rect.y0).?.style.bg);
                try std.testing.expectEqual(t.bg_canvas, h.vx.screen.readCell(0, 0).?.style.bg);
            }
            h.state.panel.openTab(.config);
            try h.render();
            try std.testing.expect(h.state.modal_rect.active);
            try std.testing.expectEqual((dock_w - theme.Layout.settings_width) / 2, h.state.modal_rect.x0);
            try std.testing.expectEqual(dock_w - h.state.modal_rect.x0, h.state.modal_rect.x1);
            try std.testing.expectEqual((h.vx.screen.height - theme.Layout.settings_height) / 2, h.state.modal_rect.y0);
            h.state.panel.open = false;
        }
    }
}

const ScreenPoint = struct { row: u16, col: u16 };

// Locate on the cell grid so a change in UTF-8 byte count can't mask a shift.
fn locate(h: *Harness, text: []const u8) !ScreenPoint {
    const screen = &h.vx.screen;
    var row: u16 = 0;
    while (row < screen.height) : (row += 1) {
        var start: u16 = 0;
        while (start < screen.width) : (start += 1) {
            var col = start;
            var rest = text;
            while (col < screen.width) {
                const cell = screen.readCell(col, row) orelse break;
                const glyph = cell.char.grapheme;
                if (glyph.len == 0 or !std.mem.startsWith(u8, rest, glyph)) break;
                rest = rest[glyph.len..];
                if (rest.len == 0) return .{ .row = row, .col = start };
                col += @max(@as(u16, 1), cell.char.width);
            }
        }
    }
    std.debug.print("Text not found in terminal: {s}\n", .{text});
    return error.MissingLabel;
}

test "focus panels: config changes, viewport and all five timeline stops stay anchored" {
    for ([_]u16{ 80, 120, 152 }) |width| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, width, 32);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.panel.openTab(.config);
        h.state.panel.selectConfig(.shimmer);
        try h.render();
        const source = try locate(&h, "开启");
        const setting = try locate(&h, "动态高亮");
        const footer = try locate(&h, "Esc 关闭");
        h.state.panel.fieldPtr(.shimmer).selected_opt = 1;
        h.state.panel.setStatusSlot("Ok");
        try h.render();
        try std.testing.expectEqual(source.col, (try locate(&h, "关闭")).col);
        try std.testing.expectEqual(setting, try locate(&h, "动态高亮"));
        try std.testing.expectEqual(footer, try locate(&h, "Esc 关闭"));
        try std.testing.expectEqual(setting.row, (try locate(&h, "关闭")).row);
        h.state.panel.selectConfig(.notify);
        try h.render();
        const mouse = try locate(&h, "鼠标操作");
        try press(&h, .{ .codepoint = vaxis.Key.up });
        try h.render();
        try std.testing.expectEqual(mouse, try locate(&h, "鼠标操作"));
        h.state.panel.openTab(.timeline);
        try h.render();
        const labels = [_][]const u8{ "仅消息", "简洁", "精简", "详细", "全部" };
        var stops: [5]ScreenPoint = undefined;
        for (labels, 0..) |p, i| stops[i] = try locate(&h, p);
        for (0..5) |_| {
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try h.render();
            for (labels, 0..) |p, i| try std.testing.expectEqual(stops[i], try locate(&h, p));
            try std.testing.expectEqual(footer, try locate(&h, "Esc 关闭"));
        }
    }
}

test "focus live rows: queue mode, spinner, job duration and telemetry cannot move adjacent fields" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.setActiveModelBuf("test-model");
    try h.state.md.appendUserMessage(gpa, "first turn");
    try h.render();
    const badge = try locate(&h, "询问 ·");
    const model = try locate(&h, "test-model");
    h.state.is_running = true;
    h.state.setEffortIdxByStr("off");
    try h.state.queue.enqueue(gpa, "后续任务", .follow_up);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try h.render();
    const msg = try locate(&h, "后续任务");
    const enter = try locate(&h, "Enter ");
    for (0..3) |_| {
        try press(&h, .{ .codepoint = vaxis.Key.tab });
        try h.render();
        try std.testing.expectEqual(msg, try locate(&h, "后续任务"));
        try std.testing.expectEqual(enter, try locate(&h, "Enter "));
        try std.testing.expectEqual(badge, try locate(&h, "询问 ·"));
        try std.testing.expectEqual(model, try locate(&h, "test-model"));
    }
    h.state.queue.focused = false;
    h.state.panel.openTab(.jobs);
    try h.state.jobs.append(gpa, .{ .id = 99, .pgid = 999, .running = true, .exit_code = 0, .elapsed_ms = 9900, .label = try gpa.dupe(u8, "job"), .command = try gpa.dupe(u8, "example-task") });
    try h.render();
    const cmd = try locate(&h, "example-task");
    try std.testing.expectEqual(cmd.col, (try locate(&h, "命令")).col);
    h.state.jobs.items[0].elapsed_ms = 60000;
    h.state.jobs.items[0].pgid = 12345678;
    h.state.jobs.items[0].running = false;
    try h.render();
    try std.testing.expect(try h.screenHas("已完成"));
    try std.testing.expect(!try h.screenHas("退出 0"));
    h.state.jobs.items[0].exit_code = 127;
    try h.render();
    try std.testing.expectEqual(cmd, try locate(&h, "example-task"));
    h.state.panel.openTab(.context);
    try h.render();
    const speed = try locate(&h, "tok/s");
    const effort = try locate(&h, "思考强度 ");
    h.state.completion_tokens = 10123;
    h.state.tok_per_sec = 250;
    h.state.setActiveModelBuf("很长的测试模型名-abcdefghijklmnopqrstuvwxyz");
    try h.render();
    try std.testing.expectEqual(speed, try locate(&h, "tok/s"));
    try std.testing.expectEqual(effort, try locate(&h, "思考强度 "));
}

// Filtering may reveal more of the transcript, never move the editor or the bottom edge.
fn expectCompletionAnchor(h: *Harness, original: anytype) !void {
    const rect = h.state.popup_rect;
    try std.testing.expect(rect.active and rect.y0 >= original.y0);
    try std.testing.expectEqual(original.x0, rect.x0);
    try std.testing.expectEqual(original.x1, rect.x1);
    try std.testing.expectEqual(original.y1, rect.y1);
    try std.testing.expectEqual(@max(1, h.state.completion_visible_rows) + 2, rect.y1 - rect.y0);
}

test "command search keeps anchors, completes by mouse and returns from settings" {
    for ([_]u16{ 36, 80, 120, 152 }) |cols| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, cols, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.panel.fixed_height = theme.Layout.focus_panel_height;
        try state_mod.insertSanitizedText(h.alloc, &h.state, "/");
        try h.render();
        const rect = h.state.popup_rect;
        try std.testing.expect(rect.active and h.state.composer_rect.active);
        const config = try locate(&h, "/config");
        try clickAt(&h, config.col, config.row);
        try std.testing.expectEqualStrings("/config ", h.state.composer.items);
        try std.testing.expectEqual("/config ".len, h.state.cursor);
        try h.render();
        try std.testing.expect(!h.state.popup_rect.active);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(h.state.panel.open and h.state.panel.tab == .config);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqualStrings("", h.state.composer.items);
        try state_mod.insertSanitizedText(h.alloc, &h.state, "/config无结果");
        try h.render();
        try expectCompletionAnchor(&h, rect);
        try std.testing.expect(try h.screenHas("没有匹配项"));
        const point = try locate(&h, "无结果");
        try clickAt(&h, point.col + 2, point.row);
        try std.testing.expectEqual("/config无".len, h.state.cursor);
        try press(&h, .{ .codepoint = vaxis.Key.home });
        try press(&h, .{ .codepoint = vaxis.Key.left });
        try std.testing.expectEqual(0, h.state.cursor);
        try press(&h, .{ .codepoint = vaxis.Key.down });
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(!h.state.panel.open);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqual(0, h.state.composer.items.len);
    }
}

test "slash and reference completion share a dock, selection and the original editor" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    try state_mod.insertSanitizedText(alloc, &h.state, "/");
    try h.render();
    const menu = h.state.popup_rect;
    const editor = h.state.composer_rect;
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try state_mod.insertSanitizedText(alloc, &h.state, "看看 @");
    try h.render();
    try expectCompletionAnchor(&h, menu);
    try std.testing.expectEqual(editor, h.state.composer_rect);
    try std.testing.expect(try h.screenHas("没有匹配项"));
    h.state.workspace_files_state = .loading;
    try h.render();
    try std.testing.expect(try h.screenHas("正在读取文件"));
    try expectCompletionAnchor(&h, menu);
    h.state.workspace_files_state = .failed;
    try h.render();
    try std.testing.expect(try h.screenHas("无法读取文件"));
    h.state.workspace_files_state = .loaded;
    for ([_][]const u8{ "README.md", "src/retry.zig" }) |name| {
        try h.state.at_candidates.append(alloc, .{
            .kind = .file,
            .name = try alloc.dupe(u8, name),
            .description = try alloc.dupe(u8, ""),
        });
    }
    try h.render();
    try expectCompletionAnchor(&h, menu);
    const file = try locate(&h, "@src/retry.zig");
    try clickAt(&h, file.col, file.row);
    try std.testing.expectEqualStrings("看看 @src/retry.zig ", h.state.composer.items);
    try std.testing.expectEqual(1, h.state.accepted_at_spans.items.len);
    try state_mod.insertSanitizedText(alloc, &h.state, "@missing");
    try h.render();
    try expectCompletionAnchor(&h, menu);
    try std.testing.expect(try h.screenHas("没有匹配项"));
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("看看 @src/retry.zig @missing", h.state.composer.items);
}

test "settings arrows cycle all simple values in place, including permissions and extensions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "settings.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.client = serve.Client.connectFd(h.alloc, std.testing.io, requests.handle);
    const path = try std.fs.path.join(h.alloc, &.{ ".zig-cache", "tmp", &tmp.sub_path, "timeline.json" });
    defer h.alloc.free(path);
    h.state.io_opt = std.testing.io;
    h.state.setTimelinePrefsPath(path);
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    h.state.focus_layout = true;
    h.state.provider_setup = .configured;
    h.state.active_supports_reasoning = true;
    const p = &h.state.panel;
    try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    const saved = p.config_fields;
    for (settings_fields) |id| {
        p.selectConfig(id);
        const quick = switch (id) {
            .provider, .model => false,
            else => true,
        };
        try std.testing.expectEqual(quick, h.state.canStepSetting(id));
        const prev = p.field(id).selected_opt;
        const preset = h.state.timeline_prefs.detail.matchedPreset();
        for ([_]u21{ vaxis.Key.left, vaxis.Key.right }, 0..) |key, i| {
            try press(&h, .{ .codepoint = key });
            try std.testing.expect(p.config_vp.selected == id.idx());
            try std.testing.expect(h.state.cfg_picker == null and !h.state.editingProviderSetup());
            if (quick and i == 0) {
                if (id == .view)
                    try std.testing.expect(preset != h.state.timeline_prefs.detail.matchedPreset())
                else
                    try std.testing.expect(prev != p.field(id).selected_opt);
            } else {
                try std.testing.expectEqualDeep(saved, p.config_fields);
                try std.testing.expectEqual(preset, h.state.timeline_prefs.detail.matchedPreset());
            }
        }
    }
    for ([_]ConfigFieldId{ .permission_mode, .sandbox_enforcement, .mcp_enabled }) |id| {
        p.selectConfig(id);
        p.fieldPtr(id).locked = true;
        try std.testing.expect(!h.state.canStepSetting(id));
        try press(&h, .{ .codepoint = vaxis.Key.right });
        try std.testing.expectEqual(saved[id.idx()].selected_opt, p.field(id).selected_opt);
        p.fieldPtr(id).locked = false;
    }
    p.selectConfig(.view);
    h.state.timeline_prefs.detail = theme.TimelineDetail.fromPreset(.text_only);
    try press(&h, .{ .codepoint = vaxis.Key.left });
    try std.testing.expectEqual(theme.TimelinePreset.everything, h.state.timeline_prefs.detail.matchedPreset().?);
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(theme.TimelinePreset.text_only, h.state.timeline_prefs.detail.matchedPreset().?);
    h.state.timeline_prefs.detail.shell.placement = .separate;
    const custom = h.state.timeline_prefs;
    try std.testing.expect(!h.state.canStepSetting(.view));
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualDeep(custom, h.state.timeline_prefs);

    p.selectConfig(.effort);
    h.state.active_supports_reasoning = false;
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqualDeep(saved, p.config_fields);
    h.state.active_supports_reasoning = true;
    h.state.provider_setup = .deferred;
    try press(&h, .{ .codepoint = vaxis.Key.left });
    try std.testing.expectEqualDeep(saved, p.config_fields);
    h.state.provider_setup = .configured;
    p.selectConfig(.language);
    p.fieldPtr(.language).locked = true;
    try press(&h, .{ .codepoint = vaxis.Key.right });
    p.fieldPtr(.language).locked = false;
    try std.testing.expectEqualDeep(saved, p.config_fields);

    p.selectConfig(.code_line_numbers);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    const idx = h.state.cfg_picker.?.vp.selected;
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expectEqual(idx, h.state.cfg_picker.?.vp.selected);
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try std.testing.expect(idx != h.state.cfg_picker.?.vp.selected);
    try std.testing.expectEqualDeep(saved, p.config_fields);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualDeep(saved, p.config_fields);
    try std.testing.expect(p.config_vp.selected == ConfigFieldId.code_line_numbers.idx());
}

test "slash results keep one ASCII order across locales, actions, custom commands and search" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 120, 32);
    defer h.deinit();
    const payload = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"commands":[{"name":"z-last"},{"name":"abc-theme"},{"name":"Zed"},{"name":"abc_2"},{"name":"abc-1"}]}
    , .{});
    defer payload.deinit();
    try rpc.applyExtListPayload(alloc, &h.state, payload.value.object);
    try h.state.md.appendUserMessage(alloc, "first");
    try h.state.stash.text.appendSlice(alloc, "draft");
    for ([_]bool{ false, true }) |focus| {
        h.state.focus_layout = focus;
        for (0..2) |language| {
            h.state.panel.fieldPtr(.language).selected_opt = language;
            try state_mod.insertSanitizedText(alloc, &h.state, "/");
            const menu = state_mod.CommandMenu.collect(&h.state);
            const first = [_][]const u8{ "Zed", "abc-1", "abc-theme", "abc_2", "compact", "config", "context", "copy" };
            for (first, 0..) |name, i| try std.testing.expectEqualStrings(name, menu.items[i].name);
            try std.testing.expectEqualStrings("z-last", menu.items[menu.len - 1].name);
            var stash = false;
            for (menu.items[1..menu.len], 1..) |item, i| {
                try std.testing.expect(std.mem.order(u8, menu.items[i - 1].name, item.name) == .lt);
                if (item.action == .stash) stash = true;
            }
            try std.testing.expectEqual(focus, stash);
            try state_mod.insertSanitizedText(alloc, &h.state, "theme");
            try h.render();
            const filtered = state_mod.CommandMenu.collect(&h.state);
            try std.testing.expectEqualStrings("abc-theme", filtered.items[0].name);
            try std.testing.expectEqualStrings("theme", filtered.items[h.state.slash_popup_vp.selected].name);
            try press(&h, .{ .codepoint = vaxis.Key.up });
            try h.render();
            try press(&h, .{ .codepoint = vaxis.Key.tab });
            try std.testing.expectEqualStrings("/abc-theme ", h.state.composer.items);
            try std.testing.expectEqual("/abc-theme ".len, h.state.cursor);
            h.state.clearComposerDraft(alloc);
        }
    }
}

test "Tab preserves the selected palette action alongside custom commands of the same name" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 100, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    const payload = try std.json.parseFromSlice(std.json.Value, a,
        \\{"commands":[{"name":"diff","template":"custom diff"},{"name":"queue","template":"custom queue"},{"name":"stash","template":"custom stash"}]}
    , .{});
    defer payload.deinit();
    try rpc.applyExtListPayload(a, &h.state, payload.value.object);
    for ([_][]const u8{ "/diff", "/queue", "/stash" }) |name| {
        try state_mod.insertSanitizedText(a, &h.state, name);
        try h.render();
        const menu = state_mod.CommandMenu.collect(&h.state);
        try std.testing.expect(menu.len >= 2);
        try std.testing.expect(menu.items[h.state.slash_popup_vp.selected].action != .custom);
        try press(&h, .{ .codepoint = vaxis.Key.tab });
        const stash: vaxis.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } };
        try press(&h, stash);
        try state_mod.insertSanitizedText(a, &h.state, "x");
        try press(&h, .{ .codepoint = 'c', .mods = .{ .ctrl = true } });
        try press(&h, stash);
        try h.render();
        try std.testing.expect(state_mod.isSlashPopupOpen(&h.state));
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(!h.state.is_running and h.state.req_turn_send == null);
        try std.testing.expectEqual(0, h.state.composer.items.len);
        try state_mod.insertSanitizedText(a, &h.state, name);
        try h.render();
        try press(&h, .{ .codepoint = vaxis.Key.tab });
        try state_mod.insertPastedText(a, &h.state, "x");
        try press(&h, .{ .codepoint = vaxis.Key.backspace });
        try std.testing.expect(!state_mod.isSlashPopupOpen(&h.state));
        try std.testing.expect(h.state.completed_action == null);
        h.state.clearComposerDraft(a);
        try state_mod.insertSanitizedText(a, &h.state, name);
        try h.render();
        try press(&h, .{ .codepoint = vaxis.Key.tab });
        try press(&h, .{ .codepoint = 'u', .mods = .{ .ctrl = true } });
        try std.testing.expect(h.state.completed_action == null);
        try state_mod.insertSanitizedText(a, &h.state, name);
        try state_mod.insertSanitizedText(a, &h.state, " ");
        try std.testing.expect(!state_mod.isSlashPopupOpen(&h.state));
        h.state.clearComposerDraft(a);
        try state_mod.insertSanitizedText(a, &h.state, name);
        try h.render();
        try press(&h, .{ .codepoint = vaxis.Key.down });
        try press(&h, .{ .codepoint = vaxis.Key.tab });
        try std.testing.expect(!state_mod.isSlashPopupOpen(&h.state));
        h.state.clearComposerDraft(a);
    }
}

test "Tab fills the selected command and Enter activates it, including palette shortcuts" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 100, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    try state_mod.insertSanitizedText(h.alloc, &h.state, "/");
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/context ", h.state.composer.items);
    try std.testing.expect(!h.state.panel.open);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.panel.open and h.state.panel.tab == .context);
    try press(&h, .{ .codepoint = vaxis.Key.escape });

    try state_mod.insertSanitizedText(h.alloc, &h.state, "/wid");
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqualStrings("/width ", h.state.composer.items);
    try std.testing.expect(!h.state.panel.open and state_mod.isSlashPopupOpen(&h.state));
    h.state.is_running = true;
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.composer.items.len == 0 and !h.state.turn_interrupt_requested);
    h.state.is_running = false;
    try state_mod.insertSanitizedText(h.alloc, &h.state, "/wid");
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.panel.timeline_nested);
    try std.testing.expectEqual(2, h.state.panel.timeline_vp.selected);
}

test "an empty transcript while resume is pending uses the session layout" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    for ([_]bool{ true, false }) |focus| {
        h.state.focus_layout = focus;
        h.state.req_session_resume = 37;
        try h.render();
        try std.testing.expect(!h.state.isWelcomeVisible());
        try std.testing.expect(try h.screenHas(if (focus) "正在恢复会话" else "Resuming session"));
        try std.testing.expect(!try h.screenHas("████"));
        h.state.req_session_resume = null;
        try std.testing.expect(h.state.isWelcomeVisible());
    }
}

test "command search matches shortcuts and bilingual intent and cancels direct previews" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    for ([_][]const u8{ "/缓存", "/cache", "/context", "/ctrl+p", "/the" }) |query| {
        try state_mod.insertSanitizedText(h.alloc, &h.state, query);
        try std.testing.expect(state_mod.isSlashPopupOpen(&h.state));
        const menu = state_mod.CommandMenu.collect(&h.state);
        try std.testing.expect(menu.len > 0);
        menu.syncViewport(&h.state, 9);
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, query, "/ctrl+p")) "config" else if (std.mem.eql(u8, query, "/the")) "theme" else "context", menu.items[h.state.slash_popup_vp.selected].name);
        h.state.clearComposerDraft(h.alloc);
    }
    h.state.panel.fieldPtr(.theme).selected_opt = 1;
    state_mod.syncLocalStateFromPanelField(&h.state, .theme);
    for ([_][]const u8{ "/theme", "/timeline" }, 0..) |query, i| {
        const before = h.state.timeline_prefs;
        try state_mod.insertSanitizedText(h.alloc, &h.state, query);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        if (i == 0) {
            try std.testing.expect(try h.screenHas("深色") and try h.screenHas("当前"));
            try std.testing.expect(!try h.screenHas("dark"));
        } else try std.testing.expect(h.state.panel.timeline_nested);
        try press(&h, .{ .codepoint = vaxis.Key.down });
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expect(!h.state.panel.open and std.meta.eql(before, h.state.timeline_prefs));
        try std.testing.expectEqualStrings("dark", h.state.panel.field(.theme).value());
        try std.testing.expectEqualStrings("", h.state.composer.items);
    }
}

test "focus popup: filtering keeps the menu and its preview anchored" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    for ([_][]const u8{ "/", "/theme " }) |prefix| {
        h.state.composer.clearRetainingCapacity();
        try h.state.composer.appendSlice(h.alloc, prefix);
        h.state.cursor = prefix.len;
        try h.render();
        const menu = h.state.popup_rect;
        try std.testing.expect(menu.active);
        try h.state.composer.appendSlice(h.alloc, if (prefix.len == 1) "theme" else "dar");
        h.state.cursor = h.state.composer.items.len;
        try h.render();
        if (prefix.len == 1) try expectCompletionAnchor(&h, menu) else try std.testing.expectEqual(menu, h.state.popup_rect);
    }
}

test "focus config: narrow editing keeps the caret visible, secrets masked and toggles readable" {
    for ([_]u16{ 36, 80, 152 }) |cols| {
        const gpa = std.testing.allocator;
        var h = try Harness.init(gpa, std.testing.io, cols, 26);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.panel.openTab(.config);
        h.state.panel.selectConfig(.provider_base_url);
        for (0..25) |_| try h.state.connection.address.appendSlice(gpa, "路径/abc");
        h.state.connectionStep(.address);
        try h.render();
        try std.testing.expect(try h.screenHas("abc"));
        try std.testing.expect(h.vx.screen.cursor_vis);
        try std.testing.expectEqual(.beam_blink, h.vx.screen.cursor_shape);
        try std.testing.expectEqualStrings("c", h.vx.screen.readCell(h.vx.screen.cursor.col - 1, h.vx.screen.cursor.row).?.char.grapheme);
        h.state.panel.selectConfig(.provider_api_key);
        std.mem.swap(std.ArrayList(u8), &h.state.connection.address, &h.state.connection.key);
        h.state.connectionStep(.key);
        try h.render();
        try std.testing.expect(try h.screenHas("***"));
        try std.testing.expect(h.vx.screen.cursor_vis);
        try std.testing.expect(!try h.screenHas("abc"));
        h.state.connection.deinit(gpa);
        h.state.connectionStep(.configured);
        h.state.panel.openTab(.timeline);
        try h.render();
        const value = try locate(&h, "适中");
        try std.testing.expectEqualStrings("关", h.vx.screen.readCell(value.col, value.row + 1).?.char.grapheme);
    }
}

test "focus turn footer: live first delta clock, per-call rates, cache coverage and history" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    try h.state.md.appendUserMessage(gpa, "First question");
    h.state.beginMetrics();
    h.state.turn_start_ms = 100;
    h.state.md.clock_override_ms = 5000;
    state_mod.updateLiveStreamTps(&h.state, 60);
    try std.testing.expectEqual(0, h.state.tok_per_sec);
    h.state.md.clock_override_ms = 5100;
    state_mod.updateLiveStreamTps(&h.state, 40);
    try h.render();
    try std.testing.expect(try h.screenHas("~100 tok/s"));
    const speed = try locate(&h, "tok/s");
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_stats","prompt_tokens":100,"cached_tokens":50,"completion_tokens":100,"tok_per_sec":100}}
    );
    try h.render();
    try std.testing.expectEqual(speed, try locate(&h, "tok/s"));
    try std.testing.expect(try h.screenHas("命中 50%"));
    h.state.md.clock_override_ms = 80000;
    state_mod.updateLiveStreamTps(&h.state, 10);
    h.state.md.clock_override_ms = 80100;
    state_mod.updateLiveStreamTps(&h.state, 80);
    try h.render();
    try std.testing.expect(try h.screenHas("~200 tok/s"));
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_stats","prompt_tokens":300,"cached_tokens":250,"completion_tokens":300,"tok_per_sec":300}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("200 tok/s"));
    try std.testing.expect(!try h.screenHas("~200 tok/s"));
    try std.testing.expect(try h.screenHas("命中 75%"));
    try std.testing.expectEqual(400, h.state.md.currentMetrics().?.output);
    try h.state.md.appendUserMessage(gpa, "Second question");
    h.state.beginMetrics();
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_stats","prompt_tokens":480,"cached_tokens":0,"cache_reported":false,"completion_tokens":100,"completion_estimated":true,"tok_per_sec":160}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("命中 —"));
    try std.testing.expect(try h.screenHas("~160 tok/s"));
    try std.testing.expect(!try h.screenHas("200 tok/s"));
    try std.testing.expectEqual(400, h.state.session_cache_inputs);
    try std.testing.expect(h.state.metricsAt(@intCast(speed.row), @intCast(speed.col)));
    try mouseAt(&h, speed.col, speed.row, .motion);
    try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
    try h.render();
    try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
    h.state.panel.openTab(.context);
    try press(&h, .{ .codepoint = vaxis.Key.left });
    try h.render();
    try std.testing.expect(try h.screenHas("第 1 / 2 轮"));
    try std.testing.expect(try h.screenHas("200 tok/s"));
    try std.testing.expect(try h.screenHas("输出 400"));
    try std.testing.expectEqual(speed.row, (try locate(&h, "~160 tok/s")).row);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_stats","prompt_tokens":500,"cached_tokens":0,"completion_tokens":1,"tok_per_sec":22}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("命中 0%"));
    try std.testing.expectEqual(900, h.state.session_cache_inputs);
    h.state.md.reset(gpa);
    try std.testing.expect(h.state.md.currentMetrics() == null);
}

test "focus settings: timeline belongs to Config, read-only pages scroll, empty jobs have no stop action" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.openTab(.config);
    try h.render();
    try std.testing.expect(!try h.screenHas("6 timeline"));
    try press(&h, .{ .codepoint = 't' });
    try h.render();
    try std.testing.expect(try h.screenHas("设置 / 时间线"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.panel.tab == .config);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.panel.tab == .timeline);
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expect(h.state.timeline_before_edit != null);
    try press(&h, .{ .codepoint = '5' });
    try std.testing.expect(h.state.panel.tab == .timeline);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    h.state.panel.openTab(.help);
    try std.testing.expect(h.state.timeline_before_edit == null);
    try std.testing.expect(h.state.panel.tab == .help);
    try h.render();
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try h.render();
    try std.testing.expectEqual(1, h.state.panel.readonly_vp.scroll_offset);
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expect(h.state.panel.tab == .help);
    h.state.panel.openTab(.jobs);
    try h.render();
    try std.testing.expect(try h.screenHas("暂无后台任务"));
    try std.testing.expect(!try h.screenHas("x 停止"));
    try std.testing.expect(!try h.screenHas("PGID"));
}

test "focus themes: code preview stays on the right in both pickers" {
    for ([_]u16{ 60, 80, 120, 152 }) |cols| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, cols, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        try h.state.composer.appendSlice(h.alloc, "/theme ");
        h.state.cursor = h.state.composer.items.len;
        try h.render();
        const sample_fn: []const u8 = if (cols == 60) "fn delay" else "fn retry";
        const code = try locate(&h, sample_fn);
        try std.testing.expect(try h.screenHas("Atom One Light"));
        try std.testing.expect(!try h.screenHas("■■■"));
        try std.testing.expect(code.col > (try locate(&h, "Atom One Dark")).col);
        try std.testing.expect(code.row < (try locate(&h, "Atom One Dark")).row);
        try std.testing.expect(try h.screenHas("+ const delay_ms"));
        try press(&h, .{ .codepoint = vaxis.Key.down });
        try h.render();
        try std.testing.expectEqual(code, try locate(&h, sample_fn));
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        h.state.clearComposerDraft(h.alloc);
        h.state.panel.openTab(.config);
        h.state.panel.selectConfig(.theme);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        const modal_code = try locate(&h, sample_fn);
        try std.testing.expect(try h.screenHas("Atom One Light"));
        try std.testing.expect(!try h.screenHas("■■■"));
        try std.testing.expect(modal_code.col > (try locate(&h, "Atom One Dark")).col);
        try std.testing.expect(modal_code.row < (try locate(&h, "Atom One Dark")).row);
        try std.testing.expect(try h.screenHas("- const delay_ms"));
    }
}

test "workbench: queue edit preserves draft, save, cancel and undo removal" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    try h.state.composer.appendSlice(alloc, "draft");
    h.state.cursor = 2;
    try h.state.queue.enqueue(alloc, "first", .follow_up);
    try h.state.queue.enqueue(alloc, "second", .follow_up);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = 'x' });
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("first", h.state.queue.items.items[0].text);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = '!' });
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"done\",\"ok\":true}}");
    try std.testing.expect(h.state.queue_waiting and h.state.editing_queue);
    try std.testing.expectEqual(@as(usize, 2), h.state.queue.items.items.len);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("draft", h.state.composer.items);
    try std.testing.expectEqual(@as(usize, 2), h.state.cursor);
    try std.testing.expectEqualStrings("first!", h.state.queue.items.items[0].text);
    try press(&h, .{ .codepoint = vaxis.Key.delete });
    try std.testing.expectEqual(@as(usize, 2), h.state.queue.items.items.len);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("second", h.state.queue.items.items[0].text);
    try press(&h, .{ .codepoint = 'z', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("first!", h.state.queue.items.items[0].text);
}

test "workbench: two drafts keep cursor and paste references, command search retains its query" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.composer.appendSlice(alloc, "first");
    try h.state.pastes.append(alloc, try alloc.dupe(u8, "long block"));
    h.state.cursor = 3;
    const swap: vaxis.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } };
    try press(&h, swap);
    try std.testing.expectEqual(@as(usize, 0), h.state.pastes.items.len);
    try h.state.composer.appendSlice(alloc, "second");
    try press(&h, swap);
    try std.testing.expectEqualStrings("first", h.state.composer.items);
    try std.testing.expectEqualStrings("second", h.state.stash.text.items);
    try std.testing.expectEqualStrings("long block", h.state.pastes.items[0]);
    try std.testing.expectEqual(@as(usize, 3), h.state.cursor);
    h.state.clearComposerDraft(alloc);
    try h.state.composer.appendSlice(alloc, "/缓存");
    h.state.cursor = h.state.composer.items.len;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.panel.open and h.state.panel.tab == .context);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("/缓存", h.state.composer.items);
}

test "workbench: scope and confirm remain anchored and conflict prevents file writes" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.rewind_panel_open = true;
    h.state.rewind_step = .pick_mode;
    try h.state.rewind_turns.append(gpa, .{ .prompt = try gpa.dupe(u8, ""), .edited_files_after = 1 });
    h.state.restore_preview = .{ .conflict = true, .ready = true, .count = 1 };
    try h.render();
    const title = try locate(&h, "回退");
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect(!h.state.rewind_confirm and h.state.req_session_rewind == null);
    try std.testing.expect(try h.screenHas("有冲突"));
    try std.testing.expectEqual(title, try locate(&h, "回退"));
    h.state.restore_preview.conflict = false;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.rewind_confirm);
    try h.render();
    try std.testing.expectEqual(title, try locate(&h, "确认回退"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!h.state.rewind_confirm and h.state.rewind_step == .pick_mode);
}

test "appearance: theme alone determines the canvas and native cursor" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    h.state.panel.openTab(.config);
    try press(&h, .{ .codepoint = 'a' });
    try h.render();
    const anchor = try locate(&h, "平滑输出");
    try std.testing.expect(!try h.screenHas("明暗模式"));
    try std.testing.expectEqual(vaxis.Color.default, h.state.tokens().bg_canvas);
    h.state.chrome.system_bg = .{ 255, 255, 255 };
    h.state.chrome.system_light = true;
    h.state.refreshSystemTokensCache();
    try std.testing.expect(h.state.usesTerminalBackground());
    try std.testing.expectEqual(theme.ThemeMode.system, h.state.tokens().mode);
    for ([_]theme.ThemeMode{ .dark, .light, .tokyonight, .catppuccin, .atom_one_light, .atom_one_dark }) |mode| {
        h.state.theme_mode = mode;
        const t = h.state.tokens();
        try std.testing.expect(!h.state.usesTerminalBackground());
        try std.testing.expectEqualDeep(theme.themeTokens(mode).forWorkbench(), t);
        try std.testing.expectEqualDeep(t, h.state.tokensFor(mode));
        h.out.clearRetainingCapacity();
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "平滑输出"));
        try std.testing.expectEqualDeep(t.fg_primary.rgb, h.state.applied_cursor_color.?);
        for ([_]vaxis.Color{ t.bg_canvas, t.bg_input, t.selection_bg }) |bg| {
            for ([_]vaxis.Color{ t.fg_primary, t.fg_secondary, t.accent, t.ok, t.warn, t.err }) |fg| {
                try std.testing.expect(theme.contrastRatio(fg.rgb, bg.rgb) >= theme.min_contrast);
            }
        }
        try std.testing.expectEqual(1, std.mem.count(u8, h.out.written(), "\x1b]12;rgb:"));
        try h.render();
        try std.testing.expectEqual(1, std.mem.count(u8, h.out.written(), "\x1b]12;rgb:"));
    }
    h.state.theme_mode = .system;
    try h.render();
    try std.testing.expect(h.state.applied_cursor_color == null);
    try std.testing.expectEqual(1, std.mem.count(u8, h.out.written(), "\x1b]112\x1b\\"));
    h.state.no_color = true;
    h.state.theme_mode = .atom_one_dark;
    h.out.clearRetainingCapacity();
    try h.render();
    try std.testing.expectEqual(theme.ThemeMode.no_color, h.state.tokens().mode);
    try std.testing.expect(std.mem.indexOf(u8, h.out.written(), "\x1b]12;") == null);
}

test "settings is one flat list, skips headings, and restores the selected field after Esc" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    const p = &h.state.panel;
    try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expectEqual(ConfigFieldId.count - 2, settings_fields.len);
    const bounds = h.state.modal_rect;
    for (settings_fields, 0..) |id, idx| {
        try std.testing.expectEqual(id.idx(), p.config_vp.selected);
        try std.testing.expectEqual(idx, p.settingsIndex());
        try h.render();
        try std.testing.expectEqual(bounds, h.state.modal_rect);
        try std.testing.expect(std.mem.indexOfScalar(?ConfigFieldId, &h.state.setting_rows, id) != null);
        try press(&h, .{ .codepoint = vaxis.Key.down });
    }
    try h.render();
    try std.testing.expect(try h.screenHas("模型与上下文"));
    try std.testing.expect(try h.screenHas("上下文压缩"));
    try std.testing.expect(try h.screenHas("外观与动效"));
    try std.testing.expect(try h.screenHas("模型服务"));
    try std.testing.expect(!try h.screenHas("1 config"));
    const fields = p.config_fields;
    for (0..2) |_| try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker.?.field == .provider);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(2, p.settingsIndex());
    try press(&h, .{ .codepoint = 'a' });
    try std.testing.expectEqual(ConfigFieldId.theme.idx(), p.config_vp.selected);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.cfg_picker.?.field == .theme);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(ConfigFieldId.theme.idx(), p.config_vp.selected);
    try std.testing.expect(std.meta.eql(fields, p.config_fields));
    try press(&h, .{ .codepoint = 't' });
    const before = h.state.timeline_prefs;
    try press(&h, .{ .codepoint = vaxis.Key.right });
    try std.testing.expect(!std.meta.eql(before, h.state.timeline_prefs));
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try std.testing.expect(!p.open and std.meta.eql(before, h.state.timeline_prefs));
}

test "settings: wheel previews themes without wrapping or committing, resize and cancel restore the selected field" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    const panel = &h.state.panel;
    panel.openTab(.config);
    panel.selectConfig(.theme);
    panel.fieldPtr(.theme).selected_opt = 1;
    state_mod.syncLocalStateFromPanelField(&h.state, .theme);
    const original = h.state.theme_mode;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    h.state.immediate_render_needed = false;
    const wheel: vaxis.Mouse = .{ .col = 5, .row = 23, .button = .wheel_down, .mods = .{}, .type = .press };
    try input.handleMouseEvent(h.alloc, &h.vx, &h.state, wheel);
    try std.testing.expect(h.state.immediate_render_needed);
    try std.testing.expectEqual(2, h.state.cfg_picker.?.vp.selected);
    try std.testing.expectEqual(2, panel.field(.theme).selected_opt);
    for ([_][2]u16{ .{ 36, 12 }, .{ 80, 24 }, .{ 152, 36 }, .{ 120, 32 } }) |size| {
        try h.vx.resize(h.alloc, &h.out.writer, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        try std.testing.expectEqual(2, h.state.cfg_picker.?.vp.selected);
    }
    for (0..10) |_| try input.handleMouseEvent(h.alloc, &h.vx, &h.state, wheel);
    try std.testing.expectEqual(panel.field(.theme).options.len - 1, h.state.cfg_picker.?.vp.selected);
    var back = wheel;
    back.button = .wheel_up;
    try input.handleMouseEvent(h.alloc, &h.vx, &h.state, back);
    try std.testing.expectEqual(panel.field(.theme).options.len - 2, h.state.cfg_picker.?.vp.selected);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(h.state.cfg_picker == null and h.state.req_config_set == null);
    try std.testing.expectEqual(original, h.state.theme_mode);
    try std.testing.expectEqual(1, panel.field(.theme).selected_opt);
    try std.testing.expectEqual(ConfigFieldId.theme.idx(), panel.config_vp.selected);
}

test "feedback: settings acknowledge saves beside a stationary exit on narrow screens" {
    for ([_]u16{ 20, 28, 42, 60, 67, 68, 120 }) |cols| {
        for (0..2) |locale| {
            var h = try Harness.init(std.testing.allocator, std.testing.io, cols, 24);
            defer h.deinit();
            h.state.focus_layout = true;
            const panel = &h.state.panel;
            panel.fieldPtr(.language).selected_opt = locale;
            const saved = h.state.language().text("Saved", "已保存");
            panel.openTab(.config);
            panel.selectConfig(.smooth_timeline);
            h.state.pending_config_txs[panel.config_vp.selected] = .{ .req_id = 501, .prev_opt = 0, .new_opt = 1 };
            try h.render();
            const exit = try locate(&h, "Esc");
            try std.testing.expect(!try h.screenHas(saved));
            try event(&h, "{\"jsonrpc\":\"2.0\",\"id\":501,\"result\":{}}");
            try h.render();
            try std.testing.expectEqual(exit, try locate(&h, "Esc"));
            try std.testing.expectEqual(exit.row, (try locate(&h, saved)).row);
            panel.selectConfig(.model);
            try h.render();
            try std.testing.expect(!try h.screenHas(saved));
            panel.setStatusSlot("Model updated");
            try h.render();
            try std.testing.expectEqual(exit, try locate(&h, "Esc"));
            try std.testing.expectEqual(exit.row, (try locate(&h, saved)).row);
        }
    }
}

test "feedback: home and chat use the reference picker label and its full hit area" {
    for (0..2) |locale| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.panel.fieldPtr(.language).selected_opt = locale;
        h.state.setWorkspaceAbs("/home/work/a-very-long-workspace-name/完整的中文目录/worktree/zbit");
        const lang = h.state.language();
        const label = lang.text("@ References", "@ 引用");
        for ([_]bool{ false, true }) |chat| {
            if (chat) try h.state.md.appendUserMessage(h.alloc, "question");
            try h.render();
            const start = try locate(&h, label);
            const rect = h.state.reference_rect;
            try std.testing.expect(rect.active and rect.x0 == start.col and rect.y0 == start.row);
            try std.testing.expectEqual(h.vx.window().gwidth(label), rect.x1 - rect.x0);
            try std.testing.expect(rect.x1 + 2 <= h.state.commands_rect.x0);
            try clickAt(&h, rect.x1 - 1, rect.y0);
            try std.testing.expectEqualStrings("@", h.state.composer.items);
            h.state.clearComposerDraft(h.alloc);
        }
    }
}

test "feedback: key entry explains reuse and errors without restating the field" {
    for (0..2) |locale| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, 96, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.panel.fieldPtr(.language).selected_opt = locale;
        const lang = h.state.language();
        h.state.panel.openTab(.config);
        h.state.connectionStep(.key);
        h.state.connection.preset = 1;
        try h.render();
        try std.testing.expect(try h.screenHas(lang.text("Required", "必填")));
        try std.testing.expect(!try h.screenHas(lang.text("Enter your provider API key", "请输入该服务的 API 密钥")));
        h.state.connection.preset = 0;
        try h.render();
        try std.testing.expect(try h.screenHas(lang.text("Optional", "可选")));
        try std.testing.expect(!try h.screenHas(lang.text("Leave blank for services without a key.", "服务无需密钥时可留空。")));
        h.state.connection.preset = 1;
        h.state.has_api_key = true;
        h.state.setBaseUrlBuf(h.state.connection.url());
        try h.render();
        try std.testing.expect(try h.screenHas(lang.text("Enter sends the key to this URL.", "按 Enter 会将已有密钥发送至上方地址。")));
        h.state.connection.problem = .auth;
        try h.render();
        try std.testing.expect(try h.screenHas(lang.text("Access denied. Check the API key.", "认证失败，请检查 API 密钥。")));
    }
}

test "settings: delayed saves retain the current action, even after changing pages" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    const panel = &h.state.panel;
    panel.openTab(.config);
    panel.selectConfig(.smooth_timeline);
    const i = panel.config_vp.selected;
    h.state.pending_config_txs[i] = .{ .req_id = 501, .prev_opt = 0, .new_opt = 1 };
    try event(&h, "{\"jsonrpc\":\"2.0\",\"id\":501,\"result\":{}}");
    try h.render();
    try std.testing.expect(try h.screenHas("已保存"));
    try std.testing.expect(try h.screenHas("平滑显示流式回复") or try h.screenHas("增量到达即显示"));
    h.state.pending_config_txs[i] = .{ .req_id = 502, .prev_opt = 1, .new_opt = 0 };
    panel.selectConfig(.theme);
    try event(&h, "{\"jsonrpc\":\"2.0\",\"id\":502,\"result\":{}}");
    try h.render();
    try std.testing.expect(!try h.screenHas("已保存"));
    try std.testing.expect(try h.screenHas("Enter 预览"));
}

test "workbench: a dock never paints over the last metrics row, even after a tiny resize" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.panel.fixed_height = theme.Layout.focus_panel_height;
    for (0..15) |turn| {
        try h.state.md.appendUserMessage(gpa, "question");
        try h.state.md.feedText(gpa, "reply\n");
        h.state.md.currentMetrics().?.record(1280, 131072, false, 1024, 320, false, if (turn == 14) 222 else 137);
    }
    try h.state.md.flushPending(gpa);
    h.state.panel.openTab(.config);
    for ([_][2]u16{ .{ 120, 32 }, .{ 16, 4 }, .{ 80, 24 }, .{ 152, 36 } }) |size| {
        try h.vx.resize(gpa, &h.out.writer, .{ .rows = size[1], .cols = size[0], .x_pixel = 0, .y_pixel = 0 });
        for ([_]theme.ThemeMode{ .dark, .light, .atom_one_dark }) |mode| {
            h.state.theme_mode = mode;
            try h.render();
            if (size[0] < theme.Layout.min_width) {
                try std.testing.expect(try h.screenHas("请放大至 20x6"));
                try std.testing.expectEqual(0, h.state.visible_hit_rows);
                continue;
            }
            try std.testing.expect(try h.screenHas("模型服务"));
            const pos = try locate(&h, "222 tok/s");
            try std.testing.expectEqual(size[1] - 1, pos.row);
        }
    }
}

test "workbench keeps the transcript anchored while opening settings and shows real sidebar items" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    try h.state.md.appendUserMessage(gpa, "first-message");
    try h.state.md.feedText(gpa, "first-answer\n");
    try h.render();
    const pos = try locate(&h, "first-message");
    const foot = try locate(&h, "命中");
    try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expectEqual(pos, try locate(&h, "first-message"));
    try std.testing.expectEqual(foot, try locate(&h, "命中"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try press(&h, .{ .codepoint = 'b', .mods = .{ .ctrl = true } });
    try h.render();
    try std.testing.expect(try h.screenHas("当前会话"));
    try std.testing.expect(!try h.screenHas("文件改动"));
    try h.state.chrome.recordModifiedFile(gpa, "src/real.zig", 15, 3);
    try h.state.chrome.setTodo(gpa, &.{ "read", "test" }, &.{ .done, .in_progress });
    try h.render();
    try std.testing.expect(try h.screenHas("src/real.zig"));
    try std.testing.expect(try h.screenHas("+15 −3"));
    try std.testing.expect(try h.screenHas("● test"));
    try std.testing.expectEqual(foot, try locate(&h, "命中"));
}

test "workbench uses one action marker with a reduced motion fallback" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.shimmer_enabled = true;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "read a file");
    try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "src/file.zig");
    h.state.shimmer_phase = 0;
    try h.render();
    const start = try locate(&h, "◐ 读取文件");
    h.state.shimmer_phase += 1;
    try h.render();
    try std.testing.expectEqual(start, try locate(&h, "◓ 读取文件"));
    h.state.shimmer_enabled = false;
    try h.render();
    try std.testing.expectEqual(start, try locate(&h, "● 读取文件"));
    try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "src/file.zig", false, "done");
    h.state.is_running = false;
    try h.render();
    try std.testing.expectEqual(start, try locate(&h, "• 读取文件"));
    try std.testing.expectEqual(h.state.tokens().ok, h.vx.screen.readCell(start.col, start.row).?.style.fg);
}

test "workbench only animates pending actions until their response or error" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.req_ext_reload = 42;
    try h.render();
    try std.testing.expect(try h.screenHas("刷新扩展"));
    try event(&h,
        \\{"jsonrpc":"2.0","id":42,"error":{"code":-32000,"message":"reload failed"}}
    );
    try std.testing.expect(h.state.currentAction() == null);
    try h.render();
    try std.testing.expect(!try h.screenHas("刷新扩展"));
    h.state.req_ext_reload = 43;
    try event(&h,
        \\{"jsonrpc":"2.0","id":43,"result":{"changed":true}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("扩展已刷新"));
    try std.testing.expect(h.state.currentAction() == null);
}

test "workbench language redraws cached turns and keeps original messages and usage" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    for (0..2) |_| {
        try h.state.md.appendUserMessage(gpa, "用户 input");
        try h.state.md.appendToolStartWithTarget(gpa, "c1", "read", "a.zig");
        try h.state.md.appendToolEndWithTarget(gpa, "c1", "read", "a.zig", false, "ok");
        try h.state.md.feedText(gpa, "原文 answer\n");
        h.state.md.currentMetrics().?.record(1280, 131072, false, 1024, 320, false, 222);
    }
    try h.state.md.flushPending(gpa);
    try h.render();
    const position = try locate(&h, "222 tok/s");
    for ([_]usize{ 1, 0, 1 }) |opt| {
        h.state.panel.fieldPtr(.language).selected_opt = opt;
        state_mod.syncLocalStateFromPanelField(&h.state, .language);
        try h.render();
        try std.testing.expect(try h.screenHas("用户 input"));
        try std.testing.expect(try h.screenHas("原文 answer"));
        try std.testing.expectEqual(position, try locate(&h, "222 tok/s"));
        try std.testing.expect(!try h.screenHas("Turn #1"));
        try std.testing.expect(!try h.screenHas("第 1 轮"));
        try std.testing.expectEqual(position.row, (try locate(&h, "○")).row);
        try std.testing.expectEqual(position.row, (try locate(&h, if (opt == 1) "Hit  80%" else "命中 80%")).row);
        try std.testing.expectEqual(opt == 1, try h.screenHas("• Read"));
        try std.testing.expectEqual(opt == 0, try h.screenHas("• 读取文件"));
    }
}

test "workbench modals separate the panel from the canvas without relying on terminal dim" {
    const gpa = std.testing.allocator;
    for ([_]theme.ThemeMode{ .dark, .light, .tokyonight, .catppuccin, .atom_one_light, .atom_one_dark }) |mode| {
        var h = try Harness.init(gpa, std.testing.io, 120, 32);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.theme_mode = mode;
        const t = h.state.tokens();
        try h.state.md.appendUserMessage(gpa, "first-prompt");
        try h.state.md.feedText(gpa, "## Heading\n\nParagraph\n\n```zig\nconst n = 3;\n```\n");
        try h.state.md.flushPending(gpa);
        try h.render();

        try std.testing.expectEqual((try locate(&h, "Heading")).row + 1, (try locate(&h, "Paragraph")).row);
        try std.testing.expect(try h.screenHas("╭─ zig"));
        for ([_][]const u8{ "Heading", "Paragraph", "const n", "tok/s" }) |text| {
            const pos = try locate(&h, text);
            try std.testing.expectEqual(t.bg_canvas, h.vx.screen.readCell(pos.col, pos.row).?.style.bg);
        }
        const prompt = try locate(&h, "first-prompt");
        const input_row = (try locate(&h, "›")).row;
        try std.testing.expectEqual(t.bg_canvas, h.vx.screen.readCell(119, input_row).?.style.bg);
        try std.testing.expect(!vaxis.Color.eql(t.bg_canvas, t.bg_input));
        for ([_]u16{ prompt.col, prompt.col + 20 }) |x| {
            try std.testing.expectEqual(t.bg_input, h.vx.screen.readCell(x, prompt.row).?.style.bg);
        }
        try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
        try h.render();
        try std.testing.expectEqual(prompt, try locate(&h, "first-prompt"));
        const muted = h.vx.screen.readCell(prompt.col, prompt.row).?.style;
        try std.testing.expect(!muted.dim and !muted.bold and !muted.fg.eql(t.fg_primary));
        try std.testing.expectEqual(t.fg_backdrop, muted.fg);
        try std.testing.expectEqual(t.bg_backdrop, muted.bg);
        try std.testing.expectEqual(t.bg_backdrop, h.vx.screen.readCell(0, input_row).?.style.bg);
        try std.testing.expect(!t.bg_backdrop.eql(t.bg_overlay));
        try std.testing.expect(!t.bg_overlay.eql(t.bg_canvas));
        const chosen = try locate(&h, "› 模型");
        try std.testing.expectEqual(t.selection_bg, h.vx.screen.readCell(55, chosen.row).?.style.bg);
        try std.testing.expectEqual(t.bg_overlay, h.vx.screen.readCell(55, chosen.row + 1).?.style.bg);
        const rect = h.state.modal_rect;
        for ([_]u16{ rect.x0, rect.x1 - 1 }) |x| {
            for ([_]u16{ rect.y0, chosen.row, rect.y1 - 1 }) |row| {
                const pad = h.vx.screen.readCell(x, row).?;
                try std.testing.expectEqualStrings(" ", pad.char.grapheme);
                try std.testing.expectEqual(t.bg_overlay, pad.style.bg);
            }
        }
        for ([_]u16{ rect.y0 - 1, rect.y1 }) |row| {
            for (rect.x0..rect.x1) |x| {
                const gap = h.vx.screen.readCell(@intCast(x), row).?;
                try std.testing.expectEqualStrings(" ", gap.char.grapheme);
                try std.testing.expectEqual(t.bg_backdrop, gap.style.bg);
            }
        }
        try std.testing.expectEqualStrings("›", h.vx.screen.readCell(2, input_row).?.char.grapheme);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expectEqual(t.bg_input, h.vx.screen.readCell(prompt.col, prompt.row).?.style.bg);
        try std.testing.expectEqual(t.bg_canvas, h.vx.screen.readCell(0, input_row).?.style.bg);
    }
}

test "system modal adapts to the detected background and keeps a border without colors" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 86, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.theme_mode = .system;
    h.state.panel.openTab(.config);
    for ([_]?[3]u8{ null, .{ 255, 255, 255 }, .{ 0, 0, 0 }, .{ 115, 115, 115 } }) |rgb| {
        h.state.chrome.system_bg = rgb;
        h.state.chrome.system_light = if (rgb) |c| theme.isLightBackground(c) else false;
        try h.render();
        const rect = h.state.modal_rect;
        const corner = h.vx.screen.readCell(rect.x0, rect.y0).?;
        const bg = h.vx.screen.readCell(0, 0).?.style.bg;
        if (rgb != null) {
            try std.testing.expectEqualStrings(" ", corner.char.grapheme);
            try std.testing.expect(bg == .rgb and corner.style.bg == .rgb and !bg.eql(corner.style.bg));
            try std.testing.expectEqual(h.state.systemPalette().bg_card, corner.style.bg);
        } else {
            try std.testing.expectEqualStrings("╭", corner.char.grapheme);
            try std.testing.expect(bg == .default and corner.style.bg == .default);
        }
    }
    h.state.no_color = true;
    try h.render();
    const rect = h.state.modal_rect;
    try std.testing.expectEqualStrings("╭", h.vx.screen.readCell(rect.x0, rect.y0).?.char.grapheme);
    try std.testing.expectEqualStrings("╯", h.vx.screen.readCell(rect.x1 - 1, rect.y1 - 1).?.char.grapheme);
}

test "approval and question overlays keep the draft and timeline in place" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"approval_required","approval_id":1,"tool_name":"bash","args_summary":"ls"}}
        ,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"question_required","question_id":"q1","question":"Which?","options":["first","second"]}}
        ,
    }, 0..) |request, i| {
        var h = try Harness.init(gpa, std.testing.io, 120, 36);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.theme_mode = .light;
        try h.state.md.appendUserMessage(gpa, "hello");
        try state_mod.insertSanitizedText(gpa, &h.state, "first\nsecond");
        try h.render();
        const rows = h.state.last_body_rows;
        const draft = try locate(&h, "second");
        try event(&h, request);
        try h.render();
        const rect = h.state.modal_rect;
        try std.testing.expect(rect.active and !h.state.composer_rect.active);
        try std.testing.expectEqual(rows, h.state.last_body_rows);
        try std.testing.expectEqualStrings("s", h.vx.screen.readCell(draft.col, draft.row).?.char.grapheme);
        try std.testing.expectEqual(@as(u16, 120), rect.x0 + rect.x1);
        try std.testing.expectEqual((36 - (rect.y1 - rect.y0)) / 2, rect.y0);
        try std.testing.expectEqual(h.state.tokens().bg_overlay, h.vx.screen.readCell(rect.x0, rect.y0).?.style.bg);
        try std.testing.expectEqual(i == 0, h.state.presented_approval_id != null);
    }
}

test "workbench uses one moving marker for the active thought" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = false;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "Question");
    try h.state.md.feedThinking(gpa, "Inspecting the current state");
    for ([_]u32{ 0, 1 }) |phase| {
        h.state.shimmer_phase = phase;
        try h.render();
        const a = try locate(&h, "思考中");
        try std.testing.expect(a.row < 28);
        var marks: u16 = 0;
        for (h.vx.screen.buf) |cell| {
            if (std.mem.eql(u8, cell.char.grapheme, if (phase == 0) "◐" else "◓")) marks += 1;
        }
        try std.testing.expectEqual(1, marks);
    }
}

test "everything keeps one activity indicator during thought, tool and stop" {
    const a = std.testing.allocator;
    const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    for ([_]bool{ false, true }) |tool| {
        var h = try Harness.init(a, std.testing.io, 100, 32);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs.detail = theme.TimelineDetail.fromPreset(.everything);
        try st.md.appendUserMessage(a, "Question");
        st.beginMetrics();
        st.is_running = true;
        if (tool) {
            try st.md.appendToolStartWithTarget(a, "c1", "bash", "echo example");
        } else {
            try st.md.feedThinking(a, "Inspecting");
        }
        for (0..3) |frame| {
            if (!tool and frame == 1) try st.md.feedThinking(a, "\nnext line");
            if (frame == 2) try press(&h, .{ .codepoint = vaxis.Key.escape });
            st.shimmer_phase = @intCast(frame);
            try h.render();
            var marks: usize = 0;
            for (h.vx.screen.buf) |cell| {
                if (std.mem.eql(u8, cell.char.grapheme, st.activityMark())) marks += 1;
            }
            try std.testing.expectEqual(1, marks);
            try std.testing.expect(try h.screenHas(if (tool) "echo example" else "Inspecting"));
            try std.testing.expectEqual(frame == 2, try h.screenHas("正在停止"));
            try std.testing.expectEqual(!tool and frame != 2, try h.screenHas("思考中"));
        }
    }
}

test "workbench code frame and sidebar keep fixed edges with wide text and no gutter" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 36, 80, 120, 121, 152 }) |cols| {
        var h = try Harness.init(gpa, std.testing.io, cols, 32);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = false;
        try h.state.md.appendUserMessage(gpa, "检查宽度");
        const comment = "// 重试间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔间隔END";
        try h.state.md.feedText(gpa, "\x60\x60\x60zig\nconst n = 3;\n" ++ comment ++ "\n\n\x60\x60\x60\n");
        try h.state.md.flushPending(gpa);
        try h.render();
        const start = try locate(&h, "╭─ zig");
        const end = try locate(&h, "╮");
        const first = try locate(&h, "const n");
        for ([_]usize{ 0, 1, 0 }) |opt| {
            h.state.panel.fieldPtr(.code_line_numbers).selected_opt = opt;
            state_mod.syncLocalStateFromPanelField(&h.state, .code_line_numbers);
            try h.render();
            try std.testing.expectEqual(start, try locate(&h, "╭─ zig"));
            try std.testing.expectEqual(end, try locate(&h, "╮"));
            try std.testing.expectEqual(first.col - 4 * opt, (try locate(&h, "const n")).col);
            try std.testing.expectEqual(opt == 0, try h.screenHas("1 │ const n"));
            const bottom = try locate(&h, "╯");
            // A wrap can split even the final ASCII token. Read all code cells back.
            var decoded: std.ArrayList(u8) = .empty;
            defer decoded.deinit(gpa);
            for (first.row + 1..bottom.row) |r| {
                var x: u16 = first.col - @as(u16, @intCast(opt * 4));
                while (x < end.col - 1) {
                    const cell = h.vx.screen.readCell(x, @intCast(r)).?;
                    try decoded.appendSlice(gpa, cell.char.grapheme);
                    x += @max(1, cell.char.width);
                }
                decoded.shrinkRetainingCapacity(std.mem.trimEnd(u8, decoded.items, " ").len);
            }
            try std.testing.expectEqualStrings(comment, decoded.items);
            try std.testing.expectEqual(end.col, bottom.col);
            try std.testing.expectEqual(start.col, (try locate(&h, "╰─")).col);
            var y = start.row + 1;
            while (y < bottom.row) : (y += 1) {
                for ([_]u16{ start.col, end.col }) |x| try std.testing.expectEqualStrings("│", h.vx.screen.readCell(x, y).?.char.grapheme);
            }
            const side = sidebar.sidebarWidth(cols, 32, &h.state);
            if (side > 0) {
                for (0..27) |sy| try std.testing.expectEqualStrings("│", h.vx.screen.readCell(cols - side, @intCast(sy)).?.char.grapheme);
            }
            const editor = h.state.composer_rect;
            for ([_]u16{ editor.y0 - 1, editor.y1 }) |cy| {
                for (0..cols) |cx| try std.testing.expectEqualStrings("─", h.vx.screen.readCell(@intCast(cx), cy).?.char.grapheme);
            }
        }
    }
}

fn mouseAt(h: *Harness, x: u16, y: u16, kind: vaxis.Mouse.Type) !void {
    try input.handleMouseEvent(std.testing.allocator, &h.vx, &h.state, .{
        .col = @intCast(x),
        .row = @intCast(y),
        .mods = .{},
        .button = if (kind == .motion) .none else .left,
        .type = kind,
    });
}

fn clickAt(h: *Harness, x: u16, y: u16) !void {
    try mouseAt(h, x, y, .press);
    try mouseAt(h, x, y, .release);
}

test "composer pointer and clicks respect grapheme cells, clipped rows, drags and modal focus" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    const prefix = "hidden\n中e\u{301}x\n\nthird\nfourth\n";
    try h.state.composer.appendSlice(alloc, prefix);
    try h.state.composer.appendNTimes(alloc, 'x', 120);
    h.state.cursor = h.state.composer.items.len;
    try h.render();
    const rect = h.state.composer_rect;
    const x = rect.x0 + theme.Layout.composerPromptCols(h.state.focus_layout);
    const y = rect.y0;
    try mouseAt(&h, @intCast(x), y, .motion);
    try h.render();
    try std.testing.expectEqual(.text, h.vx.screen.mouse_shape);
    try std.testing.expectEqual(.beam_blink, h.vx.screen.cursor_shape);
    const scrolled = h.state.composer_lines[4].start;
    try std.testing.expect(scrolled > prefix.len);
    try clickAt(&h, @intCast(x + 3), y + 4);
    try std.testing.expectEqual(scrolled + 3, h.state.cursor);
    try h.render();
    try std.testing.expectEqual(scrolled, h.state.composer_lines[4].start);
    try std.testing.expectEqual(x + 3, h.vx.screen.cursor.col);
    try clickAt(&h, @intCast(x + 1), y);
    try std.testing.expectEqual("hidden\n中".len, h.state.cursor);
    try h.render();
    try std.testing.expectEqual(y, h.vx.screen.cursor.row);
    try clickAt(&h, @intCast(x + 3), y);
    try std.testing.expectEqual("hidden\n中e\u{301}".len, h.state.cursor);
    try clickAt(&h, @intCast(x + 5), y + 1);
    const empty = "hidden\n中e\u{301}x\n".len;
    try std.testing.expectEqual(empty, h.state.cursor);
    try mouseAt(&h, 6, y, .press);
    try mouseAt(&h, 7, y, .motion);
    try mouseAt(&h, 6, y, .release);
    try std.testing.expectEqual(empty, h.state.cursor);
    h.state.panel.openTab(.config);
    try clickAt(&h, 8, y);
    try std.testing.expectEqual(empty, h.state.cursor);
    try h.render();
    try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
    try mouseAt(&h, 0, y, .motion);
    try std.testing.expectEqual(.default, h.vx.screen.mouse_shape);
    try std.testing.expect(!h.vx.screen.cursor_vis);
}

test "composer command shortcut opens exactly once and respects mouse mode" {
    const alloc = std.testing.allocator;
    var h = try Harness.init(alloc, std.testing.io, 120, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.md.appendUserMessage(alloc, "first turn");
    try h.state.md.feedText(alloc, "answer\n");
    try h.render();
    const rect = h.state.commands_rect;
    try std.testing.expect(rect.active);
    try mouseAt(&h, rect.x0, rect.y0, .motion);
    try h.render();
    try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
    h.state.mouse_enabled = false;
    try clickAt(&h, rect.x0, rect.y0);
    try std.testing.expectEqual(0, h.state.composer.items.len);
    h.state.mouse_enabled = true;
    try clickAt(&h, rect.x0, rect.y0);
    try h.render();
    try std.testing.expect(state_mod.isSlashPopupOpen(&h.state));
    try std.testing.expectEqualStrings("/", h.state.composer.items);
    // The original input remains editable while candidates are shown above it.
    const target = state_mod.mouseTarget(&h.state, @intCast(rect.y0), @intCast(rect.x0));
    try std.testing.expect(target == .composer);
    try std.testing.expectEqual(.text, h.vx.screen.mouse_shape);
    try mouseAt(&h, rect.x0, rect.y0 + 1, .motion);
    try std.testing.expectEqual(.default, h.vx.screen.mouse_shape);
}

test "header actions and command completion follow the visible controls in both languages" {
    for (0..2) |language| {
        const alloc = std.testing.allocator;
        var h = try Harness.init(alloc, std.testing.io, 120, 32);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.panel.fieldPtr(.language).selected_opt = language;
        h.state.chrome.sidebar_hidden = true;
        try h.state.md.appendUserMessage(alloc, "first");
        try h.state.md.feedText(alloc, "reply\n");
        try h.render();
        for ([_]bool{ false, true }) |hidden| {
            const side = try locate(&h, "Ctrl+B");
            try clickAt(&h, side.col, side.row);
            try h.render();
            try std.testing.expectEqual(hidden, h.state.chrome.sidebar_hidden);
        }
        try std.testing.expect(!try h.screenHas("Ctrl+P"));
        const settings = h.state.settings_rect;
        try std.testing.expect(settings.active and settings.y0 == h.vx.screen.height - 1);
        try clickAt(&h, settings.x0, settings.y0);
        try std.testing.expect(h.state.panel.open and h.state.panel.tab == .config);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try state_mod.insertSanitizedText(alloc, &h.state, "/the");
        try h.render();
        const row = try locate(&h, "/theme");
        try mouseAt(&h, row.col, row.row, .motion);
        try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
        try clickAt(&h, row.col, row.row);
        try std.testing.expectEqualStrings("/theme ", h.state.composer.items);
        try std.testing.expect(state_mod.isSlashArgPopupOpen(&h.state));
        try std.testing.expect(!h.state.panel.open);
    }
}

test "settings click targets follow their visible rows, preview does not commit or cover the code" {
    for ([_]u16{ 80, 120, 152 }) |cols| {
        var h = try Harness.init(std.testing.allocator, std.testing.io, cols, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.panel.fixed_height = theme.Layout.focus_panel_height;
        h.state.panel.openTab(.config);
        try h.render();
        const original = h.state.modal_rect;
        try std.testing.expect(!try h.screenHas("3 任务"));
        try std.testing.expectEqual((cols - @min(cols - 4, theme.Layout.settings_width)) / 2, original.x0);
        try std.testing.expectEqual(4, original.y0);
        for ([_][]const u8{ "模型服务", "上下文压缩", "动态高亮", "平滑输出" }) |label| {
            const pos = try locate(&h, label);
            try mouseAt(&h, pos.col, pos.row, .motion);
            try std.testing.expectEqual(.pointer, h.vx.screen.mouse_shape);
            try clickAt(&h, pos.col, pos.row);
            try h.render();
            if (std.mem.eql(u8, label, "模型服务")) {
                try std.testing.expect(h.state.cfg_picker.?.field == .provider);
                try std.testing.expect(try h.screenHas("添加服务商"));
            } else try std.testing.expect(h.state.cfg_picker != null);
            try std.testing.expectEqual(original, h.state.modal_rect);
            try press(&h, .{ .codepoint = vaxis.Key.escape });
            try h.render();
            try std.testing.expectEqual(original, h.state.modal_rect);
        }
        const colors = try locate(&h, "主题");
        const before = h.state.panel.field(.theme).selected_opt;
        try clickAt(&h, colors.col, colors.row);
        try h.render();
        try std.testing.expect(h.state.cfg_picker != null);
        const last_theme = try locate(&h, "Atom One Dark");
        try clickAt(&h, last_theme.col, last_theme.row);
        try h.render();
        const selected = h.state.cfg_picker.?.vp.selected;
        try std.testing.expectEqualStrings("atom_one_dark", h.state.panel.field(.theme).options[selected]);
        const code = try locate(&h, "fn retry");
        try clickAt(&h, code.col, code.row);
        try std.testing.expectEqual(selected, h.state.cfg_picker.?.vp.selected);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expectEqual(before, h.state.panel.field(.theme).selected_opt);
        try std.testing.expectEqual(original, h.state.modal_rect);
        const header = try locate(&h, "外观与动效");
        try clickAt(&h, header.col, header.row);
        try std.testing.expect(h.state.cfg_picker == null);
        const timeline = try locate(&h, "时间线");
        const initial = h.state.timeline_prefs;
        try clickAt(&h, timeline.col, timeline.row);
        try h.render();
        try std.testing.expect(h.state.panel.timeline_nested);
        const sample = try locate(&h, "修复测试");
        try std.testing.expectEqualStrings("│", h.vx.screen.readCell(sample.col - 4, sample.row).?.char.grapheme);
        const preset = try locate(&h, "预设");
        const width = try locate(&h, "时间线宽度");
        try clickAt(&h, width.col, width.row);
        try h.render();
        try std.testing.expect(h.state.timeline_prefs.width != initial.width);
        for (0..2) |_| {
            try clickAt(&h, preset.col, preset.row);
            try h.render();
        }
        try std.testing.expect(try h.screenHas("zig build test"));
        try std.testing.expect(try h.screenHas("+ expect(n == 3)"));
        try clickAt(&h, preset.col, preset.row);
        try h.render();
        try std.testing.expect(!try h.screenHas("zig build test"));
        try std.testing.expect(try h.screenHas("测试已全部通过"));
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqualDeep(initial, h.state.timeline_prefs);
        try std.testing.expect(!h.state.panel_tabs[0].active);
    }
}

test "mouse keeps accepted references and paste tokens atomic" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    const draft = "@README.md [paste #1 +12 lines] tail";
    try h.state.composer.appendSlice(h.alloc, draft);
    try h.state.accepted_at_spans.append(h.alloc, .{ .start = 0, .end = 10 });
    h.state.cursor = draft.len;
    try h.render();
    const token = try locate(&h, "[paste");
    try clickAt(&h, token.col + 3, token.row);
    try std.testing.expectEqual(11, h.state.cursor);
    try clickAt(&h, token.col + 15, token.row);
    try std.testing.expectEqual(31, h.state.cursor);
    try clickAt(&h, token.col - 4, token.row);
    try std.testing.expectEqual(10, h.state.cursor);
    try std.testing.expectEqualStrings(draft, h.state.composer.items);
}

test "file summary advertises only available diffs and click schedules a frame without another key" {
    for ([_]bool{ false, true }) |available| {
        const alloc = std.testing.allocator;
        var h = try Harness.init(alloc, std.testing.io, 120, 32);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.timeline_prefs.changed_files = true;
        h.state.chrome.sidebar_hidden = true;
        try h.state.md.appendUserMessage(alloc, "fix");
        try h.state.md.appendToolEndInfo(alloc, "edit-1", "edit", "src/main.zig", false, "updated", .{
            .diff_added = 1,
            .diff_removed = 1,
            .display_json = if (available) "{\"type\":\"diff\"}" else "",
        });
        try h.state.md.feedText(alloc, "done\n");
        try h.render();
        const row = try locate(&h, "• src/main.zig");
        try std.testing.expectEqual(available, try h.screenHas("Ctrl+D"));
        try mouseAt(&h, row.col + 3, row.row, .motion);
        try h.render();
        try std.testing.expectEqual(available, h.vx.screen.mouse_shape == .pointer);
        h.state.immediate_render_needed = false;
        try clickAt(&h, row.col + 3, row.row);
        try std.testing.expectEqual(available, h.state.review_line != null);
        try std.testing.expectEqual(available, h.state.immediate_render_needed);
    }
}

test "settings overlay retains the same coordinates across a first draft, subpages and conversation" {
    const gpa = std.testing.allocator;
    for ([_][2]u16{ .{ 36, 12 }, .{ 58, 18 }, .{ 80, 24 }, .{ 120, 32 }, .{ 152, 40 } }) |size| {
        var h = try Harness.init(gpa, std.testing.io, size[0], size[1]);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        try state_mod.insertSanitizedText(gpa, &h.state, "abc测试");
        h.state.cursor = 2;
        try h.render();
        const caret = h.vx.screen.cursor;
        const toggle = vaxis.Key{ .codepoint = 'p', .mods = .{ .ctrl = true } };
        try press(&h, toggle);
        try h.render();
        const original = h.state.modal_rect;
        try std.testing.expect(original.active);
        try std.testing.expectEqual(size[0], original.x0 + original.x1);
        try std.testing.expectEqual(size[1], original.y0 + original.y1);
        for ([_]u21{ 'a', vaxis.Key.enter, vaxis.Key.down, vaxis.Key.escape, 't', vaxis.Key.escape }) |key| {
            try press(&h, .{ .codepoint = key });
            try h.render();
            try std.testing.expectEqual(original, h.state.modal_rect);
        }
        try press(&h, toggle);
        try h.render();
        try std.testing.expectEqual(caret, h.vx.screen.cursor);
        try std.testing.expectEqualStrings("abc测试", h.state.composer.items);
        for (0..24) |_| try h.state.md.appendUserMessage(gpa, "long thread");
        try h.render();
        const scroll = h.state.timeline_vp.scroll_offset;
        const body = h.state.last_body_rows;
        try press(&h, toggle);
        try h.render();
        try std.testing.expectEqual(original, h.state.modal_rect);
        try std.testing.expectEqual(scroll, h.state.timeline_vp.scroll_offset);
        try std.testing.expectEqual(body, h.state.last_body_rows);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
        try std.testing.expectEqual(scroll, h.state.timeline_vp.scroll_offset);
        try std.testing.expectEqual(@as(usize, 2), h.state.cursor);
    }
}

test "discoverability: every setting, action and timeline option has a searchable entry in both languages" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 100, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    for (0..2) |locale| {
        h.state.panel.fieldPtr(.language).selected_opt = locale;
        for (state_mod.discoverable, 0..) |entry, i| {
            for ([_][]const u8{ entry.shortcut, entry.name, entry.label(h.state.language()) }) |q| {
                try state_mod.insertSanitizedText(h.alloc, &h.state, "/");
                try state_mod.insertSanitizedText(h.alloc, &h.state, q);
                const menu = state_mod.CommandMenu.collect(&h.state);
                for (menu.items[0..menu.len]) |item| {
                    if (item.action == .shortcut and item.action.shortcut == i) break;
                } else return error.UnreachableShortcut;
                h.state.clearComposerDraft(h.alloc);
            }
        }
        for (settings_fields) |id| {
            try state_mod.insertSanitizedText(h.alloc, &h.state, "/");
            try state_mod.insertSanitizedText(h.alloc, &h.state, render.settingLabel(h.state.language(), id));
            const menu = state_mod.CommandMenu.collect(&h.state);
            for (menu.items[0..menu.len]) |item| {
                if (item.action == .setting and item.action.setting == id) break;
                if (item.action == .builtin and item.action.builtin == switch (id) {
                    .view => @as(@TypeOf(item.action.builtin), .timeline),
                    .effort => .thinking,
                    .model => .model,
                    .provider => .provider,
                    .permission_mode => .permissions,
                    .theme => .theme,
                    else => continue,
                }) break;
            } else return error.UnreachableSetting;
            h.state.clearComposerDraft(h.alloc);
        }
        for (state_mod.timeline_options, 0..) |entry, i| {
            try state_mod.insertSanitizedText(h.alloc, &h.state, "/");
            try state_mod.insertSanitizedText(h.alloc, &h.state, if (h.state.language() == .zh) entry.zh else entry.en);
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try std.testing.expect(h.state.panel.timeline_nested);
            try std.testing.expectEqual(i + 1, h.state.panel.timeline_vp.selected);
            try press(&h, .{ .codepoint = vaxis.Key.escape });
            h.state.clearComposerDraft(h.alloc);
        }
    }
}

test "search intent never sends on first Enter, exact command closes cleanly and locked reasoning cannot preview" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 86, 24);
    defer h.deinit();
    h.state.focus_layout = true;
    for ([_][]const u8{ "/Ctrl+P 9", "/无法 匹配", "/help/provider/help" }) |q| {
        try state_mod.insertSanitizedText(h.alloc, &h.state, q);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(h.state.unknown_slash_confirm_hash != 0);
        try std.testing.expectEqualStrings(q, h.state.composer.items);
        try std.testing.expect(h.state.req_turn_send == null and h.state.queue.items.items.len == 0);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqualStrings("", h.state.notice());
        try std.testing.expectEqual(0, h.state.composer.items.len);
    }
    try state_mod.insertSanitizedText(h.alloc, &h.state, "/Ctrl+P 9");
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try state_mod.insertSanitizedText(h.alloc, &h.state, "x");
    try std.testing.expectEqualStrings("", h.state.notice());
    try std.testing.expectEqual(0, h.state.unknown_slash_confirm_hash);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    h.state.setNotice("a newer notification");
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(h.state.unknown_slash_confirm_hash != 0 and h.state.req_turn_send == null);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try state_mod.insertSanitizedText(h.alloc, &h.state, "/help");
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect(try h.screenHas("引用文件或技能"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(0, h.state.composer.items.len);
    h.state.active_supports_reasoning = false;
    for ([_][]const u8{ "/thinking", "/thinking ", "/thinking high" }) |q| {
        try state_mod.insertSanitizedText(h.alloc, &h.state, q);
        try std.testing.expect(!state_mod.isSlashArgPopupOpen(&h.state));
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expectEqualStrings("当前模型的思考强度不可调整", h.state.notice());
        try std.testing.expectEqual(0, h.state.composer.items.len);
    }
}

test "settings: narrow windows reveal the timeline layout and theme preview keys" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 42, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.panel.openTab(.config);
    for (0..2) |locale| {
        h.state.panel.fieldPtr(.language).selected_opt = locale;
        const lang = h.state.language();
        for ([_]u16{ 32, 42, 120 }) |cols| {
            try h.vx.resize(h.alloc, &h.out.writer, .{ .rows = 32, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
            h.state.panel.selectConfig(.theme);
            try h.render();
            try std.testing.expect(try h.screenHas(lang.text("Enter Preview", "Enter 预览")));
            h.state.panel.selectConfig(.view);
            try h.render();
            try std.testing.expect(try h.screenHas(if (cols == 120) lang.text("Enter Width & layout", "Enter 宽度与布局") else lang.text("Enter Layout", "Enter 布局")));
        }
    }
}

test "timeline: every entry opens the same cancellable page and a narrow screen shows fold changes" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 38, 11);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    const before = h.state.timeline_prefs;
    for ([_][]const u8{ "/timeline", "/timeline ", "/Ctrl+P 6", "/宽度" }) |q| {
        try state_mod.insertSanitizedText(h.alloc, &h.state, q);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expect(h.state.panel.timeline_nested and try h.screenHas("时间线宽度"));
        if (h.state.panel.timeline_vp.selected == 0) {
            try press(&h, .{ .codepoint = vaxis.Key.down });
            try press(&h, .{ .codepoint = vaxis.Key.down });
        }
        try press(&h, .{ .codepoint = vaxis.Key.right });
        try std.testing.expect(before.width != h.state.timeline_prefs.width);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expectEqualDeep(before, h.state.timeline_prefs);
        h.state.clearComposerDraft(h.alloc);
    }
    try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = '6' });
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try press(&h, .{ .codepoint = ' ' });
    try press(&h, .{ .codepoint = vaxis.Key.down });
    try h.render();
    const p = try locate(&h, "终端命令");
    try press(&h, .{ .codepoint = 'f' });
    try h.render();
    try std.testing.expectEqual(p, try locate(&h, "终端命令"));
    try std.testing.expect(try h.screenHas("[ ]"));
    try std.testing.expect(try h.screenHas("f折"));
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualDeep(before, h.state.timeline_prefs);
}

test "mouse: reference hint inserts a mention, and approval, question and rewind selections never submit" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 110, 34);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.render();
    const ref = try locate(&h, "@ 引用");
    try clickAt(&h, ref.col, ref.row);
    try std.testing.expectEqualStrings("@", h.state.composer.items);
    h.state.clearComposerDraft(h.alloc);
    h.state.pending_approval = .{ .approval_id = 32 };
    try h.render();
    const allow = try locate(&h, "本次会话允许");
    try modalClick(&h, allow);
    try std.testing.expectEqual(1, h.state.pending_approval.?.selected_opt);
    try std.testing.expect(h.state.pending_approval.?.submit_state == .pending);
    h.state.pending_approval = null;
    h.state.pending_question = .{};
    for ([_][]const u8{ "a-111", "b-222" }) |opt| try h.state.pending_question.?.options.append(h.alloc, try h.alloc.dupe(u8, opt));
    try h.render();
    try modalClick(&h, try locate(&h, "b-222"));
    try std.testing.expectEqual(1, h.state.pending_question.?.selected_idx);
    try std.testing.expect(h.state.pending_question.?.submit_state == .pending);
    h.state.pending_question.?.deinit(h.alloc);
    h.state.pending_question = null;
    h.state.rewind_panel_open = true;
    for ([_][]const u8{ "first-example", "second-example", "third-example" }, 1..) |str, i| try h.state.rewind_turns.append(h.alloc, .{ .prompt = try h.alloc.dupe(u8, str), .turn_idx = @intCast(i) });
    h.state.rewind_vp.total_items = 3;
    try h.render();
    try modalClick(&h, try locate(&h, "second-example"));
    try std.testing.expectEqual(1, h.state.rewind_vp.selected);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect(try h.screenHas("确认回退"));
    try std.testing.expect(h.state.req_session_rewind == null);
}

fn modalClick(h: *Harness, p: ScreenPoint) !void {
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| try input.handleMouseEventWithClient(h.alloc, &h.vx, &h.client, &h.state, .{ .col = @intCast(p.col), .row = @intCast(p.row), .mods = .{}, .button = .left, .type = kind });
}

test "workbench: compatibility keys, mouse timeline apply and provider selection use visible paths" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 110, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.io_opt = std.testing.io;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    const tab_ids = [_]@TypeOf(h.state.panel.tab){ .config, .context, .jobs, .status, .help, .timeline };
    for (tab_ids, 0..) |tab, i| {
        h.state.panel.openTab(.config);
        try press(&h, .{ .codepoint = @intCast('1' + i) });
        try std.testing.expectEqual(tab, h.state.panel.tab);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try h.alloc.print(".zig-cache/tmp/{s}/prefs.json", .{tmp.sub_path});
    defer h.alloc.free(path);
    h.state.setTimelinePrefsPath(path);
    try h.render();
    const width = try locate(&h, "时间线宽度");
    try clickAt(&h, width.col, width.row);
    try h.render();
    try std.testing.expectEqual(theme.TimelineWidth.wide, h.state.timeline_prefs.width);
    const apply = try locate(&h, "Enter 应用");
    try clickAt(&h, apply.col, apply.row);
    try std.testing.expect(h.state.panel.tab == .config and !h.state.timeline_prefs_dirty);
    try std.testing.expectEqualStrings("Saved", h.state.timelineSource());
    h.state.provider_setup = .choice;
    try h.render();
    try modalClick(&h, try locate(&h, "api.deepseek.com"));
    try std.testing.expectEqual(1, h.state.connection.preset);
    try std.testing.expect(h.state.provider_setup == .choice);
}

test "outcome review: select another ID, invalidate stale confirmation, never reuse another note" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 100, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    for ([_][]const u8{ "alpha-call", "beta-call" }) |id| try h.state.unknown_calls.append(h.alloc, try h.alloc.dupe(u8, id));
    try state_mod.insertSanitizedText(h.alloc, &h.state, "/reconcile beta-call observed");
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expectEqual(1, h.state.reconcile_review.?.index);
    try std.testing.expect(try h.screenHas("observed"));
    try modalClick(&h, try locate(&h, "alpha-call"));
    try std.testing.expectEqual(0, h.state.reconcile_review.?.index);
    try std.testing.expect(h.state.reconcile_review.?.note.len == 0);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expect(h.state.reconcile_review.?.presented);
    h.state.clearUnknownCalls(h.alloc);
    try press(&h, .{ .codepoint = 'y' });
    try std.testing.expect(h.state.reconcile_review == null and h.state.req_outcome_reconcile == null);
}

test "explicit rewind parameters require a matching target and confirmation" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 100, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    const turns = try std.json.parseFromSlice(std.json.Value, h.alloc,
        \\{"turns":[{"turn_idx":1,"prompt":"A"},{"turn_idx":2,"prompt":"B"}]}
    , .{});
    defer turns.deinit();
    for ([_][]const u8{ "/rewind 1", "/rewind 1 --files", "/rewind 77" }, 0..) |q, i| {
        try state_mod.insertSanitizedText(h.alloc, &h.state, q);
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try rpc.applySessionTurnsPayload(h.alloc, &h.state, turns.value.object);
        try std.testing.expect(h.state.req_session_rewind == null);
        if (i == 0) try std.testing.expect(h.state.rewind_step == .confirm_chat);
        if (i == 1) try std.testing.expect(h.state.rewind_step == .pick_mode and h.state.rewind_scope == 2);
        if (i == 2) try std.testing.expect(!h.state.rewind_panel_open);
        h.state.rewind_panel_open = false;
    }
}

test "Agents sidebar tree renders in both workbench and classic modes when wide" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |focus_mode| {
        var h = try Harness.init(gpa, std.testing.io, 128, 34);
        defer h.deinit();
        h.state.focus_layout = focus_mode;
        h.state.chrome.sidebar_hidden = false;
        h.state.setRootSessionId("root-main");
        try h.state.md.appendUserMessage(gpa, "Spawn tree check");
        try h.state.upsertSubagent(gpa, .{
            .session_id = "sub-1",
            .parent_session_id = "root-main",
            .role = "coder",
            .objective = "Implement sidebar",
            .status = .running,
            .steps = 3,
        });
        try h.state.upsertSubagent(gpa, .{
            .session_id = "sub-2",
            .parent_session_id = "root-main",
            .role = "verifier",
            .objective = "Run checks",
            .status = .completed,
            .steps = 2,
        });
        try h.render();
        if (focus_mode) {
            _ = try locate(&h, h.state.language().text("Agents", "子代理"));
        } else {
            _ = try locate(&h, "AGENTS");
        }
        _ = try locate(&h, "root");
        _ = try locate(&h, "coder");
        _ = try locate(&h, "verifier");
        _ = try locate(&h, "3s");
    }
}

// ════════════════ UX audit scenes (metrics harness) ════════════════

const UxScene = enum { welcome, chat, slash, at_ref, settings, usage, status, help, timeline, timeline_edit, approval, subagent_approval, question, failed, picker, sidebar, todos, subagents, agents, child_view, reconcile, setup_choice, setup_address, setup_failed };

fn uxType(h: *Harness, text: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| try press(h, .{ .codepoint = cp });
}

fn uxEvent(h: *Harness, comptime body: []const u8) !void {
    try event(h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":" ++ body ++ "}");
}

fn uxSetup(h: *Harness, scene: UxScene) !void {
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    switch (scene) {
        .welcome => return,
        // First-run provider setup replaces the welcome card; there is no transcript yet.
        .setup_choice => {
            h.state.connectionStep(.choice);
            h.state.panel.openTab(.config);
            return;
        },
        .setup_address => {
            h.state.connectionStep(.address);
            h.state.panel.openTab(.config);
            return;
        },
        .setup_failed => {
            h.state.connectionStep(.failed);
            h.state.connection.problem = .offline;
            h.state.panel.openTab(.config);
            return;
        },
        else => {},
    }
    try h.state.md.appendUserMessage(h.alloc, "你好，请总结 README 👨‍👩‍👧‍👦 and https://example.com/a/very/long/path/that/never/breaks/anywhere.html");
    try h.state.md.feedText(h.alloc, "# 概览 Overview\n\nzbit 是一个 **高性能** 的 coding agent，支持 `flock` 与 emoji 🚀🔥 混排；URL: https://raw.githubusercontent.com/lll1412/zbit/main/install.sh\n\n| 名称 | Name | 说明 |\n| --- | --- | --- |\n| 内存 | memory | 五层 5-tier |\n\n```zig\nconst x = @as(u32, 0xDEADBEEF); // 这是一个很长很长很长很长很长很长很长很长很长的注释\n```\n");
    switch (scene) {
        .welcome, .chat, .setup_choice, .setup_address, .setup_failed => {},
        .slash => try uxType(h, "/"),
        .at_ref => try uxType(h, "@"),
        .settings => h.state.panel.openTab(.config),
        .usage => h.state.panel.openTab(.context),
        .status => h.state.panel.openTab(.status),
        .help => h.state.panel.openTab(.help),
        .timeline => h.state.panel.openTab(.timeline),
        .timeline_edit => {
            try state_mod.insertSanitizedText(h.alloc, &h.state, "/timeline");
            try press(h, .{ .codepoint = vaxis.Key.enter });
        },
        .subagents => {
            try uxEvent(h, "{\"type\":\"subagent_started\",\"child_session_id\":\"sub-run-1\",\"parent_session_id\":\"root-0\",\"role\":\"coder\",\"objective\":\"排查内存分配与 CJK 对齐 🚀\",\"status\":\"running\"}");
            try uxEvent(h, "{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-run-1\",\"status\":\"running\",\"steps\":3,\"elapsed_ms\":2400}");
            try uxEvent(h, "{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fail-2\",\"parent_session_id\":\"root-0\",\"role\":\"verifier\",\"objective\":\"Run full check\",\"status\":\"failed\",\"steps\":2,\"elapsed_ms\":900,\"summary\":\"check failed on edge case\"}");
        },
        .reconcile => {
            for ([_][]const u8{ "call-write-manifest-01", "call-bash-migrate-02" }) |cid| try h.state.unknown_calls.append(h.alloc, try h.alloc.dupe(u8, cid));
            h.state.reconcile_review = .{ .index = 0, .note = try h.alloc.dupe(u8, "") };
            h.state.panel.openTab(.status);
        },
        .subagent_approval => {
            try uxEvent(h, "{\"type\":\"approval_required\",\"approval_id\":11,\"session_id\":\"sub-run-1\",\"role\":\"coder\",\"tool_name\":\"bash\",\"args_summary\":\"rm -rf ./build && zig build test --summary all -Doptimize=ReleaseSafe 中文参数\"}");
            try uxEvent(h, "{\"type\":\"approval_required\",\"approval_id\":12,\"session_id\":\"sub-fail-2\",\"role\":\"verifier\",\"tool_name\":\"bash\",\"args_summary\":\"git status\"}");
        },
        .approval => try uxEvent(h, "{\"type\":\"approval_required\",\"approval_id\":1,\"tool_name\":\"bash\",\"args_summary\":\"rm -rf ./build && zig build test --summary all -Doptimize=ReleaseSafe 中文参数\"}"),
        .picker => {
            try press(h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
            try press(h, .{ .codepoint = vaxis.Key.enter });
        },
        .sidebar => {
            h.state.chrome.sidebar_hidden = false;
            try uxEvent(h, "{\"type\":\"subagent_started\",\"child_session_id\":\"sub-run-1\",\"parent_session_id\":\"root-0\",\"role\":\"coder\",\"objective\":\"排查内存分配与 CJK 对齐 🚀\",\"status\":\"running\"}");
            try uxEvent(h, "{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-run-1\",\"status\":\"running\",\"steps\":3,\"elapsed_ms\":2400}");
            try uxEvent(h, "{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fail-2\",\"parent_session_id\":\"root-0\",\"role\":\"verifier\",\"objective\":\"Run full check\",\"status\":\"failed\",\"steps\":2,\"elapsed_ms\":900,\"summary\":\"check failed on edge case\"}");
        },
        .agents => {
            h.state.setRootSessionId("root-0");
            try uxEvent(h, "{\"type\":\"subagent_started\",\"child_session_id\":\"sub-run-1\",\"parent_session_id\":\"root-0\",\"role\":\"coder\",\"objective\":\"排查内存分配与 CJK 对齐 🚀\",\"status\":\"running\"}");
            try uxEvent(h, "{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-run-1\",\"status\":\"running\",\"steps\":3,\"elapsed_ms\":2400}");
            try uxEvent(h, "{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fail-2\",\"parent_session_id\":\"root-0\",\"role\":\"verifier\",\"objective\":\"Run full check\",\"status\":\"failed\",\"steps\":2,\"elapsed_ms\":900,\"summary\":\"check failed on edge case\"}");
            h.state.agents_modal_open = true;
        },
        .child_view => {
            h.state.setRootSessionId("root-0");
            try uxEvent(h, "{\"type\":\"subagent_started\",\"child_session_id\":\"sub-run-1\",\"parent_session_id\":\"root-0\",\"role\":\"coder\",\"objective\":\"排查内存分配与 CJK 对齐 🚀\",\"status\":\"running\"}");
            try uxEvent(h, "{\"type\":\"subagent_updated\",\"child_session_id\":\"sub-run-1\",\"status\":\"running\",\"steps\":3,\"elapsed_ms\":2400}");
            try uxEvent(h, "{\"type\":\"subagent_completed\",\"child_session_id\":\"sub-fail-2\",\"parent_session_id\":\"root-0\",\"role\":\"verifier\",\"objective\":\"Run full check\",\"status\":\"failed\",\"steps\":2,\"elapsed_ms\":900,\"summary\":\"check failed on edge case\"}");
            h.state.agents_modal_open = true;
            h.state.agents_vp.selected = 1;
            try press(h, .{ .codepoint = vaxis.Key.enter });
            try h.state.child_view.md.appendUserMessage(h.alloc, "Inspect allocator invariants");
            try h.state.child_view.md.feedText(h.alloc, "Checking L1 SegmentStore 边界与对齐…\n");
            h.state.child_view.loading = false;
        },
        .todos => try uxEvent(h, "{\"type\":\"todo_updated\",\"items\":[{\"text\":\"write the parser 解析器\",\"status\":\"done\"},{\"text\":\"wire the build\",\"status\":\"in_progress\"},{\"text\":\"ship it\",\"status\":\"pending\"}]}"),
        .failed => try uxEvent(h, "{\"type\":\"done\",\"ok\":false,\"err_msg\":\"ConnectionRefused\"}"),
        .question => try uxEvent(h, "{\"type\":\"question_required\",\"question_id\":\"q1\",\"question\":\"Which database should we use for the 会话存储?\",\"options\":[\"SQLite (single file)\",\"PostgreSQL (需要服务)\",\"Flat files\"]}"),
    }
}

/// One display row as text (wide glyph continuation cells skipped).
fn uxRow(h: *Harness, r: u16) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(h.alloc);
    var col: u16 = 0;
    while (col < h.vx.screen.width) {
        const cell = h.vx.screen.readCell(col, r) orelse {
            col += 1;
            continue;
        };
        try buf.appendSlice(h.alloc, if (cell.char.grapheme.len > 0) cell.char.grapheme else " ");
        col += @max(@as(u16, 1), cell.char.width);
    }
    return buf.toOwnedSlice(h.alloc);
}

fn uxSetLang(h: *Harness, en: bool) void {
    h.state.panel.config_fields[ConfigFieldId.language.idx()].selected_opt = if (en) 1 else 0;
}

/// Kinds of layout defects the scanner counts. Each has a ratchet budget in the tests below.
const UxIssue = enum {
    /// A double-width glyph starts in the last terminal column and would be clipped.
    wide_glyph_at_edge,
    /// Popup, panel or modal footers that show bare key names without their verbs (e.g. `Tab  Enter  Esc`).
    hint_without_verb,
    /// A label column was cut with `…` although the row still holds a value column to its right.
    label_cut_by_column,
    /// An approval prompt hides the tail of the command or path being authorised.
    approval_target_hidden,
    /// A failed turn shows the raw Zig error name (`ConnectionRefused`) outside the `[error]` transcript row.
    raw_error_name,
    /// A provider-setup error sentence is cut with `…` although the panel has a spare row for it.
    setup_message_cut,
    /// The home footer shows `/` and `Ctrl+P` without saying what they do.
    home_keys_unlabeled,
    /// The model picker lost its primary action (`Enter Apply`) to secondary help.
    primary_action_hidden,
    /// A markdown table whose `│` column dividers do not sit above/below the separator's `┼` (CJK, emoji).
    table_misaligned,
    /// The read-only child transcript banner lost its `Esc` return hint to truncation.
    child_banner_cut,
    /// A subagent timeline card dropped its status badge (`failed`/`running`) to secondary telemetry.
    subagent_status_hidden,
    /// The `/reconcile` review panel cut off its safety explanation while spare rows remained.
    reconcile_warning_cut,
    /// A boxed card (`╭…╮`) has a row whose right border is not in the corner's column.
    box_edge_misaligned,
};

const UxScan = struct {
    counts: [std.enums.values(UxIssue).len]u32 = @splat(0),
    detail: std.ArrayList(u8) = .empty,
    /// Table separators inspected; proves the alignment check really saw a table.
    tables_seen: u32 = 0,

    fn deinit(self: *UxScan, gpa: std.mem.Allocator) void {
        self.detail.deinit(gpa);
    }

    fn hit(self: *UxScan, gpa: std.mem.Allocator, issue: UxIssue, scene: UxScene, en: bool, w: u16, h_rows: u16, row: []const u8) !void {
        self.counts[@backingInt(issue)] += 1;
        try self.detail.print(gpa, "  [{s}] {s} {s} {d}x{d}: {s}\n", .{ @tagName(issue), @tagName(scene), if (en) "en" else "zh", w, h_rows, std.mem.trim(u8, row, " ") });
    }

    fn total(self: *const UxScan) u32 {
        var n: u32 = 0;
        for (self.counts) |c| n += c;
        return n;
    }
};

fn uxContains(row: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (std.mem.indexOf(u8, row, n) != null) return true;
    return false;
}

/// A hint pair such as `Esc Close` / `Esc 关闭`: the key followed by a verb.
fn uxHasEscVerb(row: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, row, from, "Esc")) |at| : (from = at + 3) {
        var rest = row[at + 3 ..];
        if (rest.len < 2 or rest[0] != ' ') continue;
        rest = std.mem.trimStart(u8, rest, " ");
        if (rest.len == 0) continue;
        const c = rest[0];
        if (c >= 0xE3 or std.ascii.isAlphabetic(c)) return true; // ASCII or CJK verb.
    }
    return false;
}

fn uxScanScene(h: *Harness, gpa: std.mem.Allocator, scan: *UxScan, scene: UxScene, en: bool) !void {
    const w = h.vx.screen.width;
    const rows = h.vx.screen.height;
    var r: u16 = 0;
    while (r < rows) : (r += 1) {
        // 1. wide glyphs at the right edge
        if (h.vx.screen.readCell(w - 1, r)) |cell| {
            if (cell.char.width >= 2) {
                const text = try uxRow(h, r);
                defer gpa.free(text);
                try scan.hit(gpa, .wide_glyph_at_edge, scene, en, w, rows, text);
            }
        }
    }
    // 2. keys without verbs in the footer of popups and panels
    const needs_hint = switch (scene) {
        .slash, .at_ref, .settings, .usage, .status, .help, .timeline, .timeline_edit, .agents, .child_view, .reconcile => true,
        else => false,
    };
    if (needs_hint) {
        var found = false;
        var last: ?[]u8 = null;
        defer if (last) |l| gpa.free(l);
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            if (uxHasEscVerb(text)) found = true;
            if (last) |l| gpa.free(l);
            last = text;
        }
        if (!found) try scan.hit(gpa, .hint_without_verb, scene, en, w, rows, "(no `Esc <verb>` pair on screen)");
    }
    // 3. cut label with a live neighbour column
    if (scene == .settings or scene == .usage or scene == .status) {
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "…")) |at| {
                const after = std.mem.trimStart(u8, text[at + "…".len ..], " ");
                const gap = text.len - at - "…".len - after.len;
                if (after.len > 0 and gap <= 4 and !std.mem.startsWith(u8, after, "│")) try scan.hit(gpa, .label_cut_by_column, scene, en, w, rows, text);
            }
        }
    }
    // 3b. a failed turn must explain itself in words
    if (scene == .failed) {
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            const in_transcript = uxContains(text, &.{ "[error]", "[错误]" });
            if (!in_transcript and std.mem.indexOf(u8, text, "ConnectionRefused") != null) try scan.hit(gpa, .raw_error_name, scene, en, w, rows, text);
        }
    }
    // 3b1. home footer: `Ctrl+P` is followed by its verb from 40 columns up
    if (scene == .welcome and w >= 40) {
        var found = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (uxContains(text, &.{ "Ctrl+P Settings", "Ctrl+P Menu", "Ctrl+P 设置" })) found = true;
        }
        if (!found) try scan.hit(gpa, .home_keys_unlabeled, scene, en, w, rows, "(`Ctrl+P` has no label)");
    }
    // 3b1b. the setup failure sentence ends in `network.` / `网络。` on screen (it may wrap inside 网络)
    if (scene == .setup_failed and w >= 40) {
        var found = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (uxContains(text, &.{ "network.", "网络。", "络。" })) found = true;
            // CJK rule: no line may start with closing punctuation.
            const inner = std.mem.trimStart(u8, std.mem.trimStart(u8, text, " │"), " ");
            if (std.mem.startsWith(u8, inner, "。")) try scan.hit(gpa, .setup_message_cut, scene, en, w, rows, text);
        }
        if (!found) try scan.hit(gpa, .setup_message_cut, scene, en, w, rows, "(setup failure sentence is cut)");
    }
    // 3b2. the picker's footer keeps `Enter Apply`
    if (scene == .picker) {
        var found = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (uxContains(text, &.{ "Enter Apply", "Enter 应用" })) found = true;
        }
        if (!found) try scan.hit(gpa, .primary_action_hidden, scene, en, w, rows, "(no `Enter Apply` in the picker footer)");
    }
    // 3b3. child-view read-only bottom banner keeps its `Esc` return hint without truncation
    if (scene == .child_view) {
        var banner_ok = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, if (en) "READ-ONLY" else "只读") != null and uxHasEscVerb(text) and std.mem.indexOf(u8, text, "…") == null) {
                banner_ok = true;
            }
        }
        if (!banner_ok) try scan.hit(gpa, .child_banner_cut, scene, en, w, rows, "(child read-only banner cut its Esc return hint)");
    }
    // 3b4. every subagent card row keeps its status badge (`running`, `failed`, ...) visible even at 40 cols
    if (scene == .subagents) {
        var count: usize = 0;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (!uxContains(text, &.{ "coder", "verifier" })) continue;
            count += 1;
            const expected = if (std.mem.indexOf(u8, text, "coder") != null) "running" else "failed";
            if (std.mem.indexOf(u8, text, expected) == null) try scan.hit(gpa, .subagent_status_hidden, scene, en, w, rows, text);
        }
        if (count != 2) try scan.hit(gpa, .subagent_status_hidden, scene, en, w, rows, "missing agent row");
    }
    // 3b5. `/reconcile` wraps its safety explanation so the tail of "without rerunning the tool." stays visible
    if (scene == .reconcile and w >= 40) {
        var saw_safety = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (uxContains(text, &.{ "the tool.", "不会重试工具。" })) saw_safety = true;
        }
        if (!saw_safety) try scan.hit(gpa, .reconcile_warning_cut, scene, en, w, rows, "(reconcile safety warning truncated)");
    }
    // 3b6. `/timeline` nested footer never leaves a bare `↑↓` without a verb
    if (scene == .timeline_edit) {
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "↑↓      ") != null) try scan.hit(gpa, .hint_without_verb, scene, en, w, rows, text);
        }
    }
    // 3c0. table column dividers line up with the separator's crossings, wide glyphs included
    if (scene == .chat) {
        r = 1;
        while (r + 1 < rows) : (r += 1) {
            var cross: [8]u16 = undefined;
            var n: usize = 0;
            var c: u16 = 0;
            while (c < w) : (c += 1) {
                const g = (h.vx.screen.readCell(c, r) orelse continue).char.grapheme;
                if (std.mem.eql(u8, g, "┼") and n < cross.len) {
                    cross[n] = c;
                    n += 1;
                }
            }
            if (n == 0) continue;
            scan.tables_seen += 1;
            for ([_]u16{ r - 1, r + 1 }) |rr| {
                var m: usize = 0;
                var ok = true;
                c = 0;
                while (c < w) : (c += 1) {
                    const g = (h.vx.screen.readCell(c, rr) orelse continue).char.grapheme;
                    if (!std.mem.eql(u8, g, "│")) continue;
                    if (m >= n or cross[m] != c) ok = false;
                    m += 1;
                }
                if (!ok or m != n) {
                    const text = try uxRow(h, rr);
                    defer gpa.free(text);
                    try scan.hit(gpa, .table_misaligned, scene, en, w, rows, text);
                }
            }
        }
    }
    // 3c. box edges: every row between `╭…╮` and `╰` keeps its right border in the corner's column
    {
        r = 0;
        while (r < rows) : (r += 1) {
            var c: u16 = 0;
            while (c < w) : (c += 1) {
                const left = h.vx.screen.readCell(c, r) orelse continue;
                if (!std.mem.eql(u8, left.char.grapheme, "╭")) continue;
                var c2 = c + 1;
                while (c2 < w) : (c2 += 1) {
                    const g = (h.vx.screen.readCell(c2, r) orelse continue).char.grapheme;
                    if (std.mem.eql(u8, g, "╮")) break;
                } else continue;
                var rr = r + 1;
                while (rr < rows) : (rr += 1) {
                    const l = (h.vx.screen.readCell(c, rr) orelse break).char.grapheme;
                    if (std.mem.eql(u8, l, "╰")) break;
                    if (!(std.mem.eql(u8, l, "│") or std.mem.eql(u8, l, "├"))) break;
                    const rg = (h.vx.screen.readCell(c2, rr) orelse break).char.grapheme;
                    if (!(std.mem.eql(u8, rg, "│") or std.mem.eql(u8, rg, "┤"))) {
                        const text = try uxRow(h, rr);
                        defer gpa.free(text);
                        try scan.hit(gpa, .box_edge_misaligned, scene, en, w, rows, text);
                    }
                }
            }
        }
    }
    // 4. approval target must be fully visible somewhere on the screen
    if (scene == .approval or scene == .subagent_approval) {
        var all = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "ReleaseSafe") != null) all = true;
        }
        var tail = false;
        r = 0;
        while (r < rows) : (r += 1) {
            const text = try uxRow(h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "中文参数") != null) tail = true;
        }
        // 40 columns cannot hold the whole command in the rows a 24-line terminal leaves; the cut is marked with `…`.
        if (w >= 60 and (!all or !tail)) try scan.hit(gpa, .approval_target_hidden, scene, en, w, rows, "(command tail not visible)");
    }
}

/// Set `ZBIT_UX_SNAPSHOT_DIR=/abs/dir` to write every scanned English screen as plain text.
fn uxSnapshot(h: *Harness, gpa: std.mem.Allocator, scene: []const u8) !void {
    const dir = std.testing.environ.getPosix("ZBIT_UX_SNAPSHOT_DIR") orelse return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var r: u16 = 0;
    while (r < h.vx.screen.height) : (r += 1) {
        const row = try uxRow(h, r);
        defer gpa.free(row);
        try out.appendSlice(gpa, std.mem.trimEnd(u8, row, " "));
        try out.append(gpa, '\n');
    }
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(std.testing.io, dir);
    const name = try gpa.print("{s}/{s}.{d}x{d}.txt", .{ dir, scene, h.vx.screen.width, h.vx.screen.height });
    defer gpa.free(name);
    try cwd.writeFile(std.testing.io, .{ .sub_path = name, .data = out.items });
}

const ux_scenes = [_]UxScene{ .welcome, .chat, .slash, .at_ref, .settings, .usage, .status, .help, .timeline, .timeline_edit, .approval, .subagent_approval, .question, .failed, .picker, .sidebar, .todos, .subagents, .agents, .child_view, .reconcile, .setup_choice, .setup_address, .setup_failed };
const ux_sizes = [_][2]u16{ .{ 40, 24 }, .{ 60, 24 }, .{ 80, 24 }, .{ 100, 30 }, .{ 120, 40 }, .{ 160, 50 } };

fn uxRunScan(gpa: std.mem.Allocator, scan: *UxScan) !void {
    for (ux_scenes) |scene| {
        for ([_]bool{ true, false }) |en| {
            for (ux_sizes) |sz| {
                var h = try Harness.init(gpa, std.testing.io, sz[0], sz[1]);
                defer h.deinit();
                uxSetLang(&h, en);
                try uxSetup(&h, scene);
                try h.render();
                try uxScanScene(&h, gpa, scan, scene, en);
                if (en) try uxSnapshot(&h, gpa, @tagName(scene));
            }
        }
    }
}

test "UX metrics: layout scan over 11 scenes x 6 sizes x 2 languages" {
    const gpa = std.testing.allocator;
    var scan: UxScan = .{};
    defer scan.deinit(gpa);
    try uxRunScan(gpa, &scan);
    // Ratchet: lower a budget whenever a defect class is fixed; never raise one.
    const budget = std.EnumArray(UxIssue, u32).init(.{
        .wide_glyph_at_edge = 0,
        .hint_without_verb = 0,
        .label_cut_by_column = 0,
        .approval_target_hidden = 0,
        .raw_error_name = 0,
        .box_edge_misaligned = 0,
        .primary_action_hidden = 0,
        .home_keys_unlabeled = 0,
        .setup_message_cut = 0,
        .table_misaligned = 0,
        .child_banner_cut = 0,
        .subagent_status_hidden = 0,
        .reconcile_warning_cut = 0,
    });
    var over = false;
    for (std.enums.values(UxIssue)) |k| {
        if (scan.counts[@backingInt(k)] > budget.get(k)) over = true;
    }
    if (over or scan.total() > 0) std.debug.print("\nUX-SCAN total={d} (budget {d})\n{s}", .{ scan.total(), budget.get(.wide_glyph_at_edge) + budget.get(.hint_without_verb) + budget.get(.label_cut_by_column) + budget.get(.approval_target_hidden) + budget.get(.raw_error_name) + budget.get(.box_edge_misaligned) + budget.get(.primary_action_hidden) + budget.get(.home_keys_unlabeled) + budget.get(.setup_message_cut) + budget.get(.table_misaligned) + budget.get(.child_banner_cut) + budget.get(.subagent_status_hidden) + budget.get(.reconcile_warning_cut), scan.detail.items });
    for (std.enums.values(UxIssue)) |k| try std.testing.expect(scan.counts[@backingInt(k)] <= budget.get(k));
}

// ════════════════ UX metric: WCAG contrast over every shipped fg/bg pair ════════════════

const ContrastReport = struct {
    pairs: u32 = 0,
    below_aa: u32 = 0,
    min_ratio: f64 = 21.0,
    detail: std.ArrayList(u8) = .empty,
};

/// Check text after the same terminal conversion used to present the frame.
/// `canvas` is the real terminal background when the theme leaves the canvas to the terminal.
fn contrastOf(gpa: std.mem.Allocator, rep: *ContrastReport, name: []const u8, t: theme.ThemeTokens, canvas: [3]u8) !void {
    const fgs = .{ "fg_primary", "fg_secondary", "fg_muted", "fg_subtle_text", "accent", "accent_alt", "link", "ok", "warn", "err", "code_keyword", "code_string", "code_number", "code_comment" };
    const bgs = .{ "bg_canvas", "bg_input", "selection_bg", "bg_overlay", "bg_surface", "bg_card", "bg_card_header" };
    inline for (fgs) |fgn| {
        inline for (bgs) |bgn| {
            const fg = @field(t, fgn);
            var bg_rgb: ?[3]u8 = null;
            switch (@field(t, bgn)) {
                .rgb => |v| bg_rgb = v,
                .default => if (std.mem.eql(u8, bgn, "bg_canvas") or std.mem.eql(u8, bgn, "bg_overlay")) {
                    bg_rgb = canvas;
                },
                else => {},
            }
            if (fg == .rgb and bg_rgb != null) {
                const ratio = theme.contrastRatio(fg.rgb, bg_rgb.?);
                rep.pairs += 1;
                rep.min_ratio = @min(rep.min_ratio, ratio);
                if (ratio < theme.min_contrast) {
                    rep.below_aa += 1;
                    try rep.detail.print(gpa, "  {s}: {s} on {s} = {d:.2}\n", .{ name, fgn, bgn, ratio });
                }
            }
        }
    }
    // Semantic soft surfaces (`bg_err_soft`, `bg_warn_soft`, `bg_ok_soft`, `bg_accent_soft`) and
    // overlay card headers (`bg_card_header`) used by subagent cards, read-only badges, pills and modals.
    const SoftPair = struct { fg: []const u8, bg: []const u8 };
    const soft_pairs = [_]SoftPair{
        .{ .fg = "fg_primary", .bg = "bg_diff_add_word" },
        .{ .fg = "fg_primary", .bg = "bg_diff_del_word" },
        .{ .fg = "fg_primary", .bg = "bg_diff_add" },
        .{ .fg = "fg_primary", .bg = "bg_diff_del" },
        .{ .fg = "ok", .bg = "bg_diff_add" },
        .{ .fg = "err", .bg = "bg_diff_del" },
        .{ .fg = "fg_primary", .bg = "bg_err_soft" },
        .{ .fg = "fg_secondary", .bg = "bg_err_soft" },
        .{ .fg = "fg_muted", .bg = "bg_err_soft" },
        .{ .fg = "accent", .bg = "bg_err_soft" },
        .{ .fg = "accent_alt", .bg = "bg_err_soft" },
        .{ .fg = "err", .bg = "bg_err_soft" },
        .{ .fg = "fg_primary", .bg = "bg_warn_soft" },
        .{ .fg = "warn", .bg = "bg_warn_soft" },
        .{ .fg = "fg_primary", .bg = "bg_ok_soft" },
        .{ .fg = "ok", .bg = "bg_ok_soft" },
        .{ .fg = "fg_primary", .bg = "bg_accent_soft" },
        .{ .fg = "accent", .bg = "bg_accent_soft" },
    };
    const ov = t.forOverlay();
    inline for (soft_pairs) |sp| {
        const fg = @field(t, sp.fg);
        const bg = @field(t, sp.bg);
        if (fg == .rgb and bg == .rgb) {
            const ratio = theme.contrastRatio(fg.rgb, bg.rgb);
            rep.pairs += 1;
            rep.min_ratio = @min(rep.min_ratio, ratio);
            if (ratio < theme.min_contrast) {
                rep.below_aa += 1;
                try rep.detail.print(gpa, "  {s}: {s} on {s} = {d:.2}\n", .{ name, sp.fg, sp.bg, ratio });
            }
        }
    }
    inline for (.{ "fg_primary", "fg_secondary", "fg_muted", "accent", "accent_alt", "ok", "warn", "err" }) |fgn| {
        const fg = @field(ov, fgn);
        const bg = ov.bg_card_header;
        if (fg == .rgb and bg == .rgb) {
            const ratio = theme.contrastRatio(fg.rgb, bg.rgb);
            rep.pairs += 1;
            rep.min_ratio = @min(rep.min_ratio, ratio);
            if (ratio < theme.min_contrast) {
                rep.below_aa += 1;
                try rep.detail.print(gpa, "  {s}(overlay): {s} on bg_card_header = {d:.2}\n", .{ name, fgn, ratio });
            }
        }
    }
}

// Resolve the xterm cube and grey ramp after the renderer quantizes both sides
// of each pair. ANSI slots 0–15 are user-defined and cannot be checked here.
fn xtermRgb(color: vaxis.Color) [3]u8 {
    const i = theme.indexedColor(color).index;
    std.debug.assert(i >= 16);
    if (i >= 232) return @splat(8 + 10 * (i - 232));
    const cube = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const n = i - 16;
    return .{ cube[n / 36], cube[(n / 6) % 6], cube[n % 6] };
}

fn checkPalette(rep: *ContrastReport, state: *state_mod.TuiAppState, mode: theme.ThemeMode, terminal: ?[3]u8) !void {
    var t = state.tokensFor(mode);
    if (state.indexed_colors) {
        inline for (@typeInfo(theme.ThemeTokens).@"struct".field_names) |name| {
            const field = &@field(t, name);
            if (@TypeOf(field.*) == vaxis.Color and field.* == .rgb) field.* = .{ .rgb = xtermRgb(field.*) };
        }
    }
    var buf: [80]u8 = undefined;
    const label = try std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{
        @tagName(mode), if (state.focus_layout) "workbench" else "classic", if (state.indexed_colors) "256" else "rgb",
    });
    try contrastOf(std.testing.allocator, rep, label, t, terminal orelse t.bg_canvas.rgb);
    if (mode != .system) {
        try std.testing.expect(!t.bg_canvas.eql(t.bg_input));
        try std.testing.expect(t.ok.rgb[1] > t.ok.rgb[0]);
        try std.testing.expect(t.err.rgb[0] > t.err.rgb[1]);
        if (state.focus_layout) {
            try std.testing.expect(!t.bg_overlay.eql(t.bg_backdrop));
            try std.testing.expect(!t.bg_overlay.eql(t.selection_bg));
        } else try std.testing.expect(!t.bg_card.eql(t.selection_bg));
    }
}

test "palette contract: all terminal text pairs survive layout and xterm-256 conversion" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    var rep: ContrastReport = .{};
    defer rep.detail.deinit(std.testing.allocator);
    for ([_]bool{ true, false }) |focus| {
        h.state.focus_layout = focus;
        for ([_]bool{ false, true }) |indexed| {
            h.state.indexed_colors = indexed;
            for (h.state.panel.field(.theme).options) |name| {
                const mode = theme.ThemeMode.fromStr(name).?;
                if (mode != .system) {
                    try checkPalette(&rep, &h.state, mode, null);
                    continue;
                }
                for ([_]u24{ 0, 0x1E1E2E, 0x2E3440, 0xFFFFFF, 0xF8F8F8, 0xFAF7F2, 0x707070, 0x757575, 0x767676, 0x7A7A7A, 0x808080 }) |value| {
                    const bg = vaxis.Color.rgbFromUint(value).rgb;
                    h.state.chrome.system_bg = bg;
                    h.state.chrome.system_light = theme.isLightBackground(bg);
                    h.state.refreshSystemTokensCache();
                    try checkPalette(&rep, &h.state, mode, bg);
                }
            }
        }
    }
    try std.testing.expect(rep.pairs > 0);
    if (rep.below_aa > 0) std.debug.print("\nUX-CONTRAST pairs={d} below_4.5={d} min={d:.2}\n{s}", .{ rep.pairs, rep.below_aa, rep.min_ratio, rep.detail.items });
    try std.testing.expectEqual(0, rep.below_aa);
}

test "palette contract: selection uses the configured surface" {
    for ([_]u24{ 0x2E3440, 0xF8F8F8 }) |value| {
        const bg = vaxis.Color.rgbFromUint(value).rgb;
        const t = theme.systemTokens(theme.isLightBackground(bg), bg);
        try std.testing.expectEqual(t.selection_bg, t.selectionStyle().bg);
        try std.testing.expectEqual(t.fg_primary, t.selectionStyle().fg);
    }
    try std.testing.expect(theme.themeTokens(.no_color).selectionStyle().reverse);
}

// The renderer has already converted the entire frame to terminal colors.
// Check roles independently so a foreground used as a fill also fails.
fn checkFrame(h: *Harness) !void {
    const t = h.state.tokens();
    const fields = @typeInfo(theme.ThemeTokens).@"struct".field_names;
    var ink: [fields.len]vaxis.Color = undefined;
    var fills: [fields.len]vaxis.Color = undefined;
    var inks: usize = 0;
    var backgrounds: usize = 0;
    inline for (fields) |name| {
        const raw = @field(t, name);
        if (@TypeOf(raw) == vaxis.Color) {
            const c = if (h.state.indexed_colors) theme.indexedColor(raw) else raw;
            if (comptime std.mem.startsWith(u8, name, "bg_") or std.mem.eql(u8, name, "selection_bg")) {
                fills[backgrounds] = c;
                backgrounds += 1;
            } else {
                ink[inks] = c;
                inks += 1;
            }
        }
    }
    for (h.vx.screen.buf, 0..) |cell, idx| {
        const st = cell.style;
        const blank = cell.char.grapheme.len == 0 or std.mem.eql(u8, cell.char.grapheme, " ");
        const fg_ok = (blank and st.fg == .default) or for (ink[0..inks]) |c| {
            if (c.eql(st.fg)) break true;
        } else false;
        const bg_ok = for (fills[0..backgrounds]) |c| {
            if (c.eql(st.bg)) break true;
        } else false;
        if (!fg_ok or !bg_ok or (t.mode != .no_color and (st.reverse or st.dim))) {
            std.debug.print("\n{s} indexed={} cell {d} '{s}' fg={any} bg={any}\n", .{ @tagName(t.mode), h.state.indexed_colors, idx, cell.char.grapheme, st.fg, st.bg });
            return error.ColorOutsideTheme;
        }
    }
}

test "palette contract: transcript and settings frames stay inside the resolved theme" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 96, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.shimmer_enabled = false;
    h.state.chrome.sidebar_hidden = true;
    h.state.chrome.system_bg = .{ 46, 52, 64 };
    h.state.refreshSystemTokensCache();
    try h.state.md.appendUserMessage(gpa, "检查入口");
    try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "src/main.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "src/main.zig", false, "ok");
    try h.state.md.feedText(gpa, "## Result\n\n- `src/main.zig`\n\n```zig\nconst n = 3;\n```\n");
    try h.state.md.flushPending(gpa);
    for ([_]bool{ false, true }) |indexed| {
        h.state.indexed_colors = indexed;
        for (std.enums.values(theme.ThemeMode)) |mode| {
            h.state.theme_mode = mode;
            try h.render();
            try checkFrame(&h);
            try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
            try h.render();
            try std.testing.expect(h.state.modal_rect.active);
            try checkFrame(&h);
            try press(&h, .{ .codepoint = vaxis.Key.escape });
            try h.render();
            try std.testing.expect(!h.state.modal_rect.active);
            try checkFrame(&h);
        }
    }
}

// ════════════════ UX metric: visual stability while streaming ════════════════

const StreamStability = struct {
    frames: u32 = 0,
    /// Frames where the composer prompt or the status row moved relative to the previous frame.
    chrome_jumps: u32 = 0,
    /// Frames where an anchor line the user scrolled back to changed its screen row.
    scrollback_drift: u32 = 0,
    /// Frames in which at least 90% of all screen rows changed text (whole-screen repaint).
    full_repaints: u32 = 0,
    max_rows_changed: u16 = 0,
    rows_changed_total: u64 = 0,
};

fn uxRowIndex(h: *Harness, needle: []const u8) !?u16 {
    var r: u16 = h.vx.screen.height;
    while (r > 0) {
        r -= 1;
        const text = try uxRow(h, r);
        defer h.alloc.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return r;
    }
    return null;
}

fn uxStream(gpa: std.mem.Allocator, w: u16, rows: u16, scrolled_back: bool) !StreamStability {
    var h = try Harness.init(gpa, std.testing.io, w, rows);
    defer h.deinit();
    uxSetLang(&h, true);
    h.state.focus_layout = true;
    h.state.chrome.sidebar_hidden = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    try h.state.md.appendUserMessage(gpa, "ANCHOR-LINE stream stability probe");
    var seed: std.ArrayList(u8) = .empty;
    defer seed.deinit(gpa);
    for (0..rows * 2) |i| try seed.print(gpa, "history line {d} 历史记录 with a few words to wrap around the window edge\n", .{i});
    try h.state.md.feedText(gpa, seed.items);
    h.state.is_running = true;
    try h.render();
    if (scrolled_back) {
        for (0..3) |_| try press(&h, .{ .codepoint = vaxis.Key.page_up });
        try h.render();
    }
    const prev_rows = try gpa.alloc([]u8, rows);
    defer {
        for (prev_rows) |r| gpa.free(r);
        gpa.free(prev_rows);
    }
    for (prev_rows, 0..) |*slot, i| slot.* = try uxRow(&h, @intCast(i));
    var m: StreamStability = .{};
    var prev_prompt = try uxRowIndex(&h, "›");
    var prev_status = try uxRowIndex(&h, "tok/s");
    var prev_anchor = try uxRowIndex(&h, "history line");
    for (0..80) |i| {
        var chunk: [96]u8 = undefined;
        const piece = try std.fmt.bufPrint(&chunk, "streamed token {d} 流式输出 words words{s}", .{ i, if (i % 5 == 4) "\n" else " " });
        try h.state.md.feedText(gpa, piece);
        try h.render();
        m.frames += 1;
        var changed: u16 = 0;
        for (prev_rows, 0..) |*slot, ri| {
            const now = try uxRow(&h, @intCast(ri));
            if (!std.mem.eql(u8, now, slot.*)) changed += 1;
            gpa.free(slot.*);
            slot.* = now;
        }
        m.rows_changed_total += changed;
        m.max_rows_changed = @max(m.max_rows_changed, changed);
        if (@as(u32, changed) * 10 >= @as(u32, rows) * 9) m.full_repaints += 1;
        const prompt = try uxRowIndex(&h, "›");
        const status = try uxRowIndex(&h, "tok/s");
        if (prompt != prev_prompt or status != prev_status) m.chrome_jumps += 1;
        prev_prompt = prompt;
        prev_status = status;
        if (scrolled_back) {
            const anchor = try uxRowIndex(&h, "history line");
            if (anchor != prev_anchor) m.scrollback_drift += 1;
            prev_anchor = anchor;
        }
    }
    return m;
}

test "UX metrics: composer and status rows never move while streaming, scrollback does not drift" {
    const gpa = std.testing.allocator;
    for ([_][2]u16{ .{ 40, 24 }, .{ 80, 24 }, .{ 120, 40 } }) |sz| {
        const live = try uxStream(gpa, sz[0], sz[1], false);
        const back = try uxStream(gpa, sz[0], sz[1], true);
        if (live.chrome_jumps != 0 or back.chrome_jumps != 0 or back.scrollback_drift != 0) {
            std.debug.print("\nUX-STREAM {d}x{d} live: frames={d} chrome_jumps={d} full_repaints={d} rows_changed/frame={d:.1} max={d} | scrolled-back: drift={d} chrome_jumps={d} rows_changed/frame={d:.1}\n", .{
                sz[0],                                                                                   sz[1],                 live.frames,           live.chrome_jumps, live.full_repaints,
                @as(f64, @floatFromInt(live.rows_changed_total)) / @as(f64, @floatFromInt(live.frames)), live.max_rows_changed, back.scrollback_drift, back.chrome_jumps, @as(f64, @floatFromInt(back.rows_changed_total)) / @as(f64, @floatFromInt(back.frames)),
            });
        }
        try std.testing.expectEqual(@as(u32, 0), live.chrome_jumps);
        try std.testing.expectEqual(@as(u32, 0), back.chrome_jumps);
        try std.testing.expectEqual(@as(u32, 0), back.scrollback_drift);
    }
}

test "command approval separates scope and command once, including after fullscreen and language changes" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 88, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    uxSetLang(&h, false);
    try uxEvent(&h,
        \\{"type":"approval_required","approval_id":7,"tool_name":"bash","is_escalation":true,
        \\ "args_summary":"[cwd: . -> /work] folder] [extra_write_roots: /tmp/data, /tmp/bin, /tmp/cache] printf demo",
        \\ "reason":"bash requested extra_write_roots: [/tmp/data, /tmp/bin, /tmp/cache]",
        \\ "preview":{"kind":"command","cwd":".","extra_write_roots":["/tmp/data","/tmp/bin","/tmp/cache"],
        \\ "text":"[cwd: .]\n[extra_write_roots: /tmp/data, /tmp/bin, /tmp/cache]\nprintf demo"}}
    );
    for (0..3) |step| {
        try h.render();
        for ([_][]const u8{ "工作目录", ". → /work] folder", "额外写入", "路径 2", "路径 3", "执行命令", "/tmp/data", "/tmp/bin", "/tmp/cache", "printf demo" }) |needle| {
            var count: usize = 0;
            for (0..h.vx.screen.height) |r| {
                const row = try uxRow(&h, @intCast(r));
                defer gpa.free(row);
                count += std.mem.count(u8, row, needle);
            }
            try std.testing.expectEqual(@as(usize, 1), count);
        }
        for ([_][]const u8{ "extra_write_roots", "bash requested", "[cwd:", "$ command", "t 布局", "←→ 平移", "[a]" }) |raw| {
            try std.testing.expect(!try h.screenHas(raw));
        }
        if (step == 1) {
            try std.testing.expect(try h.screenHas("f/Esc 返回"));
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try std.testing.expectEqual(state_mod.ModalSubmitState.pending, h.state.pending_approval.?.submit_state);
            try press(&h, .{ .codepoint = vaxis.Key.escape });
        } else {
            try std.testing.expect(try h.screenHas("仅允许一次"));
            try std.testing.expect(try h.screenHas("拒绝并说明原因"));
            try press(&h, .{ .codepoint = 't' });
            try std.testing.expect(!h.state.approval_preview.split_toggled);
            if (step == 0) try press(&h, .{ .codepoint = 'f' });
        }
    }
    uxSetLang(&h, true);
    try h.render();
    try std.testing.expect(try h.screenHas("Write to"));
    try std.testing.expect(try h.screenHas("Command"));
    try std.testing.expect(!try h.screenHas("额外写入"));
}

test "short approval cards retain scope, command and denial with an explicit full-screen path" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 30, 16);
    defer h.deinit();
    h.state.focus_layout = true;
    uxSetLang(&h, false);
    try h.state.md.appendUserMessage(gpa, "test");
    try uxEvent(&h,
        \\{"type":"approval_required","approval_id":8,"tool_name":"bash","is_escalation":true,
        \\ "preview":{"kind":"command","extra_write_roots":["/data","/bin","/cache","/more","/last"],
        \\ "text":"printf a-very-long-argument"}}
    );
    try h.render();
    for ([_][]const u8{ "额外写入", "执行命令", "printf…", "还有", "f 全屏", "[n] 拒绝" }) |s|
        try std.testing.expect(try h.screenHas(s));
    try press(&h, .{ .codepoint = 'f' });
    try h.render();
    try std.testing.expect(try h.screenHas("/last"));
    try std.testing.expectEqual((try locate(&h, "/last")).row, (try locate(&h, "路径 5")).row);
    try std.testing.expect(try h.screenHas("f/Esc 返回"));
}

test "command preview uses the planned directory even with delimiters and a cut summary" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.md.appendUserMessage(a, "test");
    try uxEvent(&h,
        \\{"type":"approval_required","approval_id":9,"tool_name":"bash",
        \\ "args_summary":"[cwd: . -> /work/demo] folder] printf lon",
        \\ "preview":{"kind":"command","cwd":".","resolved_cwd":"/work/demo] folder","text":"printf long-command"}}
    );
    for (0..2) |i| {
        if (i == 1) try press(&h, .{ .codepoint = 'f' });
        try h.render();
        try std.testing.expect(try h.screenHas(". → /work/demo] folder"));
        try std.testing.expect(try h.screenHas("printf long-command"));
    }
}

test "one or two preview rows still show the shell command" {
    const a = std.testing.allocator;
    for ([_]u16{ 12, 13 }) |height| {
        var h = try Harness.init(a, std.testing.io, 80, height);
        defer h.deinit();
        h.state.focus_layout = true;
        uxSetLang(&h, false);
        try h.state.md.appendUserMessage(a, "test");
        try uxEvent(&h,
            \\{"type":"approval_required","approval_id":9,"tool_name":"bash",
            \\ "preview":{"kind":"command","cwd":"/test","extra_write_roots":["/more"],
            \\ "text":"\n  \n\tprintf very-long-argument-that-wraps-to-a-second-row-of-the-preview-when-narrow"}}
        );
        try h.render();
        try std.testing.expect(try h.screenHas("printf"));
        try std.testing.expect(try h.screenHas("额外写入"));
        h.state.clearAllInteractions(a);
        try uxEvent(&h,
            \\{"type":"approval_required","approval_id":10,"tool_name":"bash","is_escalation":true,
            \\ "reason":"bash requested unrestricted execution outside OS sandbox (sandbox_unrestricted=true)",
            \\ "preview":{"kind":"command","sandbox_unrestricted":true,
            \\ "text":"printf very-long-argument-that-wraps-to-a-second-row-of-the-preview-when-narrow"}}
        );
        try h.render();
        try std.testing.expect(try h.screenHas("printf"));
        try std.testing.expect(try h.screenHas("在系统沙箱外执行"));
        h.state.clearAllInteractions(a);
        try uxEvent(&h,
            \\{"type":"approval_required","approval_id":11,"tool_name":"bash","is_escalation":true,
            \\ "reason":"OS sandbox unavailable; approve unsandboxed one-shot fallback",
            \\ "preview":{"kind":"command","text":"printf very-long-argument-that-wraps-to-a-second-row-of-the-preview-when-narrow"}}
        );
        try h.render();
        try std.testing.expect(try h.screenHas("printf"));
        try std.testing.expect(try h.screenHas("沙箱外执行"));
        try std.testing.expect(try h.screenHas("系统沙箱不可用"));
    }
}

test "short shell approvals put extra write roots ahead of the working directory" {
    const a = std.testing.allocator;
    for ([_]u16{ 14, 15, 16, 17, 18 }) |height| {
        var h = try Harness.init(a, std.testing.io, 80, height);
        defer h.deinit();
        h.state.focus_layout = true;
        uxSetLang(&h, false);
        try h.state.md.appendUserMessage(a, "test");
        try uxEvent(&h,
            \\{"type":"approval_required","approval_id":12,"tool_name":"bash","is_escalation":true,
            \\ "reason":"bash requested extra_write_roots: [/one, /two]",
            \\ "preview":{"kind":"command","cwd":"/test","extra_write_roots":["/one","/two"],"text":"printf demo"}}
        );
        try h.render();
        try std.testing.expect(try h.screenHas("额外写入"));
        try std.testing.expect(try h.screenHas("/one"));
        try std.testing.expect(try h.screenHas("printf demo"));
    }
}

test "approval messages show risks, custom reasons and fallback details without internal labels" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 84, 26);
    defer h.deinit();
    h.state.focus_layout = true;
    uxSetLang(&h, false);
    try uxEvent(&h,
        \\{"type":"approval_required","approval_id":1,"tool_name":"bash","is_escalation":true,
        \\ "reason":"bash requested unrestricted execution outside OS sandbox (sandbox_unrestricted=true)",
        \\ "preview":{"kind":"command","sandbox_unrestricted":true,"text":"[sandbox_unrestricted: true]\nprintf demo","truncated":true}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("在系统沙箱外执行"));
    try std.testing.expect(try h.screenHas("命令预览已截断"));
    try std.testing.expect(!try h.screenHas("sandbox_unrestricted"));
    const Case = struct { tool: []const u8, summary: []const u8, reason: []const u8, shown: []const u8, hidden: []const u8 };
    for ([_]Case{
        .{ .tool = "bash", .summary = "[extra_write_roots: /logs] printf demo", .reason = "bash requested extra_write_roots: [/logs]", .shown = "/logs", .hidden = "extra_write_roots" },
        .{ .tool = "bash", .summary = "printf demo", .reason = "OS sandbox unavailable; approve unsandboxed one-shot fallback", .shown = "系统沙箱不可用", .hidden = "fallback" },
        .{ .tool = "bash", .summary = "printf demo", .reason = "Custom hook policy", .shown = "Custom hook policy", .hidden = "系统沙箱不可用" },
        .{ .tool = "step_checkpoint", .summary = "{}", .reason = "reached step checkpoint; allow (+50 steps) or deny to stop", .shown = "增加 50 步", .hidden = "{}" },
        .{ .tool = "mcp_search", .summary = "{\"query\":\"logs\",\"refresh\":true,\"server\":\"demo\"}", .reason = "discover and refresh MCP server tools", .shown = "demo · 搜索“logs”", .hidden = "refresh" },
        .{ .tool = "job", .summary = "{\"action\":\"kill\",\"job_id\":\"one\"}", .reason = "terminate background job", .shown = "任务 one", .hidden = "job_id" },
        .{ .tool = "job", .summary = "{\"action\":\"kill\",\"job_id\":\"one\",\"other\":true}", .reason = "terminate background job", .shown = "\"other\":true", .hidden = "任务 one" },
    }) |case| {
        h.state.clearAllInteractions(gpa);
        try h.state.enqueueApproval(gpa, state_mod.PendingApproval.init(2, case.tool, case.summary, true, case.reason), null);
        try h.render();
        try std.testing.expect(try h.screenHas(case.shown));
        try std.testing.expect(!try h.screenHas(case.hidden));
    }
}

test "approval target wraps within the rows the terminal leaves and marks a cut with an ellipsis" {
    const gpa = std.testing.allocator;
    for ([_][2]u16{ .{ 40, 24 }, .{ 60, 24 }, .{ 80, 24 } }) |sz| {
        var h = try Harness.init(gpa, std.testing.io, sz[0], sz[1]);
        defer h.deinit();
        uxSetLang(&h, true);
        try uxSetup(&h, .chat);
        var long_cmd: std.ArrayList(u8) = .empty;
        defer long_cmd.deinit(gpa);
        try long_cmd.appendSlice(gpa, "echo");
        for (0..40) |_| try long_cmd.appendSlice(gpa, " segment-of-a-very-long-pipeline");
        const json = try gpa.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"type\":\"approval_required\",\"approval_id\":7,\"tool_name\":\"bash\",\"args_summary\":\"{s}\"}}}}", .{long_cmd.items});
        defer gpa.free(json);
        try event(&h, json);
        try h.render();
        // At most four target rows (two on a 24-line terminal, where the composer must stay visible);
        // the first starts after `Target:`, the rest are indented, and exactly one carries the `…` cut mark.
        const first = try locate(&h, "Target:");
        var rows_with_ellipsis: u32 = 0;
        var r: u16 = first.row;
        while (r < first.row + 4) : (r += 1) {
            const text = try uxRow(&h, r);
            defer gpa.free(text);
            if (std.mem.indexOf(u8, text, "…") != null) rows_with_ellipsis += 1;
        }
        try std.testing.expectEqual(@as(u32, 1), rows_with_ellipsis);
        // The actions, the hint footer and the composer stay on screen.
        _ = try locate(&h, "Allow once");
        _ = try locate(&h, "Esc deny");
        _ = try locate(&h, "Message zbit");
    }
}

test "speed readout ignores samples shorter than a quarter second" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 80, 120 }) |width| {
        var h = try Harness.init(gpa, std.testing.io, width, 24);
        defer h.deinit();
        uxSetLang(&h, true);
        try uxSetup(&h, .chat);
        // 10 tokens at "10000 tok/s" = 1 ms of decoding: not a speed worth printing.
        const turn = h.state.md.currentMetrics().?;
        turn.record(100, 262144, false, null, 10, false, 10000);
        try h.render();
        try std.testing.expect(!(try h.screenHas("10000")));
        // 600 more tokens at 50 tok/s = 12 s; the turn averages 610 / 12.001 = 51 tok/s.
        turn.record(100, 262144, false, null, 600, false, 50);
        try h.render();
        try std.testing.expect(try h.screenHas("51"));
        try std.testing.expect(!(try h.screenHas("10000")));
    }
}

// ════════════════ UX metric: key presses for key tasks ════════════════

const UxKey = struct { cp: u21, mods: vaxis.Key.Modifiers = .{} };

fn uxText(comptime text: []const u8) [text.len]UxKey {
    var out: [text.len]UxKey = undefined;
    for (text, 0..) |c, i| out[i] = .{ .cp = c };
    return out;
}

const UxTask = struct {
    name: []const u8,
    /// Shortest known path from the idle home screen of a session that has a transcript.
    keys: []const UxKey,
    /// Ratchet: lower when a faster path ships; never raise.
    budget: usize,
    done: *const fn (*Harness) bool,
};

const PanelTab = @FieldType(@FieldType(TuiAppState, "panel"), "tab");

fn uxTabIs(comptime tab: PanelTab) *const fn (*Harness) bool {
    return struct {
        fn f(h: *Harness) bool {
            return h.state.panel.open and h.state.panel.tab == tab;
        }
    }.f;
}

fn uxSettled(h: *Harness) bool {
    return h.state.auto_scroll;
}

fn uxModelPickerOpen(h: *Harness) bool {
    return h.state.cfg_picker != null;
}

fn uxDetailsToggled(h: *Harness) bool {
    return h.state.details_expanded;
}

fn uxAgentsOpen(h: *Harness) bool {
    return h.state.agents_modal_open;
}

fn uxPanelClosed(h: *Harness) bool {
    return !h.state.panel.open and !h.state.popup_rect.active;
}

const ux_tasks = [_]UxTask{
    .{ .name = "open settings", .keys = &.{.{ .cp = 'p', .mods = .{ .ctrl = true } }}, .budget = 1, .done = uxTabIs(.config) },
    .{ .name = "open usage (Ctrl+P 2)", .keys = &.{ .{ .cp = 'p', .mods = .{ .ctrl = true } }, .{ .cp = '2' } }, .budget = 2, .done = uxTabIs(.context) },
    .{ .name = "open status (Ctrl+P 4)", .keys = &.{ .{ .cp = 'p', .mods = .{ .ctrl = true } }, .{ .cp = '4' } }, .budget = 2, .done = uxTabIs(.status) },
    .{ .name = "open help (Ctrl+P 5)", .keys = &.{ .{ .cp = 'p', .mods = .{ .ctrl = true } }, .{ .cp = '5' } }, .budget = 2, .done = uxTabIs(.help) },
    .{ .name = "open /agents switcher", .keys = &(uxText("/ag") ++ [_]UxKey{.{ .cp = vaxis.Key.enter }}), .budget = 4, .done = uxAgentsOpen },
    .{ .name = "open help via /help", .keys = &(uxText("/h") ++ [_]UxKey{.{ .cp = vaxis.Key.enter }}), .budget = 3, .done = uxTabIs(.help) },
    .{ .name = "open usage via /context", .keys = &(uxText("/cont") ++ [_]UxKey{.{ .cp = vaxis.Key.enter }}), .budget = 6, .done = uxTabIs(.context) },
    .{ .name = "open status via /status", .keys = &(uxText("/stat") ++ [_]UxKey{.{ .cp = vaxis.Key.enter }}), .budget = 6, .done = uxTabIs(.status) },
    .{ .name = "expand all tool/thinking details", .keys = &.{.{ .cp = 'o', .mods = .{ .ctrl = true } }}, .budget = 1, .done = uxDetailsToggled },
    .{ .name = "open the model picker", .keys = &.{ .{ .cp = 'p', .mods = .{ .ctrl = true } }, .{ .cp = vaxis.Key.enter } }, .budget = 2, .done = uxModelPickerOpen },
    .{ .name = "close the settings panel", .keys = &.{ .{ .cp = 'p', .mods = .{ .ctrl = true } }, .{ .cp = vaxis.Key.escape } }, .budget = 2, .done = uxPanelClosed },
};

test "UX metrics: key presses for key tasks" {
    const gpa = std.testing.allocator;
    var total: usize = 0;
    for (ux_tasks) |task| {
        var h = try Harness.init(gpa, std.testing.io, 100, 30);
        defer h.deinit();
        uxSetLang(&h, true);
        try uxSetup(&h, .chat);
        try h.render();
        for (task.keys) |k| {
            try press(&h, .{ .codepoint = k.cp, .mods = k.mods });
            try h.render();
        }
        const ok = task.done(&h);
        if (!ok or task.keys.len > task.budget) {
            std.debug.print("UX-KEYS {s}: {d} keys (budget {d}) done={}\n", .{ task.name, task.keys.len, task.budget, ok });
        }
        try std.testing.expect(ok);
        try std.testing.expect(task.keys.len <= task.budget);
        total += task.keys.len;
    }
    try std.testing.expectEqual(@as(usize, 31), total);
}

test "reconcile review caps wrapped long actions and reserves rows for confirmation warnings" {
    const gpa = std.testing.allocator;
    var long_cmd: std.ArrayList(u8) = .empty;
    defer long_cmd.deinit(gpa);
    try long_cmd.appendSlice(gpa, "zig build test-all");
    for (0..30) |_| try long_cmd.appendSlice(gpa, " --extra-long-reconcile-flag=segment-value");

    for ([_]bool{ true, false }) |en| {
        for ([_][2]u16{ .{ 40, 24 }, .{ 80, 24 }, .{ 120, 40 } }) |sz| {
            var h = try Harness.init(gpa, std.testing.io, sz[0], sz[1]);
            defer h.deinit();
            uxSetLang(&h, en);
            h.state.focus_layout = true;
            try h.state.md.appendToolStartWithTarget(gpa, "call-long-1", "bash", long_cmd.items);
            for ([_][]const u8{ "call-long-1", "call-next-2" }) |cid| {
                try h.state.unknown_calls.append(gpa, try gpa.dupe(u8, cid));
            }
            h.state.reconcile_review = .{ .index = 0, .note = try gpa.dupe(u8, "manual-audit-note") };
            h.state.panel.openTab(.status);
            try h.render();

            try std.testing.expect(try h.screenHas("…"));
            try std.testing.expect(try h.screenHas(if (en) "confirming" else "实际状态"));
            try std.testing.expect(try h.screenHas(if (en) "rerunning" else "不会重试工具"));
            try std.testing.expect(try h.screenHas("manual-audit-note"));
            try std.testing.expect(try h.screenHas("call-next-2"));
            try std.testing.expect(!h.state.reconcile_review.?.presented);

            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try h.render();
            try std.testing.expect(h.state.reconcile_review.?.confirming);
            try std.testing.expect(h.state.reconcile_review.?.presented);
            try std.testing.expect(try h.screenHas(if (en) "y to record" else "按 y 记录"));
            try std.testing.expect(try h.screenHas("manual-audit-note"));
        }
    }

    // When a cramped viewport clips the multi-row confirmation prompt, `presented` stays false so `y` cannot fire blindly.
    var cramped = try Harness.init(gpa, std.testing.io, 22, 8);
    defer cramped.deinit();
    uxSetLang(&cramped, true);
    cramped.state.focus_layout = true;
    try cramped.state.md.appendToolStartWithTarget(gpa, "call-cramped", "bash", long_cmd.items);
    try cramped.state.unknown_calls.append(gpa, try gpa.dupe(u8, "call-cramped"));
    cramped.state.reconcile_review = .{ .index = 0, .confirming = true, .note = try gpa.dupe(u8, "") };
    cramped.state.panel.openTab(.status);
    try cramped.render();
    try std.testing.expect(!(try cramped.screenHas("record")));
    try std.testing.expect(!cramped.state.reconcile_review.?.presented);
}

test "friendly errors: every mapped name has a short status text and a sentence, in both languages" {
    const names = [_][]const u8{
        "ConnectionRefused", "UnknownHostName",    "ConnectionTimedOut", "ConnectionResetByPeer", "BrokenPipe",
        "EndOfStream",       "HttpBodyReadFailed", "Unauthorized",       "HttpRateLimited",       "HttpServerError",
        "InvalidSseJson",    "SseFrameTooLarge",
    };
    for ([_]theme.Language{ .en, .zh }) |lang| {
        for (names) |name| {
            const f = theme.friendlyError(lang, name) orelse return error.UnmappedError;
            try std.testing.expect(f.short.len > 0 and theme.utf8DisplayWidth(f.short) <= 30);
            try std.testing.expect(f.long.len > 0);
            // Neither text may be the raw identifier.
            try std.testing.expect(std.mem.indexOf(u8, f.short, name) == null and std.mem.indexOf(u8, f.long, name) == null);
        }
        const status = theme.friendlyError(lang, "HttpUnexpectedStatus (422): invalid model parameters").?;
        try std.testing.expectEqual(@as(usize, 0), status.long.len);
        try std.testing.expect(theme.friendlyError(lang, "context overflow") == null);
    }
}

fn expectTurnGap(h: *Harness, before: []const u8, after: []const u8, empty_rows: u16) !void {
    const top = (try locate(h, before)).row;
    try std.testing.expectEqual(top + empty_rows + 1, (try locate(h, after)).row);
    for (top + 1..top + 1 + empty_rows) |y| {
        for (h.state.visible_body_x0..h.state.visible_body_x1) |x| {
            const cell = h.vx.screen.readCell(@intCast(x), @intCast(y)).?;
            try std.testing.expect(std.mem.trim(u8, cell.char.grapheme, " ").len == 0);
        }
    }
}

test "workbench turn spacing follows terminal height across cached, pending and wrapped messages" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 74, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.theme_mode = .light;
    h.state.shimmer_enabled = false;
    const t = h.state.tokens();
    try h.state.md.appendUserMessage(gpa, "first prompt\nsecond line");
    try h.state.md.feedText(gpa, "first answer\n");
    try h.state.md.appendUserMessage(gpa, "follow up");
    h.state.is_running = true;
    try h.render();
    for ([_]u16{ 32, 28, 27, 20, 28, 24, 34 }) |rows| {
        try h.vx.resize(gpa, &h.out.writer, .{ .cols = 74, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        const full = rows >= 28;
        const start = try locate(&h, "first prompt");
        const end = try locate(&h, "second line");
        const next = try locate(&h, "follow up");
        try std.testing.expectEqual(@as(u16, 2), start.row);
        try std.testing.expectEqual(start.row + 1, end.row);
        try expectTurnGap(&h, "second line", "first answer", if (full) 2 else 1);
        try expectTurnGap(&h, "first answer", "follow up", if (full) 3 else 2);
        try expectTurnGap(&h, "follow up", "●", if (full) 2 else 1);
        for ([_]u16{ start.row - 1, end.row + 1, next.row - 1, next.row + 1 }) |y| {
            try std.testing.expectEqual(if (full) t.bg_input else t.bg_canvas, h.vx.screen.readCell(start.col, y).?.style.bg);
        }
        try std.testing.expectEqual(t.bg_canvas, h.vx.screen.readCell(start.col, next.row - 2).?.style.bg);
    }
    const pending = try locate(&h, "●");
    try h.state.md.feedText(gpa, "\nreply");
    try h.render();
    try std.testing.expectEqual(pending.row, (try locate(&h, "reply")).row);
    try h.state.md.feedText(gpa, " complete\n");
    try h.render();
    try std.testing.expectEqual(pending.row, (try locate(&h, "reply complete")).row);
}

test "workbench turn spacing keeps child output tight, bridges detail groups and restores collapsed rows" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 32);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    try h.state.md.appendUserMessage(gpa, "check files");
    try h.state.md.feedThinking(gpa, "find both");
    for ([_][]const u8{ "one.txt", "two.txt" }, [_][]const u8{ "alpha", "beta" }) |name, result| {
        try h.state.md.appendToolStartWithTarget(gpa, name, "read", name);
        try h.state.md.appendToolEndWithTarget(gpa, name, "read", name, false, result);
    }
    try h.state.md.feedText(gpa, "all done\n");
    try h.render();
    const summary = try locate(&h, "已完成 3 步");
    const answer = try locate(&h, "all done");
    for ([_]u16{ 32, 24, 28 }) |rows| {
        try h.vx.resize(gpa, &h.out.writer, .{ .cols = 80, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
        try h.render();
        const mark = try locate(&h, "已完成 3 步");
        h.state.setGlobalDetailFold(.expanded);
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "已完成 3 步"));
        const step: u16 = if (rows >= 28) 2 else 1;
        const one = try locate(&h, "one.txt");
        const two = try locate(&h, "two.txt");
        try std.testing.expectEqual((try locate(&h, "find both")).row + step, one.row);
        try std.testing.expectEqual(one.row + 1, (try locate(&h, "alpha")).row);
        try std.testing.expectEqual(one.row + 1 + step, two.row);
        try std.testing.expectEqual(two.row + 1, (try locate(&h, "beta")).row);
        if (step == 2) {
            try std.testing.expectEqualStrings("│", h.vx.screen.readCell(h.state.visible_body_x0, two.row - 1).?.char.grapheme);
        }
        try expectTurnGap(&h, "beta", "all done", 1);
        h.state.setGlobalDetailFold(.collapsed);
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "已完成 3 步"));
        try expectTurnGap(&h, "已完成 3 步", "all done", 1);
    }
    try std.testing.expectEqual(summary, try locate(&h, "已完成 3 步"));
    try std.testing.expectEqual(answer, try locate(&h, "all done"));
}

test "workbench expanding output taller than the room below it keeps its header visible and restores follow" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |by_click| {
        var h = try Harness.init(gpa, std.testing.io, 80, 20);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.timeline_prefs = TuiAppState.focus_defaults;
        try h.state.md.appendUserMessage(gpa, "first");
        try h.state.md.feedText(gpa, "a\nb\nc\n");
        try h.state.md.appendUserMessage(gpa, "second");
        try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "example.txt");
        try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "example.txt", false, "detail A\nB\nC\nD\nE\nF\nG\nH\nI\nJ");
        try h.state.md.feedText(gpa, "done\n");
        try h.render();
        const target = try locate(&h, "example.txt");
        const answer = try locate(&h, "done");
        for ([_]bool{ true, false }) |expanded| {
            if (by_click) try clickAt(&h, target.col, target.row) else try press(&h, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
            try h.render();
            try std.testing.expectEqual(target, try locate(&h, "example.txt"));
            try std.testing.expectEqual(expanded, try h.screenHas("detail A"));
            if (expanded) {
                try h.render();
                try std.testing.expectEqual(target, try locate(&h, "example.txt"));
            }
        }
        try std.testing.expectEqual(answer, try locate(&h, "done"));
        try std.testing.expect(h.state.auto_scroll);
    }
}

test "workbench closing global details restores the entire viewport with a sticky prompt" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 40, 20);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    try h.state.md.appendUserMessage(gpa, "first");
    try h.state.md.feedThinking(gpa, "inspect");
    try h.state.md.feedText(gpa, "hello\n");
    try h.state.md.appendUserMessage(gpa, "second");
    try h.state.md.feedThinking(gpa, "lookup");
    try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "file.txt");
    try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "file.txt", false, "result");
    try h.state.md.feedText(gpa, "reply\n\n## Title\n- One\n- Two\n");
    try h.render();
    const bottom = try locate(&h, "Two");
    const mark = try locate(&h, "已完成 2 步");
    try std.testing.expect(h.state.timeline_vp.scroll_offset > 0);
    for (0..2) |_| {
        try press(&h, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "已完成 2 步"));
    }
    try std.testing.expectEqual(bottom, try locate(&h, "Two"));
    try std.testing.expect(h.state.auto_scroll);
}

test "workbench turn spacing survives a file summary, streamed whitespace and the next turn" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 86, 35);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    h.state.is_running = true;
    h.state.shimmer_enabled = false;
    try h.state.md.appendUserMessage(gpa, "检查配置");
    try h.state.md.feedThinking(gpa, "核对路径");
    try h.state.md.appendToolStartWithTarget(gpa, "w", "write", "config.zig");
    try h.state.md.appendToolEndWithTarget(gpa, "w", "write", "config.zig", false, "saved");
    try h.state.md.feedText(gpa, "\n\n  \n已保存");
    try h.render();
    try expectTurnGap(&h, "检查配置", "已完成 2 步", 2);
    try expectTurnGap(&h, "已完成 2 步", "已保存", 1);
    try expectTurnGap(&h, "已保存", "• config.zig", 1);
    const answer = try locate(&h, "已保存");
    const summary = try locate(&h, "• config.zig");
    try h.state.md.feedText(gpa, "\n\n \n\n");
    h.state.is_running = false;
    try h.render();
    try std.testing.expectEqual(answer, try locate(&h, "已保存"));
    try std.testing.expectEqual(summary, try locate(&h, "• config.zig"));
    try h.state.md.appendUserMessage(gpa, "下一个问题");
    h.state.is_running = true;
    try h.render();
    try std.testing.expectEqual(summary, try locate(&h, "• config.zig"));
    try expectTurnGap(&h, "• config.zig", "下一个问题", 3);
    const pending = try locate(&h, "●");
    try h.state.md.feedText(gpa, "\n\n");
    try h.render();
    try std.testing.expectEqual(pending, try locate(&h, "●"));
    try h.state.md.feedText(gpa, "直接答复\n\n\n第二段\n\n");
    h.state.is_running = false;
    try h.render();
    try std.testing.expectEqual(pending.row, (try locate(&h, "直接答复")).row);
    try expectTurnGap(&h, "下一个问题", "直接答复", 2);
    try expectTurnGap(&h, "直接答复", "第二段", 1);
    try h.state.md.appendUserMessage(gpa, "第三问");
    try h.render();
    try expectTurnGap(&h, "第二段", "第三问", 3);
}

test "workbench turn spacing at a cached boundary keeps tool blocks apart and code whitespace intact" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 42);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    try h.state.md.appendUserMessage(gpa, "检查入口");
    for (0..15) |_| try h.state.md.feedText(gpa, "内容\n");
    try h.state.md.feedText(gpa, "先查文件\n");
    try h.render();
    try std.testing.expect(h.state.row_cache.stable_valid);
    try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "main.zig");
    try h.render();
    try expectTurnGap(&h, "先查文件", "读取文件", 1);
    try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "main.zig", false, "ok");
    try h.state.md.feedText(gpa, "\n\n## 结果");
    try h.render();
    const title = try locate(&h, "结果");
    try expectTurnGap(&h, "读取文件", "结果", 1);
    try h.state.md.feedText(gpa, "\n\n- 正常\n\n```zig\nalpha\n\nbeta\n```\n");
    try h.render();
    try std.testing.expectEqual(title, try locate(&h, "结果"));
    try std.testing.expectEqual(title.row + 1, (try locate(&h, "正常")).row);
    try std.testing.expectEqual((try locate(&h, "alpha")).row + 2, (try locate(&h, "beta")).row);
    try std.testing.expect(h.state.row_cache.stable_hits > 0);
}

test "workbench keeps one anchored status through first token, thinking, text and completion" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 24, 40, 84, 120 }) |cols| {
        var h = try Harness.init(gpa, std.testing.io, cols, 28);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.is_running = true;
        h.state.shimmer_enabled = true;
        h.state.timeline_prefs = TuiAppState.focus_defaults;
        try h.state.md.appendUserMessage(gpa, "问题");
        h.state.beginMetrics();
        try h.render();
        const prompt = try locate(&h, "问题");
        const mark = try locate(&h, "◐ 处理中");
        try std.testing.expectEqual(prompt.row + 3, mark.row);
        try std.testing.expectEqual(prompt.col, mark.col + 2);
        try std.testing.expect(!try h.screenHas("等待响应"));
        try std.testing.expect(!try h.screenHas("思考中"));

        try h.state.md.feedThinking(gpa, "first");
        h.state.shimmer_phase = 1;
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "◓ 思考中 first"));
        try h.state.md.feedThinking(gpa, " line\nmore");
        h.state.shimmer_phase = 2;
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "◑ 思考中 more"));
        try std.testing.expect(!try h.screenHas("first"));
        h.state.decode_start_ms = 1;
        try h.state.md.feedReply(gpa, "正文");
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "◑ 正在回复"));
        try std.testing.expect(!try h.screenHas("◇"));
        try std.testing.expect(!try h.screenHas("生成回复"));
        const answer = try locate(&h, "正文");
        try std.testing.expectEqual(mark.row + 2, answer.row);
        try std.testing.expectEqual(prompt.col, answer.col);
        try h.state.md.feedReply(gpa, "开始\n");
        h.state.shimmer_phase = 3;
        try h.render();
        try std.testing.expectEqual(answer, try locate(&h, "正文开始"));
        h.state.is_running = false;
        try h.state.md.finalizeIncompleteTurn(gpa, .completed);
        try h.render();
        try std.testing.expectEqual(prompt, try locate(&h, "问题"));
        try std.testing.expectEqual(mark, try locate(&h, "✓ 回复完成"));
        try std.testing.expectEqual(answer, try locate(&h, "正文开始"));
        try clickAt(&h, mark.col, mark.row);
        try h.render();
        try std.testing.expectEqual(mark, try locate(&h, "✓ 回复完成"));
        try std.testing.expectEqual(mark.row + 1, (try locate(&h, "工具调用 0 次")).row);
        try std.testing.expect((try locate(&h, "思考完成")).row > mark.row);
        try std.testing.expect((try locate(&h, "first line")).row > mark.row);
        try expectTurnGap(&h, "more", "正文开始", 1);
        try std.testing.expect((try locate(&h, "正文开始")).row > answer.row);
        try clickAt(&h, mark.col, mark.row);
        try h.render();
        try std.testing.expectEqual(answer, try locate(&h, "正文开始"));
    }
}

test "workbench uses the same text column for the prompt, direct answer, headings and list bodies" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 32, 84, 120 }) |cols| {
        var h = try Harness.init(gpa, std.testing.io, cols, 28);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.shimmer_enabled = false;
        h.state.is_running = true;
        try h.state.md.appendUserMessage(gpa, "提问");
        try h.render();
        const sent = try locate(&h, "提问");
        const pending = try locate(&h, "●");
        try h.state.md.feedText(gpa, "介绍");
        try h.render();
        try std.testing.expectEqual(sent.row + 3, pending.row);
        try std.testing.expectEqual(pending.row, (try locate(&h, "介绍")).row);
        try std.testing.expect(!try h.screenHas("思考完成"));
        try h.state.md.feedText(gpa, "内容\n\n# 标题\n## 子标题\n- **项目** 一\n- 读文件");
        try h.render();
        const list = try locate(&h, "读文件");
        try h.state.md.feedText(gpa, "\n  - 嵌套\n\n结束\n");
        h.state.is_running = false;
        try h.render();
        try std.testing.expectEqual(list, try locate(&h, "读文件"));
        try std.testing.expectEqual(h.state.visible_body_x0 + 2, sent.col);
        for ([_][]const u8{ "介绍", "标题", "子标题", "项目", "读文件", "结束" }) |label| {
            try std.testing.expectEqual(sent.col, (try locate(&h, label)).col);
        }
        try std.testing.expectEqual(sent.col + 2, (try locate(&h, "嵌套")).col);
        try clickAt(&h, sent.col, sent.row);
        try h.render();
        try std.testing.expect(!try h.screenHas("▸ 提问"));
        try std.testing.expectEqual(sent, try locate(&h, "提问"));
        try std.testing.expectEqual(list, try locate(&h, "读文件"));
    }
}

test "workbench margins protect both edges in light and dark themes including focused rows" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 32, 40, 81, 100, 120 }) |cols| {
        var h = try Harness.init(gpa, std.testing.io, cols, 30);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.chrome.sidebar_hidden = true;
        h.state.timeline_prefs.width = .wide;
        const long: [116]u8 = @splat('a');
        try h.state.md.appendUserMessage(gpa, "问题" ++ long);
        try h.state.md.feedText(gpa, "正文\n- 列表项" ++ long ++ "\n");
        try h.state.md.appendUserMessage(gpa, "下一轮");
        try h.state.md.feedThinking(gpa, "细节");
        try h.state.md.feedText(gpa, "回答\n");
        for ([_]theme.ThemeMode{ .light, .dark }) |mode| {
            h.state.theme_mode = mode;
            try h.render();
            const prompt = try locate(&h, "问题");
            try std.testing.expectEqual(2, h.state.visible_body_x0);
            try std.testing.expectEqual(cols - 2, h.state.visible_body_x1);
            try std.testing.expectEqual(4, prompt.col);
            try std.testing.expectEqual(prompt.col, (try locate(&h, "列表项")).col);
            try std.testing.expectEqual(2, (try locate(&h, "•")).col);
            try std.testing.expectEqual(2, (try locate(&h, "›")).col);
            const editor = h.state.composer_rect;
            try std.testing.expectEqual(4, h.vx.screen.cursor.col);
            const bg = h.vx.screen.readCell(prompt.col, prompt.row).?.style.bg;
            try std.testing.expect(!vaxis.Color.eql(bg, h.state.tokens().bg_canvas));
            for ([_]u16{ 2, 3, cols - 4, cols - 3 }) |x| {
                const cell = h.vx.screen.readCell(x, prompt.row).?;
                try std.testing.expectEqual(bg, cell.style.bg);
                if (x >= cols - 4) try std.testing.expectEqualStrings(" ", cell.char.grapheme);
            }
            try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
            try h.render();
            for ([_]u16{ 0, 1, cols - 2, cols - 1 }) |x| {
                for (0..h.vx.screen.height) |row| {
                    const cell = h.vx.screen.readCell(x, @intCast(row)).?;
                    if (row + 1 == editor.y0 or row == editor.y1) {
                        try std.testing.expectEqualStrings("─", cell.char.grapheme);
                    } else {
                        try std.testing.expectEqualStrings(" ", cell.char.grapheme);
                        try std.testing.expectEqual(h.state.tokens().bg_canvas, cell.style.bg);
                    }
                }
            }
            try press(&h, .{ .codepoint = vaxis.Key.escape });
        }
    }
}

test "wrapped prompts keep one background across padding, links and line breaks in both layouts" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |focus| {
        var h = try Harness.init(gpa, std.testing.io, 48, 32);
        defer h.deinit();
        h.state.focus_layout = focus;
        h.state.theme_mode = .light;
        try h.state.md.appendUserMessage(gpa, "开始 https://example.org/test 请检查这一段很长的提问换行之后的显示效果\n最后一行");
        try h.state.md.feedText(gpa, "第一答\n");
        try h.state.md.appendUserMessage(gpa, "第二问");
        try h.state.md.feedText(gpa, "第二答\n");
        try h.render();
        try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try h.render();
        try std.testing.expect(h.state.focus_key == null);
        const first = try locate(&h, "开始");
        const last = try locate(&h, "最后一行");
        try std.testing.expect(last.row >= first.row + 2);
        const pad: u16 = @intFromBool(focus);
        const tokens = h.state.tokens();
        const bg = if (focus) tokens.bg_input else tokens.cardStyle().bg;
        for (first.row - pad..last.row + pad + 1) |row| {
            const hit = h.state.visible_hits[row - h.state.visible_hit_top_y];
            try std.testing.expect(hit.fold_key == null);
            for (h.state.visible_body_x0..h.state.visible_body_x1) |x| {
                const cell = h.vx.screen.readCell(@intCast(x), @intCast(row)).?;
                try std.testing.expectEqual(bg, cell.style.bg);
            }
        }
    }
}

test "workbench turns stay visible and prompt padding matches the text even when navigating steps" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 24, 34 }) |height| {
        var h = try Harness.init(gpa, std.testing.io, 80, height);
        defer h.deinit();
        h.state.focus_layout = true;
        h.state.timeline_prefs = TuiAppState.focus_defaults;
        try h.state.md.appendUserMessage(gpa, "第一问");
        try h.state.md.feedThinking(gpa, "查看目录");
        try h.state.md.feedText(gpa, "第一答\n");
        try h.state.md.appendUserMessage(gpa, "第二问");
        try h.state.md.feedText(gpa, "第二答\n");
        try h.state.md.appendUserMessage(gpa, "最新提问");
        try h.state.md.feedText(gpa, "最新回答\n");
        for ([_]theme.ThemeMode{ .light, .dark }) |mode| {
            h.state.theme_mode = mode;
            try h.render();
            const answer = try locate(&h, "第一答");
            for ([_][]const u8{ "第一问", "第二问", "最新提问" }) |label| {
                const pos = try locate(&h, label);
                try std.testing.expect(h.state.visible_hits[pos.row - h.state.visible_hit_top_y].fold_key == null);
                try mouseAt(&h, pos.col, pos.row, .motion);
                try std.testing.expectEqual(.default, h.vx.screen.mouse_shape);
                try clickAt(&h, pos.col, pos.row);
                try h.render();
                try std.testing.expectEqual(answer, try locate(&h, "第一答"));
            }
            try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
            try h.render();
            const step = h.state.focus_key orelse return error.MissingStep;
            try press(&h, .{ .codepoint = 't', .mods = .{ .ctrl = true } });
            try h.render();
            try std.testing.expectEqual(step, h.state.focus_key.?);
            try std.testing.expectEqual(answer, try locate(&h, "第一答"));
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try h.render();
            try std.testing.expect(try h.screenHas("查看目录"));
            for ([_][]const u8{ "第一问", "第二问", "最新提问" }) |label| {
                const pos = try locate(&h, label);
                const pad: u16 = if (height >= 28) 1 else 0;
                for (pos.row - pad..pos.row + pad + 1) |row| {
                    for (h.state.visible_body_x0..h.state.visible_body_x1) |x| {
                        const cell = h.vx.screen.readCell(@intCast(x), @intCast(row)).?;
                        try std.testing.expectEqual(h.state.tokens().bg_input, cell.style.bg);
                    }
                }
            }
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try press(&h, .{ .codepoint = vaxis.Key.escape });
            try h.render();
            try std.testing.expect(!try h.screenHas("查看目录"));
            try std.testing.expectEqual(answer, try locate(&h, "第一答"));
            try std.testing.expect(try h.screenHas("第二答"));
            try std.testing.expect(try h.screenHas("最新回答"));
        }
    }
}

test "one live turn owns parallel tools, retry, waiting, reply receipt and late events" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 96, 34);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    st.no_color = true;
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_started","prompt":"任务","turn_id":19}}
    );
    try h.render();
    const anchor = try locate(&h, "◐ 处理中");
    try st.md.appendToolStartWithTarget(a, "one", "read", "file.txt");
    const start =
        \\{"type":"tool_start","seq":2,"name":"bash","call_id":"two","args_summary":"zig test"}
    ;
    try uxEvent(&h, start);
    try uxEvent(&h, start);
    try h.render();
    try std.testing.expectEqual(anchor, try locate(&h, "◐ 执行命令 zig test"));
    try st.md.appendToolEndWithTarget(a, "two", "bash", "", true, "error");
    try h.render();
    try std.testing.expectEqual(anchor, try locate(&h, "◐ 读取文件 file.txt"));
    try st.md.appendToolEndWithTarget(a, "one", "read", "", false, "ok");
    try st.md.feedThinking(a, "discard me");
    st.md.discardCurrentAttempt(a);
    try h.render();
    try std.testing.expectEqual(anchor, try locate(&h, "◐ 已读取 file.txt"));
    const m = st.md.currentMetrics().?;
    try std.testing.expectEqual(2, m.tool_count);
    st.pending_approval = state_mod.PendingApproval.init(1, "bash", "echo ok", false, "");
    try std.testing.expectEqual(TuiAppState.TurnPhase.waiting, st.turnPhase(m));
    try std.testing.expectEqualStrings("?", st.activityMark());
    st.pending_approval = null;
    for ([_][]const u8{ "◐", "◓", "◑", "◒" }, 0..) |mark, i| {
        st.shimmer_phase = @intCast(i);
        try std.testing.expectEqualStrings(mark, st.activityMark());
    }
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"done","ok":false,"turn_id":18}}
    );
    try std.testing.expect(st.is_running);
    try st.md.feedReply(a, "已检查");
    try h.render();
    try std.testing.expectEqual(anchor, try locate(&h, "◒ 正在回复"));
    try std.testing.expect(!try h.screenHas("回复完成"));
    st.pacer.finish = .boundary;
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"done","ok":true,"turn_id":19,"turn_summary":{"model":"Qwen-test","elapsed_ms":13200,"tok_per_sec":186}}}
    );
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"done","ok":false,"turn_id":19,"err_msg":"late error"}}
    );
    try h.render();
    try std.testing.expectEqual(anchor, try locate(&h, "✓ 回复完成"));
    try std.testing.expect(!try h.screenHas("late error"));
    const body = try locate(&h, "已检查");
    const receipt = try locate(&h, "Qwen-test · 13.2s · 186 tok/s");
    try std.testing.expectEqual(body.row + 2, receipt.row);
    try std.testing.expectEqual(body.col, receipt.col);
    try std.testing.expect(!try h.screenHas("共 "));
}

test "a steer leaves a single live marker on the most recent prompt" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 34);
    defer h.deinit();
    h.state.focus_layout = true;
    try h.state.md.appendUserMessage(a, "初始要求");
    h.state.beginMetrics();
    h.state.is_running = true;
    h.state.md.currentMetrics().?.server_turn = 7;
    try h.state.md.appendUserMessage(a, "补充要求");
    h.state.beginMetrics();
    try h.render();
    try std.testing.expectEqual(7, h.state.md.currentMetrics().?.server_turn.?);
    try std.testing.expect(try h.screenHas("已在下方继续"));
    try std.testing.expect((try locate(&h, "◐ 处理中")).row > (try locate(&h, "补充要求")).row);
}

test "late starts and local status cannot claim the current reply" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.setRootSessionId("active");
    st.branch_generation = 2;
    try st.md.appendUserMessage(a, "current");
    st.beginMetrics();
    st.is_running = true;
    st.active_turn_epoch = st.session_epoch;
    try uxEvent(&h,
        \\{"type":"turn_started","session_id":"old","branch_generation":4,"turn_id":9,"prompt":"previous"}
    );
    try uxEvent(&h,
        \\{"type":"turn_started","session_id":"active","branch_generation":1,"turn_id":8,"prompt":"old branch"}
    );
    try std.testing.expect(st.md.currentMetrics().?.server_turn == null and st.branch_generation == 2);
    try uxEvent(&h,
        \\{"type":"turn_started","session_id":"active","branch_generation":2,"turn_id":3,"prompt":"current"}
    );
    try std.testing.expect(st.md.currentMetrics().?.server_turn == 3);
    try uxEvent(&h,
        \\{"type":"text_delta","session_id":"active","branch_generation":1,"text":"stale output"}
    );
    try uxEvent(&h,
        \\{"type":"done","session_id":"active","branch_generation":1,"turn_id":3,"ok":true}
    );
    try std.testing.expect(st.is_running and st.branch_generation == 2);
    try std.testing.expect(!st.pacer.hasPending() and st.md.line_buf.items.len == 0);
    const status = try std.json.parseFromSlice(std.json.Value, a, "{\"enabled\":false}", .{});
    defer status.deinit();
    try rpc.handleMcpStatusResponse(a, st, status.value.object);
    try std.testing.expect(st.md.currentMetrics().?.action == .processing);
    try st.md.feedThinking(a, "still working");
    try rpc.handleMcpStatusResponse(a, st, status.value.object);
    try h.render();
    try std.testing.expect(try h.screenHas("思考中 still working"));
    try std.testing.expect(!try h.screenHas("正在回复"));
    try uxEvent(&h,
        \\{"type":"text_delta","session_id":"active","turn_id":3,"text":"reply"}
    );
    try uxEvent(&h,
        \\{"type":"done","session_id":"active","turn_id":3,"ok":true}
    );
    try std.testing.expect(!st.is_running and st.md.currentMetrics().?.outcome == .completed);
    try std.testing.expect(st.md.currentMetrics().?.action == .replying);
}

test "replayed turn cannot take over the next optimistic prompt or end it early" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    const old =
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    ;
    const done =
        \\{"type":"done","turn_id":7,"ok":true}
    ;
    try uxEvent(&h, old);
    try uxEvent(&h, done);
    try uxEvent(&h, old);
    try std.testing.expect(!st.is_running);
    try st.md.appendUserMessage(a, "second");
    st.beginMetrics();
    st.is_running = true;
    st.active_turn_epoch = st.session_epoch;
    try uxEvent(&h, old);
    try uxEvent(&h, done);
    try std.testing.expect(st.is_running and st.md.currentMetrics().?.server_turn == null);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"second","turn_id":8}
    );
    try uxEvent(&h,
        \\{"type":"done","turn_id":8,"ok":true}
    );
    try std.testing.expect(!st.is_running and st.md.currentMetrics().?.server_turn == 8);
}

test "a local notice follows the paced reply even before the last frame paints" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.stream_pacing_enabled = true;
    st.pacer.smooth = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try uxEvent(&h,
        \\{"type":"text_delta","turn_id":7,"text":"tail fragment"}
    );
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":true,"turn_summary":{"model":"saved","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try std.testing.expect(st.pacer.finish == .completed and st.pacer.hasPending());
    const status = try std.json.parseFromSlice(std.json.Value, a, "{\"enabled\":false}", .{});
    defer status.deinit();
    try rpc.handleMcpStatusResponse(a, st, status.value.object);
    try std.testing.expect(!st.pacer.hasPending() and st.md.currentMetrics().?.outcome == .completed);
    try h.render();
    const row = (try locate(&h, "saved · 1.4s · 31 tok/s")).row;
    try std.testing.expectEqual((try locate(&h, "tail fragment")).row + 2, row);
    try std.testing.expect(row < (try locate(&h, "[mcp] disabled")).row);
}

test "hidden tool categories keep active actions and errors but hide successful arguments" {
    const a = std.testing.allocator;
    for ([_]theme.TimelinePreset{ .text_only, .quiet }) |preset| {
        var h = try Harness.init(a, std.testing.io, 80, 28);
        defer h.deinit();
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs.detail = theme.TimelineDetail.fromPreset(preset);
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try st.md.appendToolStartWithTarget(a, "id", "bash", "echo hidden");
        try h.render();
        var shown: usize = 0;
        for (0..h.vx.screen.height) |i| {
            const line = try uxRow(&h, @intCast(i));
            defer a.free(line);
            shown += std.mem.count(u8, line, "echo hidden");
        }
        try std.testing.expectEqual(1, shown);
        try st.md.appendToolEndWithTarget(a, "id", "bash", "echo hidden", false, "ok");
        try h.render();
        try std.testing.expect(!try h.screenHas("echo hidden"));
        try st.md.appendToolStartWithTarget(a, "id2", "bash", "echo failed");
        try st.md.appendToolEndWithTarget(a, "id2", "bash", "echo failed", true, "bad");
        try h.render();
        try std.testing.expect(try h.screenHas("echo failed"));
    }
}

test "an interrupt request racing a successful server reply preserves its text and receipt" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
    h.state.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try h.render();
    try std.testing.expect(try h.screenHas("正在停止"));
    try uxEvent(&h,
        \\{"type":"text_delta","turn_id":7,"text":"final reply"}
    );
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":true,"turn_summary":{"model":"saved","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try h.render();
    try std.testing.expect(try h.screenHas("✓ 回复完成"));
    try std.testing.expect(try h.screenHas("final reply"));
    try std.testing.expect(try h.screenHas("saved · 1.4s · 31 tok/s"));
    try std.testing.expect(!try h.screenHas("已停止"));
    const status = try std.json.parseFromSlice(std.json.Value, a, "{\"enabled\":false}", .{});
    defer status.deinit();
    try rpc.handleMcpStatusResponse(a, &h.state, status.value.object);
    try h.render();
    const receipt_row = (try locate(&h, "saved · 1.4s · 31 tok/s")).row;
    try std.testing.expectEqual((try locate(&h, "final reply")).row + 2, receipt_row);
    try std.testing.expect(receipt_row < (try locate(&h, "[mcp] disabled")).row);
    try h.state.md.appendUserMessage(a, "another prompt");
    try h.render();
    try std.testing.expect((try locate(&h, "saved · 1.4s · 31 tok/s")).row < (try locate(&h, "[mcp] disabled")).row);
}

test "parallel calls sharing an ID bind results to the right target" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const md = &h.state.md;
    try md.appendUserMessage(a, "read both");
    const first = md.lines.items.len;
    try md.appendToolStartWithTarget(a, "one", "read", "a");
    try md.appendToolStartWithTarget(a, "one", "read", "b");
    try std.testing.expectEqual(2, md.active_tool_count);
    try md.appendToolEndWithTarget(a, "one", "read", "b", true, "missing");
    try std.testing.expect(md.lines.items[first].kind == .tool_running and md.lines.items[first + 1].kind == .tool_err);
    try md.appendToolEndWithTarget(a, "one", "read", "a", false, "found");
    try std.testing.expect(md.lines.items[first].kind == .tool_ok and md.lines.items[first + 2].kind == .tool_err);
    try std.testing.expectEqual(2, md.currentMetrics().?.tool_count);
    try std.testing.expectEqual(0, md.active_tool_count);
}

test "an early rejection belongs to the indexed call even with identical IDs and targets" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    const md = &h.state.md;
    const first = md.lines.items.len;
    try uxEvent(&h,
        \\{"type":"tool_start","tool_index":0,"name":"bash","call_id":"same","args_summary":"pwd"}
    );
    try uxEvent(&h,
        \\{"type":"tool_start","tool_index":1,"name":"bash","call_id":"same","args_summary":"pwd"}
    );
    try uxEvent(&h,
        \\{"type":"tool_end","tool_index":1,"name":"bash","call_id":"same","args_summary":"pwd","is_error":true,"content":"invalid directory"}
    );
    try std.testing.expect(md.lines.items[first].kind == .tool_running and md.lines.items[first + 1].kind == .tool_err);
    try uxEvent(&h,
        \\{"type":"tool_end","tool_index":0,"name":"bash","call_id":"same","args_summary":"pwd","content":"/work"}
    );
    try std.testing.expect(md.lines.items[first].kind == .tool_ok and md.lines.items[first + 2].kind == .tool_err);
    try std.testing.expectEqual(0, md.active_tool_count);
}

test "identical unsequenced results complete both parallel calls once during a stop" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    for (0..2) |_| try uxEvent(&h,
        \\{"type":"tool_start","name":"read","call_id":"w","args_summary":"same"}
    );
    h.state.turn_interrupt_requested = true;
    for (0..3) |_| try uxEvent(&h,
        \\{"type":"tool_end","name":"read","call_id":"w","args_summary":"same","content":"same"}
    );
    try std.testing.expectEqual(0, h.state.md.active_tool_count);
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false,"err_msg":"interrupted"}
    );
    var completed: usize = 0;
    for (h.state.md.lines.items) |line| {
        try std.testing.expect(line.kind != .tool_err);
        if (line.kind == .tool_ok) completed += 1;
    }
    try std.testing.expectEqual(2, completed);
}

test "a local interruption still consumes its server acknowledgement and releases the composer" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"turn_started","prompt":"停止测试","turn_id":7}}
    );
    try uxEvent(&h,
        \\{"type":"tool_start","turn_id":7,"name":"write","call_id":"w1","args_summary":"out"}
    );
    h.state.turn_interrupt_requested = true;
    try std.testing.expect(h.state.turnPhase(h.state.md.currentMetrics().?) == .stopping);
    const before = h.state.path_generation;
    try uxEvent(&h,
        \\{"type":"tool_end","turn_id":6,"name":"write","call_id":"w1","display":{"kind":"diff","path":"other"}}
    );
    try std.testing.expectEqual(before, h.state.path_generation);
    try uxEvent(&h,
        \\{"type":"tool_end","turn_id":7,"name":"write","call_id":"w1","display":{"kind":"diff","path":"out"}}
    );
    try std.testing.expect(h.state.path_generation > before and h.state.chrome.modified_files.items.len == 1);
    const tool = h.state.md.lines.items[h.state.md.lines.items.len - 1];
    try std.testing.expect(tool.kind == .tool_ok and !tool.cancelled);
    try std.testing.expect(h.state.md.currentMetrics().?.outcome == null);
    try event(&h,
        \\{"jsonrpc":"2.0","method":"event","params":{"type":"done","turn_id":7,"ok":false,"err_msg":"interrupted"}}
    );
    try h.render();
    try std.testing.expect(!h.state.is_running and !h.state.turn_interrupt_requested);
    try std.testing.expect(h.state.md.currentMetrics().?.outcome == .interrupted);
    try std.testing.expect(try h.screenHas("■ 已停止"));
    try std.testing.expect(!try h.screenHas("回复完成"));
}

fn steerAck(h: *Harness, accepted: bool) !void {
    try steerAckId(h, h.state.req_turn_inject.?, accepted);
}

fn steerAckId(h: *Harness, id: u64, accepted: bool) !void {
    const raw = try h.alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"mode\":\"steer\",\"accepted\":{}}}}}", .{ id, accepted });
    defer h.alloc.free(raw);
    try event(h, raw);
}

test "a later turn can fail before start without reopening the completed response" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "steer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 34);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.md.feedReply(a, "完成");
    const follow_up = "请读 @missing.txt 然后总结";
    try st.queue.enqueueWithEpoch(a, "do not send this", .follow_up, st.session_epoch);
    try rpc.sendSteerRpc(a, &h.client, st, follow_up);
    try rpc.sendSteerRpc(a, &h.client, st, "second steer");
    try uxEvent(&h,
        \\{"type":"text_delta","text":"-tail"}
    );
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7,"turn_summary":{"model":"sealed","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try std.testing.expect(!st.is_running and st.req_turn_inject != null);
    try std.testing.expect(st.md.currentMetrics().?.outcome == .completed or st.pacer.finish == .completed);
    try std.testing.expectEqual(1, st.md.turn_count);
    try steerAck(&h, false);
    try h.render();
    try std.testing.expect(try h.screenHas("-tail"));
    try std.testing.expectEqualStrings(follow_up, st.pending_turn_prompt.?);
    try std.testing.expectEqual(2, st.queue.items.items.len);
    try std.testing.expectEqualStrings("second steer", st.queue.items.items[0].text);
    const failed =
        \\{"type":"done","ok":false,"turn_id":8,"err_msg":"InvalidReference"}
    ;
    try uxEvent(&h, failed);
    const count = st.md.lines.items.len;
    try uxEvent(&h, failed);
    try h.render();
    try std.testing.expect(try h.screenHas("无法读取引用文件"));
    try std.testing.expect(st.md.metricsFor(1).?.outcome == .completed);
    try std.testing.expect(st.md.currentMetrics().?.outcome == .failed and !st.is_running);
    try std.testing.expect(!st.md.currentMetrics().?.continues_previous);
    try std.testing.expect(st.md.currentMetrics().?.receipt_rate == null);
    try std.testing.expectEqual(7, st.md.turnIdAt(0));
    try std.testing.expectEqual(8, st.md.turnIdAt(1));
    const receipt = try locate(&h, "sealed · 1.4s · 31 tok/s");
    const follow = try locate(&h, "请读");
    try std.testing.expect((try locate(&h, "✓ 回复完成")).row < receipt.row);
    try std.testing.expect(receipt.row < follow.row and follow.row < (try locate(&h, "本轮出错")).row);
    try std.testing.expectEqual(count, st.md.lines.items.len);
    try std.testing.expectEqual(8, st.md.last_done_turn);
    try std.testing.expect(st.queue_auto_paused and !st.queue_waiting and !st.queue.focused);
    try std.testing.expectEqual(2, st.queue.items.items.len);
    try std.testing.expectEqualStrings("", st.composer.items);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(follow_up, st.composer.items);
}

test "a late steer starting its own turn reuses the pending prompt and leaves the earlier receipt in place" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "steer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 90, 40);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.md.appendToolStartWithTarget(a, "a", "read", "one.txt");
    try st.md.appendToolEndWithTarget(a, "a", "read", "one.txt", false, "done");
    try rpc.sendSteerRpc(a, &h.client, st, "check later");
    try steerAck(&h, false);
    try st.md.feedReply(a, "answer one");
    const history = st.historyLen();
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7,"turn_summary":{"model":"earlier","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"check later","turn_id":8}
    );
    try uxEvent(&h,
        \\{"type":"attempt_discarded","turn_id":8}
    );
    try h.render();
    try std.testing.expectEqual(2, st.md.turn_count);
    try std.testing.expectEqual(history + 1, st.historyLen());
    try std.testing.expectEqual(0, st.md.currentMetrics().?.tool_count);
    try std.testing.expectEqual(1, st.md.metricsFor(1).?.tool_count);
    try std.testing.expectEqual(8, st.md.currentMetrics().?.server_turn.?);
    try std.testing.expect(!st.md.currentMetrics().?.continues_previous and st.is_running);
    try std.testing.expect(!try h.screenHas("<user_steer"));
    try std.testing.expect((try locate(&h, "earlier · 1.4s")).row < (try locate(&h, "check later")).row);
    try st.md.feedReply(a, "answer two");
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":8,"turn_summary":{"model":"later-model","elapsed_ms":1800,"tok_per_sec":53}}
    );
    try h.render();
    try std.testing.expect((try locate(&h, "answer two")).row < (try locate(&h, "later-model · 1.8s")).row);
}

test "a late steer respects a focused queue and resumes in front of ordinary follow-ups" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "steer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 90, 40);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7,"targeted_steer":true}
    );
    try st.queue.enqueueWithEpoch(a, "selected", .follow_up, st.session_epoch);
    st.queue.focused = true;
    try rpc.sendSteerRpc(a, &h.client, st, "first steer");
    try rpc.sendSteerRpc(a, &h.client, st, "second steer");
    try steerAck(&h, true);
    try std.testing.expectEqual(2, st.md.turn_count);
    try std.testing.expect(st.md.currentMetrics().?.continues_previous);
    try steerAck(&h, false);
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7}
    );
    try std.testing.expect(st.queue_waiting and st.req_turn_send == null);
    try std.testing.expectEqualStrings("selected", st.queue.items.items[st.queue.viewport.selected].text);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("second steer", st.pending_turn_prompt.?);
    try std.testing.expect(!st.md.currentMetrics().?.continues_previous);
}

test "a declined steer cannot run after an interrupt even if the old reply succeeds" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |ack_first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const requests = try tmp.dir.createFile(std.testing.io, "declined.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "never auto-submit");
        const id = st.req_turn_inject.?;
        if (ack_first) try steerAck(&h, false);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":7,"turn_summary":{"model":"sealed","elapsed_ms":1400,"tok_per_sec":31}}
        );
        if (!ack_first) try steerAckId(&h, id, false);
        try std.testing.expectEqualStrings("never auto-submit", st.composer.items);
        try std.testing.expect(st.queue_auto_paused and st.req_turn_send == null);
        try std.testing.expect(st.queue.items.items.len == 0 and st.pending_steers.items.items.len == 0);
        st.clearComposerDraft(a);
        try rpc.sendPromptRpc(a, &h.client, "unrelated", st);
        try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":8}
        );
        try std.testing.expect(!st.is_running);
        try std.testing.expectEqual(2, st.md.turn_count);
    }
}

fn busyResponse(h: *Harness, id: u64) !void {
    const raw = try h.alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32011,\"message\":\"busy\"}}}}", .{id});
    defer h.alloc.free(raw);
    try event(h, raw);
}

test "steer recovery: busy session switch cannot carry a declined instruction into another turn" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "busy.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |interrupt| {
        // Exercise every ordering of the three independent responses.
        for ([_][]const u8{ "adb", "abd", "dab", "dba", "bad", "bda" }) |order| {
            var h = try Harness.init(a, std.testing.io, 84, 36);
            defer h.deinit();
            h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
            const st = &h.state;
            st.focus_layout = true;
            try uxEvent(&h,
                \\{"type":"turn_started","prompt":"first","turn_id":7}
            );
            try rpc.sendSteerRpc(a, &h.client, st, "old instruction");
            const id = st.req_turn_inject.?;
            if (interrupt) try press(&h, .{ .codepoint = vaxis.Key.escape });
            try st.composer.appendSlice(a, "/new");
            st.cursor = st.composer.items.len;
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try std.testing.expect(st.switching_session);
            for (order) |step| switch (step) {
                'a' => try steerAckId(&h, id, false),
                'd' => try uxEvent(&h,
                    \\{"type":"done","ok":true,"turn_id":7}
                ),
                'b' => try busyResponse(&h, st.req_session_new.?),
                else => unreachable,
            };
            try std.testing.expectEqualStrings("old instruction", st.composer.items);
            try std.testing.expect(!st.is_running and st.req_turn_send == null);
            try std.testing.expect(st.pending_steers.items.items.len == 0 and st.queue.items.items.len == 0);
            st.clearComposerDraft(a);
            try rpc.sendPromptRpc(a, &h.client, "unrelated", st);
            try uxEvent(&h,
                \\{"type":"done","ok":true,"turn_id":8}
            );
            try std.testing.expect(!st.is_running and st.md.turn_count == 2);
        }
    }
}

test "steer recovery: RPC failure while editing another item restores the parked draft" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "edit.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.composer.appendSlice(a, "draft");
    st.cursor = st.composer.items.len;
    try st.queue.enqueueWithEpoch(a, "A", .follow_up, st.session_epoch);
    try st.queue.enqueueWithEpoch(a, "B", .follow_up, st.session_epoch);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = 's' });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue and st.req_turn_inject != null);
    try busyResponse(&h, st.req_turn_inject.?);
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7}
    );
    try std.testing.expectEqualStrings("B", st.composer.items);
    try std.testing.expectEqual(1, st.queue.items.items.len);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqualStrings("draft\n\nA", st.composer.items);
    try std.testing.expect(st.pending_steers.items.items.len == 0 and st.queue.items.items.len == 0);
    try std.testing.expectEqualStrings("B", st.pending_turn_prompt.?);
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":8}
    );
    try std.testing.expect(!st.is_running and st.md.turn_count == 2);
}

test "steer recovery: injection error leaves later ordinary input sendable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "ordinary.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |ack_first| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "failed");
        if (ack_first) {
            try busyResponse(&h, st.req_turn_inject.?);
            try std.testing.expectEqualStrings("failed", st.composer.items);
            st.clearComposerDraft(a);
        }
        try st.queue.enqueueWithEpoch(a, "ordinary", .follow_up, st.session_epoch);
        try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":7}
        );
        if (!ack_first) {
            try busyResponse(&h, st.req_turn_inject.?);
            try std.testing.expectEqualStrings("failed", st.composer.items);
        }
        try std.testing.expectEqualStrings("ordinary", st.pending_turn_prompt.?);
        try std.testing.expect(!st.queue_auto_paused and st.queue.items.items.len == 0);
    }
}

test "steer recovery: interruption leaves an attempted Alt Enter in the composer" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "interrupt.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |focus| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = focus;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try st.composer.appendSlice(a, "keep this");
        st.cursor = st.composer.items.len;
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try std.testing.expect(st.turn_interrupt_requested);
        try press(&h, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
        try std.testing.expect(st.req_turn_inject == null and st.pending_steers.items.items.len == 0);
        try std.testing.expectEqualStrings("keep this", st.composer.items);
    }
}

test "steer recovery: failed write during delivery leaves unsent instructions in the composer" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "partial.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |accepted| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7,"targeted_steer":true}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        try rpc.sendSteerRpc(a, &h.client, st, "B");
        try rpc.sendSteerRpc(a, &h.client, st, "C");
        h.client = serve.Client.connectFd(a, std.testing.io, -1);
        if (!accepted) try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":7}
        );
        try steerAck(&h, accepted);
        try std.testing.expectEqualStrings(if (accepted) "B\n\nC" else "A", st.composer.items);
        if (!accepted) try std.testing.expectEqual(2, st.queue.items.items.len);
        try std.testing.expect(st.req_turn_inject == null and st.pending_steers.items.items.len == 0);
        try std.testing.expectEqual(@as(usize, if (accepted) 2 else 1), st.md.turn_count);
        try state_mod.applyDisconnect(a, st);
        try std.testing.expectEqualStrings(if (accepted) "B\n\nC" else "A", st.composer.items);
    }
}

test "steer recovery: a failed turn returns declined instructions before ordinary follow-ups" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "order.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |ack_first| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try st.queue.enqueueWithEpoch(a, "B", .follow_up, st.session_epoch);
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        const id = st.req_turn_inject.?;
        if (ack_first) try steerAck(&h, false);
        try uxEvent(&h,
            \\{"type":"done","ok":false,"turn_id":7,"err_msg":"failed"}
        );
        if (!ack_first) try steerAckId(&h, id, false);
        try std.testing.expectEqualStrings("A", st.composer.items);
        try std.testing.expect(st.pending_steers.items.items.len == 0 and st.queue.items.items.len == 1);
        try std.testing.expectEqualStrings("B", st.queue.items.items[0].text);
        try std.testing.expect(st.queue_auto_paused and st.req_turn_send == null);
    }
}

test "steer recovery: a slow start dispatches both instructions in the original turn" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "slow.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    try rpc.sendPromptRpc(a, &h.client, "original", st);
    const queued = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(queued);
    try event(&h, queued);
    try rpc.sendSteerRpc(a, &h.client, st, "A");
    try rpc.sendSteerRpc(a, &h.client, st, "B");
    try std.testing.expect(st.req_turn_inject == null and st.awaiting_turn_start);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"original","turn_id":7,"targeted_steer":true}
    );
    const first = st.req_turn_inject.?;
    try steerAck(&h, true);
    try std.testing.expect(st.req_turn_inject.? != first);
    try steerAck(&h, true);
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7}
    );
    try std.testing.expect(!st.is_running and st.pending_steers.items.items.len == 0);
    try std.testing.expectEqual(3, st.historyLen());
    try std.testing.expectEqualStrings("A", st.historyAt(1));
    try std.testing.expectEqualStrings("B", st.historyAt(2));
    try std.testing.expectEqual(7, st.md.currentMetrics().?.server_turn.?);
    try std.testing.expect(st.md.currentMetrics().?.continues_previous);
}

test "steer recovery: positive gateway reply after done cannot erase a user's instruction" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "late.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |ok| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "keep me");
        const id = st.req_turn_inject.?;
        if (ok) {
            try uxEvent(&h,
                \\{"type":"done","ok":true,"turn_id":7}
            );
        } else {
            try uxEvent(&h,
                \\{"type":"done","ok":false,"turn_id":7,"err_msg":"length"}
            );
        }
        try steerAckId(&h, id, true);
        try std.testing.expect(!st.is_running and st.md.turn_count == 1 and st.req_turn_send == null);
        if (ok) {
            try std.testing.expectEqualStrings("keep me", st.historyAt(1));
        } else {
            try std.testing.expectEqualStrings("keep me", st.composer.items);
        }
    }
}

test "steer recovery: late refusal cannot pause a new local or attached turn" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "later.ndjson", .{});
    defer requests.close(std.testing.io);
    for ([_]bool{ false, true }) |local| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"first","turn_id":7}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        const id = st.req_turn_inject.?;
        if (local) try press(&h, .{ .codepoint = vaxis.Key.escape });
        try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":7}
        );
        if (!local) try uxEvent(&h,
            \\{"type":"turn_started","prompt":"external","turn_id":8}
        );
        try std.testing.expectEqualStrings("A", st.composer.items);
        st.clearComposerDraft(a);
        try st.composer.appendSlice(a, "B");
        st.cursor = 1;
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try steerAckId(&h, id, false);
        if (!local) try uxEvent(&h,
            \\{"type":"done","ok":true,"turn_id":8}
        );
        try std.testing.expectEqualStrings("B", st.pending_turn_prompt.?);
        try std.testing.expect(!st.queue_auto_paused and st.queue.items.items.len == 0);
        try std.testing.expect(st.composer.items.len == 0 and st.pending_steers.items.items.len == 0);
    }
}

test "steer recovery: earlier attached turns cannot claim a pending prompt or its interrupt" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ true, false }) |stop| {
        const requests = try tmp.dir.createFile(std.testing.io, "shared.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        try rpc.sendPromptRpc(a, &h.client, "local", st);
        try rpc.sendSteerRpc(a, &h.client, st, "more");
        try uxEvent(&h,
            \\{"type":"done","turn_id":1,"ok":false,"client_op_id":"other","err_msg":"InvalidReference"}
        );
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"other","turn_id":2,"client_op_id":"other2"}
        );
        try uxEvent(&h,
            \\{"type":"text_delta","text":"foreign"}
        );
        const before = st.path_generation;
        try uxEvent(&h,
            \\{"type":"tool_end","seq":10,"turn_id":2,"name":"write","call_id":"w","duration_ms":500,"display":{"kind":"diff","path":"other.txt","new_file":false,"added":1,"removed":1,"truncated":false,"hunks":[{"old_start":1,"old_lines":1,"new_start":1,"new_lines":1,"lines":[{"op":"-","text":"old content"},{"op":"+","text":"new content"}]}]}}
        );
        const stats =
            \\{"type":"turn_stats","seq":11,"turn_id":2,"prompt_tokens":35,"cached_tokens":15,"completion_tokens":19}
        ;
        try uxEvent(&h, stats);
        try uxEvent(&h, stats);
        try std.testing.expect(st.path_generation > before and st.chrome.modified_files.items.len == 1);
        try std.testing.expectEqual(35, st.session_total_prompt_tokens);
        try std.testing.expectEqual(15, st.session_total_cached_tokens);
        try std.testing.expectEqual(19, st.session_total_completion_tokens);
        try std.testing.expectEqual(0, st.completion_tokens);
        try std.testing.expect(st.md.currentMetrics().?.tool_ms == null);
        try std.testing.expectEqual(0, st.md.currentMetrics().?.tool_count);
        try press(&h, .{ .codepoint = 'd', .mods = .{ .ctrl = true } });
        try h.render();
        try std.testing.expect(try h.screenHas("other.txt"));
        try std.testing.expect(try h.screenHas("old content"));
        try std.testing.expect(try h.screenHas("new content"));
        try press(&h, .{ .codepoint = 'd', .mods = .{ .ctrl = true } });
        if (stop) try press(&h, .{ .codepoint = vaxis.Key.escape });
        try uxEvent(&h,
            \\{"type":"approval_resolved","approval_id":83}
        );
        try uxEvent(&h,
            \\{"type":"approval_required","approval_id":83,"tool_name":"bash","args_summary":"ls"}
        );
        try std.testing.expect(st.pending_approval != null);
        try uxEvent(&h,
            \\{"type":"done","turn_id":2,"ok":true}
        );
        try std.testing.expect(st.pending_approval == null);
        try std.testing.expect(st.is_running and st.awaiting_turn_start and st.req_turn_inject == null);
        try std.testing.expectEqual(@as(usize, @intFromBool(!stop)), st.pending_steers.items.items.len);
        try std.testing.expectEqualStrings(if (stop) "more" else "", st.composer.items);
        const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":3,\"targeted_interrupt\":true,\"targeted_steer\":true,\"prompt\":\"local\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
        defer a.free(start);
        try event(&h, start);
        const wire = try tmp.dir.readFileAlloc(std.testing.io, "shared.ndjson", a, .limited(8192));
        defer a.free(wire);
        try std.testing.expectEqual(1, std.mem.count(u8, wire, if (stop) "turn/interrupt" else "turn/inject"));
        try std.testing.expectEqual(0, std.mem.count(u8, wire, if (stop) "turn/inject" else "turn/interrupt"));
        try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"turn_id\":3"));
        if (!stop) try steerAck(&h, true);
        try uxEvent(&h,
            \\{"type":"done","turn_id":3,"ok":true}
        );
        try h.render();
        try std.testing.expect(!try h.screenHas("foreign"));
        try std.testing.expect(!st.is_running and !st.turn_interrupt_requested);
        try std.testing.expectEqualStrings(if (stop) "more" else "", st.composer.items);
    }
}

test "steer recovery: an old server never receives a delayed instruction on start or ack" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |after_ack| {
        const requests = try tmp.dir.createFile(std.testing.io, "delayed.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        try rpc.sendPromptRpc(a, &h.client, "queued", st);
        if (!after_ack) try rpc.sendSteerRpc(a, &h.client, st, "keep");
        try uxEvent(&h,
            \\{"type":"turn_started","turn_id":3,"prompt":"queued"}
        );
        if (after_ack) {
            try rpc.sendSteerRpc(a, &h.client, st, "immediate");
            try rpc.sendSteerRpc(a, &h.client, st, "keep");
            try steerAck(&h, true);
        }
        try std.testing.expectEqualStrings("keep", st.composer.items);
        try std.testing.expect(st.pending_steers.items.items.len == 0 and st.req_turn_inject == null);
        try uxEvent(&h,
            \\{"type":"done","turn_id":3,"ok":true}
        );
        try uxEvent(&h,
            \\{"type":"turn_started","turn_id":4,"prompt":"remote"}
        );
        const wire = try tmp.dir.readFileAlloc(std.testing.io, "delayed.ndjson", a, .limited(8192));
        defer a.free(wire);
        try std.testing.expectEqual(@as(usize, @intFromBool(after_ack)), std.mem.count(u8, wire, "turn/inject"));
        try std.testing.expect(std.mem.indexOf(u8, wire, "keep") == null);
        try std.testing.expectEqualStrings("keep", st.composer.items);
    }
}

test "steer recovery: a stop before start restores mixed input in order and sends the requested scope once" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |targeted| {
        for ([_]bool{ false, true }) |whole| {
            const requests = try tmp.dir.createFile(std.testing.io, "stop.ndjson", .{});
            defer requests.close(std.testing.io);
            var h = try Harness.init(a, std.testing.io, 84, 36);
            defer h.deinit();
            h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
            const st = &h.state;
            st.focus_layout = true;
            try rpc.sendPromptRpc(a, &h.client, "queued", st);
            try st.composer.append(a, 'A');
            st.cursor = 1;
            try press(&h, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
            try st.composer.append(a, 'B');
            st.cursor = 1;
            try press(&h, .{ .codepoint = vaxis.Key.enter });
            try std.testing.expectEqual(1, st.pending_steers.items.items.len);
            try std.testing.expectEqual(1, st.queue.items.items.len);
            if (whole) try press(&h, .{ .codepoint = 'c', .mods = .{ .ctrl = true } }) else try press(&h, .{ .codepoint = vaxis.Key.escape });
            try std.testing.expect(st.turn_interrupt_requested and st.queue_auto_paused);
            if (targeted) {
                try uxEvent(&h,
                    \\{"type":"turn_started","turn_id":3,"targeted_interrupt":true,"prompt":"queued"}
                );
            } else {
                try uxEvent(&h,
                    \\{"type":"turn_started","turn_id":3,"prompt":"queued"}
                );
            }
            try std.testing.expectEqual(whole or targeted, st.turn_interrupt_requested);
            try std.testing.expectEqual(whole or targeted, st.queue_auto_paused);
            try uxEvent(&h,
                \\{"type":"done","turn_id":3,"ok":false,"err_msg":"interrupted"}
            );
            try std.testing.expectEqualStrings("A", st.composer.items);
            try std.testing.expect(st.pending_steers.items.items.len == 0 and st.queue.items.items.len == 1);
            try std.testing.expectEqualStrings("B", st.queue.items.items[0].text);
            const wire = try tmp.dir.readFileAlloc(std.testing.io, "stop.ndjson", a, .limited(8192));
            defer a.free(wire);
            try std.testing.expectEqual(@as(usize, @intFromBool(whole or targeted)), std.mem.count(u8, wire, "turn/interrupt"));
            try std.testing.expectEqual(@as(usize, @intFromBool(whole)), std.mem.count(u8, wire, "whole_tree"));
            try std.testing.expectEqual(@as(usize, @intFromBool(!whole and targeted)), std.mem.count(u8, wire, "current_turn"));
            try std.testing.expectEqual(0, std.mem.count(u8, wire, "turn/inject"));
        }
    }
}

test "steer recovery: a queued draft follows only unconfirmed instructions after stop" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |accepted| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        defer sink.close(std.testing.io);
        h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
        const st = &h.state;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"active","turn_id":7,"targeted_steer":true}
        );
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        try rpc.sendSteerRpc(a, &h.client, st, "B");
        try st.queue.enqueueWithEpoch(a, "C", .follow_up, st.session_epoch);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try steerAck(&h, accepted);
        try uxEvent(&h,
            \\{"type":"done","turn_id":7,"ok":true}
        );
        try std.testing.expectEqualStrings(if (accepted) "B" else "A\n\nB", st.composer.items);
        try std.testing.expectEqual(@as(usize, 1), st.queue.items.items.len);
        try std.testing.expectEqualStrings("C", st.queue.items.items[0].text);
        try std.testing.expect(st.req_turn_inject == null and st.req_turn_send == null);
    }
}

test "steer recovery: an old server never receives a deferred stop and the draft survives" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "legacy.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    try rpc.sendPromptRpc(a, &h.client, "queued", st);
    try rpc.sendSteerRpc(a, &h.client, st, "keep");
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(st.turn_interrupt_requested);
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":3,"prompt":"queued"}
    );
    try std.testing.expect(st.is_running and !st.turn_interrupt_requested and !st.queue_auto_paused);
    try std.testing.expectEqualStrings("keep", st.composer.items);
    try std.testing.expect(st.pending_steers.items.items.len == 0);
    try uxEvent(&h,
        \\{"type":"done","turn_id":3,"ok":true}
    );
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":4,"prompt":"remote"}
    );
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "legacy.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "turn/interrupt"));
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "turn/inject"));
    try std.testing.expectEqualStrings("keep", st.composer.items);
}

test "steer recovery: a failed queue item stays out of the next attached client's turn during editing" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.queue.enqueueWithEpoch(a, "keep B", .follow_up, st.session_epoch);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue);
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false}
    );
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"external","turn_id":8}
    );
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(st.queue_auto_paused and st.queue.items.items.len == 1);
    try std.testing.expectEqualStrings("keep B", st.queue.items.items[0].text);
    try std.testing.expectEqualStrings("", st.composer.items);
    try uxEvent(&h,
        \\{"type":"done","turn_id":8,"ok":true}
    );
    try std.testing.expect(!st.is_running and st.req_turn_send == null and st.queue.items.items.len == 1);
    try std.testing.expectEqualStrings("keep B", st.queue.items.items[0].text);
    try std.testing.expectEqualStrings("", st.composer.items);
}

test "steer recovery: failed resume releases ordinary follow-up after a late positive reply" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
    const st = &h.state;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.queue.enqueueWithEpoch(a, "B", .follow_up, st.session_epoch);
    try rpc.sendSteerRpc(a, &h.client, st, "A");
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":true}
    );
    try rpc.sendSessionResumeRpc(a, &h.client, st, "another");
    try steerAck(&h, true);
    try std.testing.expect(st.req_turn_send == null and st.switching_session);
    try busyResponse(&h, st.req_session_resume.?);
    try std.testing.expectEqualStrings("B", st.pending_turn_prompt.?);
    try std.testing.expect(st.queue.items.items.len == 0 and !st.switching_session);
}

test "steer recovery: a rejected send clears deferred stop before an attached turn starts" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    const sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
    defer sink.close(std.testing.io);
    h.client = serve.Client.connectFd(a, std.testing.io, sink.handle);
    const st = &h.state;
    try rpc.sendPromptRpc(a, &h.client, "rejected", st);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(st.turn_interrupt_requested);
    try busyResponse(&h, st.req_turn_send.?);
    try std.testing.expect(!st.turn_interrupt_requested and !st.awaiting_turn_start and !st.is_running);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"external","turn_id":5}
    );
    try st.composer.appendSlice(a, "now");
    st.cursor = 3;
    try press(&h, .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } });
    try std.testing.expect(st.req_turn_inject != null and !st.turn_interrupt_requested);
}

test "a disconnect while waiting for steer acknowledgement keeps a sealed reply" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "eof.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try rpc.sendSteerRpc(a, &h.client, st, "unsure");
    try uxEvent(&h,
        \\{"type":"text_delta","text":"answer"}
    );
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7,"turn_summary":{"model":"sealed","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try state_mod.applyDisconnect(a, st);
    try h.render();
    try std.testing.expect(try h.screenHas("sealed · 1.4s · 31 tok/s"));
    try std.testing.expect(st.md.currentMetrics().?.outcome == .completed);
    try std.testing.expect(st.queue_auto_paused and st.req_turn_send == null);
    try std.testing.expectEqualStrings("unsure", st.composer.items);
    try std.testing.expectEqual(0, st.queue.items.items.len);
}

test "a subagent card stays below its reply receipt across the next prompt" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 90, 40);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.chrome.sidebar_hidden = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.upsertSubagent(a, .{ .session_id = "worker", .role = "verifier", .objective = "card target", .status = .completed });
    try st.md.feedReply(a, "first answer");
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7,"turn_summary":{"model":"sealed","elapsed_ms":1400,"tok_per_sec":31}}
    );
    try h.render();
    const receipt = try locate(&h, "sealed · 1.4s");
    const card = try locate(&h, "verifier");
    try std.testing.expect((try locate(&h, "first answer")).row < receipt.row and receipt.row < card.row);
    try st.md.appendUserMessage(a, "next");
    st.beginMetrics();
    try h.render();
    try std.testing.expectEqual(receipt, try locate(&h, "sealed · 1.4s"));
    try std.testing.expectEqual(card, try locate(&h, "verifier"));
}

test "a steer retains the call count and displays the target actually used by the hook" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try st.md.appendToolStartWithTarget(a, "r", "read", "before.txt");
    try st.md.appendUserMessage(a, "steer");
    st.beginMetrics();
    try st.md.appendToolEndWithTarget(a, "r", "read", "after.txt", false, "saved");
    try h.render();
    try std.testing.expect(try h.screenHas("已读取 after.txt"));
    try std.testing.expect(!try h.screenHas("已读取 before.txt"));
    try st.md.appendUserMessage(a, "more");
    st.beginMetrics();
    st.md.markAttemptBoundary();
    try st.md.feedThinking(a, "retry");
    st.md.discardCurrentAttempt(a);
    try h.render();
    try std.testing.expect(try h.screenHas("已读取 after.txt"));
    try std.testing.expectEqual(1, st.md.currentMetrics().?.tool_count);
    try st.md.feedReply(a, "answer");
    try st.md.finalizeIncompleteTurn(a, .completed);
    st.is_running = false;
    try h.render();
    try std.testing.expect(!try h.screenHas("after.txt"));
    const final = try locate(&h, "✓ 回复完成");
    try clickAt(&h, final.col, final.row);
    st.md.clock_override_ms = 300;
    try h.render();
    try std.testing.expect(try h.screenHas("工具调用 1 次") and try h.screenHas("after.txt"));
    // An interrupted tail restored from history may lack a summary.
    try st.md.appendUserMessage(a, "interrupted");
    try h.render();
    const cycle: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } };
    try press(&h, cycle);
    try h.render();
    try press(&h, cycle);
    try h.render();
    try std.testing.expect(st.global_detail_fold == .inherit and try h.screenHas("after.txt"));
    // Keep all three focus targets on screen. Inspection starts with the last
    // visible entry, which need not be the last turn in a shorter viewport.
    try h.vx.resize(a, &h.out.writer, .{ .rows = 54, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    try st.md.appendUserMessage(a, "another");
    st.beginMetrics();
    try st.md.feedReply(a, "another reply");
    try st.md.finalizeIncompleteTurn(a, .completed);
    try h.render();
    try press(&h, cycle);
    st.md.clock_override_ms = 500;
    try h.render();
    const up: vaxis.Key = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } };
    const down: vaxis.Key = .{ .codepoint = vaxis.Key.down, .mods = .{ .alt = true } };
    try press(&h, up);
    const next_turn = st.focus_key.?;
    try std.testing.expectEqual(st.md.lines.items[st.md.last_turn_start_li].stable_id, next_turn & 0x0000_FFFF_FFFF_FFFF);
    try press(&h, up);
    const shared = st.focus_key.?;
    try std.testing.expect(shared != next_turn);
    try press(&h, up);
    try std.testing.expectEqual(4, st.focus_key.? >> 48);
    try press(&h, down);
    try std.testing.expect(st.focus_key == shared);
    try press(&h, down);
    try std.testing.expect(st.focus_key == next_turn);
}

test "a committed tool preceding a steer survives interrupt and keeps the new prompt anchored" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try uxEvent(&h,
        \\{"type":"tool_start","turn_id":7,"name":"write","call_id":"w1","args_summary":"out"}
    );
    const tool_idx = h.state.md.lines.items.len - 1;
    try h.state.md.appendUserMessage(a, "steer");
    h.state.beginMetrics();
    h.state.turn_interrupt_requested = true;
    try std.testing.expect(h.state.turnPhase(h.state.md.currentMetrics().?) == .stopping);
    const before = h.state.path_generation;
    try uxEvent(&h,
        \\{"type":"tool_end","turn_id":7,"name":"write","call_id":"w1","content":"saved","display":{"kind":"diff","path":"out"}}
    );
    try std.testing.expect(h.state.path_generation > before and h.state.chrome.modified_files.items.len == 1);
    const md = &h.state.md;
    try std.testing.expect(md.lines.items[tool_idx].kind == .tool_ok and !md.lines.items[tool_idx].cancelled);
    try std.testing.expect(md.currentMetrics().?.outcome == null);
    try std.testing.expect(md.lines.items[md.last_turn_start_li].kind == .user_message);
    try std.testing.expectEqual(md.last_turn_start_li, md.turn_starts.items[1]);
    try h.render();
    try std.testing.expect(try h.screenHas("steer"));
}

test "interrupt before a queued start still records the matching write exactly once" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    h.state.turn_interrupt_requested = true;
    try std.testing.expect(h.state.turnPhase(h.state.md.currentMetrics().?) == .stopping);
    const before = h.state.path_generation;
    try uxEvent(&h,
        \\{"type":"tool_start","name":"write","call_id":"w1","args_summary":"out"}
    );
    const result =
        \\{"type":"tool_end","name":"write","call_id":"w1","content":"saved","display":{"kind":"diff","path":"out"}}
    ;
    try uxEvent(&h, result);
    const after = h.state.path_generation;
    try std.testing.expect(after > before and h.state.chrome.modified_files.items.len == 1);
    try uxEvent(&h, result);
    try std.testing.expectEqual(after, h.state.path_generation);
    try std.testing.expectEqual(1, h.state.md.currentMetrics().?.tool_count);
    try std.testing.expect(h.state.md.currentMetrics().?.outcome == null);
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false,"err_msg":"interrupted"}
    );
    try uxEvent(&h,
        \\{"type":"tool_end","name":"write","call_id":"w2","display":{"kind":"diff","path":"ignored"}}
    );
    try std.testing.expectEqual(after, h.state.path_generation);
}

test "interrupt drains usage and distinct calls sharing an ID without replaying effects" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try uxEvent(&h,
        \\{"type":"tool_start","seq":1,"name":"write","call_id":"w","args_summary":"one"}
    );
    try uxEvent(&h,
        \\{"type":"tool_end","seq":2,"name":"write","call_id":"w","display":{"kind":"diff","path":"one"}}
    );
    h.state.turn_interrupt_requested = true;
    try std.testing.expect(h.state.turnPhase(h.state.md.currentMetrics().?) == .stopping);
    const before = h.state.path_generation;
    const usage =
        \\{"type":"turn_stats","seq":3,"prompt_tokens":100,"cached_tokens":80,"completion_tokens":10}
    ;
    try uxEvent(&h, usage);
    try uxEvent(&h, usage);
    try uxEvent(&h,
        \\{"type":"tool_start","seq":4,"name":"write","call_id":"w","args_summary":"two"}
    );
    try std.testing.expect(h.state.md.currentMetrics().?.outcome == null and h.state.md.active_tool_count == 1);
    const result =
        \\{"type":"tool_end","seq":5,"name":"write","call_id":"w","display":{"kind":"diff","path":"two"}}
    ;
    try uxEvent(&h, result);
    try uxEvent(&h, result);
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false,"err_msg":"interrupted"}
    );
    try std.testing.expect(h.state.path_generation > before and h.state.chrome.modified_files.items.len == 2);
    try std.testing.expectEqual(2, h.state.md.currentMetrics().?.tool_count);
    try std.testing.expectEqual(100, h.state.session_total_prompt_tokens);
    try std.testing.expectEqual(80, h.state.session_total_cached_tokens);
    try std.testing.expectEqual(10, h.state.session_total_completion_tokens);
    try h.render();
    try std.testing.expect(try h.screenHas("■ 已停止"));
}

test "an empty final assistant entry still restores the confirmed receipt" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    const page = try std.json.parseFromSlice(std.json.Value, a,
        \\{"messages":[{"role":"user","turn_id":7,"content":"past prompt"},
        \\ {"role":"assistant","turn_id":7,"content":"","turn_summary":{"model":"saved","elapsed_ms":1400,"tok_per_sec":0}},
        \\ {"role":"system","turn_id":7,"content":"later notice"}]}
    , .{});
    defer page.deinit();
    try rpc.hydrateTranscriptMessages(a, &h.state, page.value.object);
    try h.render();
    try std.testing.expect(try h.screenHas("✓ 回复完成"));
    try std.testing.expect((try locate(&h, "saved · 1.4s")).row < (try locate(&h, "later notice")).row);
    try std.testing.expect(!try h.screenHas("0 tok/s"));
}

test "paging in a prompt restores the reply footer on screen" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    const end = try std.json.parseFromSlice(std.json.Value, a,
        \\{"messages":[{"role":"tool","turn_id":7,"name":"read","content":"data"},
        \\ {"role":"assistant","turn_id":7,"content":"past reply","turn_summary":{"model":"saved","elapsed_ms":1400,"tok_per_sec":31}},
        \\ {"role":"user","turn_id":9,"content":"next"}]}
    , .{});
    defer end.deinit();
    try rpc.hydrateTranscriptMessages(a, &h.state, end.value.object);
    const start = try std.json.parseFromSlice(std.json.Value, a,
        \\{"messages":[{"role":"user","turn_id":7,"content":"past prompt"}]}
    , .{});
    defer start.deinit();
    h.state.transcript_messages_req_epoch = h.state.session_epoch;
    h.state.transcript_messages_req_gen = h.state.branch_generation;
    try rpc.applySessionMessagesPayload(a, &h.state, start.value.object);
    try h.render();
    try std.testing.expect(try h.screenHas("saved · 1.4s · 31 tok/s"));
    const header = try locate(&h, "✓ 回复完成");
    h.state.shimmer_enabled = false;
    try clickAt(&h, header.col, header.row);
    try h.render();
    try std.testing.expect(try h.screenHas("工具调用 1 次"));
}

test "keyboard inspection during the first disclosure frame selects a visible row" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 38);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    try st.md.appendUserMessage(a, "检查");
    st.beginMetrics();
    try st.md.feedThinking(a, "first\nsecond");
    try st.md.feedReply(a, "结果");
    try st.md.finalizeIncompleteTurn(a, .completed);
    try st.composer.appendSlice(a, "draft");
    try h.render();
    const header = try locate(&h, "✓ 回复完成");
    try clickAt(&h, header.col, header.row);
    try h.render();
    try std.testing.expect(st.row_cache.hidden_rows > 0);
    try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
    try h.render();
    try std.testing.expect(st.focus_key != null);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try h.render();
    try std.testing.expectEqualStrings("draft", st.composer.items);
}

test "global disclosure keeps the second turn focused above a draft across motion and sticky banners" {
    const a = std.testing.allocator;
    const Case = enum { already_open, already_open_smooth, sticky, moving };
    for ([_]Case{ .already_open, .already_open_smooth, .sticky, .moving }) |scenario| {
        var h = try Harness.init(a, std.testing.io, 84, 24);
        defer h.deinit();
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs = TuiAppState.focus_defaults;
        st.md.clock_override_ms = 100;
        st.pacer.smooth = scenario == .already_open_smooth or scenario == .moving;
        try st.md.appendUserMessage(a, "first");
        st.beginMetrics();
        for (0..60) |_| try st.md.feedThinking(a, "line\n");
        try st.md.feedReply(a, "one");
        try st.md.finalizeIncompleteTurn(a, .completed);
        try st.md.appendUserMessage(a, "second");
        st.beginMetrics();
        try st.md.feedReply(a, "two");
        try st.md.finalizeIncompleteTurn(a, .completed);
        try state_mod.insertSanitizedText(a, st, "draft");
        try h.render();
        const last = try locate(&h, "second");
        const header = try locate(&h, "✓ 回复完成");
        var row = last.row;
        while (row < h.vx.screen.height and h.state.visible_hits[row - h.state.visible_hit_top_y].fold_key == null) row += 1;
        try std.testing.expect(row > header.row and row < h.vx.screen.height);
        const second = st.visible_hits[row - st.visible_hit_top_y].fold_key.?;
        switch (scenario) {
            .sticky => {
                // At 18 rows the second disclosure is on the final content row.
                try h.vx.resize(a, &h.out.writer, .{ .cols = 84, .rows = 18, .x_pixel = 0, .y_pixel = 0 });
                st.auto_scroll = false;
                st.timeline_vp.scroll_offset = 0;
            },
            .moving => try clickAt(&h, header.col, header.row),
            else => {
                try clickAt(&h, header.col, row);
                st.md.clock_override_ms = 300;
            },
        }
        try h.render();
        if (scenario == .sticky) try std.testing.expect(st.visible_hits[st.last_body_rows - 1].fold_key == second);
        if (scenario == .moving) try std.testing.expect(st.row_cache.hidden_rows > 0);
        try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try h.render();
        const key = st.focus_key.?;
        try std.testing.expectEqual(second, key);
        if (scenario == .already_open or scenario == .already_open_smooth) try std.testing.expect(st.foldOverride(key) == false);
        if (scenario == .moving) {
            for ([_]i64{ 125, 200, 300 }) |now| {
                st.md.clock_override_ms = now;
                try h.render();
                try std.testing.expect(st.focus_key == key);
            }
        }
        for ([_]i64{ 400, 600, 800 }) |now| {
            st.md.clock_override_ms = now;
            try press(&h, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
            for ([_]i64{ 0, 80, 180 }) |delta| {
                st.md.clock_override_ms = now + delta;
                try h.render();
                try std.testing.expect(st.focus_key == key);
            }
        }
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expectEqualStrings("draft", st.composer.items);
        try std.testing.expect(st.req_turn_send == null and !st.is_running);
    }
}

test "long steered disclosures keep the selected prompt and never submit a draft" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |keyboard| {
        var h = try Harness.init(a, std.testing.io, 84, 24);
        defer h.deinit();
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs = TuiAppState.focus_defaults;
        st.md.clock_override_ms = 100;
        st.pacer.smooth = keyboard;
        try st.md.appendUserMessage(a, "检查");
        st.beginMetrics();
        st.is_running = true;
        for (0..60) |_| try st.md.feedThinking(a, "line\n");
        try st.md.appendUserMessage(a, "继续");
        st.beginMetrics();
        try st.md.feedReply(a, "结果");
        try st.md.finalizeIncompleteTurn(a, .completed);
        st.is_running = false;
        try state_mod.insertSanitizedText(a, st, "draft");
        try h.render();
        if (!keyboard) {
            const first = try locate(&h, "已在下方继续");
            try clickAt(&h, first.col, first.row);
            try h.render();
            try std.testing.expectEqual(first, try locate(&h, "已在下方继续"));
            try std.testing.expect(try h.screenHas("line"));
            continue;
        }
        try press(&h, .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } });
        try h.render();
        const focused = st.focus_key.?;
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        for ([_]i64{ 100, 160, 230, 300 }) |ms| {
            st.md.clock_override_ms = ms;
            try h.render();
            try std.testing.expect(st.focus_key == focused);
            try std.testing.expect(try h.screenHas("回复完成"));
        }
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        st.md.clock_override_ms = 450;
        try h.render();
        try std.testing.expectEqualStrings("draft", st.composer.items);
        try std.testing.expect(!st.is_running and st.req_turn_send == null);
    }
}

test "the first fold frame keeps a long disclosure anchored" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 24);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    try st.md.appendUserMessage(a, "检查");
    st.beginMetrics();
    for (0..60) |_| try st.md.feedThinking(a, "line\n");
    try st.md.feedReply(a, "结果");
    try st.md.finalizeIncompleteTurn(a, .completed);
    try h.render();
    const header = try locate(&h, "✓ 回复完成");
    try clickAt(&h, header.col, header.row);
    for ([_]i64{ 100, 165, 310 }) |ms| {
        st.md.clock_override_ms = ms;
        try h.render();
        try std.testing.expect(!st.auto_scroll);
        try std.testing.expectEqual(header.row, (try locate(&h, "✓ 回复完成")).row);
    }
    const cycle: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } };
    // Remove the local choice so both presses change the disclosure.
    st.clearFoldOverrides();
    try h.render();
    for ([_]i64{ 400, 600 }) |now| {
        st.md.clock_override_ms = now;
        try press(&h, cycle);
        try std.testing.expect(st.fold_motion != null);
        st.md.clock_override_ms = now + 60;
        try h.render();
        try std.testing.expect(st.row_cache.hidden_rows > 0);
        st.md.clock_override_ms = now + 190;
        try h.render();
        try std.testing.expect(st.fold_motion == null);
    }
}

test "discarded line indices do not erase another prompt's stable disclosure key" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 28);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.md.next_line_id = 4;
    try st.md.appendUserMessage(a, "first");
    st.beginMetrics();
    const key = (@as(u64, 2) << 48) | st.md.lines.items[0].stable_id;
    try st.toggleFoldOverride(a, key, true);
    st.focus_key = key;
    try st.md.feedReply(a, "a\nb\nc\nd\ne\n");
    try std.testing.expect(st.md.lines.items.len > 4);
    st.pruneDiscardedFoldOverrides();
    st.md.discardCurrentAttempt(a);
    try std.testing.expect(st.foldOverride(key) == false and st.focus_key == key);
}

test "interleaved activity animates while prose stays visible and Ctrl+O restores a manual disclosure" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 86, 38);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    try st.md.appendUserMessage(a, "检查");
    st.beginMetrics();
    try st.md.feedReply(a, "开头\n");
    try st.md.appendToolStartWithTarget(a, "r", "read", "notes.txt");
    try st.md.appendToolEndWithTarget(a, "r", "read", "notes.txt", false, "ok");
    try st.md.feedReply(a, "结尾");
    try st.md.finalizeIncompleteTurn(a, .completed);
    try h.render();
    const header = try locate(&h, "✓ 回复完成");
    try clickAt(&h, header.col, header.row);
    try h.render();
    try std.testing.expect(st.row_cache.hidden_runs.len == 2);
    try std.testing.expect(!try h.screenHas("notes.txt"));
    try std.testing.expect(try h.screenHas("开头") and try h.screenHas("结尾"));
    st.md.clock_override_ms = 180;
    try h.render();
    try std.testing.expect(try h.screenHas("工具调用 1 次") and !try h.screenHas("notes.txt"));
    st.md.clock_override_ms = 270;
    try h.render();
    try std.testing.expect(try h.screenHas("notes.txt"));
    const cycle: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } };
    for (0..2) |_| {
        try press(&h, cycle);
        try h.render();
        st.md.clock_override_ms.? += 95;
        try h.render();
        try std.testing.expect(st.fold_motion == null and try h.screenHas("notes.txt"));
    }
    try std.testing.expect(st.global_detail_fold == .inherit);
    try clickAt(&h, header.col, header.row);
    st.md.clock_override_ms.? += 90;
    try h.render();
    try std.testing.expect(!try h.screenHas("notes.txt"));
    try std.testing.expect(try h.screenHas("开头") and try h.screenHas("结尾"));
}

test "compact disclosure reverses in place without hiding a reply or replaying its status" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 38);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.md.clock_override_ms = 100;
    try st.md.appendUserMessage(a, "检查");
    st.beginMetrics();
    try st.md.feedThinking(a, "a\nb\nc\nd\ne\nf");
    try st.md.feedReply(a, "结果");
    try st.md.finalizeIncompleteTurn(a, .completed);
    try h.render();
    const header = try locate(&h, "✓ 回复完成");
    const base = try locate(&h, "结果");
    try clickAt(&h, header.col, header.row);
    try h.render();
    st.md.clock_override_ms = 180;
    try h.render();
    const half = try locate(&h, "结果");
    try std.testing.expect(half.row > base.row and st.row_cache.hidden_rows > 0);
    try clickAt(&h, header.col, header.row);
    try h.render();
    try std.testing.expectEqual(half, try locate(&h, "结果"));
    st.md.clock_override_ms = 250;
    try h.render();
    try std.testing.expectEqual(header, try locate(&h, "✓ 回复完成"));
    try std.testing.expectEqual(base, try locate(&h, "结果"));
    try std.testing.expect(st.fold_motion == null);
}

test "closing a disclosure keeps keyboard inspection on its surviving header" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |global| {
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs = TuiAppState.focus_defaults;
        st.md.clock_override_ms = 100;
        try st.md.appendUserMessage(a, "检查");
        st.beginMetrics();
        try st.md.feedThinking(a, "first\nsecond");
        try st.md.feedReply(a, "answer");
        try st.md.finalizeIncompleteTurn(a, .completed);
        try state_mod.insertSanitizedText(a, st, "unsent");
        try h.render();
        const header = try locate(&h, "✓ 回复完成");
        const parent = st.visible_hits[header.row - st.visible_hit_top_y].fold_key.?;
        const cycle: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .ctrl = true } };
        const up: vaxis.Key = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } };
        if (global) try press(&h, cycle) else try clickAt(&h, header.col, header.row);
        st.md.clock_override_ms = 300;
        try h.render();
        try std.testing.expect(try h.screenHas("second"));
        if (global) {
            try press(&h, up);
            try h.render();
            try std.testing.expect(st.focus_key != null and st.focus_key != parent);
            try press(&h, cycle);
        } else {
            try clickAt(&h, header.col, header.row);
            try h.render();
            try press(&h, up);
        }
        for ([_]i64{ 300, 360, 450 }) |now| {
            st.md.clock_override_ms = now;
            try h.render();
            try std.testing.expect(st.focus_key == parent);
        }
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try h.render();
        try std.testing.expectEqualStrings("unsent", st.composer.items);
        try std.testing.expect(st.req_turn_send == null and !st.is_running);
    }
}

test "grouped pending thought wraps at the same column as committed detail" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 80, 32);
    defer h.deinit();
    const st = &h.state;
    st.focus_layout = true;
    st.chrome.sidebar_hidden = true;
    st.timeline_prefs = TuiAppState.focus_defaults;
    st.pacer.smooth = false;
    st.is_running = true;
    try st.md.appendUserMessage(a, "检查");
    st.beginMetrics();
    const before: [72]u8 = @splat('a');
    const after: [80]u8 = @splat('b');
    try st.md.feedThinking(a, before ++ "X" ++ after);
    try h.render();
    try press(&h, .{ .codepoint = 'o', .mods = .{ .ctrl = true } });
    try h.render();
    const x = try locate(&h, "X");
    try std.testing.expect(x.row > (try locate(&h, "思考过程")).row);
    try st.md.feedThinking(a, "\nmore");
    try h.render();
    try std.testing.expectEqual(x, try locate(&h, "X"));
}

test "compact live steps replace one row across newlines, fast commands, waiting and the final answer" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 36, 80 }) |cols| {
        var h = try Harness.init(gpa, std.testing.io, cols, 28);
        defer h.deinit();
        const st = &h.state;
        st.focus_layout = true;
        st.timeline_prefs = TuiAppState.focus_defaults;
        st.is_running = true;
        const md = &st.md;
        try md.appendUserMessage(gpa, "检查");
        st.beginMetrics();
        try h.render();
        const anchor = try locate(&h, "◐");
        const height = st.row_cache.last_total_rows;
        try md.feedThinking(gpa, "先看");
        try h.render();
        const misses = st.row_cache.misses;
        try md.feedThinking(gpa, "目录");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 先看目录"));
        try std.testing.expectEqual(misses, st.row_cache.misses);
        try md.feedThinking(gpa, "\n\n");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 先看目录"));
        for (0..500) |_| try md.feedThinking(gpa, "长行");
        try md.feedThinking(gpa, "终点\tA");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 …"));
        try std.testing.expectEqual(anchor.row, (try locate(&h, "终点 A")).row);
        try std.testing.expect(!try h.screenHas("先看目录"));
        try std.testing.expectEqual(height, st.row_cache.last_total_rows);
        // Usage closes the segment just before the tool start.
        try md.flushPending(gpa);
        try h.render();
        try std.testing.expectEqual(anchor.row, (try locate(&h, "终点 A")).row);
        try std.testing.expect(!try h.screenHas("✓"));
        try md.feedText(gpa, "\n \n");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 …"));
        try std.testing.expectEqual(height, st.row_cache.last_total_rows);

        const compound = "cd src; make test && echo done && echo more";
        try md.appendToolStartWithTarget(gpa, "compound", "bash", compound);
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 执行命令 cd src;"));
        try md.appendToolEndWithTarget(gpa, "compound", "bash", compound, false, "");
        for ([_][]const u8{ "ls", "sed" }) |name| {
            const command = try gpa.print("cd /workspace/very-long-folder/temporary-file-fixture/subdirectory/src && {s}", .{name});
            defer gpa.free(command);
            try md.appendToolStartWithTarget(gpa, name, "bash", command);
            try h.render();
            try std.testing.expectEqual(anchor, try locate(&h, "◐ 执行命令 cd … &&"));
            try std.testing.expectEqual(anchor.row, (try locate(&h, name)).row);
            try std.testing.expectEqual(height, st.row_cache.last_total_rows);
            try md.appendToolEndWithTarget(gpa, name, "bash", command, false, "ok");
            try h.render();
            try std.testing.expectEqual(anchor, try locate(&h, "◐ 命令完成 cd … &&"));
            try std.testing.expectEqual(height, st.row_cache.last_total_rows);
            try md.feedText(gpa, "\n");
            try h.render();
            try std.testing.expectEqual(anchor, try locate(&h, "◐ 命令完成 cd … &&"));
        }
        try md.feedThinking(gpa, "检查结果\n\n");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 检查结果"));
        try md.feedThinking(gpa, "整理");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 思考中 整理"));
        try std.testing.expect(!try h.screenHas("检查结果"));
        try std.testing.expectEqual(height, st.row_cache.last_total_rows);
        try md.feedReply(gpa, "正文");
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "◐ 正在回复"));
        try std.testing.expectEqual(anchor.row + 2, (try locate(&h, "正文")).row);
        try md.feedText(gpa, "\n\n");
        try md.finalizeIncompleteTurn(gpa, .completed);
        st.is_running = false;
        try h.render();
        try std.testing.expectEqual(anchor, try locate(&h, "✓ 回复完成"));
        try std.testing.expect(!try h.screenHas("◐"));
    }
}

test "workbench keeps grouped actions anchored and never reintroduces a waiting row" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 80, 28);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.timeline_prefs = TuiAppState.focus_defaults;
    h.state.is_running = true;
    h.state.shimmer_enabled = false;
    try h.state.md.appendUserMessage(gpa, "先看文件");
    h.state.beginMetrics();
    try h.state.md.feedThinking(gpa, "first");
    try h.render();
    const mark = try locate(&h, "● 思考中");
    try h.state.md.appendToolStartWithTarget(gpa, "r", "read", "src/file.zig");
    try h.render();
    try std.testing.expectEqual(mark, try locate(&h, "● 读取文件"));
    try clickAt(&h, mark.col, mark.row);
    try h.render();
    try std.testing.expectEqual(mark, try locate(&h, "● 读取文件"));
    try std.testing.expect(try h.screenHas("• 读取文件"));
    var active: usize = 0;
    for (h.vx.screen.buf) |cell| {
        if (std.mem.eql(u8, cell.char.grapheme, "●")) active += 1;
    }
    try std.testing.expectEqual(1, active);
    try clickAt(&h, mark.col, mark.row);
    try h.render();
    try h.state.md.appendToolEndWithTarget(gpa, "r", "read", "src/file.zig", false, "done");
    try h.render();
    try std.testing.expectEqual(mark, try locate(&h, "● 已读取 src/file.zig"));
    try h.state.md.feedReply(gpa, "读完");
    try h.render();
    try std.testing.expectEqual(mark, try locate(&h, "● 正在回复"));
    try std.testing.expect(!try h.screenHas("共 "));
    const answer = try locate(&h, "读完");
    try std.testing.expectEqual(mark.row + 2, answer.row);
    try h.state.md.feedReply(gpa, "了。\n");
    try h.state.md.finalizeIncompleteTurn(gpa, .completed);
    h.state.is_running = false;
    try h.render();
    try std.testing.expectEqual(answer, try locate(&h, "读完了。"));
    try std.testing.expectEqual(mark, try locate(&h, "✓ 回复完成"));
    try h.state.md.appendUserMessage(gpa, "继续");
    h.state.beginMetrics();
    h.state.is_running = true;
    try h.render();
    const second = try locate(&h, "继续");
    try std.testing.expectEqual(answer.row + (if (h.state.md.turn_metrics.items[0].model_len != 0) @as(u16, 6) else 4), second.row);
    try std.testing.expectEqual(answer.col, second.col);
    try std.testing.expectEqual(second.row + 3, (try locate(&h, "●")).row);
}

test "workbench preserves wrapped list and quote alignment when streaming commits the line" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 32, 26);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.is_running = true;
    try h.state.md.appendUserMessage(gpa, "说明");
    try h.state.md.feedText(gpa, "- 这里有十三个汉字填满第一行换行");
    try h.render();
    const first = try locate(&h, "说明");
    const wrapped = try locate(&h, "换行");
    try std.testing.expectEqual(first.col, wrapped.col);
    try std.testing.expectEqual(first.row + 3, wrapped.row);
    try h.state.md.feedText(gpa, "\n> 引用段落");
    try h.render();
    const quoted = try locate(&h, "引用段落");
    try std.testing.expectEqual(first.col, quoted.col);
    try std.testing.expectEqual(wrapped, try locate(&h, "换行"));
    try h.state.md.feedText(gpa, "\n");
    h.state.is_running = false;
    try h.render();
    try std.testing.expectEqual(quoted, try locate(&h, "引用段落"));
}

test "workbench meters stay anchored with compact gaps at every breakpoint" {
    const gpa = std.testing.allocator;
    for ([_]u16{ 36, 40, 51, 52, 63, 64, 80, 90, 99, 100, 120 }) |width| {
        var h = try Harness.init(gpa, std.testing.io, width, 24);
        defer h.deinit();
        h.state.focus_layout = true;
        try h.state.md.appendUserMessage(gpa, "问");
        try h.render();
        const origin = try locate(&h, "问");
        const prompt = try locate(&h, "›");
        try std.testing.expectEqual(@as(u16, 2), prompt.col);
        try std.testing.expect(!try h.screenHas("▸▸"));
        try std.testing.expect(!try h.screenHas("◎"));
        const usage = try locate(&h, "○");
        const cache = try locate(&h, "命中 —");
        const unit = try locate(&h, if (width < 52) "t/s" else "tok/s");
        for ([_]u32{ 7, 84, 214, 1000 }) |rate| {
            const m = h.state.md.currentMetrics().?;
            m.* = .{};
            m.record(3200, 16000, false, 1600, 3000, false, rate);
            try h.render();
            try std.testing.expectEqual(origin, try locate(&h, "问"));
            try std.testing.expectEqual(usage, try locate(&h, "◔"));
            try std.testing.expectEqual(cache, try locate(&h, "命中 50%"));
            try std.testing.expect(h.state.metricsAt(@intCast(unit.row), @intCast(unit.col)));
            try std.testing.expect(h.state.metricsAt(@intCast(cache.row), @intCast(cache.col)));
            try std.testing.expectEqual(unit, try locate(&h, if (width < 52) "t/s" else "tok/s"));
        }
        try std.testing.expectEqual(unit.col - 5, (try locate(&h, "1000 ")).col);
        h.state.panel.fieldPtr(.language).selected_opt = 1;
        state_mod.syncLocalStateFromPanelField(&h.state, .language);
        try h.render();
        try std.testing.expectEqual(unit.col - 5, (try locate(&h, "1000 ")).col);
        try std.testing.expectEqual(cache, try locate(&h, "Hit  50%"));
        h.state.md.currentMetrics().?.live_rate = 1000;
        try h.render();
        try std.testing.expectEqual(unit, try locate(&h, if (width < 52) "t/s" else "tok/s"));
        try std.testing.expect(try h.screenHas(if (width < 52) "~1000 t/s " else "~1000 tok/s "));
        try std.testing.expectEqual(usage, try locate(&h, "◔"));
        h.state.md.currentMetrics().?.live_rate = 12345;
        try h.render();
        try std.testing.expect(try h.screenHas("~12k "));
        try std.testing.expectEqual(unit, try locate(&h, if (width < 52) "t/s" else "tok/s"));
    }
}

test "workbench group headings start at their first label and share a divider" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 90, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    const cases = .{
        .{ '1', "模型与上下文", "模型 " },
        .{ '2', "暂无回合记录", "本轮解码" },
        .{ '4', "当前会话", "工作区" },
        .{ '5', "输入", "Enter " },
        .{ '6', "显示详细度", "预设" },
    };
    inline for (cases) |case| {
        try press(&h, .{ .codepoint = 'p', .mods = .{ .ctrl = true } });
        try press(&h, .{ .codepoint = case[0] });
        try h.render();
        if (case[0] == '2') {
            try std.testing.expect(try h.screenHas("— tok/s"));
            const decode = try locate(&h, "本轮解码");
            try std.testing.expectEqual(decode.col, (try locate(&h, "上下文")).col);
            try std.testing.expectEqual(decode.col, (try locate(&h, "缓存命中")).col);
            try std.testing.expect(!try h.screenHas("tok/s  —"));
        }
        const heading = try locate(&h, case[1]);
        const label = try locate(&h, case[2]);
        try std.testing.expectEqual(heading.col, label.col);
        try std.testing.expectEqualStrings("─", h.vx.screen.readCell(heading.col + 29, heading.row).?.char.grapheme);
        try press(&h, .{ .codepoint = vaxis.Key.escape });
        try h.render();
    }
}

test "workbench icons and animated frames occupy exactly one terminal cell" {
    var h = try Harness.init(std.testing.allocator, std.testing.io, 80, 24);
    defer h.deinit();
    const win = h.vx.window();
    inline for (@typeInfo(theme.Glyph).@"struct".decl_names) |name| {
        const mark = @field(theme.Glyph, name);
        if (@typeInfo(@TypeOf(mark)) == .pointer) {
            try std.testing.expectEqual(1, win.gwidth(mark));
            try std.testing.expectEqual(1, theme.utf8DisplayWidth(mark));
        }
    }
    h.state.shimmer_enabled = true;
    for (0..10) |phase| {
        h.state.shimmer_phase = @intCast(phase);
        try std.testing.expectEqual(1, win.gwidth(h.state.activityMark()));
    }
    for (0..101) |pct| try std.testing.expectEqual(1, win.gwidth(theme.Glyph.contextGauge(true, pct)));
}

test "workbench agent list offers only actions available on the selected row" {
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, std.testing.io, 100, 30);
    defer h.deinit();
    h.state.focus_layout = true;
    h.state.agents_modal_open = true;
    try h.render();
    try std.testing.expect(try h.screenHas("› root"));
    try std.testing.expect(try h.screenHas("r 刷新"));
    try std.testing.expect(!try h.screenHas("x 中断"));
    try std.testing.expect(!try h.screenHas("↑↓ 选择"));
    try h.state.upsertSubagent(gpa, .{ .session_id = "worker", .role = "coder", .status = .running });
    try h.state.upsertSubagent(gpa, .{ .session_id = "done", .role = "tester", .status = .completed });
    h.state.agents_vp.selected = 1;
    try h.render();
    try std.testing.expect(try h.screenHas("↑↓ 选择"));
    try std.testing.expect(try h.screenHas("x 中断"));
    const label = try locate(&h, "coder");
    h.state.agents_vp.selected = 2;
    try h.render();
    try std.testing.expect(!try h.screenHas("x 中断"));
    try std.testing.expect(try h.screenHas("Enter 查看"));
    try std.testing.expect(try h.screenHas("└─ ✓ [tester]"));
    try std.testing.expectEqual(label, try locate(&h, "coder"));
}

test "durable queue: earlier attached turns cannot claim a pending prompt or its interrupt" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ true, false }) |stop| {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_shared.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "local", st);
        try rpc.sendSteerRpc(a, &h.client, st, "more");
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"other","turn_id":2,"client_op_id":"other2"}
        );
        if (stop) try press(&h, .{ .codepoint = vaxis.Key.escape });
        {
            const wire_pre = try tmp.dir.readFileAlloc(std.testing.io, "durable_shared.ndjson", a, .limited(8192));
            defer a.free(wire_pre);
            try std.testing.expectEqual(0, std.mem.count(u8, wire_pre, "turn/interrupt"));
            try std.testing.expectEqual(0, std.mem.count(u8, wire_pre, "turn/inject"));
        }
        try uxEvent(&h,
            \\{"type":"done","turn_id":2,"ok":true}
        );
        try std.testing.expect(st.is_running and st.awaiting_turn_start and st.req_turn_inject == null);
        const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":3,\"targeted_interrupt\":true,\"targeted_steer\":true,\"prompt\":\"local\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
        defer a.free(start);
        try event(&h, start);
        const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_shared.ndjson", a, .limited(8192));
        defer a.free(wire);
        try std.testing.expectEqual(1, std.mem.count(u8, wire, if (stop) "turn/interrupt" else "turn/inject"));
        try std.testing.expectEqual(0, std.mem.count(u8, wire, if (stop) "turn/inject" else "turn/interrupt"));
        try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_turn\":3"));
    }
}

test "durable queue: pre-start validation failure on follow-up saves Ctrl+R retry and refreshes queue" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_invalid.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_id = st.req_session_subscribe.?;
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":2,\"mode\":\"follow_up\",\"client_op_id\":\"op-bad\",\"text\":\"read @missing.txt\"}}],\"version\":1,\"paused\":false,\"held_version\":0}}}}}}", .{sub_id});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try std.testing.expect(st.durable_queue);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try uxEvent(&h,
        \\{"type":"done","ok":true,"turn_id":7}
    );
    // Claimed item has already left queue/list before its pre-start validation failure arrives.
    const empty_q = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":2,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(empty_q);
    try event(&h, empty_q);
    try std.testing.expectEqual(@as(usize, 0), st.queue.items.items.len);
    try std.testing.expect(st.req_queue_list == null);
    try uxEvent(&h,
        \\{"type":"done","ok":false,"turn_id":8,"err_msg":"InvalidReference","client_op_id":"op-bad","prompt":"read @missing.txt"}
    );
    try std.testing.expect(st.req_queue_list != null);
    try std.testing.expect(st.queue_auto_paused);
    try std.testing.expectEqualStrings("read @missing.txt", st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("read @missing.txt", st.composer.items);
    // Same guarantee on the main done path (e.g. unstarted first turn with empty queue/list).
    st.clearComposerDraft(a);
    st.clearRetry(a);
    try uxEvent(&h,
        \\{"type":"done","ok":false,"turn_id":9,"err_msg":"InvalidReference","prompt":"first @missing.txt"}
    );
    try std.testing.expectEqualStrings("first @missing.txt", st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings("first @missing.txt", st.composer.items);
}

test "durable queue: concurrent deletion invalidates pending Delete confirmation instead of removing shifted item" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_del.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":3,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    try press(&h, .{ .codepoint = vaxis.Key.delete });
    try std.testing.expectEqual(.cancel, st.queue_action);
    try std.testing.expectEqual(@as(u64, 10), st.queue_cancel_id);
    const list_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":4,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_list.?});
    defer a.free(list_ok);
    try event(&h, list_ok);
    try std.testing.expectEqual(.follow_up, st.queue_action);
    try std.testing.expectEqual(@as(u64, 0), st.queue_cancel_id);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue and st.req_queue_change == null);
    try std.testing.expectEqualStrings("B", st.composer.items);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_del.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "queue/remove"));
}

test "durable queue: edit conflict -32010 preserves queue_hold so closing releases hold" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_hold.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":3,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    if (st.req_queue_list) |lid| {
        const l1 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{lid});
        defer a.free(l1);
        try event(&h, l1);
    }
    try std.testing.expectEqual(@as(u64, 3), st.queue_hold);
    try std.testing.expect(st.queue_waiting);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = '!', .text = "!" });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    const edit_conflict = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32010,\"message\":\"QueueChanged\"}}}}", .{st.req_queue_change.?});
    defer a.free(edit_conflict);
    try event(&h, edit_conflict);
    try std.testing.expectEqual(@as(u64, 3), st.queue_hold);
    try std.testing.expect(st.queue_waiting);
    try std.testing.expect(st.req_queue_list != null);
    const list_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}},{{\"id\":11,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B edited\"}}],\"version\":4,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_list.?});
    defer a.free(list_ok);
    try event(&h, list_ok);
    try std.testing.expectEqual(@as(u64, 3), st.queue_hold);
    try std.testing.expect(st.queue_waiting);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_hold.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "queue/resume"));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_hold\":3"));
}

test "durable queue: unstarted send paused by queue_changed clears awaiting_turn_start so R resumes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_unstarted.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[],\"version\":1,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try std.testing.expect(st.is_running and st.awaiting_turn_start);
    try uxEvent(&h,
        \\{"type":"queue_changed","paused":true,"running":false}
    );
    try std.testing.expect(!st.is_running and !st.awaiting_turn_start and st.queue_auto_paused);
    const list_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":2,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":2,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(list_ok);
    try event(&h, list_ok);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = 'r', .text = "r" });
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_unstarted.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "queue/resume"));
}

test "durable queue: steer commits to timeline and history only on steer_applied, not at ACK" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_steer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[],\"version\":1,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"first","turn_id":7}
    );
    try rpc.sendSteerRpc(a, &h.client, st, "original steer");
    const ack = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"steer\"}}}}", .{st.req_turn_inject.?});
    defer a.free(ack);
    try event(&h, ack);
    try std.testing.expectEqual(@as(usize, 1), st.md.turn_count);
    try std.testing.expectEqual(@as(usize, 1), st.historyLen());
    try uxEvent(&h,
        \\{"type":"steer_applied","turn_id":7,"id":3,"client_op_id":"op-s","text":"edited steer"}
    );
    try std.testing.expectEqual(@as(usize, 2), st.md.turn_count);
    try std.testing.expect(st.md.currentMetrics().?.continues_previous);
    try std.testing.expectEqual(@as(usize, 2), st.historyLen());
    try std.testing.expectEqualStrings("edited steer", st.historyAt(1));
}

test "durable queue: R resume waits for in-flight queue/list so expected_version is current" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_r_defer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"queued\"}}],\"version\":2,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"queued\"}}],\"version\":2,\"paused\":false,\"held_version\":2}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    if (st.req_queue_list) |lid| {
        const l1 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"queued\"}}],\"version\":2,\"paused\":false,\"held_version\":2}}}}", .{lid});
        defer a.free(l1);
        try event(&h, l1);
    }
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false,"error":"HttpBadRequest (400): refused"}
    );
    try std.testing.expect(st.queue_auto_paused and st.req_queue_list != null);
    try press(&h, .{ .codepoint = 'r', .text = "r" });
    try std.testing.expect(st.queue_resume_digest != null);
    try std.testing.expect(st.req_queue_change == null);
    const l2 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"queued\"}}],\"version\":3,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(l2);
    try event(&h, l2);
    try std.testing.expect(st.queue_resume_digest == null);
    try std.testing.expect(st.req_queue_change != null);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_r_defer.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"queue/resume\""));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_version\":3"));
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"expected_hold\":2"));
}

test "durable queue: R resume does not send queue/resume when queue changed before queue/list returns" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_r_changed.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"original A\"}}],\"version\":2,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"original A\"}}],\"version\":2,\"paused\":false,\"held_version\":2}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    if (st.req_queue_list) |lid| {
        const l1 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"original A\"}}],\"version\":2,\"paused\":false,\"held_version\":2}}}}", .{lid});
        defer a.free(l1);
        try event(&h, l1);
    }
    try uxEvent(&h,
        \\{"type":"done","turn_id":7,"ok":false,"error":"HttpBadRequest (400): refused"}
    );
    try std.testing.expect(st.queue_auto_paused and st.req_queue_list != null);
    try press(&h, .{ .codepoint = 'r', .text = "r" });
    try std.testing.expect(st.queue_resume_digest != null and !st.queue.focused);
    const l2 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"edited by peer\"}}],\"version\":3,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(l2);
    try event(&h, l2);
    try std.testing.expect(st.queue_resume_digest == null);
    try std.testing.expect(st.queue.focused);
    try std.testing.expect(st.req_queue_change == null);
    try std.testing.expectEqualStrings(st.language().text("Queue changed · review and press R again", "队列已更新 · 请核对后再按 R"), st.notice());
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_r_changed.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"method\":\"queue/resume\""));
}

test "durable queue: follow_up turn/inject does not consume pending steer while awaiting_turn_start" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Case 1: follow_up ACK arrives, then matching turn_started dispatches steer with expected_turn.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_fu_ok.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "root", st);
        const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
        defer a.free(send_ok);
        try event(&h, send_ok);
        try std.testing.expect(st.awaiting_turn_start);
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        try std.testing.expectEqual(@as(usize, 1), st.pending_steers.items.items.len);
        try std.testing.expect(st.req_turn_inject == null);
        try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", "B");
        try std.testing.expect(st.req_turn_inject != null and st.inject_follow_up);
        try std.testing.expectEqualStrings("B", st.pending_follow_up_inject.?);
        const fu_ack = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"follow_up\"}}}}", .{st.req_turn_inject.?});
        defer a.free(fu_ack);
        try event(&h, fu_ack);
        try std.testing.expect(st.req_turn_inject == null and !st.inject_follow_up);
        try std.testing.expect(st.pending_follow_up_inject == null);
        try std.testing.expectEqual(@as(usize, 1), st.pending_steers.items.items.len);
        try std.testing.expectEqualStrings("A", st.pending_steers.items.items[0].text);
        const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":9,\"targeted_steer\":true,\"prompt\":\"root\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
        defer a.free(start);
        try event(&h, start);
        const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_fu_ok.ndjson", a, .limited(8192));
        defer a.free(wire);
        try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"mode\":\"follow_up\",\"text\":\"B\""));
        try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"mode\":\"steer\",\"text\":\"A\",\"expected_turn\":9"));
    }
    // Case 2: follow_up error restores B to composer draft while keeping steer A queued.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_fu_err.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "root", st);
        try rpc.sendSteerRpc(a, &h.client, st, "A");
        try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", "B");
        const fu_err = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32011,\"message\":\"QueuePaused\"}}}}", .{st.req_turn_inject.?});
        defer a.free(fu_err);
        try event(&h, fu_err);
        try std.testing.expect(st.req_turn_inject == null and st.pending_follow_up_inject == null);
        try std.testing.expectEqualStrings("B", st.composer.items);
        try std.testing.expectEqual(@as(usize, 1), st.pending_steers.items.items.len);
        try std.testing.expectEqualStrings("A", st.pending_steers.items.items[0].text);
    }
}

test "durable queue: forbids untargeted queue/hold and steer promotion before turn_started" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_no_hold.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-b\",\"text\":\"B\"}}],\"version\":2,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try rpc.sendPromptRpc(a, &h.client, "local", st);
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":1,"prompt":"A","client_op_id":"other-a"}
    );
    try std.testing.expectEqual(@as(?u64, 1), st.preceding_turn);
    try std.testing.expectEqual(@as(u64, 0), st.queue_turn_id);
    try std.testing.expect(st.awaiting_turn_start);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try std.testing.expect(st.queue.focused);
    try std.testing.expect(st.req_queue_change == null);
    try press(&h, .{ .codepoint = vaxis.Key.tab });
    try std.testing.expectEqual(.cancel, st.queue_action);
    try press(&h, .{ .codepoint = 's', .text = "s" });
    try std.testing.expectEqualStrings(st.language().text("Waiting for current turn to start", "等待当前轮次启动"), st.notice());
    try std.testing.expect(st.req_queue_change == null);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_no_hold.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"method\":\"queue/hold\""));
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"method\":\"queue/edit\""));
}

test "durable queue: external deletion of awaiting send clears stale state via queue/list or queue/receipt" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // (a) A running (preceding_turn = 1), B deleted externally before A completes.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_ext_del_a.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "B", st);
        const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
        defer a.free(send_ok);
        try event(&h, send_ok);
        try uxEvent(&h,
            \\{"type":"turn_started","turn_id":1,"prompt":"A","client_op_id":"other-a"}
        );
        try std.testing.expectEqual(@as(?u64, 1), st.preceding_turn);
        try uxEvent(&h,
            \\{"type":"queue_changed","paused":false,"running":true}
        );
        try std.testing.expect(st.req_queue_list != null);
        const empty_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
        defer a.free(empty_list);
        try event(&h, empty_list);
        try std.testing.expect(st.awaiting_turn_start and st.req_queue_receipt != null);
        const removed_rcpt = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"removed\"}}}}", .{st.req_queue_receipt.?});
        defer a.free(removed_rcpt);
        try event(&h, removed_rcpt);
        try std.testing.expect(!st.awaiting_turn_start and !st.is_running);
        try uxEvent(&h,
            \\{"type":"done","turn_id":1,"ok":true}
        );
        try std.testing.expect(!st.awaiting_turn_start and !st.is_running);
    }
    // (b) preceding_turn == null + unpaused empty queue/list falls back to queue/receipt -> "removed".
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_ext_del_b.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "B", st);
        const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
        defer a.free(send_ok);
        try event(&h, send_ok);
        try uxEvent(&h,
            \\{"type":"queue_changed","paused":false,"running":true}
        );
        const empty_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
        defer a.free(empty_list);
        try event(&h, empty_list);
        try std.testing.expect(st.awaiting_turn_start);
        try std.testing.expect(st.req_queue_receipt != null);
        const receipt_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"removed\"}}}}", .{st.req_queue_receipt.?});
        defer a.free(receipt_ok);
        try event(&h, receipt_ok);
        try std.testing.expect(!st.awaiting_turn_start and !st.is_running);
        const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_ext_del_b.ndjson", a, .limited(8192));
        defer a.free(wire);
        try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"queue/receipt\""));
    }
}

test "durable queue: Esc after queue/edit -32010 waits for queue/list then resumes with fresh version" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_esc_defer.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}}],\"version\":3,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    if (st.req_queue_list) |lid| {
        const l1 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{lid});
        defer a.free(l1);
        try event(&h, l1);
    }
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = '!', .text = "!" });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    const edit_conflict = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32010,\"message\":\"QueueChanged\"}}}}", .{st.req_queue_change.?});
    defer a.free(edit_conflict);
    try event(&h, edit_conflict);
    try std.testing.expect(st.req_queue_list != null);
    // Press Esc immediately while queue/list is still in flight.
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!st.queue.focused);
    try std.testing.expect(st.queue_waiting);
    try std.testing.expectEqual(@as(u64, 3), st.queue_hold);
    try std.testing.expect(st.req_queue_change == null);
    // Now queue/list arrives with version 4 -> auto-sends queue/resume with expected_version:4 and expected_hold:3.
    const l2 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-a\",\"text\":\"A updated\"}}],\"version\":4,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_list.?});
    defer a.free(l2);
    try event(&h, l2);
    try std.testing.expect(st.req_queue_change != null);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_esc_defer.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"queue/resume\""));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_version\":4"));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_hold\":3"));
}

test "durable queue: queue/receipt applied for completed preceding turn clears awaiting_turn_start" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_receipt_applied.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":1,\"mode\":\"follow_up\",\"client_op_id\":\"op-other\",\"text\":\"X\"}}],\"version\":1,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":1,"prompt":"A","client_op_id":"other-a"}
    );
    try std.testing.expectEqual(@as(?u64, 1), st.preceding_turn);
    // Enter queue editor while awaiting; A finishes while editing.
    st.queue.focused = true;
    st.editing_queue = true;
    try uxEvent(&h,
        \\{"type":"done","turn_id":1,"ok":true}
    );
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!st.editing_queue);
    try std.testing.expect(st.req_queue_list != null);
    const empty_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(empty_list);
    try event(&h, empty_list);
    try std.testing.expect(st.awaiting_turn_start and st.req_queue_receipt != null);
    const receipt_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"applied\",\"turn_id\":1}}}}", .{st.req_queue_receipt.?});
    defer a.free(receipt_ok);
    try event(&h, receipt_ok);
    try std.testing.expect(!st.awaiting_turn_start and !st.is_running);
}

test "durable queue: unpaused queue_changed does not clear awaiting_turn_start or deferred_turn_stop" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_unpaused_qc.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop and st.is_running);
    try uxEvent(&h,
        \\{"type":"queue_changed","paused":false,"running":false}
    );
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop and st.is_running);
    const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":4,\"targeted_interrupt\":true,\"prompt\":\"B\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
    defer a.free(start);
    try event(&h, start);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_unpaused_qc.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"turn/interrupt\""));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_turn\":4"));
}

test "durable queue: applyDisconnect restores in-flight pending_follow_up_inject to composer draft" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_disc_fu.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":2}
    );
    try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", "unsent follow-up B");
    try std.testing.expect(st.inject_follow_up and st.pending_follow_up_inject != null);
    try state_mod.applyDisconnect(a, st);
    try std.testing.expect(st.pending_follow_up_inject == null);
    try std.testing.expect(!st.inject_follow_up);
    try std.testing.expectEqualStrings("unsent follow-up B", st.composer.items);
}

test "durable queue: turn_started updates edited prompt in transcript and input history" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_edit_prompt.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try rpc.sendPromptRpc(a, &h.client, "draft B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    const start_text = "edited B'";
    var start_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(start_text, &start_hash, .{});
    const start_hex = std.fmt.bytesToHex(start_hash, .lower);
    const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":3,\"prompt\":\"edited B'\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"{s}\"}}}}", .{ &start_hex, &st.pending_op });
    defer a.free(start);
    try event(&h, start);
    try std.testing.expectEqual(@as(usize, 1), st.historyLen());
    try std.testing.expectEqualStrings("edited B'", st.historyAt(0));
    try h.render();
    try std.testing.expect(try h.screenHas("edited B'"));
    try std.testing.expect(!try h.screenHas("draft B"));
}

test "durable queue: Delete confirmation is invalidated if item text or mode changes at same server_id" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_del_digest.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"active","turn_id":7}
    );
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":1,\"mode\":\"follow_up\",\"client_op_id\":\"op-1\",\"text\":\"old text\"}}],\"version\":3,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    const hold_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":1,\"mode\":\"follow_up\",\"client_op_id\":\"op-1\",\"text\":\"old text\"}}],\"version\":3,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_change.?});
    defer a.free(hold_ok);
    try event(&h, hold_ok);
    try press(&h, .{ .codepoint = vaxis.Key.delete });
    try std.testing.expectEqual(.cancel, st.queue_action);
    try std.testing.expect(st.queue_cancel_digest != null);
    const list_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":1,\"mode\":\"follow_up\",\"client_op_id\":\"op-1\",\"text\":\"new text\"}}],\"version\":4,\"paused\":true,\"held_version\":3}}}}", .{st.req_queue_list.?});
    defer a.free(list_ok);
    try event(&h, list_ok);
    try std.testing.expectEqual(.follow_up, st.queue_action);
    try std.testing.expectEqual(@as(u64, 0), st.queue_cancel_id);
    try std.testing.expect(st.queue_cancel_digest == null);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue and st.req_queue_change == null);
    try std.testing.expectEqualStrings("new text", st.composer.items);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_del_digest.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"method\":\"queue/remove\""));
}

test "durable queue: broken pipe preserves follow_up and queue/edit drafts with notice" {
    const a = std.testing.allocator;
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, -1);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    st.is_running = true;
    st.queue.default_mode = .follow_up;
    // 1. Follow-up submission over broken pipe keeps composer draft and sets notice.
    try st.composer.appendSlice(a, "draft follow-up");
    st.cursor = st.composer.items.len;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expectEqualStrings("draft follow-up", st.composer.items);
    try std.testing.expect(st.pending_follow_up_inject == null);
    try std.testing.expectEqualStrings(st.language().text("Message not sent", "消息发送失败，已保留草稿"), st.notice());
    st.clearComposerDraft(a);
    // 2. Saving a queue edit over broken pipe keeps editing_queue + edited draft and sets notice.
    try st.queue.enqueueWithEpoch(a, "item 1", .follow_up, st.session_epoch);
    st.queue.items.items[0].server_id = 5;
    st.queue.focused = true;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = '!', .text = "!" });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue);
    try std.testing.expectEqualStrings("item 1!", st.composer.items);
    try std.testing.expectEqualStrings(st.language().text("Queue update failed, draft preserved", "队列更新失败，已保留草稿"), st.notice());
}

test "durable queue: editing another item while B is claimed queries queue/receipt instead of clearing awaiting" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_edit_other_claimed.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-c\",\"text\":\"C\"}}],\"version\":1,\"paused\":false,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    if (st.req_queue_list) |ql| {
        const sub_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-c\",\"text\":\"C\"}}],\"version\":1,\"paused\":false,\"held_version\":0}}}}", .{ql});
        defer a.free(sub_list);
        try event(&h, sub_list);
    }
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    // B is claimed (hidden from queue/list), user edits remaining item C.
    st.queue.focused = true;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try press(&h, .{ .codepoint = '!', .text = "!" });
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    const edit_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-c\",\"text\":\"C!\"}}],\"version\":2,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_change.?});
    defer a.free(edit_ok);
    try event(&h, edit_ok);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    try std.testing.expect(st.req_queue_receipt != null);
    // Receipt reports B is still queued/claimed -> preserve awaiting_turn_start & deferred_turn_stop.
    const queued_rcpt = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"queued\"}}}}", .{st.req_queue_receipt.?});
    defer a.free(queued_rcpt);
    try event(&h, queued_rcpt);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    // Next queue/list triggers another receipt returning "removed" -> clears awaiting state.
    const list2 = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-c\",\"text\":\"C!\"}}],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(list2);
    try event(&h, list2);
    try std.testing.expect(st.req_queue_receipt != null);
    const removed_rcpt = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"removed\"}}}}", .{st.req_queue_receipt.?});
    defer a.free(removed_rcpt);
    try event(&h, removed_rcpt);
    try std.testing.expect(!st.awaiting_turn_start and !st.is_running);
}

test "durable queue: replaceLastUserMessage adjusts attempt_line_mark across 1->3 and 3->1 line edits" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 1-line -> 3-line replacement preserves all 3 lines after attempt_discarded.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_md_1to3.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "one line", st);
        var edit_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("line1\nline2\nline3", &edit_hash, .{});
        const edit_hex = std.fmt.bytesToHex(edit_hash, .lower);
        const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":2,\"prompt\":\"line1\\nline2\\nline3\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"{s}\"}}}}", .{ &edit_hex, &st.pending_op });
        defer a.free(start);
        try event(&h, start);
        try uxEvent(&h,
            \\{"type":"text_delta","turn_id":2,"text":"partial bad reply\n"}
        );
        try state_mod.flushStreamPacer(a, st);
        try h.render();
        try std.testing.expect(try h.screenHas("partial bad reply"));
        try uxEvent(&h,
            \\{"type":"attempt_discarded","turn_id":2}
        );
        try state_mod.flushStreamPacer(a, st);
        try h.render();
        try std.testing.expect(try h.screenHas("line1"));
        try std.testing.expect(try h.screenHas("line2"));
        try std.testing.expect(try h.screenHas("line3"));
        try std.testing.expect(!try h.screenHas("partial bad reply"));
    }
    // 3-line -> 1-line replacement drops discarded reply cleanly without leaving stray lines.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_md_3to1.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try rpc.sendPromptRpc(a, &h.client, "a\nb\nc", st);
        var short_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("short one", &short_hash, .{});
        const short_hex = std.fmt.bytesToHex(short_hash, .lower);
        const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":3,\"prompt\":\"short one\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"{s}\"}}}}", .{ &short_hex, &st.pending_op });
        defer a.free(start);
        try event(&h, start);
        try uxEvent(&h,
            \\{"type":"text_delta","turn_id":3,"text":"discard me\n"}
        );
        try state_mod.flushStreamPacer(a, st);
        try h.render();
        try std.testing.expect(try h.screenHas("discard me"));
        try uxEvent(&h,
            \\{"type":"attempt_discarded","turn_id":3}
        );
        try state_mod.flushStreamPacer(a, st);
        try h.render();
        try std.testing.expect(try h.screenHas("short one"));
        try std.testing.expect(!try h.screenHas("discard me"));
    }
}

test "durable queue: failed follow_up or disconnect restores to queue_draft while editing_queue" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 1. turn/inject RPC error while editing_queue routes returned follow_up to queue_draft.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_eq_fu_err.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"active","turn_id":2}
        );
        try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", "returned B");
        try st.queue.enqueueWithEpoch(a, "editing item", .follow_up, st.session_epoch);
        st.queue.focused = true;
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try std.testing.expect(st.editing_queue);
        try std.testing.expectEqualStrings("editing item", st.composer.items);
        const fu_err = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32011,\"message\":\"QueuePaused\"}}}}", .{st.req_turn_inject.?});
        defer a.free(fu_err);
        try event(&h, fu_err);
        try std.testing.expectEqualStrings("editing item", st.composer.items);
        try std.testing.expectEqualStrings("returned B", st.queue_draft.text.items);
    }
    // 2. applyDisconnect while editing_queue preserves active composer and restores to queue_draft.
    {
        const requests = try tmp.dir.createFile(std.testing.io, "durable_eq_fu_disc.ndjson", .{});
        defer requests.close(std.testing.io);
        var h = try Harness.init(a, std.testing.io, 84, 36);
        defer h.deinit();
        h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
        const st = &h.state;
        st.focus_layout = true;
        st.durable_queue = true;
        try uxEvent(&h,
            \\{"type":"turn_started","prompt":"active","turn_id":2}
        );
        try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", "disconnect B");
        try st.queue.enqueueWithEpoch(a, "editing item", .follow_up, st.session_epoch);
        st.queue.focused = true;
        try press(&h, .{ .codepoint = vaxis.Key.enter });
        try state_mod.applyDisconnect(a, st);
        try std.testing.expectEqualStrings("editing item", st.composer.items);
        try std.testing.expectEqualStrings("disconnect B", st.queue_draft.text.items);
    }
}

test "durable queue: applyDisconnect clears in-flight queue RPC state so Esc exits queue focus" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_disc_queue.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try st.queue.enqueueWithEpoch(a, "queued item", .follow_up, st.session_epoch);
    st.queue.focused = true;
    st.req_queue_change = 42;
    st.req_queue_list = 43;
    st.req_queue_receipt = 44;
    st.queue_opening = true;
    st.queue_promoting = true;
    st.queue_hold = 3;
    st.queue_waiting = true;
    try state_mod.applyDisconnect(a, st);
    try std.testing.expect(st.req_queue_change == null);
    try std.testing.expect(st.req_queue_list == null);
    try std.testing.expect(st.req_queue_receipt == null);
    try std.testing.expect(!st.queue_opening and !st.queue_promoting and !st.queue_waiting);
    try std.testing.expectEqual(@as(u64, 0), st.queue_hold);
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expect(!st.queue.focused);
}

test "durable queue: prompt_sha256 prevents wire secret redaction from overwriting local transcript or history" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_sha_preserve.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    const raw_prompt = "check task-123456789";
    try rpc.sendPromptRpc(a, &h.client, raw_prompt, st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try std.testing.expect(st.pending_turn_prompt_sha256 != null);
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_prompt, &expected_digest, .{});
    const hex = std.fmt.bytesToHex(expected_digest, .lower);
    const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":5,\"prompt\":\"check ta[REDACTED]\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"{s}\"}}}}", .{ &hex, &st.pending_op });
    defer a.free(start);
    try event(&h, start);
    try std.testing.expect(st.pending_turn_prompt_sha256 == null);
    try std.testing.expectEqual(@as(usize, 1), st.historyLen());
    try std.testing.expectEqualStrings(raw_prompt, st.historyAt(0));
    try h.render();
    try std.testing.expect(try h.screenHas("task-123456789"));
    try std.testing.expect(!try h.screenHas("[REDACTED]"));
}

test "durable queue: absent pending_op with preceding_turn queries queue/receipt and keeps awaiting when queued" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_preceding_queued.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":1,"prompt":"A","client_op_id":"other-a"}
    );
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(?u64, 1), st.preceding_turn);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    try uxEvent(&h,
        \\{"type":"queue_changed","paused":false,"running":true}
    );
    const empty_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(empty_list);
    try event(&h, empty_list);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    try std.testing.expect(st.req_queue_receipt != null);
    const queued_rcpt = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"state\":\"queued\"}}}}", .{st.req_queue_receipt.?});
    defer a.free(queued_rcpt);
    try event(&h, queued_rcpt);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop and st.is_running);
}

test "durable queue: failed done restores unredacted local retry_prompt when prompt_sha256 matches" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_done_sha_retry.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    const raw_prompt = "check task-123456789 @missing.txt";
    try rpc.sendPromptRpc(a, &h.client, raw_prompt, st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_prompt, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const done_ev = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"done\",\"turn_id\":2,\"ok\":false,\"err_msg\":\"InvalidReference\",\"prompt\":\"check ta[REDACTED] @missing.txt\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"{s}\"}}}}", .{ &hex, &st.pending_op });
    defer a.free(done_ev);
    try event(&h, done_ev);
    try std.testing.expectEqualStrings(raw_prompt, st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(raw_prompt, st.composer.items);
}

test "durable queue: editing from session/subscribe snapshot waits for unredacted queue/list" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_snap_raw.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-s\",\"text\":\"check ta[REDACTED]\"}}],\"version\":4,\"paused\":true,\"held_version\":0}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    try std.testing.expect(st.queue_from_snapshot and st.req_queue_list != null);
    st.queue.focused = true;
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(!st.editing_queue);
    try std.testing.expectEqualStrings(st.language().text("Refreshing queue text...", "正在同步队列原文..."), st.notice());
    const raw_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-s\",\"text\":\"check task-123456789\"}}],\"version\":4,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(raw_list);
    try event(&h, raw_list);
    try std.testing.expect(!st.queue_from_snapshot);
    try press(&h, .{ .codepoint = vaxis.Key.enter });
    try std.testing.expect(st.editing_queue);
    try std.testing.expectEqualStrings("check task-123456789", st.composer.items);
}

test "durable queue: turn_started without prompt_sha256 preserves local transcript and history" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_legacy_start.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    const raw_prompt = "check task-123456789";
    try rpc.sendPromptRpc(a, &h.client, raw_prompt, st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    const start = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":6,\"prompt\":\"check ta[REDACTED]\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
    defer a.free(start);
    try event(&h, start);
    try std.testing.expect(st.pending_turn_prompt_sha256 == null);
    try std.testing.expectEqual(@as(usize, 1), st.historyLen());
    try std.testing.expectEqualStrings(raw_prompt, st.historyAt(0));
    try h.render();
    try std.testing.expect(try h.screenHas("task-123456789"));
    try std.testing.expect(!try h.screenHas("[REDACTED]"));
}

test "durable queue: peer review hold preserves local awaiting_turn_start and deferred_turn_stop" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_peer_hold.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try rpc.sendPromptRpc(a, &h.client, "B", st);
    const send_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{st.req_turn_send.?});
    defer a.free(send_ok);
    try event(&h, send_ok);
    try uxEvent(&h,
        \\{"type":"turn_started","turn_id":1,"prompt":"A","client_op_id":"other-a"}
    );
    try press(&h, .{ .codepoint = vaxis.Key.escape });
    try std.testing.expectEqual(@as(?u64, 1), st.preceding_turn);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    try uxEvent(&h,
        \\{"type":"done","turn_id":1,"ok":true}
    );
    try std.testing.expect(st.req_queue_list != null);
    const held_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":2,\"mode\":\"follow_up\",\"client_op_id\":\"{s}\",\"text\":\"B\"}}],\"version\":4,\"paused\":true,\"held_version\":5}}}}", .{ st.req_queue_list.?, &st.pending_op });
    defer a.free(held_list);
    try event(&h, held_list);
    try std.testing.expect(!st.queue_auto_paused);
    try std.testing.expect(st.awaiting_turn_start and st.deferred_turn_stop);
    const start_b = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":2,\"targeted_interrupt\":true,\"prompt\":\"B\",\"client_op_id\":\"{s}\"}}}}", .{&st.pending_op});
    defer a.free(start_b);
    try event(&h, start_b);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_peer_hold.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"turn/interrupt\""));
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"expected_turn\":2"));
}

test "durable queue: failed follow_up queued via turn/inject restores unredacted text from local_queued_prompts" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_fu_sha_retry.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"A","turn_id":1}
    );
    const raw_fu = "check task-123456789 @missing.txt";
    try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", raw_fu);
    const ack = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"follow_up\"}}}}", .{st.req_turn_inject.?});
    defer a.free(ack);
    try event(&h, ack);
    try uxEvent(&h,
        \\{"type":"done","turn_id":1,"ok":true}
    );
    const empty_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[],\"version\":3,\"paused\":false,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(empty_list);
    try event(&h, empty_list);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_fu, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const done_ev = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"done\",\"turn_id\":2,\"ok\":false,\"err_msg\":\"InvalidReference\",\"prompt\":\"check ta[REDACTED] @missing.txt\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"op-fu-bad\"}}}}", .{&hex});
    defer a.free(done_ev);
    try event(&h, done_ev);
    try std.testing.expectEqualStrings(raw_fu, st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(raw_fu, st.composer.items);
}

test "durable queue: applyQueue OOM in clearStaleAwaitingTurnStart does not double-free next" {
    const base_alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_apply_oom.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(base_alloc, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(base_alloc, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    st.awaiting_turn_start = true;
    st.queue_turn_id = 0;
    try st.queue.enqueueWithEpoch(base_alloc, "old item", .follow_up, st.session_epoch);
    try st.pending_steers.enqueueWithEpoch(base_alloc, "steer S", .follow_up, st.session_epoch);

    const payload =
        \\{"jsonrpc":"2.0","id":7,"result":{"items":[{"id":10,"mode":"follow_up","client_op_id":"op-10","text":"new item"}],"version":2,"paused":true,"held_version":0}}
    ;

    // 4 allocations before clearStaleAwaitingTurnStart: next item text, client_op_id, arraylist slot;
    // then clearStaleAwaitingTurnStart -> restoreSteerDraft -> drainFollowUps allocates.
    var fail_idx: usize = 0;
    var hit_clear_oom = false;
    while (fail_idx < 128) : (fail_idx += 1) {
        st.req_queue_list = 7;
        var fa = std.testing.FailingAllocator.init(base_alloc, .{ .fail_index = fail_idx });
        const err_res = rpc.handleRpcEvent(fa.allocator(), st, &h.client, payload);
        if (err_res) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            if (!st.awaiting_turn_start) hit_clear_oom = true;
            // Re-arm for next fail_idx only while still awaiting_turn_start; once clearStaleAwaitingTurnStart
            // fails mid-way (state.queue already updated!), verify clean teardown with zero double-free.
            if (hit_clear_oom) break;
        }
    }
    try std.testing.expect(hit_clear_oom);
}

test "durable queue: idle TUI can R-resume orphaned peer hold without expected_hold" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_idle_peer_hold.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.req_session_subscribe = try h.client.request("session/subscribe", "{\"from_seq\":0}");
    const sub_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"queue\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-p\",\"text\":\"orphaned B\"}}],\"version\":4,\"paused\":true,\"held_version\":5}}}}}}", .{st.req_session_subscribe.?});
    defer a.free(sub_ok);
    try event(&h, sub_ok);
    const list_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":10,\"mode\":\"follow_up\",\"client_op_id\":\"op-p\",\"text\":\"orphaned B\"}}],\"version\":4,\"paused\":true,\"held_version\":5}}}}", .{st.req_queue_list.?});
    defer a.free(list_ok);
    try event(&h, list_ok);
    try std.testing.expect(!st.is_running and !st.queue_auto_paused and st.queue_peer_held);
    try std.testing.expectEqual(@as(u64, 0), st.queue_hold);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try std.testing.expect(st.queue.focused);
    try h.render();
    try std.testing.expect(try h.screenHas(st.language().text("R resume", "R 继续")));
    try press(&h, .{ .codepoint = 'r', .text = "r" });
    try std.testing.expect(!st.queue.focused);
    try std.testing.expect(st.req_queue_change != null);
    const wire = try tmp.dir.readFileAlloc(std.testing.io, "durable_idle_peer_hold.ndjson", a, .limited(8192));
    defer a.free(wire);
    try std.testing.expectEqual(1, std.mem.count(u8, wire, "\"method\":\"queue/resume\""));
    try std.testing.expectEqual(0, std.mem.count(u8, wire, "\"expected_hold\""));
}

test "durable queue: turn_started resolves unredacted follow_up for later done without prompt_sha256" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_start_unredact.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"A","turn_id":1}
    );
    const raw_fu = "inspect task-123456789 deeply";
    try rpc.sendTurnInjectRpc(a, &h.client, st, "follow_up", raw_fu);
    const ack = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"follow_up\"}}}}", .{st.req_turn_inject.?});
    defer a.free(ack);
    try event(&h, ack);
    try uxEvent(&h,
        \\{"type":"done","turn_id":1,"ok":true}
    );
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_fu, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const start_b = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"turn_started\",\"turn_id\":2,\"prompt\":\"inspect ta[REDACTED] deeply\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"op-fu\"}}}}", .{&hex});
    defer a.free(start_b);
    try event(&h, start_b);
    try uxEvent(&h,
        \\{"type":"done","turn_id":2,"ok":false,"err_msg":"max_steps_exceeded"}
    );
    try std.testing.expectEqualStrings(raw_fu, st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(raw_fu, st.composer.items);
}

test "durable queue: steer ACK remembers unredacted text across F follow_up conversion and preflight failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const requests = try tmp.dir.createFile(std.testing.io, "durable_steer_f_unredact.ndjson", .{});
    defer requests.close(std.testing.io);
    var h = try Harness.init(a, std.testing.io, 84, 36);
    defer h.deinit();
    h.client = serve.Client.connectFd(a, std.testing.io, requests.handle);
    const st = &h.state;
    st.focus_layout = true;
    st.durable_queue = true;
    try uxEvent(&h,
        \\{"type":"turn_started","prompt":"A","turn_id":1,"targeted_steer":true}
    );
    const raw_steer = "check task-123456789 @missing.txt";
    try rpc.sendSteerRpc(a, &h.client, st, raw_steer);
    const ack = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true,\"mode\":\"steer\"}}}}", .{st.req_turn_inject.?});
    defer a.free(ack);
    try event(&h, ack);
    try uxEvent(&h,
        \\{"type":"done","turn_id":1,"ok":false,"err_msg":"upstream dropped"}
    );
    const paused_list = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":5,\"mode\":\"steer\",\"client_op_id\":\"op-s\",\"text\":\"check task-123456789 @missing.txt\"}}],\"version\":3,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_list.?});
    defer a.free(paused_list);
    try event(&h, paused_list);
    try press(&h, .{ .codepoint = 'q', .mods = .{ .ctrl = true } });
    try press(&h, .{ .codepoint = 'f', .text = "f" });
    const edit_ok = try a.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"id\":5,\"mode\":\"follow_up\",\"client_op_id\":\"op-s\",\"text\":\"check task-123456789 @missing.txt\"}}],\"version\":4,\"paused\":true,\"held_version\":0}}}}", .{st.req_queue_change.?});
    defer a.free(edit_ok);
    try event(&h, edit_ok);
    try press(&h, .{ .codepoint = 'r', .text = "r" });
    try std.testing.expect(!st.queue.focused);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_steer, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const done_ev = try a.print("{{\"method\":\"event\",\"params\":{{\"type\":\"done\",\"turn_id\":2,\"ok\":false,\"err_msg\":\"InvalidReference\",\"prompt\":\"check ta[REDACTED] @missing.txt\",\"prompt_sha256\":\"{s}\",\"client_op_id\":\"op-s\"}}}}", .{&hex});
    defer a.free(done_ev);
    try event(&h, done_ev);
    try std.testing.expectEqualStrings(raw_steer, st.retry_prompt.?);
    try press(&h, .{ .codepoint = 'r', .mods = .{ .ctrl = true } });
    try std.testing.expectEqualStrings(raw_steer, st.composer.items);
}
