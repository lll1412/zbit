//! tools.zig — 8 个正交内置工具(read/edit/write/grep/find/bash/job/todo)、防脏写快照与 pgid=0 JobManager。
//! 边界：只依赖 mem.zig 与 store.zig；绝不依赖 agent.zig/llm.zig/ext.zig（外部工具经 ExternalDispatch 回调）。
//! 内存：tools_json 与会话级文件状态/Todo/JobManager 在 L0；单步调度、结果与临时搜索缓冲在 L2/L3。严禁活动工作区 mmap。

const std = @import("std");
const mem_mod = @import("mem.zig");
const store = @import("store.zig");

// ════════════════ § 1 公共 API ════════════════

pub const SearchOpts = struct {
    root: []const u8,
    pattern: []const u8,
    glob: ?[]const u8 = null,
    max_results: u32 = 200,
};

pub const FileReadState = struct {
    mtime_ns: i128,
    size: u64,
    sha256: [32]u8,
};

pub const EditSnapshotRef = struct {
    path: []const u8,
    prev_blob_id: ?u64 = null,
    prev_sha256: ?[32]u8 = null,
};

pub const PermLevel = enum {
    safe_read,
    workspace_write,
    danger,
};

pub const PathSet = union(enum) {
    none,
    all,
    prefix: []const u8,
};

pub const Effect = struct {
    reads: PathSet = .none,
    writes: PathSet = .none,
    exclusive: bool = true,
    speculative_ok: bool = false,
    retryable: bool = false,
    required_perm: PermLevel = .danger,
};

pub const GuardMode = enum { observe, enforce };

pub const ExternalToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    effect: Effect = .{},
};

pub const ExternalHandle = struct {
    id: u64,
    status: enum { running, waiting_input, completed, cancelled },
};

pub const ExternalDispatch = *const fn (
    ctx: *anyopaque,
    tool_id: u32,
    args_json: []const u8,
    out: *mem_mod.BoundedOutput,
) anyerror!ExternalHandle;

pub const ToolSlot = struct {
    step_idx: u32,
    choice_idx: u16 = 0,
    tool_index: u16,
};

pub const ToolCall = struct {
    call_id: []const u8,
    name: []const u8,
    args_json: []const u8,
};

pub const ToolResult = struct {
    slot: ToolSlot,
    call_id: []const u8,
    name: []const u8,
    content: []const u8, // owned_by_l2
    is_error: bool = false,
    /// Wall-clock duration of the tool execution (set by the scheduler).
    duration_ms: u64 = 0,
    /// Shell exit code (bash only).
    exit_code: ?i32 = null,
    /// True when the tool output was truncated (bash spill).
    output_truncated: bool = false,
    /// Line count of `content` (set by the scheduler).
    output_total_lines: u32 = 0,
    /// Optional structured display object JSON (diff / todo); owned_by_l2, empty when absent.
    display_json: []const u8 = "",
    /// For the todo tool: JSON array of {text,status} items for the todo_updated event; owned_by_l2.
    todo_items_json: []const u8 = "",
};

pub const TodoStatus = enum { pending, in_progress, completed };

pub const TodoItem = struct {
    id: []u8,
    title: []u8,
    status: TodoStatus,
};

pub const Registry = struct {
    l0: std.mem.Allocator,
    minimal: bool,
    frozen: bool = false,
    defs: std.ArrayList(ExternalToolDef) = .empty,
    tools_json_buf: []u8 = &.{},

    pub fn init(l0: std.mem.Allocator, minimal: bool) !Registry {
        var r: Registry = .{ .l0 = l0, .minimal = minimal };
        if (minimal) {
            try r.addBuiltin("bash", "Run shell command in isolated pgid=0 process group", "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"},\"background\":{\"type\":\"boolean\"}},\"required\":[\"command\"]}", .{ .exclusive = true, .required_perm = .danger });
            try r.addBuiltin("job", "Manage pgid=0 background jobs (list, wait, tail, kill)", "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"job_id\":{\"type\":\"string\"}},\"required\":[\"action\"]}", .{ .exclusive = false, .required_perm = .safe_read });
        } else {
            const builtins = [_]ExternalToolDef{
                .{ .name = "ask_user_question", .description = "Ask the user a structured question with choices", .parameters_json = "{\"type\":\"object\",\"properties\":{\"question\":{\"type\":\"string\"},\"options\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"multi_select\":{\"type\":\"boolean\"}},\"required\":[\"question\"]}", .effect = .{ .exclusive = false, .required_perm = .safe_read } },
                .{ .name = "bash", .description = "Run shell command in isolated pgid=0 process group", .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"},\"background\":{\"type\":\"boolean\"}},\"required\":[\"command\"]}", .effect = .{ .exclusive = true, .required_perm = .danger } },
                .{ .name = "edit", .description = "Apply exact targeted replacements (requires prior read)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_text\":{\"type\":\"string\"},\"new_text\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_text\",\"new_text\"]}", .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write } },
                .{ .name = "find", .description = "Find files by glob pattern respecting ignore rules", .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"max_results\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read } },
                .{ .name = "grep", .description = "Search file contents (ripgrep / SIMD literal fast path)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"},\"max_results\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read } },
                .{ .name = "job", .description = "Manage pgid=0 background jobs (list, wait, tail, kill)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"job_id\":{\"type\":\"string\"}},\"required\":[\"action\"]}", .effect = .{ .exclusive = false, .required_perm = .safe_read } },
                .{ .name = "read", .description = "Read text lines (offset, limit) or inspect attached images", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .retryable = true, .required_perm = .safe_read } },
                .{ .name = "todo", .description = "Track structured multi-step task progress", .parameters_json = "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\"}},\"required\":[\"items\"]}", .effect = .{ .exclusive = false, .required_perm = .safe_read } },
                .{ .name = "write", .description = "Create a new file or overwrite an entire file (tracked)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}", .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write } },
            };
            for (builtins) |b| try r.defs.append(l0, b);
        }
        return r;
    }

    pub fn deinit(self: *Registry) void {
        self.defs.deinit(self.l0);
        if (self.tools_json_buf.len > 0) self.l0.free(self.tools_json_buf);
    }

    fn addBuiltin(self: *Registry, name: []const u8, desc: []const u8, params: []const u8, eff: Effect) !void {
        try self.defs.append(self.l0, .{
            .name = name,
            .description = desc,
            .parameters_json = params,
            .effect = eff,
        });
    }

    pub fn addExternal(self: *Registry, def: ExternalToolDef) !u32 {
        if (self.frozen) return error.Frozen;
        const idx: u32 = @intCast(self.defs.items.len);
        try self.defs.append(self.l0, def);
        return idx;
    }

    /// 冻结工具表并按字典序排序生成不可变 tools_json（保 KV 缓存跨会话字节一致）
    pub fn freeze(self: *Registry) ![]const u8 {
        if (self.frozen) return self.tools_json_buf;

        std.mem.sort(ExternalToolDef, self.defs.items, {}, struct {
            fn lt(_: void, a: ExternalToolDef, b: ExternalToolDef) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);

        var w: std.Io.Writer.Allocating = .init(self.l0);
        errdefer w.deinit();
        try w.writer.writeByte('[');
        for (self.defs.items, 0..) |def, i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try std.json.Stringify.encodeJsonString(def.name, .{}, &w.writer);
            try w.writer.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(def.description, .{}, &w.writer);
            try w.writer.writeAll(",\"parameters\":");
            try w.writer.writeAll(def.parameters_json);
            try w.writer.writeAll("}}");
        }
        try w.writer.writeByte(']');
        self.tools_json_buf = try w.toOwnedSlice();
        self.frozen = true;
        return self.tools_json_buf;
    }

    pub fn findIndex(self: *const Registry, name: []const u8) ?u32 {
        for (self.defs.items, 0..) |def, i| {
            if (std.mem.eql(u8, def.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn effectOf(self: *const Registry, name: []const u8) Effect {
        if (self.findIndex(name)) |idx| return self.defs.items[idx].effect;
        return .{};
    }
};

pub const ManagedJob = struct {
    id_num: u64,
    label: []u8,
    command: []u8,
    pgid: std.posix.pid_t,
    child: std.process.Child,
    io: std.Io,
    l0: std.mem.Allocator,
    output: mem_mod.BoundedOutput,
    mutex: std.Io.Mutex = .init,
    state_cond: std.Io.Condition = .init,
    join_mutex: std.Io.Mutex = .init,
    running: std.atomic.Value(bool) = .init(true),
    reaped: bool = false,
    stdout_done: bool = false,
    stderr_done: bool = false,
    pgid_killed: bool = false,
    exit_code: ?u8 = null,
    term_signal: bool = false,
    last_activity_ms: std.atomic.Value(i64),
    start_ms: i64,
    drain_group: std.Io.Group = .init,
    awaited: bool = false,

    pub fn isCompleteUnlocked(self: *const ManagedJob) bool {
        return self.reaped and self.stdout_done and self.stderr_done;
    }
};

pub const JobManager = struct {
    l0: std.mem.Allocator,
    io: std.Io,
    jobs: std.ArrayList(*ManagedJob) = .empty,
    next_job_id: u64 = 1,
    guard_mode: GuardMode = .observe,
    default_idle_timeout_ms: u64 = 30_000,
    default_hard_timeout_ms: u64 = 120_000,
    blobs: ?*store.BlobStore = null,
    state_mutex: std.Io.Mutex = .init,
    file_states: std.StringHashMapUnmanaged(FileReadState) = .empty,
    edit_snapshots: std.ArrayList(EditSnapshotRef) = .empty,
    todos: std.ArrayList(TodoItem) = .empty,
    guard_warnings: usize = 0,

    pub fn init(l0: std.mem.Allocator, io: std.Io) JobManager {
        return .{ .l0 = l0, .io = io };
    }

    pub fn attachBlobStore(self: *JobManager, blobs: *store.BlobStore) void {
        self.blobs = blobs;
    }

    pub fn clearSessionTracking(self: *JobManager) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);

        var fs_it = self.file_states.iterator();
        while (fs_it.next()) |e| self.l0.free(e.key_ptr.*);
        self.file_states.clearRetainingCapacity();

        for (self.edit_snapshots.items) |snap| self.l0.free(snap.path);
        self.edit_snapshots.clearRetainingCapacity();

        for (self.todos.items) |t| {
            self.l0.free(t.id);
            self.l0.free(t.title);
        }
        self.todos.clearRetainingCapacity();
    }

    pub fn deinit(self: *JobManager) void {
        for (self.jobs.items) |job| {
            killJobGroupOnce(self.io, job);
            joinJobOnce(self.io, job);
            self.l0.free(job.label);
            self.l0.free(job.command);
            self.l0.destroy(job);
        }
        self.jobs.deinit(self.l0);

        self.clearSessionTracking();
        self.file_states.deinit(self.l0);
        self.edit_snapshots.deinit(self.l0);
        self.todos.deinit(self.l0);
    }

    pub fn activeCount(self: *const JobManager) usize {
        var c: usize = 0;
        for (self.jobs.items) |j| if (j.running.load(.acquire)) {
            c += 1;
        };
        return c;
    }

    pub fn recordFileState(self: *JobManager, path: []const u8, st: FileReadState) !void {
        try self.state_mutex.lock(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.file_states.getPtr(path)) |ptr| {
            ptr.* = st;
            return;
        }
        const key = try self.l0.dupe(u8, path);
        try self.file_states.put(self.l0, key, st);
    }

    pub fn getFileState(self: *JobManager, path: []const u8) ?FileReadState {
        self.state_mutex.lock(self.io) catch return null;
        defer self.state_mutex.unlock(self.io);
        return self.file_states.get(path);
    }

    pub fn formatTodosSummary(self: *JobManager, alloc: std.mem.Allocator) ![]u8 {
        try self.state_mutex.lock(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.todos.items.len == 0) return alloc.dupe(u8, "none");
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        for (self.todos.items, 0..) |item, i| {
            if (i > 0) try w.writer.writeAll("; ");
            try w.writer.print("[{s}] {s}", .{ @tagName(item.status), item.title });
        }
        return w.toOwnedSlice();
    }

    pub fn listJobsJson(self: *JobManager, alloc: std.mem.Allocator) ![]u8 {
        try self.state_mutex.lock(self.io);
        defer self.state_mutex.unlock(self.io);

        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll("{\"jobs\":[");
        const now_ms = nowMonotonicMs(self.io);
        for (self.jobs.items, 0..) |job, i| {
            if (i > 0) try w.writer.writeByte(',');
            job.mutex.lockUncancelable(self.io);
            const running = job.running.load(.acquire);
            const pgid = job.pgid;
            const exit_code: i32 = if (job.exit_code) |ec| @intCast(ec) else -1;
            const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), now_ms - job.start_ms));
            job.mutex.unlock(self.io);

            try w.writer.print("{{\"id\":{d},\"pgid\":{d},\"running\":{},\"exit_code\":{d},\"elapsed_ms\":{d},\"label\":", .{
                job.id_num,
                pgid,
                running,
                exit_code,
                elapsed_ms,
            });
            try std.json.Stringify.encodeJsonString(job.label, .{}, &w.writer);
            try w.writer.writeAll(",\"command\":");
            try std.json.Stringify.encodeJsonString(job.command, .{}, &w.writer);
            try w.writer.writeByte('}');
        }
        try w.writer.writeAll("]}");
        return w.toOwnedSlice();
    }

    pub fn killJobById(self: *JobManager, job_id: u64) bool {
        self.state_mutex.lockUncancelable(self.io);
        var target: ?*ManagedJob = null;
        for (self.jobs.items) |job| {
            if (job.id_num == job_id) {
                target = job;
                break;
            }
        }
        self.state_mutex.unlock(self.io);
        if (target) |job| {
            killJobGroupOnce(self.io, job);
            return true;
        }
        return false;
    }
};

