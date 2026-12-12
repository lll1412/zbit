//! tui/chrome_tests.zig — tests for welcome screen, pill row, notifications, todo events and the `system` theme.

const std = @import("std");
const vaxis = @import("vaxis");
const serve = @import("../serve.zig");
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const rpc = @import("rpc.zig");
const input = @import("input.zig");
const render = @import("render.zig");
const sidebar = @import("sidebar.zig");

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
    // Unknown terminal bg falls back to the dark palette on the default canvas.
    const unknown = theme.systemTokens(false, null);
    try std.testing.expectEqual(vaxis.Color.default, unknown.bg_canvas);
    try std.testing.expectEqual(vaxis.Color.default, unknown.bg_surface);
    // Explicit dark/light keep painting their Warm Obsidian / Alabaster Ink canvas.
    try std.testing.expectEqual(vaxis.Color.rgbFromUint(0x141312), theme.themeTokens(.dark).bg_canvas);
    try std.testing.expectEqual(vaxis.Color.rgbFromUint(0xF5F2EB), theme.themeTokens(.light).bg_canvas);
}

test "all 7 themes clear 4.5:1 contrast for text, muted, link, and Nord code tokens" {
    const explicit_modes = [_]theme.ThemeMode{ .dark, .light, .tokyonight, .catppuccin, .gruvbox, .nord };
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
    // Explicit Nord check + 7th theme (system on mid-luminance #707070)
    const nord = theme.themeTokens(.nord);
    try std.testing.expect(theme.contrastRatio(nord.code_keyword.rgb, nord.bg_card.rgb) >= theme.min_contrast);
    try std.testing.expect(theme.contrastRatio(nord.code_number.rgb, nord.bg_card.rgb) >= theme.min_contrast);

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

test "notifications queue only while unfocused for approval, question, done and error" {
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
    try std.testing.expect(try h.screenHas("☑ 1/3 · wire build"));
    try event(&h, "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"type\":\"todo_updated\",\"items\":[]}}");
    try std.testing.expectEqual(@as(usize, 0), h.state.chrome.todos.items.len);
    try h.render();
    try std.testing.expect(!(try h.screenHas("☑")));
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
    try std.testing.expect(try h.screenHas("☑ one"));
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
    try std.testing.expect(!(try h.screenHas("☑ 1/2 · build")));

    // Toggle sidebar off via Ctrl+B -> notice + pill row appears
    try input.handleKeyPress(gpa, &h.vx, &h.out.writer, &h.client, &h.state, .{ .codepoint = 'b', .mods = .{ .ctrl = true } });
    try std.testing.expect(h.state.chrome.sidebar_hidden);
    try std.testing.expectEqualStrings("sidebar: hidden", h.state.notice());
    try h.render();
    try std.testing.expect(!(try h.screenHas("◈ SESSION")));
    try std.testing.expect(try h.screenHas("☑ 1/2 · build"));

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
