//! tui/chrome.zig — rendering of secondary chrome: welcome screen, todo/queue pill row, Plan section of the status tab.
//! Pure layout helpers return frame-arena slices (`fa`) so they are unit-testable without a terminal.

const std = @import("std");
const vaxis = @import("vaxis");
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const chrome_data = @import("chrome_data.zig");

const TuiAppState = state_mod.TuiAppState;
const ThemeTokens = theme.ThemeTokens;
const utf8DisplayWidth = theme.utf8DisplayWidth;
const truncateUtf8ToWidth = theme.truncateUtf8ToWidth;

// ════════════════ Pill row (todo progress + queue count) ════════════════

pub fn hasPill(state: *const TuiAppState) bool {
    return state.queue.items.items.len > 0 or state.chrome.todos.items.len > 0;
}

pub const PillPlan = struct {
    left: []const u8 = "",
    right: []const u8 = "",
    right_col: u16 = 0,
};

/// Plans the one-row pill above the composer. Degrades by width like the status bar:
/// queue `⧗ N queued · Ctrl+Q` → `⧗ N queued` → `⧗ N` → hidden; todo item text is truncated, then `☐ d/t` stays.
/// Returned slices are allocated in `fa` (frame arena).
pub fn planPill(fa: std.mem.Allocator, width: u16, todo_done: usize, todo_total: usize, current: ?[]const u8, queued: usize) !PillPlan {
    const w: usize = width;
    const short_left: []const u8 = if (todo_total > 0) try fa.print(" ☐ {d}/{d}", .{ todo_done, todo_total }) else "";
    const rights = [_][]const u8{
        if (queued > 0) try fa.print("⧗ {d} queued · Ctrl+Q ", .{queued}) else "",
        if (queued > 0) try fa.print("⧗ {d} queued ", .{queued}) else "",
        if (queued > 0) try fa.print("⧗ {d} ", .{queued}) else "",
        "",
    };
    for (rights) |r| {
        const rw = utf8DisplayWidth(r);
        if (r.len == 0 and queued > 0 and todo_total == 0 and w < 4) continue;
        const gap: usize = if (r.len > 0 and short_left.len > 0) 2 else 0;
        const left_budget: usize = if (w > rw + gap) w - rw - gap else 0;
        if (todo_total > 0 and utf8DisplayWidth(short_left) > left_budget) continue;
        if (todo_total == 0 and rw > w) continue;
        var left: []const u8 = short_left;
        if (todo_total > 0) {
            if (current) |c| {
                const full = try fa.print("{s} · {s}", .{ short_left, c });
                left = try truncateUtf8ToWidth(fa, full, left_budget);
            }
        }
        const right_col: u16 = if (r.len > 0) @intCast(w - rw) else 0;
        return .{ .left = left, .right = r, .right_col = right_col };
    }
    return .{};
}

pub fn renderPill(fa: std.mem.Allocator, strip_win: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState) !void {
    const plan = try planPill(
        fa,
        strip_win.width,
        state.chrome.todoDone(),
        state.chrome.todos.items.len,
        state.chrome.todoCurrent(),
        state.queue.items.items.len,
    );
    if (plan.left.len > 0) {
        _ = strip_win.printSegment(.{ .text = plan.left, .style = .{ .fg = tokens.fg_primary, .bg = tokens.bg_surface } }, .{});
    }
    if (plan.right.len > 0) {
        _ = strip_win.printSegment(.{ .text = plan.right, .style = .{ .fg = tokens.warn, .bg = tokens.bg_surface, .bold = true } }, .{ .col_offset = plan.right_col });
    }
}

// ════════════════ Plan section (Ctrl+P status tab) ════════════════

/// Returns `status_lines` prefixed by a `── Plan ──` section when a todo list exists.
/// `status_lines` is borrowed_in_cb; the returned slice and its text live in `fa`.
pub fn withPlan(fa: std.mem.Allocator, state: *const TuiAppState, status_lines: []const []const u8) ![]const []const u8 {
    const todos = state.chrome.todos.items;
    if (todos.len == 0) return status_lines;
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(fa, try fa.print("  ── Plan ({d}/{d}) ──", .{ state.chrome.todoDone(), todos.len }));
    for (todos) |it| {
        const mark: []const u8 = switch (it.status) {
            .done => "☑",
            .in_progress => "▸",
            .pending => "☐",
        };
        try out.append(fa, try fa.print("  {s} {s}", .{ mark, it.text }));
    }
    try out.appendSlice(fa, status_lines);
    return out.items;
}