const PendingCall = struct {
    slot: ToolSlot,
    call: ToolCall,
};

pub const Scheduler = struct {
    l2: std.mem.Allocator,
    io: std.Io,
    jobs: *JobManager,
    reg: *const Registry,
    ext_cb: ?ExternalDispatch,
    ext_ctx: ?*anyopaque,
    pending: std.ArrayList(PendingCall) = .empty,
    results: std.ArrayList(ToolResult) = .empty,

    pub fn init(
        l2: std.mem.Allocator,
        io: std.Io,
        jobs: *JobManager,
        reg: *const Registry,
        ext_cb: ?ExternalDispatch,
        ext_ctx: ?*anyopaque,
    ) Scheduler {
        return .{
            .l2 = l2,
            .io = io,
            .jobs = jobs,
            .reg = reg,
            .ext_cb = ext_cb,
            .ext_ctx = ext_ctx,
        };
    }

    pub fn submitAtSlot(self: *Scheduler, slot: ToolSlot, call: ToolCall) !void {
        try self.pending.append(self.l2, .{ .slot = slot, .call = call });
    }

    pub fn joinAll(self: *Scheduler) ![]ToolResult {
        const items = self.pending.items;
        if (items.len == 0) return self.results.items;

        var all_parallel_safe = items.len > 1;
        for (items) |p| {
            if (self.reg.effectOf(p.call.name).exclusive) {
                all_parallel_safe = false;
                break;
            }
        }

        if (all_parallel_safe) {
            const out_slots = try self.l2.alloc(ToolResult, items.len);
            var group: std.Io.Group = .init;
            for (items, 0..) |p, idx| {
                try group.concurrent(self.io, runSlotTask, .{ self, p, &out_slots[idx] });
            }
            try group.await(self.io);
            for (out_slots) |r| try self.results.append(self.l2, r);
        } else {
            for (items) |p| {
                const res = executeCallSafe(self, p.slot, p.call);
                try self.results.append(self.l2, res);
            }
        }

        self.pending.clearRetainingCapacity();

        std.mem.sort(ToolResult, self.results.items, {}, struct {
            fn lt(_: void, a: ToolResult, b: ToolResult) bool {
                return a.slot.tool_index < b.slot.tool_index;
            }
        }.lt);
        return self.results.items;
    }

    pub fn interruptSlot(_: *Scheduler, _: ToolSlot) void {}
};

/// Number of display lines in `text` (a trailing newline does not add an empty line).
pub fn countLines(text: []const u8) u32 {
    if (text.len == 0) return 0;
    var n: u32 = 0;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    if (text[text.len - 1] != '\n') n += 1;
    return n;
}

/// JSON array `[{"text":...,"status":"pending|in_progress|done"}]` for the todo display / todo_updated event.
pub fn todoItemsJson(alloc: std.mem.Allocator, items: []const TodoItem) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeByte('[');
    for (items, 0..) |it, i| {
        if (i > 0) try w.writer.writeByte(',');
        try w.writer.writeAll("{\"text\":");
        try std.json.Stringify.encodeJsonString(it.title, .{}, &w.writer);
        try w.writer.print(",\"status\":\"{s}\"}}", .{switch (it.status) {
            .pending => "pending",
            .in_progress => "in_progress",
            .completed => "done",
        }});
    }
    try w.writer.writeByte(']');
    return w.toOwnedSlice();
}

// ════════════════ § 3 Diff display / approval preview ════════════════

pub const diff_max_lines: usize = 400;
const diff_context: usize = 3;
const diff_dp_cell_cap: usize = 2_000_000;

const DiffOp = struct { op: u8, a: u32, b: u32 };

