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

pub const TodoItem = struct {
    text: []u8,
    status: TodoStatus,
};

// ════════════════ Aggregate state embedded in TuiAppState ════════════════

pub const ChromeState = struct {
    /// Terminal focus (CSI ?1004). Assumed focused until the first focus-out report.
    focused: bool = true,
    notify_mode: NotifyMode = .auto,
    /// Set by rpc handlers; the run loop writes the bytes when the terminal is unfocused and clears it.
    pending_notify: ?NotifyKind = null,
    /// `system` theme probe: false/null until an OSC 11 reply arrives.
    system_light: bool = false,
    system_bg: ?[3]u8 = null,
    todos: std.ArrayList(TodoItem) = .empty,
    version_buf: [32]u8 = @splat(0),
    version_len: usize = 0,

    pub fn deinit(self: *ChromeState, alloc: std.mem.Allocator) void {
        self.clearTodos(alloc);
        self.todos.deinit(alloc);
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