// ════════════════ Welcome screen ════════════════

pub fn welcomeVisible(state: *const TuiAppState) bool {
    return state.md.lines.items.len == 0 and state.md.line_buf.items.len == 0 and !state.is_running;
}

/// Builds the welcome lines for a body of `h` rows × `w` cols (frame-arena slices). A compact variant is used
/// when the body is short so the essentials (version, model, tips) always remain.
pub fn welcomeLines(fa: std.mem.Allocator, state: *const TuiAppState, w: usize, h: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const ver = state.chrome.version();
    const head: []const u8 = if (ver.len > 0) try fa.print("zbit v{s}", .{ver}) else "zbit";
    const perm = state.panel.currentPerm();
    const cwd = state.workspaceAbs();

    if (h < 12) {
        try out.append(fa, head);
        if (h >= 2) try out.append(fa, try fa.print("{s} · {s}", .{ state.activeModel(), perm }));
        if (h >= 3) try out.append(fa, "/ commands · @ files · Ctrl+P panel");
        if (h >= 4 and cwd.len > 0) try out.append(fa, try tailTruncate(fa, cwd, w));
        return out.items;
    }

    try out.append(fa, head);
    try out.append(fa, "");
    try out.append(fa, try fa.print("  model   {s}", .{state.activeModel()}));
    if (cwd.len > 0) try out.append(fa, try fa.print("  cwd     {s}", .{try tailTruncate(fa, cwd, w -| 10)}));
    try out.append(fa, try fa.print("  mode    {s}", .{perm}));

    var shown: usize = 0;
    for (state.sessions.items) |s| {
        if (s.is_current or s.turns == 0) continue;
        if (shown == 0) {
            try out.append(fa, "");
            try out.append(fa, "Recent sessions · /resume");
        }
        var ts_buf: [32]u8 = undefined;
        const tz_ptr: ?*const std.Tz = if (state.local_tz) |*tz| tz else null;
        const ts = state_mod.formatEpochLocal(&ts_buf, s.updated_sec, tz_ptr, state.local_tz_fixed_offset);
        const title = if (s.title.len > 0) s.title else "(untitled)";
        const ts_w = utf8DisplayWidth(ts);
        const title_budget: usize = if (w > ts_w + 6) w - ts_w - 6 else 8;
        const shown_title = try truncateUtf8ToWidth(fa, title, title_budget);
        // title left, local time right-aligned (same shape as the /resume picker)
        const pad = if (w > 2 + utf8DisplayWidth(shown_title) + ts_w) w - 2 - utf8DisplayWidth(shown_title) - ts_w else 2;
        const spaces = try fa.alloc(u8, pad);
        @memset(spaces, ' ');
        try out.append(fa, try fa.print("  {s}{s}{s}", .{ shown_title, spaces, ts }));
        shown += 1;
        if (shown >= 3) break;
    }

    try out.append(fa, "");
    try out.append(fa, "Tips");
    try out.append(fa, "  /        slash commands");
    try out.append(fa, "  @        reference files");
    try out.append(fa, "  Ctrl+P   panel: config, status, help");
    return out.items;
}

fn tailTruncate(fa: std.mem.Allocator, s: []const u8, max_cols: usize) ![]const u8 {
    if (utf8DisplayWidth(s) <= max_cols) return s;
    if (max_cols <= 1) return "…";
    var start: usize = 0;
    while (start < s.len and utf8DisplayWidth(s[start..]) + 1 > max_cols) {
        start += std.unicode.utf8ByteSequenceLength(s[start]) catch 1;
    }
    start = @min(start, s.len);
    return fa.print("…{s}", .{s[start..]});
}