fn splitDiffLines(alloc: std.mem.Allocator, data: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    if (data.len == 0) return out.toOwnedSlice(alloc);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        // A trailing '\n' yields one final empty piece that is not a line.
        if (it.peek() == null and line.len == 0) break;
        try out.append(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}

/// Line-level edit script (common prefix/suffix trim + LCS table on the middle). Oversized middles degrade to replace-all.
fn diffOps(alloc: std.mem.Allocator, a: []const []const u8, b: []const []const u8) ![]DiffOp {
    var ops: std.ArrayList(DiffOp) = .empty;
    errdefer ops.deinit(alloc);
    var p: usize = 0;
    while (p < a.len and p < b.len and std.mem.eql(u8, a[p], b[p])) p += 1;
    var sfx: usize = 0;
    while (sfx < a.len - p and sfx < b.len - p and std.mem.eql(u8, a[a.len - 1 - sfx], b[b.len - 1 - sfx])) sfx += 1;

    var i: usize = 0;
    while (i < p) : (i += 1) try ops.append(alloc, .{ .op = ' ', .a = @intCast(i), .b = @intCast(i) });

    const am = a[p .. a.len - sfx];
    const bm = b[p .. b.len - sfx];
    const n = am.len;
    const m = bm.len;
    if (n == 0 or m == 0 or (n + 1) * (m + 1) > diff_dp_cell_cap) {
        for (0..n) |k| try ops.append(alloc, .{ .op = '-', .a = @intCast(p + k), .b = @intCast(p) });
        for (0..m) |k| try ops.append(alloc, .{ .op = '+', .a = @intCast(p + n), .b = @intCast(p + k) });
    } else {
        const w = m + 1;
        const t = try alloc.alloc(u32, (n + 1) * w);
        defer alloc.free(t);
        @memset(t, 0);
        var ii: usize = n;
        while (ii > 0) {
            ii -= 1;
            var jj: usize = m;
            while (jj > 0) {
                jj -= 1;
                t[ii * w + jj] = if (std.mem.eql(u8, am[ii], bm[jj]))
                    t[(ii + 1) * w + jj + 1] + 1
                else
                    @max(t[(ii + 1) * w + jj], t[ii * w + jj + 1]);
            }
        }
        var x: usize = 0;
        var y: usize = 0;
        while (x < n or y < m) {
            if (x < n and y < m and std.mem.eql(u8, am[x], bm[y])) {
                try ops.append(alloc, .{ .op = ' ', .a = @intCast(p + x), .b = @intCast(p + y) });
                x += 1;
                y += 1;
            } else if (x < n and (y >= m or t[(x + 1) * w + y] >= t[x * w + y + 1])) {
                try ops.append(alloc, .{ .op = '-', .a = @intCast(p + x), .b = @intCast(p + y) });
                x += 1;
            } else {
                try ops.append(alloc, .{ .op = '+', .a = @intCast(p + x), .b = @intCast(p + y) });
                y += 1;
            }
        }
    }

    i = 0;
    while (i < sfx) : (i += 1) {
        try ops.append(alloc, .{ .op = ' ', .a = @intCast(a.len - sfx + i), .b = @intCast(b.len - sfx + i) });
    }
    return ops.toOwnedSlice(alloc);
}

fn writeDiffLine(w: *std.Io.Writer, op: u8, text: []const u8) !void {
    const shown = if (text.len > 0 and text[text.len - 1] == '\r') text[0 .. text.len - 1] else text;
    try w.print("{{\"op\":\"{c}\",\"text\":", .{op});
    try std.json.Stringify.encodeJsonString(shown, .{}, w);
    try w.writeByte('}');
}

/// Builds the `{"kind":"diff",...}` display object for old (null = new file) → new content, in memory.
/// Returns null for binary / non-UTF-8 content (no display). Result is owned by `alloc`.
pub fn buildDiffDisplayJson(alloc: std.mem.Allocator, path: []const u8, old: ?[]const u8, new: []const u8) !?[]u8 {
    const old_data = old orelse "";
    if (std.mem.indexOfScalar(u8, old_data, 0) != null or std.mem.indexOfScalar(u8, new, 0) != null) return null;
    if (!std.unicode.utf8ValidateSlice(old_data) or !std.unicode.utf8ValidateSlice(new)) return null;

    const a = try splitDiffLines(alloc, old_data);
    defer alloc.free(a);
    const b = try splitDiffLines(alloc, new);
    defer alloc.free(b);
    const ops = try diffOps(alloc, a, b);
    defer alloc.free(ops);

    var added: usize = 0;
    var removed: usize = 0;
    for (ops) |o| switch (o.op) {
        '+' => added += 1,
        '-' => removed += 1,
        else => {},
    };

    var hunks: std.Io.Writer.Allocating = .init(alloc);
    defer hunks.deinit();
    var emitted: usize = 0;
    var truncated = false;
    var hunk_count: usize = 0;

    var idx: usize = 0;
    outer: while (idx < ops.len) {
        var c = idx;
        while (c < ops.len and ops[c].op == ' ') c += 1;
        if (c >= ops.len) break;
        const start = @max(idx, c -| diff_context);
        var last = c;
        var k = c + 1;
        while (k < ops.len and k - last <= 2 * diff_context + 1) : (k += 1) {
            if (ops[k].op != ' ') last = k;
        }
        const end = @min(ops.len, last + diff_context + 1);
        idx = end;

        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        var old_n: usize = 0;
        var new_n: usize = 0;
        var first_line = true;
        var cut = false;
        for (ops[start..end]) |o| {
            if (emitted >= diff_max_lines) {
                truncated = true;
                cut = true;
                break;
            }
            const text = switch (o.op) {
                '+' => b[o.b],
                else => a[o.a],
            };
            if (!first_line) try body.writer.writeByte(',');
            first_line = false;
            try writeDiffLine(&body.writer, o.op, text);
            emitted += 1;
            if (o.op != '+') old_n += 1;
            if (o.op != '-') new_n += 1;
        }
        if (old_n + new_n > 0) {
            if (hunk_count > 0) try hunks.writer.writeByte(',');
            hunk_count += 1;
            const os: u32 = if (old_n == 0) ops[start].a else ops[start].a + 1;
            const ns: u32 = if (new_n == 0) ops[start].b else ops[start].b + 1;
            try hunks.writer.print(
                "{{\"old_start\":{d},\"old_lines\":{d},\"new_start\":{d},\"new_lines\":{d},\"lines\":[{s}]}}",
                .{ os, old_n, ns, new_n, body.written() },
            );
        }
        if (cut) break :outer;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"kind\":\"diff\",\"path\":");
    try std.json.Stringify.encodeJsonString(path, .{}, &out.writer);
    try out.writer.print(
        ",\"new_file\":{},\"added\":{d},\"removed\":{d},\"truncated\":{},\"hunks\":[{s}]}}",
        .{ old == null, added, removed, truncated, hunks.written() },
    );
    return try out.toOwnedSlice();
}

/// Approval preview for a pending tool call, computed in memory (never writes):
/// edit/write → diff object against the current file; bash → `{"kind":"command","text":...}`.
/// Returns null when no preview applies. Result owned by `alloc`.
pub fn buildApprovalPreviewJson(io: std.Io, alloc: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const out = (try buildApprovalPreviewScratch(io, arena.allocator(), tool_name, args_json)) orelse return null;
    return try alloc.dupe(u8, out);
}

/// `alloc` is a scratch arena (L2/L3 style); nothing is freed individually.
fn buildApprovalPreviewScratch(io: std.Io, alloc: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    if (std.mem.eql(u8, tool_name, "bash")) {
        const cmd = getOptStr(obj, "command") orelse return null;
        // Same 400-line cap as diffs.
        var end: usize = cmd.len;
        var lines: usize = 0;
        var truncated = false;
        for (cmd, 0..) |ch, i| {
            if (ch == '\n') {
                lines += 1;
                if (lines >= diff_max_lines and i + 1 < cmd.len) {
                    end = i;
                    truncated = true;
                    break;
                }
            }
        }
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll("{\"kind\":\"command\",\"text\":");
        try std.json.Stringify.encodeJsonString(cmd[0..end], .{}, &w.writer);
        if (truncated) try w.writer.writeAll(",\"truncated\":true");
        try w.writer.writeByte('}');
        return try w.toOwnedSlice();
    }

    const is_edit = std.mem.eql(u8, tool_name, "edit");
    const is_write = std.mem.eql(u8, tool_name, "write");
    if (!is_edit and !is_write) return null;
    const path = getOptStr(obj, "path") orelse return null;
    if (path.len == 0) return null;

    // Absent file => new file. Anything else we cannot read faithfully (non-regular, unreadable, >= cap) => no preview,
    // so the panel never shows a bogus diff against a truncated/missing copy.
    const preview_read_cap: usize = 4 * 1024 * 1024;
    const cur: ?[]const u8 = blk: {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk null,
            else => return null,
        };
        if (st.kind != .file or st.size >= preview_read_cap) return null;
        const loaded = readWholeChunked(io, alloc, path, preview_read_cap) catch return null;
        break :blk loaded.data;
    };

    if (is_write) {
        const content = getOptStr(obj, "content") orelse return null;
        return buildDiffDisplayJson(alloc, path, cur, content);
    }
    const old_text = getOptStr(obj, "old_text") orelse return null;
    const new_text = getOptStr(obj, "new_text") orelse return null;
    const data = cur orelse return null;
    const outcome = try computeEdit(alloc, data, old_text, new_text);
    return switch (outcome) {
        .ok => |nb| try buildDiffDisplayJson(alloc, path, data, nb),
        else => null,
    };
}

// ════════════════ § 2 内部执行、8 工具实现、JobManager 与全面测试 ════════════════

fn runSlotTask(sched: *Scheduler, p: PendingCall, out: *ToolResult) void {
    out.* = executeCallSafe(sched, p.slot, p.call);
}

fn executeCallSafe(self: *Scheduler, slot: ToolSlot, call: ToolCall) ToolResult {
    const t0 = nowMonotonicMs(self.io);
    var res = executeCallInner(self, slot, call);
    res.duration_ms = @intCast(@max(0, nowMonotonicMs(self.io) - t0));
    res.output_total_lines = countLines(res.content);
    return res;
}

fn executeCallInner(self: *Scheduler, slot: ToolSlot, call: ToolCall) ToolResult {
    return executeCall(self, slot, call) catch |err| ToolResult{
        .slot = slot,
        .call_id = self.l2.dupe(u8, call.call_id) catch call.call_id,
        .name = self.l2.dupe(u8, call.name) catch call.name,
        .content = self.l2.print("[TOOL_ERROR] {s} failed: {s}", .{ call.name, @errorName(err) }) catch "[TOOL_ERROR]",
        .is_error = true,
    };
}

fn executeCall(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    if (std.mem.eql(u8, call.name, "read")) return executeRead(self, slot, call);
    if (std.mem.eql(u8, call.name, "edit")) return executeEdit(self, slot, call);
    if (std.mem.eql(u8, call.name, "write")) return executeWrite(self, slot, call);
    if (std.mem.eql(u8, call.name, "find")) return executeFind(self, slot, call);
    if (std.mem.eql(u8, call.name, "grep")) return executeGrep(self, slot, call);
    if (std.mem.eql(u8, call.name, "bash")) return executeBash(self, slot, call);
    if (std.mem.eql(u8, call.name, "job")) return executeJob(self, slot, call);
    if (std.mem.eql(u8, call.name, "todo")) return executeTodo(self, slot, call);
    if (std.mem.eql(u8, call.name, "ask_user_question")) return makeOk(self.l2, slot, call, "Interactive user prompt handled by session.");

    if (self.reg.findIndex(call.name)) |tid| {
        const builtin_count: u32 = if (self.reg.minimal) 2 else 9;
        if (tid >= builtin_count) {
            if (self.ext_cb) |cb| {
                var out = mem_mod.BoundedOutput.init();
                _ = try cb(self.ext_ctx.?, tid, call.args_json, &out);
                return .{
                    .slot = slot,
                    .call_id = try self.l2.dupe(u8, call.call_id),
                    .name = try self.l2.dupe(u8, call.name),
                    .content = try self.l2.dupe(u8, out.headSlice()),
                    .is_error = false,
                };
            }
        }
    }
    return makeError(self.l2, slot, call, "[TOOL_DENIED] Unknown or disabled tool '{s}'.", .{call.name});
}

fn makeError(l2: std.mem.Allocator, slot: ToolSlot, call: ToolCall, comptime fmt: []const u8, args: anytype) !ToolResult {
    return .{
        .slot = slot,
        .call_id = try l2.dupe(u8, call.call_id),
        .name = try l2.dupe(u8, call.name),
        .content = try l2.print(fmt, args),
        .is_error = true,
    };
}

fn makeOk(l2: std.mem.Allocator, slot: ToolSlot, call: ToolCall, content: []const u8) !ToolResult {
    return .{
        .slot = slot,
        .call_id = try l2.dupe(u8, call.call_id),
        .name = try l2.dupe(u8, call.name),
        .content = content,
        .is_error = false,
    };
}

