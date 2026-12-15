//! tui/chrome_data.zig — plain data + pure helpers for terminal chrome: notifications (OSC 9 / BEL),
//! terminal focus tracking, the `system` theme probe result, todo progress and welcome metadata.
//! No rendering and no TuiAppState dependency, so state.zig can embed `ChromeState` without cycles.

const std = @import("std");

// ════════════════ Notifications ════════════════

pub const NotifyMode = enum {
    auto,
    osc9,
    bell,
    off,

    pub fn fromStr(s: []const u8) ?NotifyMode {
        return std.meta.stringToEnum(NotifyMode, s);
    }
};

pub const NotifyKind = enum {
    turn_done,
    approval,
    question,
    turn_error,

    pub fn message(self: NotifyKind) []const u8 {
        return switch (self) {
            .turn_done => "zbit: turn finished",
            .approval => "zbit: approval required",
            .question => "zbit: question waiting for your answer",
            .turn_error => "zbit: turn failed",
        };
    }
};

/// Writes the terminal escape bytes for one notification. `auto` = OSC 9 + BEL, `osc9` = OSC 9 only,
/// `bell` = BEL only, `off` = nothing. `w` is borrowed for the call.
pub fn writeNotify(w: *std.Io.Writer, mode: NotifyMode, kind: NotifyKind) !void {
    switch (mode) {
        .off => {},
        .osc9 => try w.print("\x1b]9;{s}\x1b\\", .{kind.message()}),
        .bell => try w.writeAll("\x07"),
        .auto => {
            try w.print("\x1b]9;{s}\x1b\\", .{kind.message()});
            try w.writeAll("\x07");
        },
    }
}

// ════════════════ Todo progress ════════════════

pub const TodoStatus = enum {
    pending,
    in_progress,
    done,

    pub fn fromStr(s: []const u8) TodoStatus {
        if (std.mem.eql(u8, s, "done") or std.mem.eql(u8, s, "completed")) return .done;
        if (std.mem.eql(u8, s, "in_progress")) return .in_progress;
        return .pending;
    }
};

pub const SubagentStatus = enum {
    spawned,
    running,
    waiting,
    completed,
    interrupted,
    failed,
    needs_reconciliation,

    /// `s` is borrowed_in_cb for comparison only; no slice is retained.
    pub fn fromStr(s: []const u8) SubagentStatus {
        if (std.mem.eql(u8, s, "spawned")) return .spawned;
        if (std.mem.eql(u8, s, "running")) return .running;
        if (std.mem.eql(u8, s, "waiting")) return .waiting;
        if (std.mem.eql(u8, s, "completed") or std.mem.eql(u8, s, "done")) return .completed;
        if (std.mem.eql(u8, s, "interrupted") or std.mem.eql(u8, s, "cancelled")) return .interrupted;
        if (std.mem.eql(u8, s, "failed") or std.mem.eql(u8, s, "error")) return .failed;
        if (std.mem.eql(u8, s, "needs_reconciliation") or std.mem.eql(u8, s, "needs_reconcile")) return .needs_reconciliation;
        return .running;
    }

    pub fn isActive(self: SubagentStatus) bool {
        return switch (self) {
            .spawned, .running, .waiting => true,
            else => false,
        };
    }

    /// Returns static literal (`immutable_shared`).
    pub fn shortLabel(self: SubagentStatus) []const u8 {
        return switch (self) {
            .spawned => "spawned",
            .running => "running",
            .waiting => "waiting",
            .completed => "completed",
            .interrupted => "interrupted",
            .failed => "failed",
            .needs_reconciliation => "needs_reconcile",
        };
    }

    /// Returns static literal (`immutable_shared`).
    pub fn glyph(self: SubagentStatus) []const u8 {
        return switch (self) {
            .spawned, .running => "◐",
            .waiting => "◷",
            .completed => "✓",
            .interrupted => "⊘",
            .failed => "✕",
            .needs_reconciliation => "⚠",
        };
    }
};