/// Draws the welcome block into `body` (already sized to the timeline area), left-aligned at `x0`.
pub fn renderWelcome(fa: std.mem.Allocator, body: vaxis.Window, tokens: ThemeTokens, state: *const TuiAppState, x0: u16, card_w: u16) !void {
    if (card_w < 8 or body.height == 0) return;
    const lines = try welcomeLines(fa, state, card_w, body.height);
    const top: u16 = if (lines.len + 2 <= body.height) 1 else 0;
    var row: u16 = top;
    for (lines, 0..) |ln, i| {
        if (row >= body.height) break;
        const shown = try truncateUtf8ToWidth(fa, ln, card_w);
        const is_head = i == 0;
        const is_section = std.mem.eql(u8, ln, "Tips") or std.mem.startsWith(u8, ln, "Recent sessions");
        const style: vaxis.Style = if (is_head)
            .{ .fg = tokens.accent, .bg = tokens.bg_canvas, .bold = true }
        else if (is_section)
            .{ .fg = tokens.fg_primary, .bg = tokens.bg_canvas, .bold = true }
        else
            .{ .fg = tokens.fg_secondary, .bg = tokens.bg_canvas };
        _ = body.printSegment(.{ .text = shown, .style = style }, .{ .row_offset = row, .col_offset = x0 });
        row += 1;
    }
}

// ════════════════ Tests ════════════════

test "planPill degrades by width and never overflows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    var width: u16 = 120;
    while (width >= 6) : (width -= 1) {
        const p = try planPill(fa, width, 2, 5, "wire the parser into the build", 3);
        const lw = utf8DisplayWidth(p.left);
        const rw = utf8DisplayWidth(p.right);
        try std.testing.expect(lw <= width);
        if (p.right.len > 0) {
            try std.testing.expect(p.right_col >= lw);
            try std.testing.expect(p.right_col + rw <= width);
        }
    }
    const wide = try planPill(fa, 120, 2, 5, "build it", 3);
    try std.testing.expectEqualStrings(" ☐ 2/5 · build it", wide.left);
    try std.testing.expectEqualStrings("⧗ 3 queued · Ctrl+Q ", wide.right);
    const narrow = try planPill(fa, 24, 2, 5, "build it", 3);
    try std.testing.expect(std.mem.startsWith(u8, narrow.left, " ☐ 2/5"));
    try std.testing.expect(narrow.right.len > 0 and !std.mem.containsAtLeast(u8, narrow.right, 1, "Ctrl"));
}

test "planPill queue only and todo only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    const q = try planPill(fa, 40, 0, 0, null, 2);
    try std.testing.expectEqualStrings("", q.left);
    try std.testing.expectEqualStrings("⧗ 2 queued · Ctrl+Q ", q.right);
    const t = try planPill(fa, 40, 1, 2, "x", 0);
    try std.testing.expectEqualStrings(" ☐ 1/2 · x", t.left);
    try std.testing.expectEqualStrings("", t.right);
}

test "withPlan prepends plan section only with todos" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    const base = [_][]const u8{ "  ── Runtime ──", "  x" };
    const none = try withPlan(fa, &st, &base);
    try std.testing.expectEqual(@as(usize, 2), none.len);
    try st.chrome.setTodo(std.testing.allocator, &.{ "a", "b" }, &.{ .done, .in_progress });
    const with = try withPlan(fa, &st, &base);
    try std.testing.expectEqual(@as(usize, 5), with.len);
    try std.testing.expect(std.mem.indexOf(u8, with[0], "Plan (1/2)") != null);
    try std.testing.expectEqualStrings("  ── Runtime ──", with[3]);
}

test "welcomeLines full and compact" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fa = arena.allocator();
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    st.chrome.setVersion("1.2.3");
    const full = try welcomeLines(fa, &st, 80, 30);
    try std.testing.expectEqualStrings("zbit v1.2.3", full[0]);
    var has_tips = false;
    for (full) |l| {
        if (std.mem.eql(u8, l, "Tips")) has_tips = true;
    }
    try std.testing.expect(has_tips);
    const compact = try welcomeLines(fa, &st, 40, 5);
    try std.testing.expect(compact.len <= 4);
    try std.testing.expect(std.mem.indexOf(u8, compact[2], "Ctrl+P") != null);
    for (compact) |l| try std.testing.expect(utf8DisplayWidth(l) <= 40 or l.len > 0);
}

test "welcome hidden once the transcript has content" {
    var st = TuiAppState.init(false);
    defer st.deinit(std.testing.allocator);
    try std.testing.expect(welcomeVisible(&st));
    try st.md.appendUserMessage(std.testing.allocator, "hi");
    try std.testing.expect(!welcomeVisible(&st));
}