fn parseArgsObj(l2: std.mem.Allocator, slot: ToolSlot, call: ToolCall) union(enum) { ok: std.json.Parsed(std.json.Value), err: ToolResult } {
    const parsed = std.json.parseFromSlice(std.json.Value, l2, call.args_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .err = .{
            .slot = slot,
            .call_id = l2.dupe(u8, call.call_id) catch call.call_id,
            .name = l2.dupe(u8, call.name) catch call.name,
            .content = l2.print("[MALFORMED_TOOL_CALL tool=\"{s}\"] Invalid JSON/schema. Re-emit valid arguments matching the schema.", .{call.name}) catch "[MALFORMED_TOOL_CALL]",
            .is_error = true,
        } };
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return .{ .err = .{
            .slot = slot,
            .call_id = l2.dupe(u8, call.call_id) catch call.call_id,
            .name = l2.dupe(u8, call.name) catch call.name,
            .content = l2.print("[MALFORMED_TOOL_CALL tool=\"{s}\"] Root arguments must be a JSON object.", .{call.name}) catch "[MALFORMED_TOOL_CALL]",
            .is_error = true,
        } };
    }
    return .{ .ok = parsed };
}

fn getOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| if (v == .string) return v.string;
    return null;
}

fn getOptInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    if (obj.get(key)) |v| if (v == .integer) return v.integer;
    return null;
}

fn getOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    if (obj.get(key)) |v| if (v == .bool) return v.bool;
    return null;
}

fn hashFileChunked(io: std.Io, file: std.Io.File) !struct { sha256: [32]u8, size: u64, has_nul: bool } {
    var rbuf: [8192]u8 = undefined;
    var r = file.reader(io, &rbuf);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var total: u64 = 0;
    var first = true;
    var has_nul = false;

    while (true) {
        var tmp: [4096]u8 = undefined;
        const n = r.interface.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        const slice = tmp[0..n];
        if (first) {
            first = false;
            if (std.mem.indexOfScalar(u8, slice, 0) != null) has_nul = true;
        }
        hasher.update(slice);
        total += n;
    }
    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    return .{ .sha256 = sha, .size = total, .has_nul = has_nul };
}

fn readWholeChunked(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) !struct { data: []u8, sha256: [32]u8, mtime_ns: i128, has_nul: bool } {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var rbuf: [8192]u8 = undefined;
    var r = file.reader(io, &rbuf);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var first = true;
    var has_nul = false;

    while (out.written().len < max_bytes) {
        var tmp: [4096]u8 = undefined;
        const want = @min(tmp.len, max_bytes - out.written().len);
        const n = r.interface.readSliceShort(tmp[0..want]) catch break;
        if (n == 0) break;
        const slice = tmp[0..n];
        if (first) {
            first = false;
            if (std.mem.indexOfScalar(u8, slice, 0) != null) has_nul = true;
        }
        hasher.update(slice);
        try out.writer.writeAll(slice);
    }

    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    const stat = file.stat(io) catch null;
    return .{
        .data = try out.toOwnedSlice(),
        .sha256 = sha,
        .mtime_ns = if (stat) |st| st.mtime.toNanoseconds() else 0,
        .has_nul = has_nul,
    };
}

fn writeFileAtomicTracked(self: *Scheduler, path: []const u8, new_bytes: []const u8) !FileReadState {
    const cwd = std.Io.Dir.cwd();
    const parent_sub = std.fs.path.dirname(path) orelse ".";
    if (!std.mem.eql(u8, parent_sub, ".")) {
        try cwd.createDirPath(self.io, parent_sub);
    }
    var dir = try cwd.openDir(self.io, parent_sub, .{ .iterate = true });
    defer dir.close(self.io);

    const base = std.fs.path.basename(path);
    var atomic = try dir.createFileAtomic(self.io, base, .{
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(self.io);

    try atomic.file.writeStreamingAll(self.io, new_bytes);
    try atomic.file.sync(self.io);
    try atomic.replace(self.io);
    const os_tag = @import("builtin").os.tag;
    if (os_tag == .linux or os_tag.isDarwin()) {
        while (true) {
            const rc = std.posix.system.fsync(dir.handle);
            switch (std.posix.errno(rc)) {
                .SUCCESS => break,
                .INTR => continue,
                .INVAL, .ROFS => break,
                else => return error.DirSyncFailed,
            }
        }
    }

    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(new_bytes, &sha, .{});
    const st: FileReadState = .{
        .mtime_ns = std.Io.Timestamp.now(self.io, .real).nanoseconds,
        .size = new_bytes.len,
        .sha256 = sha,
    };
    try self.jobs.recordFileState(path, st);
    return st;
}

fn executeRead(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"read\"] Missing string field 'path'.", .{});
    if (path.len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"read\"] Empty 'path'.", .{});

    const offset_1based: usize = if (getOptInt(obj, "offset")) |v| @intCast(@max(1, v)) else 1;
    const limit: usize = if (getOptInt(obj, "limit")) |v| @intCast(@max(1, @min(2000, v))) else 200;

    const loaded = readWholeChunked(self.io, self.l2, path, 2 * 1024 * 1024) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (loaded.has_nul) {
        return makeError(self.l2, slot, call, "[BINARY_FILE path=\"{s}\"] Non-text binary content detected (NUL byte in first 8KB). Do not read as text; use metadata/size tools instead.", .{path});
    }

    try self.jobs.recordFileState(path, .{
        .mtime_ns = loaded.mtime_ns,
        .size = loaded.data.len,
        .sha256 = loaded.sha256,
    });

    // If neither offset nor limit was passed and file fits within default limit, keep exact raw bytes for fast zero-overhead path
    const raw_has_range = obj.contains("offset") or obj.contains("limit");
    var total_lines: usize = 0;
    var line_it = std.mem.splitScalar(u8, loaded.data, '\n');
    while (line_it.next()) |_| total_lines += 1;
    // Do not count trailing empty split after final '\n' if file ends with '\n'
    if (loaded.data.len > 0 and loaded.data[loaded.data.len - 1] == '\n' and total_lines > 0) {
        total_lines -= 1;
    }

    if (!raw_has_range and total_lines <= limit) {
        return makeOk(self.l2, slot, call, loaded.data);
    }

    var out: std.Io.Writer.Allocating = .init(self.l2);
    var cur_line: usize = 1;
    var shown_end: usize = 0;
    var it = std.mem.splitScalar(u8, loaded.data, '\n');
    while (it.next()) |line| {
        if (cur_line > total_lines and total_lines > 0) break;
        if (cur_line >= offset_1based and cur_line < offset_1based + limit) {
            if (raw_has_range) {
                try out.writer.print("{s}\n", .{std.mem.trimEnd(u8, line, "\r")});
            } else {
                try out.writer.print("{s}\n", .{line});
            }
            shown_end = cur_line;
        }
        cur_line += 1;
    }

    if (shown_end < total_lines) {
        try out.writer.print(
            "[Truncated: showed L{d}..L{d} of {d}; call read(path=\"{s}\", offset={d}, limit=200)]",
            .{ offset_1based, shown_end, total_lines, path, shown_end + 1 },
        );
    }
    return makeOk(self.l2, slot, call, try out.toOwnedSlice());
}

fn executeEdit(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Missing 'path'.", .{});
    const old_text = getOptStr(obj, "old_text") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Missing 'old_text'.", .{});
    const new_text = getOptStr(obj, "new_text") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Missing 'new_text'.", .{});

    const expected = self.jobs.getFileState(path) orelse
        return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] You MUST call read(\"{s}\") before editing.", .{path});

    const cur = readWholeChunked(self.io, self.l2, path, 4 * 1024 * 1024) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (!std.mem.eql(u8, &expected.sha256, &cur.sha256)) {
        return makeError(
            self.l2,
            slot,
            call,
            "[STALE_FILE path=\"{s}\"] File changed on disk since last read (expected sha256={x}, found={x}). Call read(\"{s}\") before editing again.",
            .{ path, expected.sha256[0..4], cur.sha256[0..4], path },
        );
    }

    const new_bytes = switch (computeEdit(self.l2, cur.data, old_text, new_text) catch |err| return err) {
        .ok => |nb| nb,
        .not_found => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text not found.", .{path}),
        .multiple => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text matched multiple locations; provide more context.", .{path}),
    };

    var snap_id: ?u64 = null;
    if (self.jobs.blobs) |bs| {
        const res = try bs.writeAtomicWithSha256(self.io, cur.data, "text/plain");
        snap_id = res.id;
        try self.jobs.edit_snapshots.append(self.jobs.l0, .{
            .path = try self.jobs.l0.dupe(u8, path),
            .prev_blob_id = res.id,
            .prev_sha256 = res.sha256,
        });
    }

    _ = try writeFileAtomicTracked(self, path, new_bytes);

    var res = if (snap_id) |bid|
        try makeOk(self.l2, slot, call, try self.l2.print("edited {s} ({d} bytes; blob_snapshot=blob_{d}.dat)", .{ path, new_bytes.len, bid }))
    else
        try makeOk(self.l2, slot, call, try self.l2.print("edited {s} ({d} bytes)", .{ path, new_bytes.len }));
    res.display_json = (buildDiffDisplayJson(self.l2, path, cur.data, new_bytes) catch null) orelse "";
    return res;
}

const EditOutcome = union(enum) { ok: []u8, not_found, multiple };

/// Pure replacement logic shared by the edit tool and the approval preview (CRLF-aware, unique match required).
/// Returned bytes are allocated from `alloc`.
fn computeEdit(alloc: std.mem.Allocator, data: []const u8, old_text: []const u8, new_text: []const u8) !EditOutcome {
    const uses_crlf = std.mem.indexOf(u8, data, "\r\n") != null;
    const effective_old = if (uses_crlf and std.mem.indexOf(u8, old_text, "\r\n") == null and std.mem.indexOfScalar(u8, old_text, '\n') != null)
        try replaceLfWithCrlf(alloc, old_text)
    else
        old_text;
    const effective_new = if (uses_crlf and std.mem.indexOf(u8, new_text, "\r\n") == null and std.mem.indexOfScalar(u8, new_text, '\n') != null)
        try replaceLfWithCrlf(alloc, new_text)
    else
        new_text;

    const first_idx = std.mem.indexOf(u8, data, effective_old) orelse return .not_found;
    if (std.mem.indexOfPos(u8, data, first_idx + effective_old.len, effective_old) != null) return .multiple;

    var updated: std.Io.Writer.Allocating = .init(alloc);
    errdefer updated.deinit();
    try updated.writer.writeAll(data[0..first_idx]);
    try updated.writer.writeAll(effective_new);
    try updated.writer.writeAll(data[first_idx + effective_old.len ..]);
    return .{ .ok = try updated.toOwnedSlice() };
}