pub const TodoItem = struct {
    text: []u8,
    status: TodoStatus,
};

pub const ModifiedFileStat = struct {
    path: []u8,
    added: u32 = 0,
    removed: u32 = 0,
};

// ════════════════ Aggregate state embedded in TuiAppState ════════════════

pub const ChromeState = struct {
    pub const max_modified_files: usize = 16;

    /// Terminal focus (CSI ?1004). Assumed focused until the first focus-out report.
    focused: bool = true,
    notify_mode: NotifyMode = .auto,
    /// Set by rpc handlers; the run loop writes the bytes when the terminal is unfocused and clears it.
    pending_notify: ?NotifyKind = null,
    /// `system` theme probe: false/null until an OSC 11 reply arrives.
    system_light: bool = false,
    system_bg: ?[3]u8 = null,
    /// Wide-screen right sidebar visibility toggle (Ctrl+B).
    sidebar_hidden: bool = false,
    todos: std.ArrayList(TodoItem) = .empty,
    modified_files: std.ArrayList(ModifiedFileStat) = .empty,
    version_buf: [32]u8 = @splat(0),
    version_len: usize = 0,

    pub fn deinit(self: *ChromeState, alloc: std.mem.Allocator) void {
        self.clearTodos(alloc);
        self.todos.deinit(alloc);
        self.clearModifiedFiles(alloc);
        self.modified_files.deinit(alloc);
    }

    pub fn clearModifiedFiles(self: *ChromeState, alloc: std.mem.Allocator) void {
        for (self.modified_files.items) |it| alloc.free(it.path);
        self.modified_files.clearRetainingCapacity();
    }

    /// Records or accumulates diff stats for `path` (up to `max_modified_files` = 16 entries).
    /// `path` is borrowed_in_cb; copied when inserted.
    pub fn recordModifiedFile(self: *ChromeState, alloc: std.mem.Allocator, path: []const u8, added: u32, removed: u32) !void {
        if (path.len == 0) return;
        for (self.modified_files.items, 0..) |*it, idx| {
            if (std.mem.eql(u8, it.path, path)) {
                it.added +|= added;
                it.removed +|= removed;
                if (idx + 1 < self.modified_files.items.len) {
                    const updated = self.modified_files.orderedRemove(idx);
                    try self.modified_files.append(alloc, updated);
                }
                return;
            }
        }
        if (self.modified_files.items.len >= max_modified_files) {
            const oldest = self.modified_files.orderedRemove(0);
            alloc.free(oldest.path);
        }
        const copy = try alloc.dupe(u8, path);
        errdefer alloc.free(copy);
        try self.modified_files.append(alloc, .{
            .path = copy,
            .added = added,
            .removed = removed,
        });
    }

    pub fn clearTodos(self: *ChromeState, alloc: std.mem.Allocator) void {
        for (self.todos.items) |it| alloc.free(it.text);
        self.todos.clearRetainingCapacity();
    }

    /// Replaces the todo list. `texts`/`statuses` are borrowed_in_cb; text is copied.
    pub fn setTodo(self: *ChromeState, alloc: std.mem.Allocator, texts: []const []const u8, statuses: []const TodoStatus) !void {
        self.clearTodos(alloc);
        for (texts, statuses) |t, st| {
            const copy = try alloc.dupe(u8, t);
            errdefer alloc.free(copy);
            try self.todos.append(alloc, .{ .text = copy, .status = st });
        }
    }

    pub fn todoDone(self: *const ChromeState) usize {
        var n: usize = 0;
        for (self.todos.items) |it| {
            if (it.status == .done) n += 1;
        }
        return n;
    }

    /// First in_progress item, else first pending one; null when nothing is left to do.
    pub fn todoCurrent(self: *const ChromeState) ?[]const u8 {
        for (self.todos.items) |it| if (it.status == .in_progress) return it.text;
        for (self.todos.items) |it| if (it.status == .pending) return it.text;
        return null;
    }

    pub fn setVersion(self: *ChromeState, v: []const u8) void {
        const n = @min(v.len, self.version_buf.len);
        @memcpy(self.version_buf[0..n], v[0..n]);
        self.version_len = n;
    }

    pub fn version(self: *const ChromeState) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    /// Records a notification request; only honoured while the terminal is unfocused.
    pub fn requestNotify(self: *ChromeState, kind: NotifyKind) void {
        if (self.focused or self.notify_mode == .off) return;
        self.pending_notify = kind;
    }
};