fn executeWrite(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Missing 'path'.", .{});
    const content = getOptStr(obj, "content") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Missing 'content'.", .{});

    var prev_content: ?[]const u8 = null;
    // If file already exists, require prior read + stale check + snapshot
    if (std.Io.Dir.cwd().openFile(self.io, path, .{})) |existing| {
        existing.close(self.io);
        const expected = self.jobs.getFileState(path) orelse
            return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] Existing file '{s}' must be read before overwriting.", .{path});
        const cur = try readWholeChunked(self.io, self.l2, path, 4 * 1024 * 1024);
        if (!std.mem.eql(u8, &expected.sha256, &cur.sha256)) {
            return makeError(self.l2, slot, call, "[STALE_FILE path=\"{s}\"] File changed on disk since last read. Call read(\"{s}\") first.", .{ path, path });
        }
        prev_content = cur.data;
        if (self.jobs.blobs) |bs| {
            const res = try bs.writeAtomicWithSha256(self.io, cur.data, "text/plain");
            try self.jobs.edit_snapshots.append(self.jobs.l0, .{
                .path = try self.jobs.l0.dupe(u8, path),
                .prev_blob_id = res.id,
                .prev_sha256 = res.sha256,
            });
        }
    } else |_| {}

    _ = try writeFileAtomicTracked(self, path, content);
    var res = try makeOk(self.l2, slot, call, try self.l2.print("wrote {s} ({d} bytes)", .{ path, content.len }));
    res.display_json = (buildDiffDisplayJson(self.l2, path, prev_content, content) catch null) orelse "";
    return res;
}

fn replaceLfWithCrlf(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    for (s) |ch| {
        if (ch == '\n') try w.writer.writeAll("\r\n") else try w.writer.writeByte(ch);
    }
    return w.toOwnedSlice();
}

fn shouldSkipDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".zbit");
}

fn matchGlob(pattern: []const u8, text: []const u8) bool {
    var p_idx: usize = 0;
    var t_idx: usize = 0;
    var star_idx: ?usize = null;
    var match_idx: usize = 0;

    while (t_idx < text.len) {
        if (p_idx < pattern.len and (pattern[p_idx] == '?' or pattern[p_idx] == text[t_idx])) {
            p_idx += 1;
            t_idx += 1;
        } else if (p_idx < pattern.len and pattern[p_idx] == '*') {
            star_idx = p_idx;
            match_idx = t_idx;
            p_idx += 1;
        } else if (star_idx) |si| {
            p_idx = si + 1;
            match_idx += 1;
            t_idx = match_idx;
        } else {
            return false;
        }
    }
    while (p_idx < pattern.len and pattern[p_idx] == '*') : (p_idx += 1) {}
    return p_idx == pattern.len;
}

fn matchPathOrBasename(pattern: []const u8, rel_path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '/') != null) {
        return matchGlob(pattern, rel_path);
    }
    const base = std.fs.path.basename(rel_path);
    return matchGlob(pattern, base) or matchGlob(pattern, rel_path);
}

fn collectFiles(io: std.Io, alloc: std.mem.Allocator, root: []const u8, max_files: usize) ![][]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(alloc, try alloc.dupe(u8, root));

    while (dirs.items.len > 0 and files.items.len < max_files) {
        const cur_dir = dirs.pop().?;
        var d = std.Io.Dir.cwd().openDir(io, cur_dir, .{ .iterate = true }) catch continue;
        defer d.close(io);

        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            if (files.items.len >= max_files) break;
            if (entry.kind == .directory) {
                if (shouldSkipDir(entry.name)) continue;
                const sub = if (std.mem.eql(u8, cur_dir, "."))
                    try alloc.dupe(u8, entry.name)
                else
                    try std.fs.path.join(alloc, &.{ cur_dir, entry.name });
                try dirs.append(alloc, sub);
            } else if (entry.kind == .file) {
                const full = if (std.mem.eql(u8, cur_dir, "."))
                    try alloc.dupe(u8, entry.name)
                else
                    try std.fs.path.join(alloc, &.{ cur_dir, entry.name });
                try files.append(alloc, full);
            }
        }
    }
    return files.items;
}

fn executeFind(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const pattern = getOptStr(obj, "pattern") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"find\"] Missing 'pattern'.", .{});
    const root = getOptStr(obj, "path") orelse ".";
    const max_res: usize = if (getOptInt(obj, "max_results")) |v| @intCast(@max(1, @min(1000, v))) else 200;

    const candidates = try collectFiles(self.io, self.l2, root, 4096);
    var out: std.Io.Writer.Allocating = .init(self.l2);
    var count: usize = 0;
    var truncated = false;

    for (candidates) |path| {
        if (matchPathOrBasename(pattern, path)) {
            if (count >= max_res) {
                truncated = true;
                break;
            }
            try out.writer.print("{s}\n", .{path});
            count += 1;
        }
    }
    if (count == 0) try out.writer.writeAll("(no matches)\n");
    if (truncated) try out.writer.print("[Truncated at {d} matches; narrow 'path' or 'pattern']\n", .{max_res});
    return makeOk(self.l2, slot, call, try out.toOwnedSlice());
}

fn executeGrep(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const pattern = getOptStr(obj, "pattern") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"grep\"] Missing 'pattern'.", .{});
    if (pattern.len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"grep\"] Empty 'pattern'.", .{});

    const root = getOptStr(obj, "path") orelse ".";
    const glob_pat = getOptStr(obj, "glob");
    const max_res: usize = if (getOptInt(obj, "max_results")) |v| @intCast(@max(1, @min(1000, v))) else 200;

    const candidates = try collectFiles(self.io, self.l2, root, 4096);
    var out: std.Io.Writer.Allocating = .init(self.l2);
    var matches: usize = 0;
    var truncated = false;

    for (candidates) |path| {
        if (glob_pat) |gp| {
            if (!matchPathOrBasename(gp, path)) continue;
        }
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch continue;
        defer file.close(self.io);

        var rbuf: [8192]u8 = undefined;
        var r = file.reader(self.io, &rbuf);
        var line_no: usize = 1;
        var checked_bin = false;

        while (r.interface.takeDelimiter('\n') catch null) |raw| {
            if (!checked_bin) {
                checked_bin = true;
                if (std.mem.indexOfScalar(u8, raw, 0) != null) break;
            }
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.indexOf(u8, line, pattern) != null) {
                if (matches >= max_res) {
                    truncated = true;
                    break;
                }
                try out.writer.print("{s}:{d}:{s}\n", .{ path, line_no, line });
                matches += 1;
            }
            line_no += 1;
        }
        if (truncated) break;
    }

    if (matches == 0) try out.writer.writeAll("(no matches)\n");
    if (truncated) try out.writer.print("[Truncated at {d} matches; narrow 'path' or 'glob']\n", .{max_res});
    return makeOk(self.l2, slot, call, try out.toOwnedSlice());
}

fn detectUnsafeBashPattern(cmd: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, cmd, "pgrep -f") != null or std.mem.indexOf(u8, cmd, "pkill -f") != null) {
        return "Self-matching `pgrep -f` / `pkill -f` can hang or match parent shell; use `job` or exact pid.";
    }
    if (std.mem.indexOf(u8, cmd, "tail -f") != null) {
        return "Unbounded `tail -f` never exits; set `background=true` or use finite `tail -n`.";
    }
    if (std.mem.indexOf(u8, cmd, "while true") != null and std.mem.indexOf(u8, cmd, "sleep") != null) {
        return "Unbounded `while true; ... sleep` polling loop detected; use `job` waiting instead.";
    }
    return null;
}

fn killProcessGroup(io: std.Io, pgid: std.posix.pid_t) void {
    if (pgid <= 0) return;
    std.posix.kill(-pgid, .TERM) catch {};
    io.sleep(.fromMilliseconds(40), .awake) catch {};
    std.posix.kill(-pgid, .KILL) catch {};
}

fn nowMonotonicMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn killJobGroupOnce(io: std.Io, job: *ManagedJob) void {
    job.mutex.lockUncancelable(io);
    const should_kill = (job.running.load(.acquire) or !job.reaped) and !job.pgid_killed and job.pgid > 0;
    if (should_kill) job.pgid_killed = true;
    const pgid = job.pgid;
    job.mutex.unlock(io);
    if (should_kill) {
        killProcessGroup(io, pgid);
    }
}

fn joinJobOnce(io: std.Io, job: *ManagedJob) void {
    job.join_mutex.lockUncancelable(io);
    defer job.join_mutex.unlock(io);
    if (!job.awaited) {
        job.drain_group.await(io) catch {};
        job.awaited = true;
    }
}

fn drainPipeTask(job: *ManagedJob, file_opt: ?std.Io.File, is_stderr: bool) void {
    defer {
        if (file_opt) |f| f.close(job.io);
        job.mutex.lockUncancelable(job.io);
        if (is_stderr) {
            job.stderr_done = true;
        } else {
            job.stdout_done = true;
        }
        job.state_cond.broadcast(job.io);
        job.mutex.unlock(job.io);
    }
    const file = file_opt orelse return;
    var buf: [4096]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(job.io, &iov) catch break;
        if (n == 0) break;
        job.mutex.lockUncancelable(job.io);
        job.output.append(buf[0..n]);
        job.mutex.unlock(job.io);
        job.last_activity_ms.store(nowMonotonicMs(job.io), .release);
    }
}

fn reapChildTask(job: *ManagedJob) void {
    const term = job.child.wait(job.io) catch null;
    job.mutex.lockUncancelable(job.io);
    if (term) |t| switch (t) {
        .exited => |c| job.exit_code = @intCast(c),
        else => job.term_signal = true,
    };
    job.reaped = true;
    job.running.store(false, .release);
    job.state_cond.broadcast(job.io);
    job.mutex.unlock(job.io);
}

fn sampleProcCpuTicks(io: std.Io, pid: std.posix.pid_t) ?u64 {
    if (comptime @import("builtin").os.tag != .linux) return null;
    if (pid <= 0) return null;
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/proc/{d}/stat", .{pid}) catch return null;
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    var raw: [512]u8 = undefined;
    const n: usize = if (@import("builtin").os.tag == .linux) blk: {
        while (true) {
            const rc = std.os.linux.read(f.handle, &raw, raw.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => break :blk @intCast(rc),
                .INTR => continue,
                else => return null,
            }
        }
    } else blk: {
        var iov = [_][]u8{&raw};
        break :blk f.readStreaming(io, &iov) catch return null;
    };
    const slice = raw[0..n];
    const rparen = std.mem.lastIndexOfScalar(u8, slice, ')') orelse return null;
    var tok = std.mem.tokenizeScalar(u8, slice[rparen + 1 ..], ' ');
    var field: usize = 3;
    var total_ticks: u64 = 0;
    while (tok.next()) |part| : (field += 1) {
        if (field == 14 or field == 15) {
            total_ticks += std.fmt.parseInt(u64, part, 10) catch 0;
        }
        if (field > 15) break;
    }
    return total_ticks;
}

fn executeBash(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const command = getOptStr(obj, "command") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Missing 'command'.", .{});
    const background = getOptBool(obj, "background") orelse false;
    const hard_ms: u64 = if (getOptInt(obj, "timeout_ms")) |v| @intCast(@max(50, v)) else self.jobs.default_hard_timeout_ms;
    const idle_ms: u64 = if (getOptInt(obj, "idle_timeout_ms")) |v| @intCast(@max(50, v)) else self.jobs.default_idle_timeout_ms;

    var guard_note: []const u8 = "";
    if (detectUnsafeBashPattern(command)) |warn| {
        self.jobs.guard_warnings += 1;
        if (self.jobs.guard_mode == .enforce) {
            return makeError(self.l2, slot, call, "[TOOL_DENIED code=COMMAND_GUARD source=tools] {s}", .{warn});
        }
        guard_note = warn;
    }

    const child = try std.process.spawn(self.io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const pgid: std.posix.pid_t = child.id orelse return makeError(self.l2, slot, call, "[BASH_ERROR] Missing child pgid.", .{});

    const jnum = self.jobs.next_job_id;
    self.jobs.next_job_id += 1;
    const now_ms = nowMonotonicMs(self.io);

    // Pre-reserve list slot so ownership transfer after task spawn cannot OOM
    try self.jobs.jobs.ensureUnusedCapacity(self.jobs.l0, 1);

    const label = try self.jobs.l0.print("job_{d}", .{jnum});
    errdefer self.jobs.l0.free(label);
    const cmd_copy = try self.jobs.l0.dupe(u8, command);
    errdefer self.jobs.l0.free(cmd_copy);

    var owned_child = child;
    // Transfer pipe fd ownership BEFORE launching reapChildTask so Zig's childCleanupPosix never closes active reader fds
    const out_file = owned_child.stdout;
    owned_child.stdout = null;
    const err_file = owned_child.stderr;
    owned_child.stderr = null;

    const job = try self.jobs.l0.create(ManagedJob);
    job.* = .{
        .id_num = jnum,
        .label = label,
        .command = cmd_copy,
        .pgid = pgid,
        .child = owned_child,
        .io = self.io,
        .l0 = self.jobs.l0,
        .output = mem_mod.BoundedOutput.init(),
        .last_activity_ms = .init(now_ms),
        .start_ms = now_ms,
    };

    var out_started = false;
    var err_started = false;
    var reap_started = false;
    errdefer {
        if (!out_started) if (out_file) |f| f.close(self.io);
        if (!err_started) if (err_file) |f| f.close(self.io);
        killProcessGroup(self.io, pgid);
        if (!reap_started) _ = job.child.wait(self.io) catch {};
        if (out_started or err_started or reap_started) job.drain_group.await(self.io) catch {};
        self.jobs.l0.destroy(job);
    }

    try job.drain_group.concurrent(self.io, drainPipeTask, .{ job, out_file, false });
    out_started = true;
    try job.drain_group.concurrent(self.io, drainPipeTask, .{ job, err_file, true });
    err_started = true;
    try job.drain_group.concurrent(self.io, reapChildTask, .{job});
    reap_started = true;

    self.jobs.jobs.appendAssumeCapacity(job);

    if (background) {
        return makeOk(self.l2, slot, call, try self.l2.print("started background job {s} (pgid={d})", .{ job.label, job.pgid }));
    }

    return waitForJobOrTimeout(self, slot, call, job, idle_ms, hard_ms, guard_note);
}

fn waitForJobOrTimeout(
    self: *Scheduler,
    slot: ToolSlot,
    call: ToolCall,
    job: *ManagedJob,
    idle_ms: u64,
    hard_ms: u64,
    guard_note: []const u8,
) !ToolResult {
    var last_cpu = sampleProcCpuTicks(self.io, job.pgid) orelse 0;
    const poll_tick_ms: u64 = 20;

    while (true) {
        try job.mutex.lock(self.io);
        if (job.isCompleteUnlocked()) {
            job.mutex.unlock(self.io);
            break;
        }
        const still_alive = !job.reaped;
        job.mutex.unlock(self.io);

        const cur_ms = nowMonotonicMs(self.io);
        if (still_alive) {
            if (sampleProcCpuTicks(self.io, job.pgid)) |ticks| {
                if (ticks > last_cpu) {
                    last_cpu = ticks;
                    job.last_activity_ms.store(cur_ms, .release);
                }
            }
        }

        const elapsed_ms: u64 = @intCast(@max(0, cur_ms - job.start_ms));
        const idle_elapsed_ms: u64 = @intCast(@max(0, cur_ms - job.last_activity_ms.load(.acquire)));

        if (elapsed_ms >= hard_ms) {
            killJobGroupOnce(self.io, job);
            joinJobOnce(self.io, job);
            return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.", .{ job.label, job.pgid, hard_ms });
        }
        if (idle_elapsed_ms >= idle_ms) {
            return makeOk(self.l2, slot, call, try self.l2.print(
                "[SUSPECTED_HANG job_id=\"{s}\" pgid={d}] No output or CPU progress for {d}ms. Process remains tracked; call job(action=\"wait\"|\"tail\"|\"kill\", job_id=\"{s}\").",
                .{ job.label, job.pgid, idle_ms, job.label },
            ));
        }

        const rem_hard = hard_ms - elapsed_ms;
        const rem_idle = idle_ms - idle_elapsed_ms;
        const wait_ms = @max(@as(u64, 1), @min(poll_tick_ms, @min(rem_hard, rem_idle)));

        try job.mutex.lock(self.io);
        if (job.isCompleteUnlocked()) {
            job.mutex.unlock(self.io);
            break;
        }
        const wait_res = job.state_cond.waitTimeout(self.io, &job.mutex, .{
            .duration = .{
                .raw = .fromMilliseconds(@intCast(wait_ms)),
                .clock = .awake,
            },
        });
        const completed_now = job.isCompleteUnlocked();
        job.mutex.unlock(self.io);

        wait_res catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
        if (completed_now) break;
    }

    joinJobOnce(self.io, job);

    try job.mutex.lock(self.io);
    defer job.mutex.unlock(self.io);

    var spill_blob_id: ?u64 = null;
    if (job.output.truncated) {
        if (self.jobs.blobs) |bs| {
            spill_blob_id = try bs.writeAtomic(self.io, job.output.headSlice(), "text/plain");
        }
    }
    const text = try job.output.writeSpillSummary(self.l2, spill_blob_id);
    const code = job.exit_code orelse 1;

    const was_truncated = job.output.truncated;
    if (guard_note.len > 0) {
        var r = try makeOk(self.l2, slot, call, try self.l2.print("[guard_observe: {s}]\nexit={d}\n{s}", .{ guard_note, code, text }));
        r.exit_code = code;
        r.output_truncated = was_truncated;
        return r;
    }
    if (code != 0) {
        return .{
            .slot = slot,
            .call_id = try self.l2.dupe(u8, call.call_id),
            .name = try self.l2.dupe(u8, call.name),
            .content = try self.l2.print("exit={d}\n{s}", .{ code, text }),
            .is_error = true,
            .exit_code = code,
            .output_truncated = was_truncated,
        };
    }
    var r = try makeOk(self.l2, slot, call, text);
    r.exit_code = code;
    r.output_truncated = was_truncated;
    return r;
}

fn findJobByLabel(jobs: *JobManager, label: []const u8) ?*ManagedJob {
    for (jobs.jobs.items) |j| {
        if (std.mem.eql(u8, j.label, label)) return j;
    }
    return null;
}

fn executeJob(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const action = getOptStr(obj, "action") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"job\"] Missing 'action'.", .{});

    if (std.mem.eql(u8, action, "list")) {
        var w: std.Io.Writer.Allocating = .init(self.l2);
        for (self.jobs.jobs.items) |j| {
            const st = if (j.running.load(.acquire)) "running" else "exited";
            try w.writer.print("{s} pgid={d} state={s} cmd=\"{s}\"\n", .{ j.label, j.pgid, st, j.command });
        }
        if (self.jobs.jobs.items.len == 0) try w.writer.writeAll("(no jobs)\n");
        return makeOk(self.l2, slot, call, try w.toOwnedSlice());
    }

    const jid = getOptStr(obj, "job_id") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"job\"] Missing 'job_id' for action '{s}'.", .{action});
    const job = findJobByLabel(self.jobs, jid) orelse
        return makeError(self.l2, slot, call, "[JOB_NOT_FOUND job_id=\"{s}\"] Unknown job.", .{jid});

    if (std.mem.eql(u8, action, "kill")) {
        killJobGroupOnce(self.io, job);
        joinJobOnce(self.io, job);
        return makeOk(self.l2, slot, call, try self.l2.print("killed {s} (pgid=-{d})", .{ job.label, job.pgid }));
    }

    if (std.mem.eql(u8, action, "wait")) {
        joinJobOnce(self.io, job);
        try job.mutex.lock(self.io);
        defer job.mutex.unlock(self.io);
        const text = try job.output.writeSpillSummary(self.l2, null);
        return makeOk(self.l2, slot, call, try self.l2.print("exit={d}\n{s}", .{ job.exit_code orelse 1, text }));
    }

    if (std.mem.eql(u8, action, "tail")) {
        try job.mutex.lock(self.io);
        defer job.mutex.unlock(self.io);
        if (!job.output.truncated) {
            return makeOk(self.l2, slot, call, try self.l2.dupe(u8, job.output.headSlice()));
        }
        var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
        const tn = job.output.copyTail(&tail_buf);
        return makeOk(self.l2, slot, call, try self.l2.dupe(u8, tail_buf[0..tn]));
    }

    return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"job\"] Invalid action '{s}'.", .{action});
}