// ════════════════ Tests ════════════════

test "writeNotify emits OSC 9 and/or BEL per mode" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeNotify(&w, .auto, .turn_done);
    try std.testing.expectEqualStrings("\x1b]9;zbit: turn finished\x1b\\\x07", w.buffered());
    w = .fixed(&buf);
    try writeNotify(&w, .osc9, .approval);
    try std.testing.expectEqualStrings("\x1b]9;zbit: approval required\x1b\\", w.buffered());
    w = .fixed(&buf);
    try writeNotify(&w, .bell, .turn_error);
    try std.testing.expectEqualStrings("\x07", w.buffered());
    w = .fixed(&buf);
    try writeNotify(&w, .off, .question);
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
}

test "requestNotify only while unfocused and not off" {
    var cs: ChromeState = .{};
    cs.requestNotify(.turn_done);
    try std.testing.expect(cs.pending_notify == null);
    cs.focused = false;
    cs.requestNotify(.approval);
    try std.testing.expectEqual(NotifyKind.approval, cs.pending_notify.?);
    cs.pending_notify = null;
    cs.notify_mode = .off;
    cs.requestNotify(.turn_done);
    try std.testing.expect(cs.pending_notify == null);
}

test "NotifyMode.fromStr" {
    try std.testing.expectEqual(NotifyMode.osc9, NotifyMode.fromStr("osc9").?);
    try std.testing.expect(NotifyMode.fromStr("nope") == null);
}

test "todo list progress and current item" {
    const a = std.testing.allocator;
    var cs: ChromeState = .{};
    defer cs.deinit(a);
    try cs.setTodo(a, &.{ "a", "b", "c" }, &.{ .done, .in_progress, .pending });
    try std.testing.expectEqual(@as(usize, 1), cs.todoDone());
    try std.testing.expectEqualStrings("b", cs.todoCurrent().?);
    try cs.setTodo(a, &.{"x"}, &.{.done});
    try std.testing.expect(cs.todoCurrent() == null);
}

test "recordModifiedFile accumulates duplicates, caps at 16, and frees cleanly" {
    const a = std.testing.allocator;
    var cs: ChromeState = .{};
    defer cs.deinit(a);
    try std.testing.expect(!cs.sidebar_hidden);

    try cs.recordModifiedFile(a, "src/a.zig", 3, 1);
    try cs.recordModifiedFile(a, "src/b.zig", 2, 0);
    try cs.recordModifiedFile(a, "src/a.zig", 4, 2);
    try std.testing.expectEqual(@as(usize, 2), cs.modified_files.items.len);
    try std.testing.expectEqualStrings("src/b.zig", cs.modified_files.items[0].path);
    try std.testing.expectEqualStrings("src/a.zig", cs.modified_files.items[1].path);
    try std.testing.expectEqual(@as(u32, 7), cs.modified_files.items[1].added);
    try std.testing.expectEqual(@as(u32, 3), cs.modified_files.items[1].removed);

    var buf: [32]u8 = undefined;
    for (0..18) |i| {
        const p = try std.fmt.bufPrint(&buf, "src/f{d}.zig", .{i});
        try cs.recordModifiedFile(a, p, 1, 0);
    }
    try std.testing.expectEqual(@as(usize, ChromeState.max_modified_files), cs.modified_files.items.len);
    try std.testing.expectEqualStrings("src/f2.zig", cs.modified_files.items[0].path);
    try std.testing.expectEqualStrings("src/f17.zig", cs.modified_files.items[15].path);
}