fn executeTodo(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const items_val = obj.get("items") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"todo\"] Missing array 'items'.", .{});
    if (items_val != .array)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"todo\"] 'items' must be an array.", .{});

    try self.jobs.state_mutex.lock(self.io);
    defer self.jobs.state_mutex.unlock(self.io);

    for (self.jobs.todos.items) |t| {
        self.jobs.l0.free(t.id);
        self.jobs.l0.free(t.title);
    }
    self.jobs.todos.clearRetainingCapacity();

    for (items_val.array.items, 0..) |entry, idx| {
        if (entry != .object) continue;
        const eo = entry.object;
        const title = getOptStr(eo, "title") orelse getOptStr(eo, "content") orelse getOptStr(eo, "text") orelse "untitled";
        const id_str = getOptStr(eo, "id");
        const st_str = getOptStr(eo, "status") orelse "pending";
        const status = std.meta.stringToEnum(TodoStatus, st_str) orelse if (std.mem.eql(u8, st_str, "done")) TodoStatus.completed else TodoStatus.pending;

        try self.jobs.todos.append(self.jobs.l0, .{
            .id = if (id_str) |s| try self.jobs.l0.dupe(u8, s) else try self.jobs.l0.print("{d}", .{idx + 1}),
            .title = try self.jobs.l0.dupe(u8, title),
            .status = status,
        });
    }

    const summary = try formatTodosUnlocked(&self.jobs.todos, self.l2);
    var res = try makeOk(self.l2, slot, call, try self.l2.print("todos updated ({d}): {s}", .{ self.jobs.todos.items.len, summary }));
    const items_json = try todoItemsJson(self.l2, self.jobs.todos.items);
    res.todo_items_json = items_json;
    res.display_json = try self.l2.print("{{\"kind\":\"todo\",\"items\":{s}}}", .{items_json});
    return res;
}

fn formatTodosUnlocked(todos: *const std.ArrayList(TodoItem), alloc: std.mem.Allocator) ![]u8 {
    if (todos.items.len == 0) return alloc.dupe(u8, "none");
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    for (todos.items, 0..) |item, i| {
        if (i > 0) try w.writer.writeAll("; ");
        try w.writer.print("[{s}] {s}", .{ @tagName(item.status), item.title });
    }
    return w.toOwnedSlice();
}

test "Registry sorts 8 tools deterministically and enforces Frozen + minimal" {
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    const json = try reg.freeze();
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"write\"") != null);
    try std.testing.expectError(error.Frozen, reg.addExternal(.{ .name = "custom", .description = "d" }));

    var reg_min = try Registry.init(gpa, true);
    defer reg_min.deinit();
    const min_json = try reg_min.freeze();
    try std.testing.expect(std.mem.indexOf(u8, min_json, "\"name\":\"bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, min_json, "\"name\":\"read\"") == null);
}

test "read, edit, write enforce prior read, STALE_FILE guard, and BlobStore snapshots" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "l1\nl2\nl3\nl4\n" });
    const fpath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sample.txt" });
    defer gpa.free(fpath);
    const wpath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "created.txt" });
    defer gpa.free(wpath);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var blobs = store.BlobStore.init(blob_dir);
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    jobs.attachBlobStore(&blobs);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. Edit before read must be denied
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const args = try std.json.Stringify.valueAlloc(l2, .{ .path = fpath, .old_text = "l2", .new_text = "L2" }, .{});
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "e0", .name = "edit", .args_json = args });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "UNREAD_FILE") != null);
    }

    // 2. Read with offset & limit
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const args = try std.json.Stringify.valueAlloc(l2, .{ .path = fpath, .offset = 2, .limit = 2 }, .{});
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "r1", .name = "read", .args_json = args });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "l2\nl3") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "offset=4") != null);
    }

    // 3. External disk change triggers [STALE_FILE]
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "l1\nl2\next\nl4\n" });
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const args = try std.json.Stringify.valueAlloc(l2, .{ .path = fpath, .old_text = "l2", .new_text = "L2" }, .{});
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{ .call_id = "e1", .name = "edit", .args_json = args });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[STALE_FILE") != null);
    }

    // 4. Re-read then edit + snapshot + write new file
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const rargs = try std.json.Stringify.valueAlloc(l2, .{ .path = fpath }, .{});
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "r2", .name = "read", .args_json = rargs });
        _ = try sched.joinAll();
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const eargs = try std.json.Stringify.valueAlloc(l2, .{ .path = fpath, .old_text = "ext", .new_text = "UPDATED" }, .{});
        const wargs = try std.json.Stringify.valueAlloc(l2, .{ .path = wpath, .content = "brand new\n" }, .{});
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{ .call_id = "e2", .name = "edit", .args_json = eargs });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 1 }, .{ .call_id = "w1", .name = "write", .args_json = wargs });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "blob_snapshot=") != null);
        try std.testing.expect(!r[1].is_error);
        try std.testing.expectEqual(@as(usize, 1), jobs.edit_snapshots.items.len);
    }
}

test "executeTodo accepts title, content, and text fallbacks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    const args = "{\"items\":[{\"title\":\"from title\",\"status\":\"completed\"},{\"content\":\"from content\",\"status\":\"in_progress\"},{\"text\":\"from text\",\"status\":\"pending\"},{\"status\":\"pending\"}]}";
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "td1", .name = "todo", .args_json = args });
    const r = try sched.joinAll();
    try std.testing.expect(!r[0].is_error);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"from title\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"from content\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"from text\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"untitled\"") != null);
}

test "find, grep, and todo tools work in-process skipping ignored dirs" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/ignored.zig", .data = "NEEDLE\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "first line\nNEEDLE_HERE\n" });

    const root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    const fargs = try std.json.Stringify.valueAlloc(l2, .{ .pattern = "*.zig", .path = root }, .{});
    const gargs = try std.json.Stringify.valueAlloc(l2, .{ .pattern = "NEEDLE_HERE", .path = root }, .{});
    const targs = "{\"items\":[{\"id\":\"1\",\"title\":\"step A\",\"status\":\"in_progress\"}]}";

    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "f1", .name = "find", .args_json = fargs });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "g1", .name = "grep", .args_json = gargs });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "t1", .name = "todo", .args_json = targs });

    const r = try sched.joinAll();
    try std.testing.expectEqual(@as(usize, 3), r.len);
    try std.testing.expect(std.mem.indexOf(u8, r[0].content, "a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].content, ".git") == null);
    try std.testing.expect(std.mem.indexOf(u8, r[1].content, ":2:NEEDLE_HERE") != null);
    const todo_sum = try jobs.formatTodosSummary(gpa);
    defer gpa.free(todo_sum);
    try std.testing.expectEqualStrings("[in_progress] step A", todo_sum);
}

test "bash and job handle command guard, idle_timeout hang diagnosis, and -pgid kill" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    jobs.guard_mode = .enforce;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. Guard rejects pgrep -f in enforce mode
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "b0",
            .name = "bash",
            .args_json = "{\"command\":\"pgrep -f zbit\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "COMMAND_GUARD") != null);
    }

    // 2. Simulated silent hang triggers idle_timeout diagnosis, then job(kill) terminates -pgid cleanly
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "b1",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 30\",\"idle_timeout_ms\":120}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[SUSPECTED_HANG") != null);
        try std.testing.expectEqual(@as(usize, 1), jobs.activeCount());
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "j1",
            .name = "job",
            .args_json = "{\"action\":\"kill\",\"job_id\":\"job_1\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expectEqual(@as(usize, 0), jobs.activeCount());
    }

    // 3. Fast bash completion preserves both stdout & stderr tail without 20ms sleep stalls
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "b_fast",
            .name = "bash",
            .args_json = "{\"command\":\"printf 'OUT_HEAD\\\\n'; seq 1 120; printf 'OUT_TAIL_MARKER\\\\n'; printf 'ERR_TAIL_MARKER\\\\n' >&2\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "OUT_HEAD") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "OUT_TAIL_MARKER") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "ERR_TAIL_MARKER") != null);
    }

    // 4. Hard timeout kills process group cleanly even if active/nested sleep runs
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "b_hard",
            .name = "bash",
            .args_json = "{\"command\":\"(sleep 10) & sleep 10\",\"timeout_ms\":70,\"idle_timeout_ms\":500}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "HARD_TIMEOUT") != null);
    }
}

fn expectDiffLines(json: []const u8, hunk: usize, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const lines = parsed.value.object.get("hunks").?.array.items[hunk].object.get("lines").?.array.items;
    try std.testing.expectEqual(expected.len, lines.len);
    for (lines, expected) |l, want| {
        var buf: [256]u8 = undefined;
        const got = try std.fmt.bufPrint(&buf, "{s}{s}", .{ l.object.get("op").?.string, l.object.get("text").?.string });
        try std.testing.expectEqualStrings(want, got);
    }
}

test "diff display: replace keeps 3 context lines and exact hunk header" {
    const gpa = std.testing.allocator;
    const old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";
    const new = "1\n2\n3\n4\nFIVE\n6\n7\n8\n9\n10\n";
    const j = (try buildDiffDisplayJson(gpa, "src/a.txt", old, new)).?;
    defer gpa.free(j);
    try expectDiffLines(j, 0, &.{ " 2", " 3", " 4", "-5", "+FIVE", " 6", " 7", " 8" });
    const p = try std.json.parseFromSlice(std.json.Value, gpa, j, .{});
    defer p.deinit();
    const o = p.value.object;
    try std.testing.expectEqualStrings("diff", o.get("kind").?.string);
    try std.testing.expectEqualStrings("src/a.txt", o.get("path").?.string);
    try std.testing.expect(!o.get("new_file").?.bool);
    try std.testing.expect(!o.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 1), o.get("added").?.integer);
    try std.testing.expectEqual(@as(i64, 1), o.get("removed").?.integer);
    const h = o.get("hunks").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 2), h.get("old_start").?.integer);
    try std.testing.expectEqual(@as(i64, 7), h.get("old_lines").?.integer);
    try std.testing.expectEqual(@as(i64, 2), h.get("new_start").?.integer);
    try std.testing.expectEqual(@as(i64, 7), h.get("new_lines").?.integer);
}

test "diff display: pure insert and pure delete" {
    const gpa = std.testing.allocator;
    const ins = (try buildDiffDisplayJson(gpa, "f", "a\nb\n", "a\nX\nb\n")).?;
    defer gpa.free(ins);
    try expectDiffLines(ins, 0, &.{ " a", "+X", " b" });
    const del = (try buildDiffDisplayJson(gpa, "f", "a\nX\nb\n", "a\nb\n")).?;
    defer gpa.free(del);
    try expectDiffLines(del, 0, &.{ " a", "-X", " b" });
    try std.testing.expect(std.mem.indexOf(u8, del, "\"added\":0,\"removed\":1") != null);
}

test "diff display: far-apart changes yield separate hunks" {
    const gpa = std.testing.allocator;
    var old: std.Io.Writer.Allocating = .init(gpa);
    defer old.deinit();
    var new: std.Io.Writer.Allocating = .init(gpa);
    defer new.deinit();
    for (1..31) |i| {
        try old.writer.print("l{d}\n", .{i});
        if (i == 2) try new.writer.writeAll("CHANGED2\n") else if (i == 29) try new.writer.writeAll("CHANGED29\n") else try new.writer.print("l{d}\n", .{i});
    }
    const j = (try buildDiffDisplayJson(gpa, "f", old.written(), new.written())).?;
    defer gpa.free(j);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, j, .{});
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.value.object.get("hunks").?.array.items.len);
}

test "diff display: new file, empty->content, and binary has no display" {
    const gpa = std.testing.allocator;
    const j = (try buildDiffDisplayJson(gpa, "n.txt", null, "x\ny\n")).?;
    defer gpa.free(j);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"new_file\":true,\"added\":2,\"removed\":0") != null);
    try expectDiffLines(j, 0, &.{ "+x", "+y" });
    try std.testing.expect(std.mem.indexOf(u8, j, "\"old_start\":0,\"old_lines\":0,\"new_start\":1,\"new_lines\":2") != null);
    try std.testing.expect((try buildDiffDisplayJson(gpa, "b.bin", "a\x00b", "c")) == null);
    try std.testing.expect((try buildDiffDisplayJson(gpa, "b.bin", null, "\xff\xfe")) == null);
}

test "diff display: CRLF lines are shown without carriage returns; no-trailing-newline handled" {
    const gpa = std.testing.allocator;
    const j = (try buildDiffDisplayJson(gpa, "w.txt", "a\r\nb\r\nc\r\n", "a\r\nB\r\nc\r\n")).?;
    defer gpa.free(j);
    try expectDiffLines(j, 0, &.{ " a", "-b", "+B", " c" });
    try std.testing.expect(std.mem.indexOf(u8, j, "\\r") == null);

    const k = (try buildDiffDisplayJson(gpa, "t.txt", "a\nb", "a\nc")).?;
    defer gpa.free(k);
    try expectDiffLines(k, 0, &.{ " a", "-b", "+c" });
    // Same text with/without final newline is not a visible change.
    const same = (try buildDiffDisplayJson(gpa, "t.txt", "a\nb", "a\nb\n")).?;
    defer gpa.free(same);
    try std.testing.expect(std.mem.indexOf(u8, same, "\"added\":0,\"removed\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, same, "\"hunks\":[]") != null);
}

test "diff display: output capped at 400 lines with truncated=true" {
    const gpa = std.testing.allocator;
    var new: std.Io.Writer.Allocating = .init(gpa);
    defer new.deinit();
    for (0..1000) |i| try new.writer.print("line {d}\n", .{i});
    const j = (try buildDiffDisplayJson(gpa, "big.txt", null, new.written())).?;
    defer gpa.free(j);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, j, .{});
    defer p.deinit();
    const o = p.value.object;
    try std.testing.expect(o.get("truncated").?.bool);
    try std.testing.expectEqual(@as(i64, 1000), o.get("added").?.integer);
    const h = o.get("hunks").?.array.items[0].object;
    try std.testing.expectEqual(@as(usize, diff_max_lines), h.get("lines").?.array.items.len);
    try std.testing.expectEqual(@as(i64, diff_max_lines), h.get("new_lines").?.integer);
}

test "edit/write tools attach diff display, duration and line counts; todo attaches todo display" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "e.txt", .data = "one\ntwo\nthree\n" });
    const path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "e.txt" });
    defer gpa.free(path);
    const npath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "new.txt" });
    defer gpa.free(npath);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    const rargs = try std.json.Stringify.valueAlloc(l2, .{ .path = path }, .{});
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "r", .name = "read", .args_json = rargs });
    _ = try sched.joinAll();

    var sched2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
    const eargs = try std.json.Stringify.valueAlloc(l2, .{ .path = path, .old_text = "two", .new_text = "2" }, .{});
    const wargs = try std.json.Stringify.valueAlloc(l2, .{ .path = npath, .content = "hello\n" }, .{});
    const targs = "{\"items\":[{\"title\":\"a\",\"status\":\"completed\"},{\"title\":\"b\",\"status\":\"in_progress\"},{\"title\":\"c\"}]}";
    const bargs = "{\"command\":\"printf 'x\\ny\\n'; exit 3\"}";
    try sched2.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "e", .name = "edit", .args_json = eargs });
    try sched2.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{ .call_id = "w", .name = "write", .args_json = wargs });
    try sched2.submitAtSlot(.{ .step_idx = 1, .tool_index = 2 }, .{ .call_id = "t", .name = "todo", .args_json = targs });
    try sched2.submitAtSlot(.{ .step_idx = 1, .tool_index = 3 }, .{ .call_id = "b", .name = "bash", .args_json = bargs });
    const r = try sched2.joinAll();
    try std.testing.expectEqual(@as(usize, 4), r.len);
    try std.testing.expect(!r[0].is_error);
    try expectDiffLines(r[0].display_json, 0, &.{ " one", "-two", "+2", " three" });
    try std.testing.expect(std.mem.indexOf(u8, r[1].display_json, "\"new_file\":true") != null);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"todo\",\"items\":[{\"text\":\"a\",\"status\":\"done\"},{\"text\":\"b\",\"status\":\"in_progress\"},{\"text\":\"c\",\"status\":\"pending\"}]}",
        r[2].display_json,
    );
    try std.testing.expect(std.mem.startsWith(u8, r[2].todo_items_json, "[{\"text\":\"a\""));
    try std.testing.expectEqual(@as(?i32, 3), r[3].exit_code);
    try std.testing.expect(r[3].is_error);
    try std.testing.expectEqual(@as(u32, 3), r[3].output_total_lines); // "exit=3", "x", "y"
    try std.testing.expectEqualStrings("", r[3].display_json);
}

test "approval preview is computed in memory without writing; bash shows full command" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "p.txt", .data = "alpha\nbeta\n" });
    const path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "p.txt" });
    defer gpa.free(path);
    const npath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "created.txt" });
    defer gpa.free(npath);

    const eargs = try std.json.Stringify.valueAlloc(gpa, .{ .path = path, .old_text = "beta", .new_text = "BETA" }, .{});
    defer gpa.free(eargs);
    const ej = (try buildApprovalPreviewJson(io, gpa, "edit", eargs)).?;
    defer gpa.free(ej);
    try expectDiffLines(ej, 0, &.{ " alpha", "-beta", "+BETA" });

    const wargs = try std.json.Stringify.valueAlloc(gpa, .{ .path = npath, .content = "x\n" }, .{});
    defer gpa.free(wargs);
    const wj = (try buildApprovalPreviewJson(io, gpa, "write", wargs)).?;
    defer gpa.free(wj);
    try std.testing.expect(std.mem.indexOf(u8, wj, "\"new_file\":true") != null);

    // Nothing was written: original unchanged, new file not created.
    var rbuf: [64]u8 = undefined;
    const got = try tmp.dir.readFile(io, "p.txt", &rbuf);
    try std.testing.expectEqualStrings("alpha\nbeta\n", got);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "created.txt", .{}));

    const cj = (try buildApprovalPreviewJson(io, gpa, "bash", "{\"command\":\"rm -rf build && make \\\"all\\\"\\necho done\"}")).?;
    defer gpa.free(cj);
    try std.testing.expectEqualStrings("{\"kind\":\"command\",\"text\":\"rm -rf build && make \\\"all\\\"\\necho done\"}", cj);

    // Existing file at/over the read cap: no preview (never a diff against a truncated copy or as "new file").
    const huge = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(huge);
    @memset(huge, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.txt", .data = huge });
    const hpath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "huge.txt" });
    defer gpa.free(hpath);
    const hargs = try std.json.Stringify.valueAlloc(gpa, .{ .path = hpath, .content = "y\n" }, .{});
    defer gpa.free(hargs);
    try std.testing.expect((try buildApprovalPreviewJson(io, gpa, "write", hargs)) == null);
    // Directories (non-regular) are not previewed either.
    const dpath = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(dpath);
    const dargs = try std.json.Stringify.valueAlloc(gpa, .{ .path = dpath, .content = "y\n" }, .{});
    defer gpa.free(dargs);
    try std.testing.expect((try buildApprovalPreviewJson(io, gpa, "write", dargs)) == null);

    // No preview for read-only tools, unmatched edits, or malformed args.
    try std.testing.expect((try buildApprovalPreviewJson(io, gpa, "read", eargs)) == null);
    const bad = try std.json.Stringify.valueAlloc(gpa, .{ .path = path, .old_text = "nope", .new_text = "x" }, .{});
    defer gpa.free(bad);
    try std.testing.expect((try buildApprovalPreviewJson(io, gpa, "edit", bad)) == null);
    try std.testing.expect((try buildApprovalPreviewJson(io, gpa, "edit", "not json")) == null);
}
