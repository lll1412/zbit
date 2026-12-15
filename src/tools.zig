//! tools.zig — 8 个正交内置工具(read/edit/write/grep/find/bash/job/todo)、防脏写快照与 pgid=0 JobManager。
//! 边界：只依赖 mem.zig 与 store.zig；绝不依赖 agent.zig/llm.zig/ext.zig（外部工具经 ExternalDispatch 回调）。
//! 内存：tools_json 与会话级文件状态/Todo/JobManager 在 L0；单步调度、结果与临时搜索缓冲在 L2/L3。严禁活动工作区 mmap。

const std = @import("std");
const builtin = @import("builtin");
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
    written_sha256: [32]u8,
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

pub const ToolBackend = union(enum) {
    builtin,
    external: u32,
};

pub const ExternalToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
    effect: Effect = .{},
    backend: ToolBackend = .builtin,
};

pub const ExternalHandle = struct {
    id: u64 = 0,
    status: enum { running, waiting_input, completed, cancelled } = .completed,
    is_error: bool = false,
    output_truncated: bool = false,
    outcome_unknown: bool = false,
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

pub const CancelToken = struct {
    /// borrowed_in_cb: valid for the lifetime of the owning `CancelScope` / `Session`.
    scope: *CancelScope,
    epoch: u64,

    pub fn isCancelled(self: CancelToken) bool {
        return self.scope.isCancelledFor(self.epoch);
    }
};

/// 代际取消作用域：用单调 `epoch` 隔离跨轮次信号，保证刚启动一轮时不会误清刚到达的取消。
pub const CancelScope = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    next_epoch: u64 = 0,
    active_epoch: u64 = 0,
    cancelled_through: std.atomic.Value(u64) = .init(0),
    /// borrowed_in_cb: optional legacy atomic cancel flag kept synchronized under `mutex`.
    compat_flag: ?*std.atomic.Value(bool) = null,
    /// borrowed_in_cb: optional wakeup callback invoked under `mutex` on cancel.
    wake_cb: ?*const fn (ctx: *anyopaque, epoch: u64) void = null,
    wake_ctx: ?*anyopaque = null,

    pub fn init() CancelScope {
        return .{};
    }

    /// Registers an optional legacy atomic cancel flag (`borrowed_in_cb`, kept synchronized under `mutex`).
    pub fn attachCompatFlag(self: *CancelScope, io: std.Io, flag: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.compat_flag = flag;
    }

    /// Registers a wakeup callback (`ctx` is `borrowed_in_cb` until cleared or `CancelScope` stops being signalled).
    pub fn attachWakeHook(self: *CancelScope, io: std.Io, cb: *const fn (ctx: *anyopaque, epoch: u64) void, ctx: *anyopaque) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.wake_cb = cb;
        self.wake_ctx = ctx;
    }

    pub fn issueEpoch(self: *CancelScope, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.next_epoch += 1;
        return self.next_epoch;
    }

    pub fn beginEpoch(self: *CancelScope, io: std.Io, epoch: u64) CancelToken {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const eff_epoch = if (epoch > 0) epoch else blk: {
            self.next_epoch += 1;
            break :blk self.next_epoch;
        };
        if (eff_epoch > self.next_epoch) self.next_epoch = eff_epoch;
        self.active_epoch = eff_epoch;
        const already_cancelled = self.cancelled_through.load(.acquire) >= eff_epoch;
        if (self.compat_flag) |cf| cf.store(already_cancelled, .release);
        return .{ .scope = self, .epoch = eff_epoch };
    }

    pub fn clearActiveEpoch(self: *CancelScope, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.active_epoch == epoch) {
            self.active_epoch = 0;
            if (self.compat_flag) |cf| cf.store(false, .release);
        }
    }

    /// Returns the most recently issued epoch (`0` if none issued yet).
    pub fn currentEpoch(self: *CancelScope, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.next_epoch;
    }

    /// Returns the currently executing epoch (`0` when idle between turns).
    pub fn activeEpoch(self: *CancelScope, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.active_epoch;
    }

    /// Returns the highest epoch already cancelled (`0` if none cancelled).
    pub fn cancelledThrough(self: *const CancelScope) u64 {
        return self.cancelled_through.load(.acquire);
    }

    /// Clears the legacy `compat_flag` after a queued-but-unstarted cancelled turn is drained/aborted,
    /// so unrelated subsequent turns are not poisoned when idle between turns.
    pub fn finishQueuedEpoch(self: *CancelScope, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.active_epoch == 0) {
            if (self.compat_flag) |cf| {
                const ct = self.cancelled_through.load(.acquire);
                if (self.next_epoch > ct or epoch >= ct) {
                    cf.store(false, .release);
                }
            }
        }
    }

    pub fn cancel(self: *CancelScope, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        const target = @max(self.next_epoch, self.active_epoch);
        if (target > 0) {
            self.cancelLocked(io, target);
        } else {
            if (self.wake_cb) |cb| {
                if (self.wake_ctx) |ctx| cb(ctx, 0);
            }
            self.cond.broadcast(io);
        }
        self.mutex.unlock(io);
    }

    pub fn cancelThrough(self: *CancelScope, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        const target = @max(epoch, self.active_epoch);
        self.cancelLocked(io, target);
        self.mutex.unlock(io);
    }

    /// Cancels epochs `<= epoch` (`epoch > 0`) without expanding to newer `active_epoch` or `next_epoch`.
    pub fn cancelExactThrough(self: *CancelScope, io: std.Io, epoch: u64) void {
        if (epoch == 0) return;
        self.mutex.lockUncancelable(io);
        self.cancelLocked(io, epoch);
        self.mutex.unlock(io);
    }

    /// Cancels only the currently active turn (`active_epoch > 0`) without cancelling
    /// queued turns that have not yet started (used by orderly `.close` shutdown).
    pub fn cancelActiveOnly(self: *CancelScope, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        if (self.active_epoch > 0) {
            self.cancelLocked(io, self.active_epoch);
        }
        self.mutex.unlock(io);
    }

    fn cancelLocked(self: *CancelScope, io: std.Io, target: u64) void {
        if (target > self.cancelled_through.load(.acquire)) {
            self.cancelled_through.store(target, .release);
        }
        if (self.compat_flag) |cf| {
            const ct = self.cancelled_through.load(.acquire);
            if ((self.active_epoch == 0 and self.next_epoch <= ct) or
                (self.active_epoch > 0 and ct >= self.active_epoch))
            {
                cf.store(true, .release);
            }
        }
        if (self.wake_cb) |cb| {
            if (self.wake_ctx) |ctx| cb(ctx, target);
        }
        self.cond.broadcast(io);
    }

    pub fn isCancelledFor(self: *const CancelScope, epoch: u64) bool {
        if (epoch == 0) return false;
        return self.cancelled_through.load(.acquire) >= epoch;
    }

    pub fn wakeWaiters(self: *CancelScope, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }
};

pub const ToolEffect = Effect;

pub const ToolCall = struct {
    call_id: []const u8,
    name: []const u8,
    args_json: []const u8,
    /// Optional per-call workspace root (`borrowed_in_cb`, defaults to `JobManager.workspace_root`).
    cwd: ?[]const u8 = null,
    /// Optional per-call OS sandbox policy (`borrowed_in_cb`, valid for duration of `Scheduler.joinAll`).
    /// Used by `bash` to enforce immutable per-call write boundaries without mutating shared config.
    sandbox_policy: ?SandboxPolicy = null,
    /// Optional per-call resolved effect override (defaults to `null` = derive from `Registry` + call args).
    effect_override: ?ToolEffect = null,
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
    /// True when an external side-effecting call ended ambiguously (mid-call crash/timeout/cancel).
    outcome_unknown: bool = false,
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
    filtered: bool = false,
    frozen: bool = false,
    next_external_id: u32 = 1,
    defs: std.ArrayList(ExternalToolDef) = .empty,
    tools_json_buf: []u8 = &.{},

    pub fn init(l0: std.mem.Allocator, minimal: bool) !Registry {
        var r: Registry = .{ .l0 = l0, .minimal = minimal };
        if (minimal) {
            try r.addBuiltin("bash", "Run shell command in OS-sandboxed pgid=0 process group", "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"},\"background\":{\"type\":\"boolean\"},\"sandbox_unrestricted\":{\"type\":\"boolean\"},\"extra_write_roots\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"command\"]}", .{ .exclusive = true, .required_perm = .danger });
            try r.addBuiltin("job", "Manage pgid=0 background jobs (list, wait, tail, kill)", "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"job_id\":{\"type\":\"string\"}},\"required\":[\"action\"]}", .{ .exclusive = true, .required_perm = .workspace_write });
        } else {
            for (allBuiltinDefs()) |b| try r.defs.append(l0, b);
        }
        return r;
    }

    /// 构造仅包含白名单内置工具的子集 Registry（`allowed_builtins` 为 `borrowed_in_cb`）。
    pub fn initFiltered(l0: std.mem.Allocator, allowed_builtins: []const []const u8) !Registry {
        var r: Registry = .{ .l0 = l0, .minimal = false, .filtered = true };
        errdefer r.deinit();
        for (allBuiltinDefs()) |b| {
            for (allowed_builtins) |name| {
                if (std.mem.eql(u8, b.name, name)) {
                    try r.defs.append(l0, b);
                    break;
                }
            }
        }
        return r;
    }

    fn allBuiltinDefs() []const ExternalToolDef {
        return &.{
            .{ .name = "ask_user_question", .description = "Ask the user a structured question with choices", .parameters_json = "{\"type\":\"object\",\"properties\":{\"question\":{\"type\":\"string\"},\"options\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"multi_select\":{\"type\":\"boolean\"}},\"required\":[\"question\"]}", .effect = .{ .exclusive = false, .required_perm = .safe_read } },
            .{ .name = "bash", .description = "Run shell command in OS-sandboxed pgid=0 process group", .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"},\"background\":{\"type\":\"boolean\"},\"sandbox_unrestricted\":{\"type\":\"boolean\"},\"extra_write_roots\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"command\"]}", .effect = .{ .exclusive = true, .required_perm = .danger } },
            .{ .name = "edit", .description = "Apply exact targeted replacements (requires prior read)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_text\":{\"type\":\"string\"},\"new_text\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_text\",\"new_text\"]}", .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write } },
            .{ .name = "find", .description = "Find files by glob pattern respecting ignore rules", .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"max_results\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read } },
            .{ .name = "grep", .description = "Search file contents (ripgrep / SIMD literal fast path)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"},\"max_results\":{\"type\":\"integer\"}},\"required\":[\"pattern\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read } },
            .{ .name = "job", .description = "Manage pgid=0 background jobs (list, wait, tail, kill)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"job_id\":{\"type\":\"string\"}},\"required\":[\"action\"]}", .effect = .{ .exclusive = true, .required_perm = .workspace_write } },
            .{ .name = "read", .description = "Read text lines (offset, limit) or inspect attached images", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}", .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .retryable = true, .required_perm = .safe_read } },
            .{ .name = "todo", .description = "Track structured multi-step task progress", .parameters_json = "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\"}},\"required\":[\"items\"]}", .effect = .{ .exclusive = true, .required_perm = .workspace_write } },
            .{ .name = "write", .description = "Create a new file or overwrite an entire file (tracked)", .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}", .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write } },
        };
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
        const ext_id = self.next_external_id;
        self.next_external_id += 1;
        var owned_def = def;
        owned_def.backend = .{ .external = ext_id };
        try self.defs.append(self.l0, owned_def);
        return ext_id;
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

    /// Returns true if `name` (`borrowed_in_cb`) is registered in this `Registry`.
    pub fn contains(self: *const Registry, name: []const u8) bool {
        return self.findIndex(name) != null;
    }

    /// Looks up a registered tool definition by exact `name` (`borrowed` for the call).
    /// Returns a shallow copy whose internal string slices remain `immutable_shared` until `Registry.deinit()`.
    pub fn findDef(self: *const Registry, name: []const u8) ?ExternalToolDef {
        if (self.findIndex(name)) |idx| return self.defs.items[idx];
        return null;
    }

    /// Runtime membership check before execution: verifies `name` (`borrowed_in_cb`) belongs to the active
    /// (and if frozen, frozen) Registry; returned definition slices are `immutable_shared` until `Registry.deinit()`.
    pub fn isAllowedAtRuntime(self: *const Registry, name: []const u8) ?ExternalToolDef {
        if (self.frozen and self.tools_json_buf.len == 0) return null;
        return self.findDef(name);
    }

    pub fn effectOf(self: *const Registry, name: []const u8) Effect {
        if (self.findIndex(name)) |idx| return self.defs.items[idx].effect;
        return .{};
    }

    /// Resolves the effective per-call `Effect` for `call` (`call` slices are `borrowed_in_cb`).
    /// Honors `call.effect_override` when set; otherwise derives per-action effects for `job`
    /// (`list`/`wait`/`tail` -> `.safe_read`, `kill`/unknown -> mutating) and falls back to `effectOf`.
    pub fn effectOfCall(self: *const Registry, call: ToolCall) Effect {
        if (call.effect_override) |ov| return ov;
        const base = self.effectOf(call.name);
        if (std.mem.eql(u8, call.name, "job")) {
            var fba_buf: [8192]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            const parsed = std.json.parseFromSlice(std.json.Value, fba.allocator(), call.args_json, .{ .ignore_unknown_fields = true }) catch return base;
            defer parsed.deinit();
            if (parsed.value != .object) return base;
            const act_val = parsed.value.object.get("action") orelse return base;
            if (act_val != .string) return base;
            if (std.mem.eql(u8, act_val.string, "list") or
                std.mem.eql(u8, act_val.string, "wait") or
                std.mem.eql(u8, act_val.string, "tail"))
            {
                return .{ .exclusive = false, .required_perm = .safe_read };
            }
            return base;
        }
        return base;
    }

    /// Registers frozen L0 subagent meta-tools for `tier` (`none` / `compact_task_only` / `full`)
    /// before `freeze()`. No-op if already frozen or already present.
    pub fn addSubagentTools(self: *Registry, tier: SubagentToolTier) !void {
        if (self.frozen) return error.Frozen;
        for (subagentToolDefsForTier(tier)) |def| {
            if (!self.contains(def.name)) {
                _ = try self.addExternal(def);
            }
        }
    }
};

pub const SubagentToolTier = enum {
    none,
    compact_task_only,
    full,
};

pub const TASK_COMPACT_TOOL_DEF: ExternalToolDef = .{
    .name = "task",
    .description = "Delegate a focused sub-task to a specialized subagent and wait for its result.",
    .parameters_json = "{\"type\":\"object\",\"properties\":{\"objective\":{\"type\":\"string\",\"description\":\"Clear task objective for the subagent\"},\"role\":{\"type\":\"string\",\"description\":\"Subagent role (default: explore)\"}},\"required\":[\"objective\"]}",
    .effect = .{ .exclusive = true, .required_perm = .safe_read },
};

pub const TASK_FULL_TOOL_DEF: ExternalToolDef = .{
    .name = "task",
    .description = "Delegate a sub-task to a specialized subagent (foreground wait by default, or background=true).",
    .parameters_json = "{\"type\":\"object\",\"properties\":{\"objective\":{\"type\":\"string\",\"description\":\"Clear task objective for the subagent\"},\"role\":{\"type\":\"string\",\"description\":\"Subagent role (default: explore)\"},\"background\":{\"type\":\"boolean\",\"description\":\"Run in background and return child id immediately\"}},\"required\":[\"objective\"]}",
    .effect = .{ .exclusive = true, .required_perm = .safe_read },
};

pub const SEND_INPUT_TOOL_DEF: ExternalToolDef = .{
    .name = "send_input",
    .description = "Send steer (mid-turn) or follow_up (next turn) input to a spawned subagent by id.",
    .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Child session id\"},\"text\":{\"type\":\"string\",\"description\":\"Instruction text\"},\"mode\":{\"type\":\"string\",\"enum\":[\"steer\",\"follow_up\"],\"description\":\"Delivery mode (steer or follow_up)\"}},\"required\":[\"id\",\"text\"]}",
    .effect = .{ .exclusive = true, .required_perm = .safe_read },
};

pub const WAIT_AGENT_TOOL_DEF: ExternalToolDef = .{
    .name = "wait_agent",
    .description = "Block without polling until any specified background subagent finishes and returns its report.",
    .parameters_json = "{\"type\":\"object\",\"properties\":{\"ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Child session ids to wait on\"}},\"required\":[\"ids\"]}",
    .effect = .{ .exclusive = false, .required_perm = .safe_read },
};

/// Returns true if `name` (`borrowed_in_cb`) is a delegation meta-tool (`task`, `send_input`, `wait_agent`).
pub fn isSubagentMetaToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "task") or
        std.mem.eql(u8, name, "send_input") or
        std.mem.eql(u8, name, "wait_agent");
}

/// Returns the static `immutable_shared` slice of frozen tool definitions for `tier`.
pub fn subagentToolDefsForTier(tier: SubagentToolTier) []const ExternalToolDef {
    return switch (tier) {
        .none => &.{},
        .compact_task_only => &.{TASK_COMPACT_TOOL_DEF},
        .full => &.{ TASK_FULL_TOOL_DEF, SEND_INPUT_TOOL_DEF, WAIT_AGENT_TOOL_DEF },
    };
}

pub const ManagedJob = struct {
    /// Borrowed until all drain/reap tasks return. The manager joins them before teardown.
    manager: *JobManager,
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
    refs: std.atomic.Value(usize) = .init(1),
    running: std.atomic.Value(bool) = .init(true),
    reaped: bool = false,
    stdout_done: bool = false,
    stderr_done: bool = false,
    // Only the reaper and the signal sender acquire this mutex. Never
    // hold the manager or output locks while waiting for either one.
    signal_mutex: std.Io.Mutex = .init,
    reaping: bool = false,
    pgid_killed: bool = false,
    exit_code: ?u8 = null,
    term_signal: bool = false,
    last_activity_ms: std.atomic.Value(i64),
    start_ms: i64,
    finished_ms: ?i64 = null,
    drain_group: std.Io.Group = .init,
    awaited: bool = false,

    pub fn isCompleteUnlocked(self: *const ManagedJob) bool {
        return self.reaped and self.stdout_done and self.stderr_done;
    }

    // Called under mutex by the reaper and both drainers. A surviving pipe writer
    // still belongs to this session even after the shell itself has exited.
    fn notifyProgressAndUnlock(self: *ManagedJob) void {
        const finished = self.isCompleteUnlocked();
        if (finished) self.finished_ms = nowMonotonicMs(self.io);
        self.state_cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        // Readers lock the manager before a job. Never take those locks in reverse.
        if (finished) self.manager.finishJob(self);
    }

    // The manager keeps a reference through join. A caller leaving the manager
    // or scheduler lock with a job pointer must take its own reference first.
    fn retain(self: *ManagedJob) *ManagedJob {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    fn release(self: *ManagedJob) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.awaited);
        self.l0.free(self.label);
        self.l0.free(self.command);
        self.l0.destroy(self);
    }
};

pub const JobManager = struct {
    const completed_limit = 64;

    l0: std.mem.Allocator,
    io: std.Io,
    jobs: std.ArrayList(*ManagedJob) = .empty,
    // Non-owning FIFO in completion order. The jobs list retains its display order.
    completed: [completed_limit]?*ManagedJob = @splat(null),
    completed_next: usize = 0,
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
    workspace_root: ?[]u8 = null,
    sandbox_dirs: ?SandboxDirs = null,
    sandbox_cleanup_dirs: bool = false,
    /// immutable_shared optional host environment map (sanitized before every child spawn).
    host_env: ?*const std.process.Environ.Map = null,
    sandbox_spawn_opts: SandboxSpawnOptions = .{},

    pub fn init(l0: std.mem.Allocator, io: std.Io) JobManager {
        return .{ .l0 = l0, .io = io };
    }

    /// Sets the workspace root bound to this `JobManager`. `path` is `copied_by_callee` into `self.l0`.
    pub fn setWorkspaceRoot(self: *JobManager, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidWorkspaceRoot;
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const dup = try self.l0.dupe(u8, path);
        if (self.workspace_root) |old| self.l0.free(old);
        self.workspace_root = dup;
    }

    /// Copies the bound workspace root (if set) into `alloc` (`owned_transfer`).
    pub fn getWorkspaceRootAlloc(self: *JobManager, alloc: std.mem.Allocator) !?[]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const ws = self.workspace_root orelse return null;
        if (ws.len == 0) return null;
        return try alloc.dupe(u8, ws);
    }

    /// Wakes all threads currently waiting in `waitForJobOrTimeout` / `job(action="wait")` (non-blocking).
    pub fn wakeWaiters(self: *JobManager) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        for (self.jobs.items) |job| {
            job.mutex.lockUncancelable(self.io);
            job.state_cond.broadcast(self.io);
            job.mutex.unlock(self.io);
        }
    }

    /// Cascade-kills (`-pgid`) all still-running jobs tracked by this `JobManager`.
    pub fn killActiveJobs(self: *JobManager) void {
        var targets: std.ArrayList(*ManagedJob) = .empty;
        defer targets.deinit(self.l0);
        self.state_mutex.lockUncancelable(self.io);
        for (self.jobs.items) |job| {
            if (job.running.load(.acquire)) {
                targets.append(self.l0, job) catch continue;
                _ = job.retain();
            }
        }
        self.state_mutex.unlock(self.io);
        for (targets.items) |job| {
            defer job.release();
            killJobGroupOnce(self.io, job);
            job.mutex.lockUncancelable(self.io);
            job.state_cond.broadcast(self.io);
            job.mutex.unlock(self.io);
        }
    }

    /// Lazily prepares private `0700` sandbox tmp/cache directories owned by this `JobManager`.
    /// `base_parent` and `label` are `borrowed` for the call (`copied_by_callee` when creating owned paths);
    /// returned `SandboxDirs` slices are `immutable_shared` until `JobManager.deinit()`.
    pub fn ensureSandboxDirs(self: *JobManager, base_parent: []const u8, label: []const u8) !SandboxDirs {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.sandbox_dirs) |dirs| return dirs;
        const dirs = try prepareSandboxDirsImpl(self.io, self.l0, base_parent, label);
        self.sandbox_dirs = dirs;
        self.sandbox_cleanup_dirs = true;
        return dirs;
    }

    pub fn attachBlobStore(self: *JobManager, blobs: *store.BlobStore) void {
        self.blobs = blobs;
    }

    // Completion and publication can race for a short-lived command. Whichever
    // runs second records the job exactly once under state_mutex.
    fn finishJob(self: *JobManager, job: *ManagedJob) void {
        self.state_mutex.lockUncancelable(self.io);
        job.running.store(false, .release);
        const expired = if (std.mem.indexOfScalar(*ManagedJob, self.jobs.items, job) != null)
            self.rememberFinishedLocked(job)
        else
            null;
        self.state_mutex.unlock(self.io);
        self.releaseExpired(expired);
    }

    fn rememberFinishedLocked(self: *JobManager, job: *ManagedJob) ?*ManagedJob {
        const expired = self.completed[self.completed_next];
        self.completed[self.completed_next] = job;
        self.completed_next = (self.completed_next + 1) % completed_limit;
        const oldest = expired orelse return null;
        const index = std.mem.indexOfScalar(*ManagedJob, self.jobs.items, oldest).?;
        return self.jobs.orderedRemove(index);
    }

    fn releaseExpired(self: *JobManager, expired: ?*ManagedJob) void {
        // Only join older jobs, outside both locks. Waiters retain their own references.
        const job = expired orelse return;
        joinJobOnce(self.io, job);
        job.release();
    }

    pub fn clearSessionTracking(self: *JobManager) void {
        self.resetTracking(false);
    }

    fn resetTracking(self: *JobManager, shutting_down: bool) void {
        self.state_mutex.lockUncancelable(self.io);
        if (!shutting_down and self.activeCountLocked() != 0) {
            self.state_mutex.unlock(self.io);
            return;
        }
        // Keep next_job_id monotonic so a stale kill request cannot hit a new job.
        var detached = self.jobs;
        self.jobs = .empty;
        self.completed = @splat(null);
        self.completed_next = 0;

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
        self.state_mutex.unlock(self.io);

        defer detached.deinit(self.l0);
        for (detached.items) |job| {
            if (shutting_down) killJobGroupOnce(self.io, job);
            joinJobOnce(self.io, job);
            job.release();
        }
    }

    pub fn deinit(self: *JobManager) void {
        self.resetTracking(true);
        self.file_states.deinit(self.l0);
        self.edit_snapshots.deinit(self.l0);
        self.todos.deinit(self.l0);
        if (self.workspace_root) |ws| {
            self.l0.free(ws);
            self.workspace_root = null;
        }
        if (self.sandbox_dirs) |*dirs| {
            if (self.sandbox_cleanup_dirs and dirs.root_dir.len > 0) {
                std.Io.Dir.cwd().deleteTree(self.io, dirs.root_dir) catch {};
            }
            dirs.deinit(self.l0);
            self.sandbox_dirs = null;
        }
    }

    pub fn activeCount(self: *JobManager) usize {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.activeCountLocked();
    }

    fn activeCountLocked(self: *const JobManager) usize {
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
            const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), (job.finished_ms orelse now_ms) - job.start_ms));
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
                target = job.retain();
                break;
            }
        }
        self.state_mutex.unlock(self.io);
        if (target) |job| {
            defer job.release();
            return stopJob(self.io, job) == .killed;
        }
        return false;
    }
};

const PendingCall = struct {
    slot: ToolSlot,
    call: ToolCall,
};

const ActiveSlot = struct {
    slot: ToolSlot,
    cancelled: std.atomic.Value(bool) = .init(false),
    job: ?*ManagedJob = null,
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
    cancel_token: ?CancelToken = null,
    slot_mutex: std.Io.Mutex = .init,
    active_slots: std.ArrayList(*ActiveSlot) = .empty,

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

    /// Attaches a generation-scoped cancel token (`token.scope` is `borrowed_in_cb` for the scheduler lifetime).
    pub fn attachCancelToken(self: *Scheduler, token: CancelToken) void {
        self.cancel_token = token;
    }

    pub fn submitAtSlot(self: *Scheduler, slot: ToolSlot, call: ToolCall) !void {
        try self.pending.append(self.l2, .{ .slot = slot, .call = call });
    }

    pub fn joinAll(self: *Scheduler) ![]ToolResult {
        const items = self.pending.items;
        if (items.len == 0) return self.results.items;

        var all_parallel_safe = items.len > 1;
        for (items) |p| {
            if (self.reg.effectOfCall(p.call).exclusive) {
                all_parallel_safe = false;
                break;
            }
        }

        try self.active_slots.ensureTotalCapacity(self.l2, self.active_slots.items.len + items.len);

        if (all_parallel_safe) {
            const out_slots = try self.l2.alloc(ToolResult, items.len);
            var safe_l2: MutexAllocator = .{ .io = self.io, .child = self.l2 };
            const saved_l2 = self.l2;
            self.l2 = safe_l2.allocator();
            defer self.l2 = saved_l2;
            var group: std.Io.Group = .init;
            errdefer group.await(self.io) catch {};
            for (items, 0..) |p, idx| {
                try group.concurrent(self.io, runSlotTask, .{ self, p, &out_slots[idx] });
            }
            try group.await(self.io);
            for (out_slots) |r| try self.results.append(saved_l2, r);
        } else {
            var saw_outcome_unknown = false;
            for (items) |p| {
                if (saw_outcome_unknown and self.reg.effectOfCall(p.call).required_perm != .safe_read) {
                    try self.results.append(self.l2, .{
                        .slot = p.slot,
                        .call_id = try self.l2.dupe(u8, p.call.call_id),
                        .name = try self.l2.dupe(u8, p.call.name),
                        .content = "[TOOL_DENIED code=OUTCOME_UNKNOWN source=durable_recovery] Aborted remaining side-effecting call in batch after prior outcome_unknown.",
                        .is_error = true,
                    });
                    continue;
                }
                const res = executeCallSafe(self, p.slot, p.call);
                if (res.outcome_unknown) saw_outcome_unknown = true;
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

    pub fn interruptSlot(self: *Scheduler, slot: ToolSlot) void {
        var target_job: ?*ManagedJob = null;
        self.slot_mutex.lockUncancelable(self.io);
        for (self.active_slots.items) |entry| {
            if (entry.slot.step_idx == slot.step_idx and
                entry.slot.choice_idx == slot.choice_idx and
                entry.slot.tool_index == slot.tool_index)
            {
                entry.cancelled.store(true, .release);
                if (entry.job) |job| target_job = job.retain();
                break;
            }
        }
        self.slot_mutex.unlock(self.io);

        if (target_job) |job| {
            defer job.release();
            killJobGroupOnce(self.io, job);
            job.mutex.lockUncancelable(self.io);
            job.state_cond.broadcast(self.io);
            job.mutex.unlock(self.io);
        }
    }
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

// ── Cross-Platform OS Sandbox Engine (Landlock ABI >= 3 / macOS Seatbelt) ──

pub const SandboxEnforcement = enum { auto, off, strict };
pub const SandboxScope = enum { read_only, workspace_write, unrestricted };
pub const SandboxBackend = enum { none, landlock, seatbelt };

pub const SandboxCapability = struct {
    backend: SandboxBackend,
    available: bool,
    linux_landlock_abi: u32 = 0,
    /// immutable_shared static diagnostic reason when `available == false`.
    reason: []const u8 = "",
};

pub const SandboxPolicy = struct {
    scope: SandboxScope,
    enforcement: SandboxEnforcement,
    /// borrowed_in_cb canonical/absolute workspace directory path.
    workspace_root: []const u8,
    /// borrowed_in_cb additional absolute writable roots (directories or files).
    extra_write_roots: []const []const u8 = &.{},
    /// borrowed_in_cb optional private temporary directory (mode 0700).
    private_tmp_dir: ?[]const u8 = null,
    /// borrowed_in_cb optional private cache directory (mode 0700).
    private_cache_dir: ?[]const u8 = null,
};

pub const SandboxDirs = struct {
    /// owned_transfer paths allocated with caller's allocator.
    root_dir: []u8,
    tmp_dir: []u8,
    cache_dir: []u8,

    pub fn deinit(self: *SandboxDirs, alloc: std.mem.Allocator) void {
        alloc.free(self.root_dir);
        alloc.free(self.tmp_dir);
        alloc.free(self.cache_dir);
        self.* = undefined;
    }
};

pub const SandboxSpawnOptions = struct {
    stdin: std.process.SpawnOptions.StdIo = .ignore,
    stdout: std.process.SpawnOptions.StdIo = .pipe,
    stderr: std.process.SpawnOptions.StdIo = .pipe,
    /// borrowed_in_cb optional absolute path to the `zbit` binary for self-reexec (Linux).
    launcher_exe_path: ?[]const u8 = null,
    /// Optional capability override (primarily for deterministic unit tests).
    capability_override: ?SandboxCapability = null,
};

pub const SandboxError = error{
    SandboxUnavailable,
    InvalidSandboxPolicy,
    SandboxSetupFailed,
};

pub const sandbox_launcher_exit_code: u8 = 125;
pub const landlock_min_abi: u32 = 3;

pub const LandlockFsAccess = struct {
    pub const execute: u64 = 1 << 0;
    pub const write_file: u64 = 1 << 1;
    pub const read_file: u64 = 1 << 2;
    pub const read_dir: u64 = 1 << 3;
    pub const remove_dir: u64 = 1 << 4;
    pub const remove_file: u64 = 1 << 5;
    pub const make_char: u64 = 1 << 6;
    pub const make_dir: u64 = 1 << 7;
    pub const make_reg: u64 = 1 << 8;
    pub const make_sock: u64 = 1 << 9;
    pub const make_fifo: u64 = 1 << 10;
    pub const make_block: u64 = 1 << 11;
    pub const make_sym: u64 = 1 << 12;
    pub const refer: u64 = 1 << 13;
    pub const truncate: u64 = 1 << 14;
    pub const ioctl_dev: u64 = 1 << 15;
};

pub const LandlockRulesetAttr = extern struct {
    handled_access_fs: u64,
};

pub const LandlockPathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

comptime {
    if (@sizeOf(LandlockRulesetAttr) != 8) @compileError("LandlockRulesetAttr must be 8 bytes");
    if (@sizeOf(LandlockPathBeneathAttr) != 12) @compileError("LandlockPathBeneathAttr must be 12 bytes");
    if (@offsetOf(LandlockPathBeneathAttr, "allowed_access") != 0) @compileError("LandlockPathBeneathAttr.allowed_access offset must be 0");
    if (@offsetOf(LandlockPathBeneathAttr, "parent_fd") != 8) @compileError("LandlockPathBeneathAttr.parent_fd offset must be 8");
}

pub const SeatbeltPlan = struct {
    /// owned_transfer static SBPL profile referencing only named `(param "...")` keys.
    profile: []u8,
    /// owned_transfer `-D` argument values (`KEY=VALUE`) paired with the profile.
    params: [][]u8,

    pub fn deinit(self: *SeatbeltPlan, alloc: std.mem.Allocator) void {
        alloc.free(self.profile);
        for (self.params) |p| alloc.free(p);
        alloc.free(self.params);
        self.* = undefined;
    }
};

/// Returns all Landlock filesystem access bits supported by kernel ABI version `abi`.
pub fn landlockSupportedFsMask(abi: u32) u64 {
    return landlockSupportedFsMaskImpl(abi);
}

/// Returns the handled filesystem access mask enforced by zbit for kernel ABI version `abi`.
pub fn landlockHandledFsMask(abi: u32) u64 {
    return landlockHandledFsMaskImpl(abi);
}

/// Returns read-only (+execute) access bits granted on `/` under `abi`.
pub fn landlockReadOnlyFsMask(abi: u32) u64 {
    return landlockReadOnlyFsMaskImpl(abi);
}

/// Returns file-only write access bits (valid for non-directory anchors like `/dev/null`).
pub fn landlockFileWriteFsMask(abi: u32) u64 {
    return landlockFileWriteFsMaskImpl(abi);
}

/// Probes OS sandbox backend availability (Linux Landlock ABI >= 3; macOS `/usr/bin/sandbox-exec`).
pub fn probeSandboxCapability(io: std.Io) SandboxCapability {
    return probeSandboxCapabilityImpl(io);
}

/// Validates a `SandboxPolicy` (absolute paths, no embedded NULs, bounded roots).
pub fn validateSandboxPolicy(policy: SandboxPolicy) SandboxError!void {
    return validateSandboxPolicyImpl(policy);
}

/// Creates private `0700` sandbox tmp/cache directories under `base_parent/<label>`.
/// Returned `SandboxDirs` is `owned_transfer` (caller frees with `deinit`).
pub fn prepareSandboxDirs(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_parent: []const u8,
    label: []const u8,
) !SandboxDirs {
    return prepareSandboxDirsImpl(io, alloc, base_parent, label);
}

/// Returns true if an environment variable name holds sensitive credentials or loader-injection hooks.
pub fn isSensitiveEnvKey(key: []const u8) bool {
    return isSensitiveEnvKeyImpl(key);
}

/// Builds a filtered child `Environ.Map` stripping sensitive credentials/hooks and configuring
/// isolated `TMPDIR`/`TMP`/`TEMP` and `ZIG_*_CACHE_DIR`/`XDG_CACHE_HOME`.
/// Returned map is `owned_transfer` (caller calls `deinit`).
pub fn buildSanitizedChildEnv(
    alloc: std.mem.Allocator,
    base_env: *const std.process.Environ.Map,
    policy: SandboxPolicy,
) !std.process.Environ.Map {
    return buildSanitizedChildEnvImpl(alloc, base_env, policy);
}

/// Canonicalizes macOS firmlink/symlink prefixes (`/tmp` -> `/private/tmp`, `/var` -> `/private/var`,
/// `/etc` -> `/private/etc`) and rejects invalid/control-character paths. Returned slice is `owned_transfer`.
pub fn canonicalizeMacosPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return canonicalizeMacosPathImpl(alloc, path);
}

/// Escapes a string literal for Seatbelt SBPL (`\` and `"`); rejects NUL/CR/LF. Returned slice is `owned_transfer`.
pub fn escapeSeatbeltString(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    return escapeSeatbeltStringImpl(alloc, raw);
}

/// Builds the fixed, audited macOS Seatbelt profile and `-D KEY=VALUE` parameter bindings.
/// Returned `SeatbeltPlan` is `owned_transfer` (caller calls `deinit`).
pub fn buildSeatbeltPlan(alloc: std.mem.Allocator, policy: SandboxPolicy) !SeatbeltPlan {
    return buildSeatbeltPlanImpl(alloc, policy);
}

/// Spawns `/bin/sh -c <command>` inside the active OS sandbox (`.pgid = 0`).
/// Fails closed with `error.SandboxUnavailable` for both `.strict` and `.auto` when no supported
/// backend is available; only `.off` or `.unrestricted` bypasses OS sandboxing.
pub fn spawnSandboxedShell(
    io: std.Io,
    alloc: std.mem.Allocator,
    policy: SandboxPolicy,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: ?*const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    return spawnSandboxedShellImpl(io, alloc, policy, command, cwd_path, env_map, opts);
}

pub const BashSandboxRequest = struct {
    /// owned_transfer command string (empty slice if omitted or empty).
    command: []const u8 = "",
    has_command: bool = false,
    sandbox_unrestricted: bool = false,
    /// owned_transfer validated absolute extra write roots (`&.{}` if omitted or invalid).
    extra_write_roots: []const []const u8 = &.{},
    invalid_extra_roots: bool = false,
};

pub const BashSandboxPrefixStyle = enum {
    preview_multiline,
    summary_inline,
};

/// Parses `bash` tool JSON arguments for command and sandbox escalation fields (`sandbox_unrestricted`, `extra_write_roots`).
/// `args_json` is `borrowed_in_cb`. Returned `BashSandboxRequest` owns `command` and `extra_write_roots`
/// (`owned_transfer`); caller MUST release them via `freeBashSandboxRequest`.
pub fn parseBashSandboxRequest(alloc: std.mem.Allocator, args_json: []const u8) !BashSandboxRequest {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{ .ignore_unknown_fields = true }) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;

    var out: BashSandboxRequest = .{};
    errdefer freeBashSandboxRequest(alloc, out);

    if (obj.get("command")) |cv| {
        if (cv == .string) {
            out.command = try alloc.dupe(u8, cv.string);
            out.has_command = true;
        }
    }
    if (obj.get("sandbox_unrestricted")) |uv| {
        if (uv == .bool) out.sandbox_unrestricted = uv.bool;
    }
    if (obj.get("extra_write_roots")) |rv| {
        if (rv != .array or rv.array.items.len > sandbox_max_extra_roots) {
            out.invalid_extra_roots = true;
            return out;
        }
        var roots: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (roots.items) |r| alloc.free(r);
            roots.deinit(alloc);
        }
        for (rv.array.items) |item| {
            if (item != .string or !isValidSandboxPath(item.string)) {
                out.invalid_extra_roots = true;
                for (roots.items) |r| alloc.free(r);
                roots.deinit(alloc);
                return out;
            }
            try roots.append(alloc, try alloc.dupe(u8, item.string));
        }
        out.extra_write_roots = try roots.toOwnedSlice(alloc);
    }
    return out;
}

/// Releases slices owned by `req` (`owned_transfer` from `parseBashSandboxRequest`).
pub fn freeBashSandboxRequest(alloc: std.mem.Allocator, req: BashSandboxRequest) void {
    if (req.command.len > 0) alloc.free(req.command);
    for (req.extra_write_roots) |r| alloc.free(r);
    if (req.extra_write_roots.len > 0) alloc.free(req.extra_write_roots);
}

fn writeJoinedRoots(writer: *std.Io.Writer, roots: []const []const u8) !void {
    for (roots, 0..) |root, idx| {
        if (idx > 0) try writer.writeAll(", ");
        try writer.writeAll(root);
    }
}

/// Writes the sandbox escalation prefix (if any) for `req` into `writer`.
/// `writer` and `req` slices are `borrowed_in_cb`.
pub fn formatBashSandboxPrefix(
    writer: *std.Io.Writer,
    req: BashSandboxRequest,
    style: BashSandboxPrefixStyle,
) !void {
    if (req.sandbox_unrestricted) {
        try writer.writeAll(switch (style) {
            .preview_multiline => "[sandbox_unrestricted: true]\n",
            .summary_inline => "[sandbox_unrestricted] ",
        });
        return;
    }
    if (req.extra_write_roots.len > 0) {
        try writer.writeAll("[extra_write_roots: ");
        try writeJoinedRoots(writer, req.extra_write_roots);
        try writer.writeAll(switch (style) {
            .preview_multiline => "]\n",
            .summary_inline => "] ",
        });
        return;
    }
    if (req.invalid_extra_roots) {
        try writer.writeAll(switch (style) {
            .preview_multiline => "[extra_write_roots: <invalid>]\n",
            .summary_inline => "[extra_write_roots: <invalid>] ",
        });
    }
}

/// Formats a human-readable escalation reason listing requested `extra_write_roots`.
/// `roots` is `borrowed_in_cb`; returned slice is `owned_transfer` (caller frees with `alloc`).
pub fn formatExtraWriteRootsReason(alloc: std.mem.Allocator, roots: []const []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll("bash requested extra_write_roots: [");
    try writeJoinedRoots(&w.writer, roots);
    try w.writer.writeByte(']');
    return w.toOwnedSlice();
}

/// Early entry point for `zbit --internal-sandbox` (Linux Landlock launcher).
/// On success replaces the current process image via `execve` and never returns;
/// on failure reports diagnostics over `--err-fd` (if supplied) or stderr and returns exit code 125.
pub fn runInternalSandboxLauncher(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
) u8 {
    return runInternalSandboxLauncherImpl(io, gpa, args, env_map);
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
    return buildApprovalPreviewJsonWithCwd(io, alloc, null, tool_name, args_json);
}

/// Workspace-scoped approval preview (`cwd`, `tool_name`, `args_json` are `borrowed_in_cb`; relative paths resolve against `cwd`).
/// Result owned by `alloc` (`owned_transfer`).
pub fn buildApprovalPreviewJsonWithCwd(
    io: std.Io,
    alloc: std.mem.Allocator,
    cwd: ?[]const u8,
    tool_name: []const u8,
    args_json: []const u8,
) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const out = (try buildApprovalPreviewScratch(io, arena.allocator(), cwd, tool_name, args_json)) orelse return null;
    return try alloc.dupe(u8, out);
}

/// `alloc` is a scratch arena (L2/L3 style); nothing is freed individually.
fn buildApprovalPreviewScratch(io: std.Io, alloc: std.mem.Allocator, cwd: ?[]const u8, tool_name: []const u8, args_json: []const u8) !?[]u8 {
    if (std.mem.eql(u8, tool_name, "bash")) {
        const req = try parseBashSandboxRequest(alloc, args_json);
        defer freeBashSandboxRequest(alloc, req);
        if (!req.has_command) return null;

        var full_w: std.Io.Writer.Allocating = .init(alloc);
        defer full_w.deinit();
        try formatBashSandboxPrefix(&full_w.writer, req, .preview_multiline);
        try full_w.writer.writeAll(req.command);
        const display_cmd = full_w.written();

        // Same 400-line cap as diffs.
        var end: usize = display_cmd.len;
        var lines: usize = 0;
        var truncated = false;
        for (display_cmd, 0..) |ch, i| {
            if (ch == '\n') {
                lines += 1;
                if (lines >= diff_max_lines and i + 1 < display_cmd.len) {
                    end = i;
                    truncated = true;
                    break;
                }
            }
        }
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll("{\"kind\":\"command\",\"text\":");
        try std.json.Stringify.encodeJsonString(display_cmd[0..end], .{}, &w.writer);
        if (req.sandbox_unrestricted) try w.writer.writeAll(",\"sandbox_unrestricted\":true");
        if (req.extra_write_roots.len > 0) {
            try w.writer.writeAll(",\"extra_write_roots\":[");
            for (req.extra_write_roots, 0..) |root, idx| {
                if (idx > 0) try w.writer.writeByte(',');
                try std.json.Stringify.encodeJsonString(root, .{}, &w.writer);
            }
            try w.writer.writeByte(']');
        }
        if (truncated) try w.writer.writeAll(",\"truncated\":true");
        try w.writer.writeByte('}');
        return try w.toOwnedSlice();
    }

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    const is_edit = std.mem.eql(u8, tool_name, "edit");
    const is_write = std.mem.eql(u8, tool_name, "write");
    if (!is_edit and !is_write) return null;
    const path = getOptStr(obj, "path") orelse return null;
    if (path.len == 0) return null;

    if (cwd) |c| {
        if (c.len == 0 or std.mem.indexOfScalar(u8, c, 0) != null) return null;
        ensureExistingWorkspaceDir(io, c) catch return null;
    }

    // Absent file => new file. Anything else we cannot read faithfully (non-regular, unreadable, >= cap) => no preview,
    // so the panel never shows a bogus diff against a truncated/missing copy.
    const resolved_path = try resolveToolPathAlloc(alloc, cwd, path);
    const preview_read_cap: usize = 4 * 1024 * 1024;
    const cur: ?[]const u8 = blk: {
        const st = std.Io.Dir.cwd().statFile(io, resolved_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk null,
            else => return null,
        };
        if (st.kind != .file or st.size >= preview_read_cap) return null;
        const loaded = readWholeChunked(io, alloc, resolved_path, preview_read_cap) catch return null;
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

const MutexAllocator = struct {
    io: std.Io,
    child: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,

    fn allocator(self: *MutexAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *MutexAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn runSlotTask(sched: *Scheduler, p: PendingCall, out: *ToolResult) void {
    out.* = executeCallSafe(sched, p.slot, p.call);
}

fn registerActiveSlot(self: *Scheduler, entry: *ActiveSlot) void {
    self.slot_mutex.lockUncancelable(self.io);
    defer self.slot_mutex.unlock(self.io);
    if (self.active_slots.items.len < self.active_slots.capacity) {
        self.active_slots.appendAssumeCapacity(entry);
    } else {
        self.active_slots.append(self.l2, entry) catch {};
    }
}

fn unregisterActiveSlot(self: *Scheduler, entry: *ActiveSlot) void {
    defer if (entry.job) |job| job.release();
    self.slot_mutex.lockUncancelable(self.io);
    defer self.slot_mutex.unlock(self.io);
    for (self.active_slots.items, 0..) |it, idx| {
        if (it == entry) {
            _ = self.active_slots.orderedRemove(idx);
            break;
        }
    }
}

fn bindSlotJob(self: *Scheduler, slot: ToolSlot, job: *ManagedJob) void {
    self.slot_mutex.lockUncancelable(self.io);
    defer self.slot_mutex.unlock(self.io);
    for (self.active_slots.items) |entry| {
        if (entry.slot.step_idx == slot.step_idx and
            entry.slot.choice_idx == slot.choice_idx and
            entry.slot.tool_index == slot.tool_index)
        {
            if (entry.job != null) continue;
            entry.job = job.retain();
            break;
        }
    }
}

fn isSlotCancelled(self: *Scheduler, slot: ToolSlot) bool {
    if (self.cancel_token) |tok| {
        if (tok.isCancelled()) return true;
    }
    self.slot_mutex.lockUncancelable(self.io);
    defer self.slot_mutex.unlock(self.io);
    for (self.active_slots.items) |entry| {
        if (entry.slot.step_idx == slot.step_idx and
            entry.slot.choice_idx == slot.choice_idx and
            entry.slot.tool_index == slot.tool_index)
        {
            return entry.cancelled.load(.acquire);
        }
    }
    return false;
}

fn workspaceRootForCallAlloc(self: *Scheduler, call: ToolCall) !?[]u8 {
    if (call.cwd) |c| {
        if (c.len == 0 or std.mem.indexOfScalar(u8, c, 0) != null) return error.InvalidWorkspaceRoot;
        ensureExistingWorkspaceDir(self.io, c) catch return error.InvalidWorkspaceRoot;
        return try self.l2.dupe(u8, c);
    }
    const ws = (try self.jobs.getWorkspaceRootAlloc(self.l2)) orelse return null;
    if (ws.len == 0 or std.mem.indexOfScalar(u8, ws, 0) != null) return error.InvalidWorkspaceRoot;
    ensureExistingWorkspaceDir(self.io, ws) catch return error.InvalidWorkspaceRoot;
    return ws;
}

fn resolveToolPathAlloc(alloc: std.mem.Allocator, ws_root: ?[]const u8, raw_path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(raw_path)) {
        return alloc.dupe(u8, raw_path);
    }
    if (ws_root) |ws| {
        if (ws.len > 0 and !std.mem.eql(u8, ws, ".")) {
            return std.fs.path.join(alloc, &.{ ws, raw_path });
        }
    }
    return alloc.dupe(u8, raw_path);
}

fn executeCallSafe(self: *Scheduler, slot: ToolSlot, call: ToolCall) ToolResult {
    const t0 = nowMonotonicMs(self.io);
    var slot_entry: ActiveSlot = .{ .slot = slot };
    registerActiveSlot(self, &slot_entry);
    defer unregisterActiveSlot(self, &slot_entry);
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
    const def = self.reg.isAllowedAtRuntime(call.name) orelse
        return makeError(self.l2, slot, call, "[TOOL_DENIED] Unknown or disabled tool '{s}'.", .{call.name});
    if (isSlotCancelled(self, slot)) {
        return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled before execution.", .{});
    }

    switch (def.backend) {
        .external => |ext_id| {
            const cb = self.ext_cb orelse
                return makeError(self.l2, slot, call, "[TOOL_DENIED] External tool '{s}' has no runtime dispatcher.", .{call.name});
            const ctx = self.ext_ctx orelse
                return makeError(self.l2, slot, call, "[TOOL_DENIED] External tool '{s}' missing dispatcher context.", .{call.name});
            var out = mem_mod.BoundedOutput.init();
            const handle = try cb(ctx, ext_id, call.args_json, &out);
            const content = if (out.truncated) blk: {
                var tail_tmp: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
                const tail_n = out.copyTail(&tail_tmp);
                break :blk try self.l2.print("{s}\n... [truncated {d} bytes] ...\n{s}", .{
                    out.headSlice(),
                    out.total_bytes -| (out.headSlice().len + tail_n),
                    tail_tmp[0..tail_n],
                });
            } else try self.l2.dupe(u8, out.headSlice());
            return .{
                .slot = slot,
                .call_id = try self.l2.dupe(u8, call.call_id),
                .name = try self.l2.dupe(u8, call.name),
                .content = content,
                .is_error = handle.is_error,
                .output_truncated = handle.output_truncated or out.truncated,
                .outcome_unknown = handle.outcome_unknown,
            };
        },
        .builtin => {
            if (std.mem.eql(u8, call.name, "read")) return executeRead(self, slot, call);
            if (std.mem.eql(u8, call.name, "edit")) return executeEdit(self, slot, call);
            if (std.mem.eql(u8, call.name, "write")) return executeWrite(self, slot, call);
            if (std.mem.eql(u8, call.name, "find")) return executeFind(self, slot, call);
            if (std.mem.eql(u8, call.name, "grep")) return executeGrep(self, slot, call);
            if (std.mem.eql(u8, call.name, "bash")) return executeBash(self, slot, call);
            if (std.mem.eql(u8, call.name, "job")) return executeJob(self, slot, call);
            if (std.mem.eql(u8, call.name, "todo")) return executeTodo(self, slot, call);
            if (std.mem.eql(u8, call.name, "ask_user_question")) return makeOk(self.l2, slot, call, "Interactive user prompt handled by session.");
            return makeError(self.l2, slot, call, "[TOOL_DENIED] Unknown or disabled tool '{s}'.", .{call.name});
        },
    }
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

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const resolved_path = try resolveToolPathAlloc(self.l2, ws_root, path);

    const loaded = readWholeChunked(self.io, self.l2, resolved_path, 2 * 1024 * 1024) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (loaded.has_nul) {
        return makeError(self.l2, slot, call, "[BINARY_FILE path=\"{s}\"] Non-text binary content detected (NUL byte in first 8KB). Do not read as text; use metadata/size tools instead.", .{path});
    }

    try self.jobs.recordFileState(resolved_path, .{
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

// Reserve bookkeeping before replacing the file, publish the snapshot only after success.
fn replaceTracked(self: *Scheduler, path: []const u8, before: ?[]const u8, after: []const u8) !?u64 {
    if (self.jobs.blobs) |bs| {
        if (before) |bytes| {
            const blob = try bs.writeAtomicWithSha256(self.io, bytes, "text/plain");
            const alloc = self.jobs.l0;
            const owned_path = try alloc.dupe(u8, path);
            errdefer alloc.free(owned_path);
            try self.jobs.edit_snapshots.ensureUnusedCapacity(alloc, 1);
            const written = try writeFileAtomicTracked(self, path, after);
            self.jobs.edit_snapshots.appendAssumeCapacity(.{
                .path = owned_path,
                .prev_blob_id = blob.id,
                .prev_sha256 = blob.sha256,
                .written_sha256 = written.sha256,
            });
            return blob.id;
        }
    }
    _ = try writeFileAtomicTracked(self, path, after);
    return null;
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

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const resolved_path = try resolveToolPathAlloc(self.l2, ws_root, path);

    const expected = self.jobs.getFileState(resolved_path) orelse
        return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] You MUST call read(\"{s}\") before editing.", .{path});

    const cur = readWholeChunked(self.io, self.l2, resolved_path, 4 * 1024 * 1024) catch |err| {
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

    const snap_id = try replaceTracked(self, resolved_path, cur.data, new_bytes);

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

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const resolved_path = try resolveToolPathAlloc(self.l2, ws_root, path);

    var prev_content: ?[]const u8 = null;
    // If file already exists, require prior read + stale check + snapshot
    if (std.Io.Dir.cwd().openFile(self.io, resolved_path, .{})) |existing| {
        existing.close(self.io);
        const expected = self.jobs.getFileState(resolved_path) orelse
            return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] Existing file '{s}' must be read before overwriting.", .{path});
        const cur = try readWholeChunked(self.io, self.l2, resolved_path, 4 * 1024 * 1024);
        if (!std.mem.eql(u8, &expected.sha256, &cur.sha256)) {
            return makeError(self.l2, slot, call, "[STALE_FILE path=\"{s}\"] File changed on disk since last read. Call read(\"{s}\") first.", .{ path, path });
        }
        prev_content = cur.data;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    _ = try replaceTracked(self, resolved_path, prev_content, content);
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

const WorkspaceBaseDir = struct {
    dir: std.Io.Dir,
    close_needed: bool,
};

fn openWorkspaceBaseDir(io: std.Io, ws_root: ?[]const u8) !WorkspaceBaseDir {
    if (ws_root) |ws| {
        if (ws.len > 0 and !std.mem.eql(u8, ws, ".")) {
            return .{
                .dir = try std.Io.Dir.cwd().openDir(io, ws, .{ .iterate = true }),
                .close_needed = true,
            };
        }
    }
    return .{ .dir = std.Io.Dir.cwd(), .close_needed = false };
}

fn collectFilesInDir(io: std.Io, alloc: std.mem.Allocator, base_dir: std.Io.Dir, root: []const u8, max_files: usize) ![][]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(alloc, try alloc.dupe(u8, root));

    while (dirs.items.len > 0 and files.items.len < max_files) {
        const cur_dir = dirs.pop().?;
        var d = base_dir.openDir(io, cur_dir, .{ .iterate = true }) catch continue;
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

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };
    const base: WorkspaceBaseDir = if (std.fs.path.isAbsolute(root))
        .{ .dir = std.Io.Dir.cwd(), .close_needed = false }
    else
        openWorkspaceBaseDir(self.io, ws_root) catch |err| {
            return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
    defer if (base.close_needed) base.dir.close(self.io);

    const candidates = try collectFilesInDir(self.io, self.l2, base.dir, root, 4096);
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

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };
    const base: WorkspaceBaseDir = if (std.fs.path.isAbsolute(root))
        .{ .dir = std.Io.Dir.cwd(), .close_needed = false }
    else
        openWorkspaceBaseDir(self.io, ws_root) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
    defer if (base.close_needed) base.dir.close(self.io);

    const candidates = try collectFilesInDir(self.io, self.l2, base.dir, root, 4096);
    var out: std.Io.Writer.Allocating = .init(self.l2);
    var matches: usize = 0;
    var truncated = false;

    for (candidates) |path| {
        if (glob_pat) |gp| {
            if (!matchPathOrBasename(gp, path)) continue;
        }
        const file = base.dir.openFile(self.io, path, .{}) catch continue;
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

/// Hang and self-termination guard for shell commands (e.g. `pgrep -f`, unbounded `tail -f`,
/// `while true; ... sleep`). This is purely an availability/liveness guard, NOT a security sandbox.
fn detectHangingCommandPattern(cmd: []const u8) ?[]const u8 {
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

// Pin only descendants of this job, only for the duration of cancellation.
// A nested timeout may have created its own process group. Never signal a
// numeric PID/PGID read from procfs: the process could already have exited.
const ChildHandles = struct {
    const Entry = struct { pid: std.posix.pid_t, fd: std.posix.fd_t, separate: bool };
    entries: [64]Entry = undefined,
    len: usize = 0,

    fn deinit(self: *ChildHandles) void {
        for (self.entries[0..self.len]) |e| linuxCloseFd(e.fd);
    }

    fn collect(self: *ChildHandles, io: std.Io, root: std.posix.pid_t) void {
        if (comptime builtin.os.tag != .linux) return;
        self.addChildren(io, root, null);
        var i: usize = 0;
        while (i < self.len and self.len < self.entries.len) : (i += 1) {
            self.addChildren(io, root, self.entries[i]);
        }
    }

    fn addChildren(self: *ChildHandles, io: std.Io, root: std.posix.pid_t, parent: ?Entry) void {
        const linux = std.os.linux;
        const ppid = if (parent) |p| p.pid else root;
        var path: [96]u8 = undefined;
        var buf: [1024]u8 = undefined;
        const children = std.fmt.bufPrint(&path, "/proc/{d}/task/{d}/children", .{ ppid, ppid }) catch return;
        const ids = std.Io.Dir.cwd().readFile(io, children, &buf) catch return;
        var iter = std.mem.tokenizeAny(u8, ids, " \n");
        while (iter.next()) |id| {
            if (self.len == self.entries.len) return;
            const pid = std.fmt.parseInt(std.posix.pid_t, id, 10) catch continue;
            if (pid <= 0) continue;
            const rc = linux.pidfd_open(pid, 0);
            if (linux.errno(rc) != .SUCCESS) continue;
            const fd: std.posix.fd_t = @intCast(rc);
            var kept = false;
            defer if (!kept) linuxCloseFd(fd);

            // Verify the edge *after* opening the handle. The root cannot be
            // reaped under signal_mutex. Other parents must still be live.
            var stat_buf: [512]u8 = undefined;
            const stat = std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch continue;
            const raw = std.Io.Dir.cwd().readFile(io, stat, &stat_buf) catch continue;
            const end = std.mem.lastIndexOfScalar(u8, raw, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, raw[end + 1 ..], ' ');
            _ = fields.next() orelse continue;
            const actual = std.fmt.parseInt(std.posix.pid_t, fields.next() orelse continue, 10) catch continue;
            if (actual != ppid) continue;
            const pgid = std.fmt.parseInt(std.posix.pid_t, fields.next() orelse continue, 10) catch continue;
            if (parent) |p| {
                var pollfd = [_]linux.pollfd{.{ .fd = p.fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&pollfd, 1, 0) != 0) return;
            }
            self.entries[self.len] = .{ .pid = pid, .fd = fd, .separate = pgid != root };
            self.len += 1;
            kept = true;
        }
    }

    fn signal(self: *const ChildHandles, sig: std.posix.SIG) void {
        if (comptime builtin.os.tag != .linux) return;
        for (self.entries[0..self.len]) |e| {
            if (e.separate) _ = std.os.linux.pidfd_send_signal(e.fd, sig, null, 0);
        }
    }
};

// Wait for the root to exit without releasing its PID. An unprotected wait()
// can recycle the group ID between TERM and KILL, even before reaped is set.
fn observeRootExit(pid: std.posix.pid_t) void {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.siginfo_t = undefined;
        while (linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT, null)) == .INTR) {}
    } else if (comptime builtin.os.tag.isDarwin()) {
        const Darwin = struct {
            extern "c" fn waitid(kind: c_uint, id: c_uint, info: *std.posix.siginfo_t, options: c_int) c_int;
        };
        var info: std.posix.siginfo_t = undefined;
        // Darwin sys/wait.h: P_PID, WEXITED | WNOWAIT.
        while (std.posix.errno(Darwin.waitid(1, @intCast(pid), &info, 0x04 | 0x20)) == .INTR) {}
    }
}

fn killJobGroupOnce(io: std.Io, job: *ManagedJob) void {
    _ = requestJobStop(io, job);
}

fn requestJobStop(io: std.Io, job: *ManagedJob) bool {
    job.signal_mutex.lockUncancelable(io);
    defer job.signal_mutex.unlock(io);
    if (job.reaping or job.pgid_killed or job.pgid <= 0) return false;

    var children: ChildHandles = .{};
    defer children.deinit();
    children.collect(io, job.pgid);
    if (std.posix.kill(-job.pgid, .TERM)) |_| {
        job.pgid_killed = true;
    } else |_| {}
    children.signal(.TERM);
    io.sleep(.fromMilliseconds(40), .awake) catch {};
    if (std.posix.kill(-job.pgid, .KILL)) |_| {
        job.pgid_killed = true;
    } else |_| {}
    children.signal(.KILL);
    return job.pgid_killed;
}

const JobStop = enum { killed, exited, pending };

fn stopJob(io: std.Io, job: *ManagedJob) JobStop {
    const requested = requestJobStop(io, job);
    // A detached writer or inaccessible descendant can keep a pipe open.
    // Leave ownership with the manager and let the normal drainers finish.
    const deadline = nowMonotonicMs(io) + 400;
    job.mutex.lockUncancelable(io);
    while (!job.isCompleteUnlocked()) {
        const remaining = deadline - nowMonotonicMs(io);
        if (remaining <= 0) break;
        job.state_cond.waitTimeout(io, &job.mutex, .{
            .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake },
        }) catch break;
    }
    const complete = job.isCompleteUnlocked();
    const signalled = job.term_signal;
    job.mutex.unlock(io);
    if (!complete) return .pending;
    joinJobOnce(io, job);
    return if (requested and signalled) .killed else .exited;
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
        job.notifyProgressAndUnlock();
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
    observeRootExit(job.pgid);
    job.signal_mutex.lockUncancelable(job.io);
    job.reaping = true;
    job.signal_mutex.unlock(job.io);
    const term = job.child.wait(job.io) catch null;
    job.mutex.lockUncancelable(job.io);
    if (term) |t| switch (t) {
        .exited => |c| job.exit_code = @intCast(c),
        .signal => |sig| job.term_signal = sig == .TERM or sig == .KILL,
        else => {},
    };
    job.reaped = true;
    job.notifyProgressAndUnlock();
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
    if (detectHangingCommandPattern(command)) |warn| {
        self.jobs.guard_warnings += 1;
        if (self.jobs.guard_mode == .enforce) {
            return makeError(self.l2, slot, call, "[TOOL_DENIED code=COMMAND_GUARD source=tools] {s}", .{warn});
        }
        guard_note = warn;
    }

    // Resolve effective per-call sandbox policy (fail-closed by default: workspace_write + auto).
    var fallback_ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const raw_ws_opt = workspaceRootForCallAlloc(self, call) catch {
        return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid workspace root; refusing execution.", .{});
    };
    const default_ws: []const u8 = if (raw_ws_opt) |ws| blk: {
        if (std.fs.path.isAbsolute(ws)) break :blk ws;
        if (std.Io.Dir.cwd().realPathFileAlloc(self.io, ws, self.l2)) |abs_ws| {
            break :blk abs_ws;
        } else |_| {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to resolve workspace root '{s}'.", .{ws});
        }
    } else if (std.Io.Dir.cwd().realPath(self.io, &fallback_ws_buf)) |n|
        fallback_ws_buf[0..n]
    else |_|
        return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to resolve workspace root.", .{});

    const sb_dirs = blk: {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        break :blk self.jobs.sandbox_dirs;
    };

    var effective_policy: SandboxPolicy = if (call.sandbox_policy) |p| p else .{
        .scope = .workspace_write,
        .enforcement = .auto,
        .workspace_root = default_ws,
    };
    if (effective_policy.private_tmp_dir == null) {
        if (sb_dirs) |d| effective_policy.private_tmp_dir = d.tmp_dir;
    }
    if (effective_policy.private_cache_dir == null) {
        if (sb_dirs) |d| effective_policy.private_cache_dir = d.cache_dir;
    }

    if (effective_policy.enforcement == .off or effective_policy.scope == .unrestricted) {
        if (!isValidSandboxPath(effective_policy.workspace_root)) {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid sandbox policy; refusing execution.", .{});
        }
        ensureExistingDir(self.io, effective_policy.workspace_root) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to resolve workspace root '{s}'.", .{effective_policy.workspace_root});
        };
    }
    const cwd_path: ?[]const u8 = effective_policy.workspace_root;

    var spawn_opts = self.jobs.sandbox_spawn_opts;
    spawn_opts.stdin = .ignore;
    spawn_opts.stdout = .pipe;
    spawn_opts.stderr = .pipe;

    // Check cancellation right before spawning child process.
    if (isSlotCancelled(self, slot)) {
        return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled before bash spawn.", .{});
    }

    // Reserve list capacity under mutex before spawning so post-spawn publish is infallible.
    {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        try self.jobs.jobs.ensureUnusedCapacity(self.jobs.l0, 1);
    }

    // Pre-allocate job ledger BEFORE spawning so post-spawn OOM cannot leak child processes or pipes.
    self.jobs.state_mutex.lockUncancelable(self.io);
    const jnum = self.jobs.next_job_id;
    self.jobs.next_job_id += 1;
    self.jobs.state_mutex.unlock(self.io);

    var job_owned_by_list = false;
    const label = try self.jobs.l0.print("job_{d}", .{jnum});
    defer if (!job_owned_by_list) self.jobs.l0.free(label);
    const cmd_copy = try self.jobs.l0.dupe(u8, command);
    defer if (!job_owned_by_list) self.jobs.l0.free(cmd_copy);
    const job = try self.jobs.l0.create(ManagedJob);
    defer if (!job_owned_by_list) self.jobs.l0.destroy(job);

    var owned_child = spawnSandboxedShellImpl(
        self.io,
        self.l2,
        effective_policy,
        command,
        cwd_path,
        self.jobs.host_env,
        spawn_opts,
    ) catch |err| switch (err) {
        error.SandboxUnavailable => {
            const cap = spawn_opts.capability_override orelse probeSandboxCapabilityImpl(self.io);
            const reason = if (cap.reason.len > 0) cap.reason else "no supported OS sandbox backend available";
            return makeError(
                self.l2,
                slot,
                call,
                "[SANDBOX_UNAVAILABLE enforcement={s}] OS sandbox unavailable ({s}). Refusing unsandboxed execution.",
                .{ @tagName(effective_policy.enforcement), reason },
            );
        },
        error.InvalidSandboxPolicy => return makeError(
            self.l2,
            slot,
            call,
            "[SANDBOX_ERROR code=INVALID_POLICY] Invalid sandbox policy; refusing execution.",
            .{},
        ),
        error.SandboxSetupFailed => return makeError(
            self.l2,
            slot,
            call,
            "[SANDBOX_ERROR code=SETUP_FAILED] OS sandbox launcher setup failed; refusing execution.",
            .{},
        ),
        else => return err,
    };
    const pgid: std.posix.pid_t = owned_child.id orelse {
        if (owned_child.stdout) |f| f.close(self.io);
        if (owned_child.stderr) |f| f.close(self.io);
        _ = owned_child.wait(self.io) catch {};
        return makeError(self.l2, slot, call, "[BASH_ERROR] Missing child pgid.", .{});
    };

    const now_ms = nowMonotonicMs(self.io);

    // Transfer pipe fd ownership BEFORE launching reapChildTask so Zig's childCleanupPosix never closes active reader fds
    const out_file = owned_child.stdout;
    owned_child.stdout = null;
    const err_file = owned_child.stderr;
    owned_child.stderr = null;

    job.* = .{
        .manager = self.jobs,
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
    errdefer if (!job_owned_by_list) {
        if (!out_started) if (out_file) |f| f.close(self.io);
        if (!err_started) if (err_file) |f| f.close(self.io);
        killJobGroupOnce(self.io, job);
        if (!reap_started) _ = job.child.wait(self.io) catch {};
        if (out_started or err_started or reap_started) job.drain_group.await(self.io) catch {};
    };

    // Reserve list capacity under mutex before launching drain/reap tasks so publish is infallible.
    {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        try self.jobs.jobs.ensureUnusedCapacity(self.jobs.l0, 1);
    }

    try job.drain_group.concurrent(self.io, drainPipeTask, .{ job, out_file, false });
    out_started = true;
    try job.drain_group.concurrent(self.io, drainPipeTask, .{ job, err_file, true });
    err_started = true;
    try job.drain_group.concurrent(self.io, reapChildTask, .{job});
    reap_started = true;

    const expired = blk: {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        try self.jobs.jobs.ensureUnusedCapacity(self.jobs.l0, 1);
        self.jobs.jobs.appendAssumeCapacity(job.retain());
        job_owned_by_list = true;
        break :blk if (job.running.load(.acquire)) null else self.jobs.rememberFinishedLocked(job);
    };
    defer job.release();
    self.jobs.releaseExpired(expired);
    bindSlotJob(self, slot, job);

    // If cancellation arrived during spawn/setup, immediately cascade-kill -pgid before waiting.
    if (isSlotCancelled(self, slot)) {
        _ = stopJob(self.io, job);
        return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled by interrupt.", .{ job.label, job.pgid });
    }

    const sandbox_restricted: ?SandboxScope = if (effective_policy.enforcement != .off and effective_policy.scope != .unrestricted)
        effective_policy.scope
    else
        null;

    if (background) {
        return makeOk(self.l2, slot, call, try self.l2.print("started background job {s} (pgid={d})", .{ job.label, job.pgid }));
    }

    return waitForJobOrTimeout(self, slot, call, job, idle_ms, hard_ms, guard_note, sandbox_restricted);
}

const JobWaitOutcome = enum { completed, hard_timeout, hard_timeout_pending, idle_timeout, cancelled };

fn awaitJobWithCancelAndTimeouts(
    self: *Scheduler,
    slot: ToolSlot,
    job: *ManagedJob,
    idle_ms: ?u64,
    hard_ms: ?u64,
) !JobWaitOutcome {
    var last_cpu = sampleProcCpuTicks(self.io, job.pgid) orelse 0;
    const poll_tick_ms: u64 = 20;

    while (true) {
        if (isSlotCancelled(self, slot)) {
            _ = stopJob(self.io, job);
            return .cancelled;
        }

        try job.mutex.lock(self.io);
        if (job.isCompleteUnlocked()) {
            job.mutex.unlock(self.io);
            return .completed;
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

        var wait_ms: u64 = poll_tick_ms;
        if (hard_ms) |hms| {
            const elapsed_ms: u64 = @intCast(@max(0, cur_ms - job.start_ms));
            if (elapsed_ms >= hms) {
                return if (stopJob(self.io, job) == .pending) .hard_timeout_pending else .hard_timeout;
            }
            wait_ms = @min(wait_ms, hms - elapsed_ms);
        }
        if (idle_ms) |ims| {
            const idle_elapsed_ms: u64 = @intCast(@max(0, cur_ms - job.last_activity_ms.load(.acquire)));
            if (idle_elapsed_ms >= ims) {
                return .idle_timeout;
            }
            wait_ms = @min(wait_ms, ims - idle_elapsed_ms);
        }
        wait_ms = @max(@as(u64, 1), wait_ms);

        try job.mutex.lock(self.io);
        if (job.isCompleteUnlocked()) {
            job.mutex.unlock(self.io);
            return .completed;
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
            error.Canceled => {
                _ = stopJob(self.io, job);
                return error.Canceled;
            },
        };
        if (isSlotCancelled(self, slot)) {
            _ = stopJob(self.io, job);
            return .cancelled;
        }
        if (completed_now) return .completed;
    }
}

fn waitForJobOrTimeout(
    self: *Scheduler,
    slot: ToolSlot,
    call: ToolCall,
    job: *ManagedJob,
    idle_ms: u64,
    hard_ms: u64,
    guard_note: []const u8,
    sandbox_restricted: ?SandboxScope,
) !ToolResult {
    switch (try awaitJobWithCancelAndTimeouts(self, slot, job, idle_ms, hard_ms)) {
        .completed => {},
        .hard_timeout => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Job exceeded the {d}ms deadline.", .{ job.label, job.pgid, hard_ms }),
        .hard_timeout_pending => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Cancellation unconfirmed. Job remains tracked.", .{ job.label, job.pgid }),
        .idle_timeout => return makeOk(self.l2, slot, call, try self.l2.print(
            "[SUSPECTED_HANG job_id=\"{s}\" pgid={d}] No output or CPU progress for {d}ms. Process remains tracked; call job(action=\"wait\"|\"tail\"|\"kill\", job_id=\"{s}\").",
            .{ job.label, job.pgid, idle_ms, job.label },
        )),
        .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled by interrupt.", .{ job.label, job.pgid }),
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
        const hint = try formatSandboxDenialHint(self.l2, sandbox_restricted, text);
        return .{
            .slot = slot,
            .call_id = try self.l2.dupe(u8, call.call_id),
            .name = try self.l2.dupe(u8, call.name),
            .content = try self.l2.print("exit={d}\n{s}{s}", .{ code, text, hint }),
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

fn retainJobByLabelLocked(jobs: *JobManager, label: []const u8) ?*ManagedJob {
    for (jobs.jobs.items) |j| {
        if (std.mem.eql(u8, j.label, label)) return j.retain();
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
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        for (self.jobs.jobs.items) |j| {
            const st = if (j.running.load(.acquire)) "running" else "exited";
            try w.writer.print("{s} pgid={d} state={s} cmd=\"{s}\"\n", .{ j.label, j.pgid, st, j.command });
        }
        if (self.jobs.jobs.items.len == 0) try w.writer.writeAll("(no jobs)\n");
        return makeOk(self.l2, slot, call, try w.toOwnedSlice());
    }

    const jid = getOptStr(obj, "job_id") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"job\"] Missing 'job_id' for action '{s}'.", .{action});
    const job = blk: {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        break :blk retainJobByLabelLocked(self.jobs, jid);
    } orelse
        return makeError(self.l2, slot, call, "[JOB_NOT_FOUND job_id=\"{s}\"] Unknown job.", .{jid});
    defer job.release();

    if (std.mem.eql(u8, action, "kill")) {
        return switch (stopJob(self.io, job)) {
            .killed => makeOk(self.l2, slot, call, try self.l2.print("killed {s} (pgid=-{d})", .{ job.label, job.pgid })),
            .exited => makeError(self.l2, slot, call, "[JOB_ALREADY_EXITED job_id=\"{s}\"] Job has already exited.", .{job.label}),
            .pending => makeError(self.l2, slot, call, "[JOB_CANCEL_PENDING job_id=\"{s}\"] Cancellation unconfirmed. Job remains tracked.", .{job.label}),
        };
    }

    if (std.mem.eql(u8, action, "wait")) {
        bindSlotJob(self, slot, job);
        const opt_timeout: ?u64 = if (getOptInt(obj, "timeout_ms")) |v| @intCast(@max(50, v)) else null;
        switch (try awaitJobWithCancelAndTimeouts(self, slot, job, null, opt_timeout)) {
            .completed => {},
            .hard_timeout => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Job exceeded the wait deadline.", .{ job.label, job.pgid }),
            .hard_timeout_pending => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Cancellation unconfirmed. Job remains tracked.", .{ job.label, job.pgid }),
            .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled while waiting for job.", .{ job.label, job.pgid }),
            .idle_timeout => unreachable,
        }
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

fn jobTestCall(arena: std.mem.Allocator, jobs: *JobManager, registry: *Registry, name: []const u8, args: []const u8) !ToolResult {
    var sched = Scheduler.init(arena, jobs.io, jobs, registry, null, null);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
        .call_id = "job_cancel_test",
        .name = name,
        .args_json = args,
    });
    return (try sched.joinAll())[0];
}

fn countJobPidfds(io: std.Io) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        var buf: [128]u8 = undefined;
        const n = dir.readLink(io, entry.name, &buf) catch continue;
        if (std.mem.eql(u8, buf[0..n], "anon_inode:[pidfd]")) count += 1;
    }
    return count;
}

fn waitForJobOutput(io: std.Io, job: *ManagedJob) !void {
    const deadline = nowMonotonicMs(io) + 2000;
    while (nowMonotonicMs(io) < deadline) {
        job.mutex.lockUncancelable(io);
        const ready = job.output.headSlice().len != 0;
        job.mutex.unlock(io);
        if (ready) return;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "job cancellation: direct and nested commands stop promptly without affecting another job" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    const initial_fds = if (builtin.os.tag == .linux) try countJobPidfds(io) else 0;
    const other = try jobTestCall(l2, &jobs, &reg, "bash", "{\"command\":\"sleep 10\",\"background\":true}");
    try std.testing.expect(!other.is_error);
    const commands = [_][]const u8{
        "sleep 4",
        "timeout 7 sleep 4",
        "timeout 7 sh -c 'trap \"\" TERM; printf ready; exec sleep 4'",
    };
    for (commands, 2..) |command, id| {
        if (id > 2 and builtin.os.tag != .linux) break;
        const args = try std.json.Stringify.valueAlloc(l2, .{ .command = command, .background = true }, .{});
        const start = try jobTestCall(l2, &jobs, &reg, "bash", args);
        try std.testing.expect(!start.is_error);
        const current = jobs.jobs.items[id - 1];
        if (id == 4) try waitForJobOutput(io, current) else try io.sleep(.fromMilliseconds(150), .awake);
        try std.testing.expect(current.running.load(.acquire));
        const kill_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "kill", .job_id = current.label }, .{});
        const before = nowMonotonicMs(io);
        const stop = try jobTestCall(l2, &jobs, &reg, "job", kill_args);
        try std.testing.expect(nowMonotonicMs(io) - before < 1500);
        try std.testing.expect(!stop.is_error);
        try std.testing.expect(!current.running.load(.acquire));
        try std.testing.expect(current.term_signal);
        try std.testing.expect(jobs.jobs.items[0].running.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), jobs.activeCount());
        if (id == 4) try std.testing.expectEqualStrings("ready", current.output.headSlice());
    }
    try std.testing.expect(jobs.killJobById(1));
    try std.testing.expect(!jobs.killJobById(1));
    if (builtin.os.tag == .linux) try std.testing.expectEqual(initial_fds, try countJobPidfds(io));
}

test "job cancellation: a kill racing a nonzero exit reports only a confirmed signal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_]u32{ 0, 5, 10, 15, 20, 25 }) |ms| {
        const bg = try jobTestCall(arena.allocator(), &jobs, &reg, "bash",
            \\{"command":"printf ready; sleep 0.015; exit 17","background":true}
        );
        try std.testing.expect(!bg.is_error);
        const job = jobs.jobs.getLast();
        try waitForJobOutput(io, job);
        try io.sleep(.fromMilliseconds(ms), .awake);
        const killed = jobs.killJobById(job.id_num);
        joinJobOnce(io, job);
        try std.testing.expectEqual(job.term_signal, killed);
        if (!killed) try std.testing.expectEqual(@as(?u8, 17), job.exit_code);
        try std.testing.expectEqualStrings("ready", job.output.headSlice());
    }
}

test "job cancellation: natural nonzero exit and both streams survive a late kill" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();
    const bg = try jobTestCall(l2, &jobs, &reg, "bash",
        \\{"command":"printf OUT; printf ERR >&2; exit 17","background":true}
    );
    try std.testing.expect(!bg.is_error);
    const job = jobs.jobs.items[0];
    joinJobOnce(io, job);
    try std.testing.expect(!jobs.killJobById(1));
    const stop = try jobTestCall(l2, &jobs, &reg, "job", "{\"action\":\"kill\",\"job_id\":\"job_1\"}");
    try std.testing.expect(stop.is_error and std.mem.indexOf(u8, stop.content, "JOB_ALREADY_EXITED") != null);
    try std.testing.expectEqual(@as(?u8, 17), job.exit_code);
    try std.testing.expect(!job.term_signal);
    try std.testing.expect(std.mem.indexOf(u8, job.output.headSlice(), "OUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, job.output.headSlice(), "ERR") != null);
}

test "job cancellation: never signal a reaped leader or block on a surviving pipe writer" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();
    const bg = try jobTestCall(l2, &jobs, &reg, "bash",
        \\{"command":"(sleep 1.8; printf tail) & exit 0","background":true}
    );
    try std.testing.expect(!bg.is_error);
    const job = jobs.jobs.items[0];
    const before = nowMonotonicMs(io);
    while (true) {
        job.mutex.lockUncancelable(io);
        const reaped = job.reaped;
        job.mutex.unlock(io);
        if (reaped) break;
        if (nowMonotonicMs(io) - before > 1000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const stop = try jobTestCall(l2, &jobs, &reg, "job", "{\"action\":\"kill\",\"job_id\":\"job_1\"}");
    try std.testing.expect(nowMonotonicMs(io) - before < 1200);
    try std.testing.expect(stop.is_error and std.mem.indexOf(u8, stop.content, "JOB_CANCEL_PENDING") != null);
    try std.testing.expect(job.running.load(.acquire));
    const timed = try jobTestCall(l2, &jobs, &reg, "job",
        \\{"action":"wait","job_id":"job_1","timeout_ms":50}
    );
    try std.testing.expect(nowMonotonicMs(io) - before < 1400);
    try std.testing.expect(timed.is_error and std.mem.indexOf(u8, timed.content, "HARD_TIMEOUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, timed.content, "remains tracked") != null);
    joinJobOnce(io, job);
    try std.testing.expectEqualStrings("tail", job.output.headSlice());
    try std.testing.expectEqual(@as(?u8, 0), job.exit_code);
}

test "completed job history limits only finished jobs and preserves readers across eviction" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = struct {
        fn call(l2: std.mem.Allocator, manager: *JobManager, registry: *Registry, name: []const u8, args: []const u8) !ToolResult {
            var scheduler = Scheduler.init(l2, manager.io, manager, registry, null, null);
            try scheduler.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
                .call_id = "retention",
                .name = name,
                .args_json = args,
            });
            return (try scheduler.joinAll())[0];
        }
    }.call;
    const l2 = arena.allocator();
    const bg = try run(l2, &jobs, &reg, "bash", "{\"command\":\"sleep 60\",\"background\":true}");
    try std.testing.expect(!bg.is_error);
    const cmd = "{\"command\":\"printf retained\"}";
    try std.testing.expect(!(try run(l2, &jobs, &reg, "bash", cmd)).is_error);
    const held = blk: {
        jobs.state_mutex.lockUncancelable(io);
        defer jobs.state_mutex.unlock(io);
        break :blk retainJobByLabelLocked(&jobs, "job_2").?;
    };
    defer held.release();
    for (0..64) |_| {
        try std.testing.expect(!(try run(l2, &jobs, &reg, "bash", cmd)).is_error);
    }
    try std.testing.expectEqual(@as(usize, 1), jobs.activeCount());
    try std.testing.expectEqual(@as(usize, 65), jobs.jobs.items.len);
    try std.testing.expectEqualStrings("retained", held.output.headSlice());
    const expired = try run(l2, &jobs, &reg, "job", "{\"action\":\"tail\",\"job_id\":\"job_2\"}");
    try std.testing.expect(expired.is_error and std.mem.indexOf(u8, expired.content, "JOB_NOT_FOUND") != null);

    // The first job finishes last and must survive the next eviction.
    const stop = try run(l2, &jobs, &reg, "job", "{\"action\":\"kill\",\"job_id\":\"job_1\"}");
    try std.testing.expect(!stop.is_error);
    try std.testing.expectEqual(@as(usize, 0), jobs.activeCount());
    try std.testing.expectEqual(@as(usize, 64), jobs.jobs.items.len);
    try std.testing.expectEqual(@as(u64, 1), jobs.jobs.items[0].id_num);
    try std.testing.expectEqual(@as(u64, 4), jobs.jobs.items[1].id_num);
    const recent = try run(l2, &jobs, &reg, "job", "{\"action\":\"tail\",\"job_id\":\"job_66\"}");
    try std.testing.expectEqualStrings("retained", recent.content);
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
        jobs.clearSessionTracking();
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
        jobs.clearSessionTracking();
        try std.testing.expectEqual(@as(usize, 0), jobs.jobs.items.len);
        try std.testing.expect(!jobs.killJobById(1));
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
        try std.testing.expectEqual(@as(u64, 2), jobs.jobs.items[0].id_num);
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

    const ej_root = (try buildApprovalPreviewJson(io, gpa, "bash", "{\"command\":\"touch x\",\"extra_write_roots\":[\"/\"]}")).?;
    defer gpa.free(ej_root);
    const ej_tmp = (try buildApprovalPreviewJson(io, gpa, "bash", "{\"command\":\"touch x\",\"extra_write_roots\":[\"/tmp/out\"]}")).?;
    defer gpa.free(ej_tmp);
    try std.testing.expect(!std.mem.eql(u8, ej_root, ej_tmp));
    try std.testing.expect(std.mem.indexOf(u8, ej_root, "[extra_write_roots: /]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ej_tmp, "[extra_write_roots: /tmp/out]") != null);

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

test "parseBashSandboxRequest and shared prefix/reason/hint formatters" {
    const gpa = std.testing.allocator;

    const req = try parseBashSandboxRequest(gpa, "{\"command\":\"rm -f x\",\"sandbox_unrestricted\":false,\"extra_write_roots\":[\"/tmp/a\",\"/var/tmp/b\"]}");
    defer freeBashSandboxRequest(gpa, req);
    try std.testing.expect(req.has_command);
    try std.testing.expectEqualStrings("rm -f x", req.command);
    try std.testing.expect(!req.sandbox_unrestricted);
    try std.testing.expect(!req.invalid_extra_roots);
    try std.testing.expectEqual(@as(usize, 2), req.extra_write_roots.len);

    var w_prev: std.Io.Writer.Allocating = .init(gpa);
    defer w_prev.deinit();
    try formatBashSandboxPrefix(&w_prev.writer, req, .preview_multiline);
    try std.testing.expectEqualStrings("[extra_write_roots: /tmp/a, /var/tmp/b]\n", w_prev.written());

    var w_sum: std.Io.Writer.Allocating = .init(gpa);
    defer w_sum.deinit();
    try formatBashSandboxPrefix(&w_sum.writer, req, .summary_inline);
    try std.testing.expectEqualStrings("[extra_write_roots: /tmp/a, /var/tmp/b] ", w_sum.written());

    const reason = try formatExtraWriteRootsReason(gpa, req.extra_write_roots);
    defer gpa.free(reason);
    try std.testing.expectEqualStrings("bash requested extra_write_roots: [/tmp/a, /var/tmp/b]", reason);

    const bad_req = try parseBashSandboxRequest(gpa, "{\"command\":\"echo x\",\"extra_write_roots\":[\"/ok\",\"relative/bad\"]}");
    defer freeBashSandboxRequest(gpa, bad_req);
    try std.testing.expect(bad_req.has_command);
    try std.testing.expect(bad_req.invalid_extra_roots);
    try std.testing.expectEqual(@as(usize, 0), bad_req.extra_write_roots.len);

    const hint = try formatSandboxDenialHint(gpa, .workspace_write, "sh: /tmp/x: Permission denied");
    defer gpa.free(hint);
    try std.testing.expect(std.mem.indexOf(u8, hint, "[sandbox_hint] Blocked by OS sandbox (scope=workspace_write)") != null);
    try std.testing.expectEqualStrings("", try formatSandboxDenialHint(gpa, null, "Permission denied"));
}

// ── Cross-Platform OS Sandbox Engine Implementation (§ 2 private) ──

fn formatSandboxDenialHint(
    alloc: std.mem.Allocator,
    sandbox_restricted: ?SandboxScope,
    output_text: []const u8,
) ![]const u8 {
    const sb_scope = sandbox_restricted orelse return "";
    if (std.mem.indexOf(u8, output_text, "Permission denied") != null or
        std.mem.indexOf(u8, output_text, "Operation not permitted") != null or
        std.mem.indexOf(u8, output_text, "Read-only file system") != null)
    {
        return try alloc.print(
            "\n[sandbox_hint] Blocked by OS sandbox (scope={s}). If writing outside the workspace is intended, retry with extra_write_roots or sandbox_unrestricted to request one-shot approval.",
            .{@tagName(sb_scope)},
        );
    }
    return "";
}

const sandbox_max_path_bytes: usize = 4096;
const sandbox_max_extra_roots: usize = 128;
const sandbox_max_policy_bytes: usize = 64 * 1024;
const landlock_create_ruleset_version_flag: usize = 1 << 0;
const landlock_rule_path_beneath: usize = 1;

const landlock_abi1_fs_mask: u64 =
    LandlockFsAccess.execute |
    LandlockFsAccess.write_file |
    LandlockFsAccess.read_file |
    LandlockFsAccess.read_dir |
    LandlockFsAccess.remove_dir |
    LandlockFsAccess.remove_file |
    LandlockFsAccess.make_char |
    LandlockFsAccess.make_dir |
    LandlockFsAccess.make_reg |
    LandlockFsAccess.make_sock |
    LandlockFsAccess.make_fifo |
    LandlockFsAccess.make_block |
    LandlockFsAccess.make_sym;

const landlock_abi2_fs_mask: u64 = landlock_abi1_fs_mask | LandlockFsAccess.refer;
const landlock_abi3_fs_mask: u64 = landlock_abi2_fs_mask | LandlockFsAccess.truncate;
const landlock_abi5_fs_mask: u64 = landlock_abi3_fs_mask | LandlockFsAccess.ioctl_dev;

fn landlockSupportedFsMaskImpl(abi: u32) u64 {
    return switch (abi) {
        0 => 0,
        1 => landlock_abi1_fs_mask,
        2 => landlock_abi2_fs_mask,
        3, 4 => landlock_abi3_fs_mask,
        else => landlock_abi5_fs_mask,
    };
}

fn landlockHandledFsMaskImpl(abi: u32) u64 {
    // Handle all read/execute/write/create/remove/refer/truncate bits up to the kernel ABI.
    // `ioctl_dev` is intentionally omitted from handled_access_fs so standard terminal/device
    // ioctls remain functional while filesystem content & namespace mutations stay strictly gated.
    return landlock_abi3_fs_mask & landlockSupportedFsMaskImpl(abi);
}

fn landlockReadOnlyFsMaskImpl(abi: u32) u64 {
    const ro = LandlockFsAccess.execute | LandlockFsAccess.read_file | LandlockFsAccess.read_dir;
    return ro & landlockHandledFsMaskImpl(abi);
}

fn landlockFileWriteFsMaskImpl(abi: u32) u64 {
    // Non-directory anchors (e.g. /dev/null or single extra files) may ONLY carry file rights;
    // passing directory-only bits causes the kernel to reject landlock_add_rule with EINVAL.
    const rw_file = LandlockFsAccess.read_file | LandlockFsAccess.write_file | LandlockFsAccess.truncate;
    return rw_file & landlockHandledFsMaskImpl(abi);
}

fn probeSandboxCapabilityImpl(io: std.Io) SandboxCapability {
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.syscall3(
            .landlock_create_ruleset,
            0,
            0,
            landlock_create_ruleset_version_flag,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                const abi: u32 = @intCast(rc);
                if (abi >= landlock_min_abi) {
                    return .{
                        .backend = .landlock,
                        .available = true,
                        .linux_landlock_abi = abi,
                        .reason = "",
                    };
                }
                return .{
                    .backend = .landlock,
                    .available = false,
                    .linux_landlock_abi = abi,
                    .reason = "linux landlock ABI < 3 (TRUNCATE enforcement unavailable)",
                };
            },
            .NOSYS => return .{
                .backend = .none,
                .available = false,
                .reason = "landlock syscall unsupported by kernel",
            },
            .OPNOTSUPP => return .{
                .backend = .none,
                .available = false,
                .reason = "landlock disabled by kernel LSM configuration",
            },
            .PERM, .ACCES => return .{
                .backend = .none,
                .available = false,
                .reason = "landlock blocked by security policy or seccomp",
            },
            else => return .{
                .backend = .none,
                .available = false,
                .reason = "landlock capability probe failed",
            },
        }
    } else if (comptime builtin.os.tag == .macos) {
        std.Io.Dir.accessAbsolute(io, "/usr/bin/sandbox-exec", .{ .execute = true }) catch {
            return .{
                .backend = .none,
                .available = false,
                .reason = "/usr/bin/sandbox-exec not found or not executable",
            };
        };
        return .{
            .backend = .seatbelt,
            .available = true,
            .reason = "",
        };
    } else {
        return .{
            .backend = .none,
            .available = false,
            .reason = "OS sandbox backend unsupported on this platform",
        };
    }
}

fn isValidSandboxPath(p: []const u8) bool {
    if (p.len == 0 or p.len > sandbox_max_path_bytes) return false;
    if (p[0] != '/') return false;
    for (p) |c| {
        if (c == 0 or c == '\r' or c == '\n') return false;
    }
    return true;
}

fn validateSandboxPolicyImpl(policy: SandboxPolicy) SandboxError!void {
    if (!isValidSandboxPath(policy.workspace_root)) return error.InvalidSandboxPolicy;
    if (policy.private_tmp_dir) |p| {
        if (!isValidSandboxPath(p)) return error.InvalidSandboxPolicy;
    }
    if (policy.private_cache_dir) |p| {
        if (!isValidSandboxPath(p)) return error.InvalidSandboxPolicy;
    }
    if (policy.extra_write_roots.len > sandbox_max_extra_roots) return error.InvalidSandboxPolicy;
    for (policy.extra_write_roots) |r| {
        if (!isValidSandboxPath(r)) return error.InvalidSandboxPolicy;
    }
}

fn isSafeSandboxLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > 128) return false;
    if (std.mem.eql(u8, label, ".") or std.mem.eql(u8, label, "..")) return false;
    for (label) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return true;
}

fn createPrivateDir0700(io: std.Io, abs_path: []const u8) !void {
    const mode_0700: std.Io.Dir.Permissions = .fromMode(0o700);
    _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, abs_path, mode_0700);
    var d = try std.Io.Dir.openDirAbsolute(io, abs_path, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, mode_0700);
}

fn canonicalizeExistingPath(io: std.Io, alloc: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    if (!isValidSandboxPath(abs_path)) return error.InvalidSandboxPolicy;
    const real_z = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs_path, alloc) catch {
        return error.InvalidSandboxPolicy;
    };
    defer alloc.free(real_z);
    if (!isValidSandboxPath(real_z)) return error.InvalidSandboxPolicy;
    if (comptime builtin.os.tag == .macos) {
        return canonicalizeMacosPathImpl(alloc, real_z);
    }
    return try alloc.dupe(u8, real_z);
}

fn ensureExistingDir(io: std.Io, abs_path: []const u8) SandboxError!void {
    var d = std.Io.Dir.openDirAbsolute(io, abs_path, .{}) catch return error.InvalidSandboxPolicy;
    d.close(io);
}

fn ensureExistingWorkspaceDir(io: std.Io, path: []const u8) SandboxError!void {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSandboxPolicy;
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return error.InvalidSandboxPolicy;
    d.close(io);
}

fn prepareSandboxDirsImpl(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_parent: []const u8,
    label: []const u8,
) !SandboxDirs {
    if (!isValidSandboxPath(base_parent) or !isSafeSandboxLabel(label)) {
        return error.InvalidSandboxPolicy;
    }

    const root_raw = try std.fs.path.join(alloc, &.{ base_parent, label });
    defer alloc.free(root_raw);
    const tmp_raw = try std.fs.path.join(alloc, &.{ root_raw, "tmp" });
    defer alloc.free(tmp_raw);
    const cache_raw = try std.fs.path.join(alloc, &.{ root_raw, "cache" });
    defer alloc.free(cache_raw);
    const zig_local_raw = try std.fs.path.join(alloc, &.{ cache_raw, "zig-local" });
    defer alloc.free(zig_local_raw);
    const zig_global_raw = try std.fs.path.join(alloc, &.{ cache_raw, "zig-global" });
    defer alloc.free(zig_global_raw);
    const xdg_raw = try std.fs.path.join(alloc, &.{ cache_raw, "xdg" });
    defer alloc.free(xdg_raw);

    try createPrivateDir0700(io, root_raw);
    try createPrivateDir0700(io, tmp_raw);
    try createPrivateDir0700(io, cache_raw);
    try createPrivateDir0700(io, zig_local_raw);
    try createPrivateDir0700(io, zig_global_raw);
    try createPrivateDir0700(io, xdg_raw);

    const root_dir = try canonicalizeExistingPath(io, alloc, root_raw);
    errdefer alloc.free(root_dir);
    const tmp_dir = try canonicalizeExistingPath(io, alloc, tmp_raw);
    errdefer alloc.free(tmp_dir);
    const cache_dir = try canonicalizeExistingPath(io, alloc, cache_raw);
    errdefer alloc.free(cache_dir);

    return .{
        .root_dir = root_dir,
        .tmp_dir = tmp_dir,
        .cache_dir = cache_dir,
    };
}

fn eqlIgnoreCaseAscii(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn startsWithIgnoreCaseAscii(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn endsWithIgnoreCaseAscii(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn isSensitiveEnvKeyImpl(key: []const u8) bool {
    const exact_keys = [_][]const u8{
        "OPENAI_API_KEY",
        "ZBIT_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "OPENROUTER_API_KEY",
        "DEEPSEEK_API_KEY",
        "GROQ_API_KEY",
        "MISTRAL_API_KEY",
        "XAI_API_KEY",
        "COHERE_API_KEY",
        "HF_TOKEN",
        "HUGGING_FACE_HUB_TOKEN",
        "GITHUB_TOKEN",
        "GH_TOKEN",
        "GITLAB_TOKEN",
        "NPM_TOKEN",
        "PYPI_TOKEN",
        "CARGO_REGISTRY_TOKEN",
        "DOCKER_PASSWORD",
        "SSH_AUTH_SOCK",
        "SSH_AGENT_PID",
        "GPG_AGENT_INFO",
        "LD_PRELOAD",
        "LD_AUDIT",
    };
    for (exact_keys) |k| {
        if (eqlIgnoreCaseAscii(key, k)) return true;
    }

    const prefixes = [_][]const u8{
        "AWS_",
        "DYLD_",
        "OPENAI_",
        "ANTHROPIC_",
        "AZURE_",
    };
    for (prefixes) |p| {
        if (startsWithIgnoreCaseAscii(key, p)) return true;
    }

    const suffixes = [_][]const u8{
        "_API_KEY",
        "_SECRET_KEY",
        "_ACCESS_TOKEN",
    };
    for (suffixes) |s| {
        if (endsWithIgnoreCaseAscii(key, s)) return true;
    }

    return false;
}

fn buildSanitizedChildEnvImpl(
    alloc: std.mem.Allocator,
    base_env: *const std.process.Environ.Map,
    policy: SandboxPolicy,
) !std.process.Environ.Map {
    var out: std.process.Environ.Map = .init(alloc);
    errdefer out.deinit();

    var it = base_env.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (isSensitiveEnvKeyImpl(k)) continue;
        try out.put(k, v);
    }

    if (policy.private_tmp_dir) |tmp| {
        try out.put("TMPDIR", tmp);
        try out.put("TMP", tmp);
        try out.put("TEMP", tmp);
    }

    if (policy.private_cache_dir) |cache| {
        const zig_local = try std.fs.path.join(alloc, &.{ cache, "zig-local" });
        defer alloc.free(zig_local);
        const zig_global = try std.fs.path.join(alloc, &.{ cache, "zig-global" });
        defer alloc.free(zig_global);
        const xdg_cache = try std.fs.path.join(alloc, &.{ cache, "xdg" });
        defer alloc.free(xdg_cache);

        try out.put("XDG_CACHE_HOME", xdg_cache);
        try out.put("ZIG_LOCAL_CACHE_DIR", zig_local);
        try out.put("ZIG_GLOBAL_CACHE_DIR", zig_global);
    }

    if (policy.scope == .read_only) {
        try out.put("GIT_OPTIONAL_LOCKS", "0");
    }

    return out;
}

fn canonicalizeMacosPathImpl(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (!isValidSandboxPath(path)) return error.InvalidSandboxPolicy;

    var trimmed = path;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }

    const aliases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "/tmp", .to = "/private/tmp" },
        .{ .from = "/var", .to = "/private/var" },
        .{ .from = "/etc", .to = "/private/etc" },
    };

    for (aliases) |alias| {
        if (std.mem.eql(u8, trimmed, alias.from)) {
            return try alloc.dupe(u8, alias.to);
        }
        if (trimmed.len > alias.from.len and
            std.mem.startsWith(u8, trimmed, alias.from) and
            trimmed[alias.from.len] == '/')
        {
            return try alloc.print("{s}{s}", .{ alias.to, trimmed[alias.from.len..] });
        }
    }

    return try alloc.dupe(u8, trimmed);
}

fn escapeSeatbeltStringImpl(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    for (raw) |c| {
        if (c == 0 or c == '\r' or c == '\n') return error.InvalidSandboxPolicy;
    }
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    for (raw) |c| {
        switch (c) {
            '\\', '"' => {
                try w.writer.writeByte('\\');
                try w.writer.writeByte(c);
            },
            else => try w.writer.writeByte(c),
        }
    }
    return try w.toOwnedSlice();
}

fn buildSeatbeltPlanImpl(alloc: std.mem.Allocator, policy: SandboxPolicy) !SeatbeltPlan {
    try validateSandboxPolicyImpl(policy);
    if (policy.scope == .unrestricted) return error.InvalidSandboxPolicy;

    var profile: std.Io.Writer.Allocating = .init(alloc);
    errdefer profile.deinit();

    var params: std.ArrayList([]u8) = .empty;
    errdefer {
        for (params.items) |p| alloc.free(p);
        params.deinit(alloc);
    }

    // Audited fixed SBPL profile: reads/exec allowed by default; ALL writes denied except
    // exact /dev/null and named runtime (param "...") subpaths passed via `-D KEY=VALUE`.
    try profile.writer.writeAll(
        "(version 1)\n" ++
            "(allow default)\n" ++
            "(deny file-write*)\n" ++
            "(allow file-write* (literal \"/dev/null\"))\n",
    );

    if (policy.scope == .workspace_write) {
        const ws = try canonicalizeMacosPathImpl(alloc, policy.workspace_root);
        defer alloc.free(ws);
        try params.append(alloc, try alloc.print("WORKSPACE={s}", .{ws}));
        try profile.writer.writeAll("(allow file-write* (subpath (param \"WORKSPACE\")))\n");
    }

    if (policy.private_tmp_dir) |tmp_raw| {
        const tmp = try canonicalizeMacosPathImpl(alloc, tmp_raw);
        defer alloc.free(tmp);
        try params.append(alloc, try alloc.print("TMPDIR={s}", .{tmp}));
        try profile.writer.writeAll("(allow file-write* (subpath (param \"TMPDIR\")))\n");
    }

    if (policy.private_cache_dir) |cache_raw| {
        const cache = try canonicalizeMacosPathImpl(alloc, cache_raw);
        defer alloc.free(cache);
        try params.append(alloc, try alloc.print("CACHEDIR={s}", .{cache}));
        try profile.writer.writeAll("(allow file-write* (subpath (param \"CACHEDIR\")))\n");
    }

    for (policy.extra_write_roots, 0..) |extra_raw, idx| {
        const extra = try canonicalizeMacosPathImpl(alloc, extra_raw);
        defer alloc.free(extra);
        try params.append(alloc, try alloc.print("EXTRA_{d}={s}", .{ idx, extra }));
        try profile.writer.print("(allow file-write* (subpath (param \"EXTRA_{d}\")))\n", .{idx});
    }

    const prof_slice = try profile.toOwnedSlice();
    errdefer alloc.free(prof_slice);
    const params_slice = try params.toOwnedSlice(alloc);
    return .{
        .profile = prof_slice,
        .params = params_slice,
    };
}

const SandboxWirePolicy = struct {
    version: u32 = 1,
    scope: []const u8,
    min_abi: u32 = landlock_min_abi,
    workspace_root: []const u8,
    private_tmp_dir: ?[]const u8 = null,
    private_cache_dir: ?[]const u8 = null,
    extra_write_roots: []const []const u8 = &.{},
};

fn serializeWirePolicyJson(alloc: std.mem.Allocator, policy: SandboxPolicy) ![]u8 {
    if (policy.scope == .unrestricted) return error.InvalidSandboxPolicy;
    const wire: SandboxWirePolicy = .{
        .version = 1,
        .scope = @tagName(policy.scope),
        .min_abi = landlock_min_abi,
        .workspace_root = policy.workspace_root,
        .private_tmp_dir = policy.private_tmp_dir,
        .private_cache_dir = policy.private_cache_dir,
        .extra_write_roots = policy.extra_write_roots,
    };
    const encoded = try std.json.Stringify.valueAlloc(alloc, wire, .{});
    if (encoded.len > sandbox_max_policy_bytes) {
        alloc.free(encoded);
        return error.InvalidSandboxPolicy;
    }
    return encoded;
}

fn spawnDirectShell(
    io: std.Io,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = "/bin/sh" } },
        .argv = &.{ "/bin/sh", "-c", command },
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = env_map,
        .pgid = 0,
        .stdin = opts.stdin,
        .stdout = opts.stdout,
        .stderr = opts.stderr,
    });
}

fn prepareSanitizedEnvOrMinimal(
    alloc: std.mem.Allocator,
    base_env: ?*const std.process.Environ.Map,
    policy: SandboxPolicy,
) !std.process.Environ.Map {
    if (base_env) |em| {
        return buildSanitizedChildEnvImpl(alloc, em, policy);
    }
    var minimal: std.process.Environ.Map = .init(alloc);
    defer minimal.deinit();
    try minimal.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return buildSanitizedChildEnvImpl(alloc, &minimal, policy);
}

fn spawnSandboxedShellImpl(
    io: std.Io,
    alloc: std.mem.Allocator,
    policy: SandboxPolicy,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: ?*const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidSandboxPolicy;
    if (cwd_path) |p| {
        if (!isValidSandboxPath(p)) return error.InvalidSandboxPolicy;
    }

    if (policy.enforcement == .off or policy.scope == .unrestricted) {
        var sanitized = try prepareSanitizedEnvOrMinimal(alloc, env_map, policy);
        defer sanitized.deinit();
        return spawnDirectShell(io, command, cwd_path, &sanitized, opts);
    }

    try validateSandboxPolicyImpl(policy);

    const cap = opts.capability_override orelse probeSandboxCapabilityImpl(io);
    if (!cap.available) return error.SandboxUnavailable;

    // Canonicalize all policy roots on the host before spawning so symlinked paths
    // (including macOS /tmp -> /private/tmp and /var -> /private/var) are enforced accurately.
    const ws_real = try canonicalizeExistingPath(io, alloc, policy.workspace_root);
    defer alloc.free(ws_real);
    try ensureExistingDir(io, ws_real);

    const tmp_real: ?[]u8 = if (policy.private_tmp_dir) |p| blk: {
        const r = try canonicalizeExistingPath(io, alloc, p);
        errdefer alloc.free(r);
        try ensureExistingDir(io, r);
        break :blk r;
    } else null;
    defer if (tmp_real) |p| alloc.free(p);

    const cache_real: ?[]u8 = if (policy.private_cache_dir) |p| blk: {
        const r = try canonicalizeExistingPath(io, alloc, p);
        errdefer alloc.free(r);
        try ensureExistingDir(io, r);
        break :blk r;
    } else null;
    defer if (cache_real) |p| alloc.free(p);

    var extra_reals: std.ArrayList([]u8) = .empty;
    defer {
        for (extra_reals.items) |r| alloc.free(r);
        extra_reals.deinit(alloc);
    }
    for (policy.extra_write_roots) |er| {
        try extra_reals.append(alloc, try canonicalizeExistingPath(io, alloc, er));
    }

    const extra_slices = try alloc.alloc([]const u8, extra_reals.items.len);
    defer alloc.free(extra_slices);
    for (extra_reals.items, 0..) |item, i| extra_slices[i] = item;

    const canon_policy: SandboxPolicy = .{
        .scope = policy.scope,
        .enforcement = policy.enforcement,
        .workspace_root = ws_real,
        .extra_write_roots = extra_slices,
        .private_tmp_dir = tmp_real,
        .private_cache_dir = cache_real,
    };

    var sanitized = try prepareSanitizedEnvOrMinimal(alloc, env_map, canon_policy);
    defer sanitized.deinit();

    if (comptime builtin.os.tag == .linux) {
        if (cap.backend != .landlock or cap.linux_landlock_abi < landlock_min_abi) {
            return error.SandboxUnavailable;
        }
        return spawnLinuxLandlockShell(io, alloc, canon_policy, command, cwd_path, &sanitized, opts);
    } else if (comptime builtin.os.tag == .macos) {
        if (cap.backend != .seatbelt) {
            return error.SandboxUnavailable;
        }
        return spawnMacosSeatbeltShell(io, alloc, canon_policy, command, cwd_path, &sanitized, opts);
    } else {
        return error.SandboxUnavailable;
    }
}

fn spawnMacosSeatbeltShell(
    io: std.Io,
    alloc: std.mem.Allocator,
    policy: SandboxPolicy,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    if (comptime builtin.os.tag != .macos) {
        return error.SandboxUnavailable;
    }

    var plan = try buildSeatbeltPlanImpl(alloc, policy);
    defer plan.deinit(alloc);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);

    try argv.append(alloc, "/usr/bin/sandbox-exec");
    try argv.append(alloc, "-p");
    try argv.append(alloc, plan.profile);
    for (plan.params) |param_kv| {
        try argv.append(alloc, "-D");
        try argv.append(alloc, param_kv);
    }
    try argv.append(alloc, "/bin/sh");
    try argv.append(alloc, "-c");
    try argv.append(alloc, command);

    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = "/usr/bin/sandbox-exec" } },
        .argv = argv.items,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = env_map,
        .pgid = 0,
        .stdin = opts.stdin,
        .stdout = opts.stdout,
        .stderr = opts.stderr,
    });
}

fn linuxPipeCloexec() SandboxError![2]std.posix.fd_t {
    if (comptime builtin.os.tag != .linux) return error.SandboxUnavailable;
    var fds: [2]std.os.linux.fd_t = undefined;
    const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (std.os.linux.errno(rc) != .SUCCESS) return error.SandboxSetupFailed;
    return fds;
}

fn linuxCloseFd(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag != .linux) return;
    if (fd >= 0) _ = std.os.linux.close(fd);
}

fn linuxWriteAllFd(fd: std.posix.fd_t, data: []const u8) bool {
    if (comptime builtin.os.tag != .linux) return false;
    var off: usize = 0;
    while (off < data.len) {
        const rc = std.os.linux.write(fd, data.ptr + off, data.len - off);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                off += rc;
            },
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn linuxReadUpToFd(fd: std.posix.fd_t, out_buf: []u8) usize {
    if (comptime builtin.os.tag != .linux) return 0;
    var total: usize = 0;
    while (total < out_buf.len) {
        const rc = std.os.linux.read(fd, out_buf.ptr + total, out_buf.len - total);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                total += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    return total;
}

fn linuxCreatePolicyMemfd(data: []const u8) ?std.posix.fd_t {
    if (comptime builtin.os.tag != .linux) return null;
    const rc = std.os.linux.memfd_create("zbit-sandbox-policy", std.os.linux.MFD.CLOEXEC);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    const fd: std.posix.fd_t = @intCast(rc);
    if (!linuxWriteAllFd(fd, data)) {
        linuxCloseFd(fd);
        return null;
    }
    const seek_rc = std.os.linux.lseek(fd, 0, std.os.linux.SEEK.SET);
    if (std.os.linux.errno(seek_rc) != .SUCCESS) {
        linuxCloseFd(fd);
        return null;
    }
    return fd;
}

fn linuxSocketPairCloexec() SandboxError![2]std.posix.fd_t {
    if (comptime builtin.os.tag != .linux) return error.SandboxUnavailable;
    var fds: [2]std.os.linux.fd_t = undefined;
    const rc = std.os.linux.socketpair(
        std.os.linux.AF.UNIX,
        std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC,
        0,
        &fds,
    );
    if (std.os.linux.errno(rc) != .SUCCESS) return error.SandboxSetupFailed;
    return fds;
}

fn linuxSendAllNoSigpipe(fd: std.posix.fd_t, data: []const u8) bool {
    if (comptime builtin.os.tag != .linux) return false;
    var off: usize = 0;
    while (off < data.len) {
        const rc = std.os.linux.sendto(
            fd,
            data.ptr + off,
            data.len - off,
            std.os.linux.MSG.NOSIGNAL,
            null,
            0,
        );
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                off += rc;
            },
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

fn spawnLinuxLandlockShell(
    io: std.Io,
    alloc: std.mem.Allocator,
    policy: SandboxPolicy,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    if (comptime builtin.os.tag != .linux) {
        return error.SandboxUnavailable;
    }

    const wire_json = try serializeWirePolicyJson(alloc, policy);
    defer alloc.free(wire_json);

    // Prefer memfd_create (pre-populated before spawn -> zero SIGPIPE, zero buffer deadlock).
    // Fall back to AF_UNIX socketpair with MSG_NOSIGNAL if memfd_create is blocked by seccomp.
    var policy_child_fd: std.posix.fd_t = -1;
    var policy_parent_fd: std.posix.fd_t = -1;
    errdefer {
        linuxCloseFd(policy_child_fd);
        linuxCloseFd(policy_parent_fd);
    }
    if (linuxCreatePolicyMemfd(wire_json)) |mfd| {
        policy_child_fd = mfd;
    } else {
        const sp = try linuxSocketPairCloexec();
        policy_child_fd = sp[0];
        policy_parent_fd = sp[1];
    }

    var err_pipe = try linuxPipeCloexec();
    errdefer {
        linuxCloseFd(err_pipe[0]);
        linuxCloseFd(err_pipe[1]);
    }

    var self_exe_file: ?std.Io.File = null;
    defer if (self_exe_file) |f| f.close(io);
    var fallback_exe_path: ?[:0]u8 = null;
    defer if (fallback_exe_path) |p| alloc.free(p);

    const exe_spec: std.process.ReplaceOptions.Exe = if (opts.launcher_exe_path) |explicit_path| blk: {
        if (!isValidSandboxPath(explicit_path)) return error.InvalidSandboxPolicy;
        break :blk .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = explicit_path } };
    } else if (comptime builtin.is_test) blk: {
        // Never self-reexec the Zig unit-test runner binary; locate the built `zbit` executable.
        const built_bin = std.Io.Dir.cwd().realPathFileAlloc(io, "zig-out/bin/zbit", alloc) catch {
            return error.SandboxUnavailable;
        };
        fallback_exe_path = built_bin;
        break :blk .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = built_bin } };
    } else blk: {
        if (std.process.openExecutable(io, .{})) |f| {
            self_exe_file = f;
            break :blk .{ .file = f };
        } else |_| {
            const p = std.process.executablePathAlloc(io, alloc) catch return error.SandboxSetupFailed;
            fallback_exe_path = p;
            break :blk .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = p } };
        }
    };

    var pfd_buf: [24]u8 = undefined;
    var efd_buf: [24]u8 = undefined;
    const pfd_str = std.fmt.bufPrint(&pfd_buf, "{d}", .{policy_child_fd}) catch unreachable;
    const efd_str = std.fmt.bufPrint(&efd_buf, "{d}", .{err_pipe[1]}) catch unreachable;

    const argv = [_][]const u8{
        "zbit",
        "--internal-sandbox",
        "--policy-fd",
        pfd_str,
        "--err-fd",
        efd_str,
        "--",
        "/bin/sh",
        "-c",
        command,
    };

    const inherit_files = [_]std.Io.File{
        .{ .handle = policy_child_fd, .flags = .{ .nonblocking = false } },
        .{ .handle = err_pipe[1], .flags = .{ .nonblocking = false } },
    };

    var child = try std.process.spawn(io, .{
        .exe = exe_spec,
        .argv = &argv,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = env_map,
        .pgid = 0,
        .stdin = opts.stdin,
        .stdout = opts.stdout,
        .stderr = opts.stderr,
        .inherit_files = &inherit_files,
    });

    // Parent immediately closes child ends of policy channel and error pipe.
    linuxCloseFd(policy_child_fd);
    policy_child_fd = -1;
    linuxCloseFd(err_pipe[1]);
    err_pipe[1] = -1;

    var policy_sent_ok = true;
    if (policy_parent_fd >= 0) {
        policy_sent_ok = linuxSendAllNoSigpipe(policy_parent_fd, wire_json);
        linuxCloseFd(policy_parent_fd);
        policy_parent_fd = -1;
    }

    // Wait for either CLOEXEC EOF (execve succeeded) or structured launcher error payload.
    var err_buf: [512]u8 = undefined;
    const err_n = linuxReadUpToFd(err_pipe[0], &err_buf);
    linuxCloseFd(err_pipe[0]);
    err_pipe[0] = -1;

    if (err_n > 0) {
        if (child.id) |pid| killProcessGroup(io, pid);
        _ = child.wait(io) catch {};
        const msg = err_buf[0..err_n];
        if (std.mem.startsWith(u8, msg, "UNAVAILABLE:")) return error.SandboxUnavailable;
        if (std.mem.startsWith(u8, msg, "INVALID_POLICY:")) return error.InvalidSandboxPolicy;
        return error.SandboxSetupFailed;
    }

    if (!policy_sent_ok) {
        if (child.id) |pid| killProcessGroup(io, pid);
        _ = child.wait(io) catch {};
        return error.SandboxSetupFailed;
    }

    return child;
}

fn launcherReportError(err_fd: ?std.posix.fd_t, comptime tag: []const u8, detail: []const u8) u8 {
    if (comptime builtin.os.tag == .linux) {
        var buf: [384]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}:{s}\n", .{ tag, detail }) catch "SETUP:error\n";
        const target_fd: std.posix.fd_t = err_fd orelse 2;
        _ = linuxWriteAllFd(target_fd, line);
        if (err_fd) |fd| linuxCloseFd(fd);
    }
    return sandbox_launcher_exit_code;
}

fn setFdCloexecLinux(fd: std.posix.fd_t) bool {
    if (comptime builtin.os.tag != .linux) return false;
    const rc = std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(u32, std.posix.FD_CLOEXEC));
    return std.posix.errno(rc) == .SUCCESS;
}

fn markExtraFdsCloexecLinux(err_fd: ?std.posix.fd_t) void {
    if (comptime builtin.os.tag != .linux) return;
    const rc = std.os.linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = true });
    if (std.os.linux.errno(rc) == .SUCCESS) return;
    // Fallback if close_range is unavailable or blocked: ensure err_fd itself is CLOEXEC.
    if (err_fd) |fd| _ = setFdCloexecLinux(fd);
}

fn addLandlockRuleForPathLinux(
    alloc: std.mem.Allocator,
    ruleset_fd: std.os.linux.fd_t,
    path: []const u8,
    dir_access: u64,
    file_access: u64,
    require_dir: bool,
) !void {
    if (comptime builtin.os.tag != .linux) return error.SandboxUnavailable;
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);

    var open_rc = std.os.linux.openat(
        std.os.linux.AT.FDCWD,
        path_z.ptr,
        .{ .PATH = true, .CLOEXEC = true, .DIRECTORY = true },
        0,
    );
    var is_dir = true;
    switch (std.os.linux.errno(open_rc)) {
        .SUCCESS => {},
        .NOTDIR => {
            if (require_dir) return error.InvalidSandboxPolicy;
            is_dir = false;
            open_rc = std.os.linux.openat(
                std.os.linux.AT.FDCWD,
                path_z.ptr,
                .{ .PATH = true, .CLOEXEC = true },
                0,
            );
            if (std.os.linux.errno(open_rc) != .SUCCESS) return error.SandboxSetupFailed;
        },
        else => return error.SandboxSetupFailed,
    }
    const anchor_fd: std.os.linux.fd_t = @intCast(open_rc);
    defer _ = std.os.linux.close(anchor_fd);

    const rule: LandlockPathBeneathAttr = .{
        .allowed_access = if (is_dir) dir_access else file_access,
        .parent_fd = anchor_fd,
    };
    const add_rc = std.os.linux.syscall4(
        .landlock_add_rule,
        @as(usize, @intCast(ruleset_fd)),
        landlock_rule_path_beneath,
        @intFromPtr(&rule),
        0,
    );
    if (std.os.linux.errno(add_rc) != .SUCCESS) return error.SandboxSetupFailed;
}

fn runInternalSandboxLauncherImpl(
    io: std.Io,
    gpa: std.mem.Allocator,
    args: []const []const u8,
    env_map: *const std.process.Environ.Map,
) u8 {
    if (comptime builtin.os.tag != .linux) {
        return sandbox_launcher_exit_code;
    }

    var policy_fd: ?std.posix.fd_t = null;
    var err_fd: ?std.posix.fd_t = null;
    var sep_idx: ?usize = null;

    // Pre-scan for --err-fd so even early argument validation errors report on the error channel.
    {
        var k: usize = 0;
        while (k < args.len) : (k += 1) {
            if (std.mem.eql(u8, args[k], "--")) break;
            if (std.mem.eql(u8, args[k], "--err-fd") and k + 1 < args.len) {
                if (std.fmt.parseInt(std.posix.fd_t, args[k + 1], 10)) |parsed_fd| {
                    if (parsed_fd >= 3) {
                        err_fd = parsed_fd;
                        _ = setFdCloexecLinux(parsed_fd);
                    }
                } else |_| {}
                k += 1;
            }
        }
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            sep_idx = i;
            break;
        } else if (std.mem.eql(u8, arg, "--policy-fd")) {
            if (policy_fd != null or i + 1 >= args.len) {
                return launcherReportError(err_fd, "INVALID_POLICY", "duplicate_or_missing_policy_fd");
            }
            i += 1;
            const parsed_fd = std.fmt.parseInt(std.posix.fd_t, args[i], 10) catch {
                return launcherReportError(err_fd, "INVALID_POLICY", "invalid_policy_fd");
            };
            if (parsed_fd < 3) {
                return launcherReportError(err_fd, "INVALID_POLICY", "reserved_policy_fd");
            }
            policy_fd = parsed_fd;
            _ = setFdCloexecLinux(parsed_fd);
        } else if (std.mem.eql(u8, arg, "--err-fd")) {
            if (i + 1 >= args.len) {
                return launcherReportError(err_fd, "INVALID_POLICY", "missing_err_fd");
            }
            i += 1;
            const parsed_fd = std.fmt.parseInt(std.posix.fd_t, args[i], 10) catch {
                return launcherReportError(err_fd, "INVALID_POLICY", "invalid_err_fd");
            };
            if (parsed_fd < 3) {
                return launcherReportError(err_fd, "INVALID_POLICY", "reserved_err_fd");
            }
            if (err_fd != null and err_fd.? != parsed_fd) {
                return launcherReportError(err_fd, "INVALID_POLICY", "duplicate_err_fd");
            }
            err_fd = parsed_fd;
            _ = setFdCloexecLinux(parsed_fd);
        } else {
            return launcherReportError(err_fd, "INVALID_POLICY", "unknown_launcher_flag");
        }
    }

    const pfd = policy_fd orelse return launcherReportError(err_fd, "INVALID_POLICY", "missing_policy_fd");
    if (err_fd) |efd| {
        if (efd == pfd) return launcherReportError(err_fd, "INVALID_POLICY", "overlapping_fds");
    }
    const sep = sep_idx orelse {
        linuxCloseFd(pfd);
        return launcherReportError(err_fd, "INVALID_POLICY", "missing_argv_separator");
    };
    const target_argv = args[sep + 1 ..];
    if (target_argv.len == 0 or !isValidSandboxPath(target_argv[0])) {
        linuxCloseFd(pfd);
        return launcherReportError(err_fd, "INVALID_POLICY", "invalid_target_executable");
    }
    for (target_argv) |t_arg| {
        if (std.mem.indexOfScalar(u8, t_arg, 0) != null) {
            linuxCloseFd(pfd);
            return launcherReportError(err_fd, "INVALID_POLICY", "nul_in_target_argv");
        }
    }

    // Read full policy payload from policy_fd (bounded) and close policy_fd immediately.
    var raw_policy: std.ArrayList(u8) = .empty;
    defer raw_policy.deinit(gpa);
    {
        defer linuxCloseFd(pfd);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const rc = std.os.linux.read(pfd, &chunk, chunk.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    if (raw_policy.items.len + rc > sandbox_max_policy_bytes) {
                        return launcherReportError(err_fd, "INVALID_POLICY", "policy_too_large");
                    }
                    raw_policy.appendSlice(gpa, chunk[0..rc]) catch {
                        return launcherReportError(err_fd, "SETUP", "oom");
                    };
                },
                .INTR => continue,
                else => return launcherReportError(err_fd, "INVALID_POLICY", "policy_read_failed"),
            }
        }
    }

    if (raw_policy.items.len == 0) {
        return launcherReportError(err_fd, "INVALID_POLICY", "empty_policy");
    }

    const parsed = std.json.parseFromSlice(SandboxWirePolicy, gpa, raw_policy.items, .{
        .ignore_unknown_fields = false,
    }) catch {
        return launcherReportError(err_fd, "INVALID_POLICY", "malformed_policy_json");
    };
    defer parsed.deinit();
    const wire = parsed.value;

    if (wire.version != 1) {
        return launcherReportError(err_fd, "INVALID_POLICY", "unsupported_policy_version");
    }
    if (wire.min_abi < landlock_min_abi) {
        return launcherReportError(err_fd, "INVALID_POLICY", "min_abi_below_3");
    }

    const scope: SandboxScope = if (std.mem.eql(u8, wire.scope, "read_only"))
        .read_only
    else if (std.mem.eql(u8, wire.scope, "workspace_write"))
        .workspace_write
    else
        return launcherReportError(err_fd, "INVALID_POLICY", "forbidden_or_unknown_scope");

    const policy: SandboxPolicy = .{
        .scope = scope,
        .enforcement = .strict,
        .workspace_root = wire.workspace_root,
        .extra_write_roots = wire.extra_write_roots,
        .private_tmp_dir = wire.private_tmp_dir,
        .private_cache_dir = wire.private_cache_dir,
    };
    validateSandboxPolicyImpl(policy) catch {
        return launcherReportError(err_fd, "INVALID_POLICY", "invalid_policy_paths");
    };

    // Verify kernel Landlock ABI >= max(3, wire.min_abi).
    const cap = probeSandboxCapabilityImpl(io);
    if (!cap.available or cap.backend != .landlock or cap.linux_landlock_abi < wire.min_abi) {
        return launcherReportError(err_fd, "UNAVAILABLE", "landlock_abi_insufficient");
    }

    // Install PR_SET_NO_NEW_PRIVS (required before landlock_restrict_self).
    const prctl_rc = std.os.linux.prctl(
        @backingInt(std.os.linux.PR.SET_NO_NEW_PRIVS),
        1,
        0,
        0,
        0,
    );
    if (std.os.linux.errno(prctl_rc) != .SUCCESS) {
        return launcherReportError(err_fd, "SETUP", "prctl_no_new_privs_failed");
    }

    const handled = landlockHandledFsMaskImpl(cap.linux_landlock_abi);
    const ro_mask = landlockReadOnlyFsMaskImpl(cap.linux_landlock_abi);
    const file_rw_mask = landlockFileWriteFsMaskImpl(cap.linux_landlock_abi);

    var ruleset_attr: LandlockRulesetAttr = .{ .handled_access_fs = handled };
    const ruleset_rc = std.os.linux.syscall3(
        .landlock_create_ruleset,
        @intFromPtr(&ruleset_attr),
        @sizeOf(LandlockRulesetAttr),
        0,
    );
    if (std.os.linux.errno(ruleset_rc) != .SUCCESS) {
        return launcherReportError(err_fd, "SETUP", "landlock_create_ruleset_failed");
    }
    const ruleset_fd: std.os.linux.fd_t = @intCast(ruleset_rc);
    _ = setFdCloexecLinux(ruleset_fd);

    // 1. Read-only + execute on `/`.
    addLandlockRuleForPathLinux(gpa, ruleset_fd, "/", ro_mask, ro_mask, true) catch {
        linuxCloseFd(ruleset_fd);
        return launcherReportError(err_fd, "SETUP", "root_rule_failed");
    };

    // 2. Exact `/dev/null` file write exception.
    addLandlockRuleForPathLinux(gpa, ruleset_fd, "/dev/null", file_rw_mask, file_rw_mask, false) catch {
        linuxCloseFd(ruleset_fd);
        return launcherReportError(err_fd, "SETUP", "dev_null_rule_failed");
    };

    // 3. Workspace write root (only under workspace_write; read_only denies workspace writes).
    if (policy.scope == .workspace_write) {
        const ws_canon = canonicalizeExistingPath(io, gpa, policy.workspace_root) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "workspace_canonicalize_failed");
        };
        defer gpa.free(ws_canon);
        addLandlockRuleForPathLinux(gpa, ruleset_fd, ws_canon, handled, file_rw_mask, true) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "SETUP", "workspace_rule_failed");
        };
    } else {
        // Still validate workspace_root exists as a directory even in read_only mode.
        const ws_canon = canonicalizeExistingPath(io, gpa, policy.workspace_root) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "workspace_canonicalize_failed");
        };
        defer gpa.free(ws_canon);
        ensureExistingDir(io, ws_canon) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "workspace_not_dir");
        };
    }

    // 4. Private TMPDIR & cache roots.
    if (policy.private_tmp_dir) |tmp_p| {
        const tmp_canon = canonicalizeExistingPath(io, gpa, tmp_p) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "tmp_canonicalize_failed");
        };
        defer gpa.free(tmp_canon);
        addLandlockRuleForPathLinux(gpa, ruleset_fd, tmp_canon, handled, file_rw_mask, true) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "SETUP", "tmp_rule_failed");
        };
    }
    if (policy.private_cache_dir) |cache_p| {
        const cache_canon = canonicalizeExistingPath(io, gpa, cache_p) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "cache_canonicalize_failed");
        };
        defer gpa.free(cache_canon);
        addLandlockRuleForPathLinux(gpa, ruleset_fd, cache_canon, handled, file_rw_mask, true) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "SETUP", "cache_rule_failed");
        };
    }

    // 5. Extra write roots (directories or individual files).
    for (policy.extra_write_roots) |extra_p| {
        const extra_canon = canonicalizeExistingPath(io, gpa, extra_p) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "INVALID_POLICY", "extra_root_canonicalize_failed");
        };
        defer gpa.free(extra_canon);
        addLandlockRuleForPathLinux(gpa, ruleset_fd, extra_canon, handled, file_rw_mask, false) catch {
            linuxCloseFd(ruleset_fd);
            return launcherReportError(err_fd, "SETUP", "extra_root_rule_failed");
        };
    }

    // 6. Enforce Landlock on current process and close ruleset fd.
    const restrict_rc = std.os.linux.syscall2(
        .landlock_restrict_self,
        @as(usize, @intCast(ruleset_fd)),
        0,
    );
    linuxCloseFd(ruleset_fd);
    if (std.os.linux.errno(restrict_rc) != .SUCCESS) {
        return launcherReportError(err_fd, "SETUP", "landlock_restrict_self_failed");
    }

    // Defense-in-depth: sanitize child environment inside the launcher as well so even direct
    // `--internal-sandbox` invocations strip sensitive provider/credential environment variables.
    var sanitized_env = buildSanitizedChildEnvImpl(gpa, env_map, policy) catch {
        return launcherReportError(err_fd, "SETUP", "env_sanitize_failed");
    };
    defer sanitized_env.deinit();

    // Ensure all FDs >= 3 (including err_fd and any unexpected inherited FDs) are CLOEXEC
    // so `execve` atomically closes them and signals setup success to the parent.
    markExtraFdsCloexecLinux(err_fd);

    const exec_err = std.process.replace(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = target_argv[0] } },
        .argv = target_argv,
        .environ_map = &sanitized_env,
    });
    return launcherReportError(err_fd, "SETUP", @errorName(exec_err));
}

test "sandbox: Landlock ABI struct layout and ABI 1/2/3/5/8 access masks" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(LandlockRulesetAttr));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(LandlockPathBeneathAttr));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LandlockPathBeneathAttr, "allowed_access"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(LandlockPathBeneathAttr, "parent_fd"));

    try std.testing.expectEqual(@as(u64, 0), landlockSupportedFsMask(0));

    const abi1 = landlockSupportedFsMask(1);
    try std.testing.expect((abi1 & LandlockFsAccess.write_file) != 0);
    try std.testing.expect((abi1 & LandlockFsAccess.refer) == 0);
    try std.testing.expect((abi1 & LandlockFsAccess.truncate) == 0);
    try std.testing.expect((abi1 & LandlockFsAccess.ioctl_dev) == 0);

    const abi2 = landlockSupportedFsMask(2);
    try std.testing.expect((abi2 & LandlockFsAccess.refer) != 0);
    try std.testing.expect((abi2 & LandlockFsAccess.truncate) == 0);

    const abi3 = landlockSupportedFsMask(3);
    try std.testing.expect((abi3 & LandlockFsAccess.refer) != 0);
    try std.testing.expect((abi3 & LandlockFsAccess.truncate) != 0);
    try std.testing.expect((abi3 & LandlockFsAccess.ioctl_dev) == 0);

    const abi5 = landlockSupportedFsMask(5);
    const abi8 = landlockSupportedFsMask(8);
    try std.testing.expect((abi5 & LandlockFsAccess.ioctl_dev) != 0);
    try std.testing.expectEqual(abi5, abi8);

    // Handled mask includes TRUNCATE & REFER at ABI >= 3, omits directory bits from file-only mask.
    const handled8 = landlockHandledFsMask(8);
    try std.testing.expect((handled8 & LandlockFsAccess.truncate) != 0);
    try std.testing.expect((handled8 & LandlockFsAccess.refer) != 0);
    try std.testing.expect((handled8 & LandlockFsAccess.ioctl_dev) == 0);

    const ro8 = landlockReadOnlyFsMask(8);
    try std.testing.expect((ro8 & LandlockFsAccess.read_file) != 0);
    try std.testing.expect((ro8 & LandlockFsAccess.read_dir) != 0);
    try std.testing.expect((ro8 & LandlockFsAccess.execute) != 0);
    try std.testing.expect((ro8 & LandlockFsAccess.write_file) == 0);
    try std.testing.expect((ro8 & LandlockFsAccess.truncate) == 0);

    const file_rw = landlockFileWriteFsMask(8);
    try std.testing.expect((file_rw & LandlockFsAccess.write_file) != 0);
    try std.testing.expect((file_rw & LandlockFsAccess.truncate) != 0);
    try std.testing.expect((file_rw & LandlockFsAccess.read_dir) == 0);
    try std.testing.expect((file_rw & LandlockFsAccess.make_reg) == 0);
    try std.testing.expect((file_rw & LandlockFsAccess.refer) == 0);
}

test "sandbox: macOS Seatbelt profile rendering, canonicalization, and injection resistance" {
    const gpa = std.testing.allocator;

    // Canonicalize /tmp -> /private/tmp, /var -> /private/var, strip trailing slash.
    const c_tmp = try canonicalizeMacosPath(gpa, "/tmp/zbit-ws/");
    defer gpa.free(c_tmp);
    try std.testing.expectEqualStrings("/private/tmp/zbit-ws", c_tmp);

    const c_var = try canonicalizeMacosPath(gpa, "/var/folders/ab/cd");
    defer gpa.free(c_var);
    try std.testing.expectEqualStrings("/private/var/folders/ab/cd", c_var);

    // Escaping handles spaces, quotes, backslashes, and rejects NUL/newlines.
    const esc = try escapeSeatbeltString(gpa, "/Users/dev/dir \"quoted\" \\ name");
    defer gpa.free(esc);
    try std.testing.expectEqualStrings("/Users/dev/dir \\\"quoted\\\" \\\\ name", esc);
    try std.testing.expectError(error.InvalidSandboxPolicy, escapeSeatbeltString(gpa, "/tmp/bad\x00path"));
    try std.testing.expectError(error.InvalidSandboxPolicy, escapeSeatbeltString(gpa, "/tmp/bad\n(allow file-write*)"));
    try std.testing.expectError(error.InvalidSandboxPolicy, canonicalizeMacosPath(gpa, "relative/path"));
    try std.testing.expectError(error.InvalidSandboxPolicy, canonicalizeMacosPath(gpa, "/tmp/has\x00nul"));

    // Workspace write plan uses parameterized (param "...") only — never interpolates path bytes.
    const ws_tricky = "/tmp/ws with spaces & \"quotes\" (allow file-write*)";
    var plan = try buildSeatbeltPlan(gpa, .{
        .scope = .workspace_write,
        .enforcement = .strict,
        .workspace_root = ws_tricky,
        .private_tmp_dir = "/var/folders/sandbox/tmp",
        .private_cache_dir = "/tmp/sandbox/cache",
        .extra_write_roots = &.{"/tmp/extra out"},
    });
    defer plan.deinit(gpa);

    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(deny file-write*)") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(allow file-write* (literal \"/dev/null\"))") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(allow file-write* (subpath (param \"WORKSPACE\")))") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(allow file-write* (subpath (param \"TMPDIR\")))") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(allow file-write* (subpath (param \"CACHEDIR\")))") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "(allow file-write* (subpath (param \"EXTRA_0\")))") != null);
    // Crucial: raw path content MUST NOT appear inside SBPL profile source.
    try std.testing.expect(std.mem.indexOf(u8, plan.profile, "ws with spaces") == null);
    try std.testing.expectEqual(@as(usize, 4), plan.params.len);
    try std.testing.expectEqualStrings("WORKSPACE=/private/tmp/ws with spaces & \"quotes\" (allow file-write*)", plan.params[0]);
    try std.testing.expectEqualStrings("TMPDIR=/private/var/folders/sandbox/tmp", plan.params[1]);
    try std.testing.expectEqualStrings("CACHEDIR=/private/tmp/sandbox/cache", plan.params[2]);
    try std.testing.expectEqualStrings("EXTRA_0=/private/tmp/extra out", plan.params[3]);

    // read_only plan denies workspace writes (no WORKSPACE allow rule).
    var ro_plan = try buildSeatbeltPlan(gpa, .{
        .scope = .read_only,
        .enforcement = .strict,
        .workspace_root = "/tmp/ro-ws",
    });
    defer ro_plan.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, ro_plan.profile, "WORKSPACE") == null);
    try std.testing.expectEqual(@as(usize, 0), ro_plan.params.len);
}

test "sandbox: environment filtering strips secrets and configures private tmp/cache" {
    const gpa = std.testing.allocator;
    var base: std.process.Environ.Map = .init(gpa);
    defer base.deinit();

    try base.put("PATH", "/usr/bin:/bin");
    try base.put("HOME", "/home/dev");
    try base.put("OPENAI_API_KEY", "sk-canary-openai");
    try base.put("ZBIT_API_KEY", "zbit-canary-secret");
    try base.put("ANTHROPIC_API_KEY", "sk-ant-canary");
    try base.put("AWS_SECRET_ACCESS_KEY", "aws-secret");
    try base.put("AWS_SESSION_TOKEN", "aws-tok");
    try base.put("SSH_AUTH_SOCK", "/tmp/ssh-agent.sock");
    try base.put("LD_PRELOAD", "/tmp/evil.so");
    try base.put("DYLD_INSERT_LIBRARIES", "/tmp/evil.dylib");
    try base.put("CUSTOM_SERVICE_API_KEY", "custom-canary");

    var filtered = try buildSanitizedChildEnv(gpa, &base, .{
        .scope = .read_only,
        .enforcement = .strict,
        .workspace_root = "/tmp/ws",
        .private_tmp_dir = "/tmp/sb/tmp",
        .private_cache_dir = "/tmp/sb/cache",
    });
    defer filtered.deinit();

    try std.testing.expectEqualStrings("/usr/bin:/bin", filtered.get("PATH").?);
    try std.testing.expectEqualStrings("/home/dev", filtered.get("HOME").?);
    try std.testing.expect(filtered.get("OPENAI_API_KEY") == null);
    try std.testing.expect(filtered.get("ZBIT_API_KEY") == null);
    try std.testing.expect(filtered.get("ANTHROPIC_API_KEY") == null);
    try std.testing.expect(filtered.get("AWS_SECRET_ACCESS_KEY") == null);
    try std.testing.expect(filtered.get("AWS_SESSION_TOKEN") == null);
    try std.testing.expect(filtered.get("SSH_AUTH_SOCK") == null);
    try std.testing.expect(filtered.get("LD_PRELOAD") == null);
    try std.testing.expect(filtered.get("DYLD_INSERT_LIBRARIES") == null);
    try std.testing.expect(filtered.get("CUSTOM_SERVICE_API_KEY") == null);

    try std.testing.expectEqualStrings("/tmp/sb/tmp", filtered.get("TMPDIR").?);
    try std.testing.expectEqualStrings("/tmp/sb/tmp", filtered.get("TMP").?);
    try std.testing.expectEqualStrings("/tmp/sb/tmp", filtered.get("TEMP").?);
    try std.testing.expectEqualStrings("/tmp/sb/cache/xdg", filtered.get("XDG_CACHE_HOME").?);
    try std.testing.expectEqualStrings("/tmp/sb/cache/zig-local", filtered.get("ZIG_LOCAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("/tmp/sb/cache/zig-global", filtered.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("0", filtered.get("GIT_OPTIONAL_LOCKS").?);
}

test "sandbox: strict and auto fail closed when unavailable; off runs with filtered env; 0700 dirs" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base_rel);
    const base_abs_z = try std.Io.Dir.cwd().realPathFileAlloc(io, base_rel, gpa);
    defer gpa.free(base_abs_z);

    var sb_dirs = try prepareSandboxDirs(io, gpa, base_abs_z, "unit-sb-1");
    defer sb_dirs.deinit(gpa);

    const st_tmp = try std.Io.Dir.cwd().statFile(io, sb_dirs.tmp_dir, .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, st_tmp.kind);
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(st_tmp.permissions.toMode())) & 0o777);

    const unavail: SandboxCapability = .{
        .backend = .landlock,
        .available = false,
        .linux_landlock_abi = 2,
        .reason = "ABI 2 < 3",
    };

    // Both `strict` and `auto` MUST fail closed with SandboxUnavailable (never silent bypass).
    try std.testing.expectError(error.SandboxUnavailable, spawnSandboxedShell(
        io,
        gpa,
        .{
            .scope = .workspace_write,
            .enforcement = .strict,
            .workspace_root = base_abs_z,
        },
        "echo should-not-run",
        base_abs_z,
        null,
        .{ .capability_override = unavail },
    ));
    try std.testing.expectError(error.SandboxUnavailable, spawnSandboxedShell(
        io,
        gpa,
        .{
            .scope = .workspace_write,
            .enforcement = .auto,
            .workspace_root = base_abs_z,
        },
        "echo should-not-run",
        base_abs_z,
        null,
        .{ .capability_override = unavail },
    ));

    // Invalid policy (relative path / embedded NUL) rejected immediately.
    try std.testing.expectError(error.InvalidSandboxPolicy, spawnSandboxedShell(
        io,
        gpa,
        .{
            .scope = .workspace_write,
            .enforcement = .strict,
            .workspace_root = "relative/ws",
        },
        "true",
        null,
        null,
        .{ .capability_override = unavail },
    ));

    // `off` bypasses OS sandbox but STILL strips sensitive environment variables.
    var dirty_env: std.process.Environ.Map = .init(gpa);
    defer dirty_env.deinit();
    try dirty_env.put("PATH", "/usr/bin:/bin");
    try dirty_env.put("OPENAI_API_KEY", "sk-must-be-stripped");
    try dirty_env.put("ZBIT_API_KEY", "zbit-must-be-stripped");

    var child = try spawnSandboxedShell(
        io,
        gpa,
        .{
            .scope = .workspace_write,
            .enforcement = .off,
            .workspace_root = base_abs_z,
            .private_tmp_dir = sb_dirs.tmp_dir,
            .private_cache_dir = sb_dirs.cache_dir,
        },
        "printf '%s|%s|%s' \"$TMPDIR\" \"$OPENAI_API_KEY\" \"$ZBIT_API_KEY\"",
        base_abs_z,
        &dirty_env,
        .{ .capability_override = unavail },
    );
    var out_buf: [512]u8 = undefined;
    var out_len: usize = 0;
    if (child.stdout) |f| {
        var iov = [_][]u8{out_buf[0..]};
        out_len = f.readStreaming(io, &iov) catch 0;
    }
    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    const expected = try gpa.print("{s}||", .{sb_dirs.tmp_dir});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out_buf[0..out_len]);

    // Sanity check live capability probe doesn't crash on any OS.
    const live_cap = probeSandboxCapability(io);
    if (comptime builtin.os.tag == .linux) {
        if (live_cap.available) {
            try std.testing.expectEqual(SandboxBackend.landlock, live_cap.backend);
            try std.testing.expect(live_cap.linux_landlock_abi >= landlock_min_abi);
        }
    }
}

test "executeBash enforces kernel OS sandbox (write/truncate/symlink/extra_write_roots/env/fail-closed)" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "extra_ok");
    try tmp.dir.createDirPath(io, "sb_base");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/precious.txt", .data = "KEEP_INTACT" });

    const base_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base_rel);
    const base_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, base_rel, gpa);
    defer gpa.free(base_abs);
    const ws_abs = try std.fs.path.join(gpa, &.{ base_abs, "ws" });
    defer gpa.free(ws_abs);
    const outside_abs = try std.fs.path.join(gpa, &.{ base_abs, "outside" });
    defer gpa.free(outside_abs);
    const extra_abs = try std.fs.path.join(gpa, &.{ base_abs, "extra_ok" });
    defer gpa.free(extra_abs);
    const sb_base_abs = try std.fs.path.join(gpa, &.{ base_abs, "sb_base" });
    defer gpa.free(sb_base_abs);

    // Create an in-workspace symlink pointing to outside/precious.txt
    const precious_abs = try std.fs.path.join(gpa, &.{ outside_abs, "precious.txt" });
    defer gpa.free(precious_abs);
    try tmp.dir.symLink(io, precious_abs, "ws/escape_link", .{});

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    const sb_dirs = try jobs.ensureSandboxDirs(sb_base_abs, "exec-bash-sb");

    var dirty_env: std.process.Environ.Map = .init(gpa);
    defer dirty_env.deinit();
    try dirty_env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try dirty_env.put("OPENAI_API_KEY", "sk-canary-never-leak-123456");
    try dirty_env.put("ZBIT_API_KEY", "zbit-canary-never-leak-789");
    jobs.host_env = &dirty_env;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. Fail-closed on SandboxUnavailable for BOTH .auto and .strict (NEVER silent fallback!)
    const unavail: SandboxCapability = .{
        .backend = .none,
        .available = false,
        .reason = "simulated missing sandbox",
    };
    jobs.sandbox_spawn_opts.capability_override = unavail;
    for ([_]SandboxEnforcement{ .auto, .strict }) |enf| {
        const marker = try l2.print("{s}/should_not_exist_{s}", .{ ws_abs, @tagName(enf) });
        const args = try std.json.Stringify.valueAlloc(l2, .{
            .command = try l2.print("echo ran > '{s}'", .{marker}),
        }, .{});
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "unavail_call",
            .name = "bash",
            .args_json = args,
            .sandbox_policy = .{
                .scope = .workspace_write,
                .enforcement = enf,
                .workspace_root = ws_abs,
                .private_tmp_dir = sb_dirs.tmp_dir,
                .private_cache_dir = sb_dirs.cache_dir,
            },
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "SANDBOX_UNAVAILABLE") != null);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
    }

    // 2. enforcement=.off runs with sanitized env (canary secrets STILL stripped)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "off_call",
            .name = "bash",
            .args_json = "{\"command\":\"printf 'K=%s|%s' \\\"$OPENAI_API_KEY\\\" \\\"$ZBIT_API_KEY\\\"\"}",
            .sandbox_policy = .{
                .scope = .workspace_write,
                .enforcement = .off,
                .workspace_root = ws_abs,
                .private_tmp_dir = sb_dirs.tmp_dir,
                .private_cache_dir = sb_dirs.cache_dir,
            },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "K=|") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "sk-canary") == null);
    }

    // 3. Real kernel enforcement (Linux Landlock ABI >= 3 / macOS Seatbelt)
    jobs.sandbox_spawn_opts.capability_override = null;
    const live_cap = probeSandboxCapability(io);
    if (live_cap.available) {
        const ws_policy: SandboxPolicy = .{
            .scope = .workspace_write,
            .enforcement = .auto,
            .workspace_root = ws_abs,
            .private_tmp_dir = sb_dirs.tmp_dir,
            .private_cache_dir = sb_dirs.cache_dir,
        };

        // 3a. Inside workspace write + private TMPDIR write succeed; secrets stripped
        {
            var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
            try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
                .call_id = "ws_ok",
                .name = "bash",
                .args_json = "{\"command\":\"printf 'hello_ws' > inside.txt && printf 'tmp_ok' > \\\"$TMPDIR/t.txt\\\" && printf 'ENV=%s' \\\"$OPENAI_API_KEY\\\"\"}",
                .sandbox_policy = ws_policy,
            });
            const r = try sched.joinAll();
            try std.testing.expect(!r[0].is_error);
            try std.testing.expect(std.mem.indexOf(u8, r[0].content, "ENV=") != null);
            try std.testing.expect(std.mem.indexOf(u8, r[0].content, "sk-canary") == null);
            const in_data = try tmp.dir.readFileAlloc(io, "ws/inside.txt", gpa, .limited(64));
            defer gpa.free(in_data);
            try std.testing.expectEqualStrings("hello_ws", in_data);
        }

        // 3b. Outside workspace write, truncate, and symlink escape ALL denied by OS kernel
        {
            const outside_new = try l2.print("{s}/pwn.txt", .{outside_abs});
            const cmds = [_][]const u8{
                try l2.print("echo pwn > '{s}'", .{outside_new}),
                try l2.print(": > '{s}'", .{precious_abs}),
                "echo pwn > escape_link",
            };
            for (cmds, 0..) |cmd, ci| {
                const args = try std.json.Stringify.valueAlloc(l2, .{ .command = cmd }, .{});
                var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
                try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = @intCast(ci) }, .{
                    .call_id = try l2.print("deny_{d}", .{ci}),
                    .name = "bash",
                    .args_json = args,
                    .sandbox_policy = ws_policy,
                });
                const r = try sched.joinAll();
                try std.testing.expect(r[0].is_error);
                try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[sandbox_hint]") != null);
            }
            // Control: unrestricted scope emits NO [sandbox_hint] even when failing with EACCES/nonzero
            {
                const fail_args = try std.json.Stringify.valueAlloc(l2, .{ .command = "exit 7" }, .{});
                var sched_u = Scheduler.init(l2, io, &jobs, &reg, null, null);
                try sched_u.submitAtSlot(.{ .step_idx = 31, .tool_index = 0 }, .{
                    .call_id = "unres_fail",
                    .name = "bash",
                    .args_json = fail_args,
                    .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
                });
                const r_u = try sched_u.joinAll();
                try std.testing.expect(r_u[0].is_error);
                try std.testing.expect(std.mem.indexOf(u8, r_u[0].content, "[sandbox_hint]") == null);
            }
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, outside_new, .{}));
            const keep = try tmp.dir.readFileAlloc(io, "outside/precious.txt", gpa, .limited(64));
            defer gpa.free(keep);
            try std.testing.expectEqualStrings("KEEP_INTACT", keep);
        }

        // 3c. Per-call extra_write_roots grants exact outside dir while sibling outside remains locked
        {
            const extra_file = try l2.print("{s}/granted.txt", .{extra_abs});
            const denied_file = try l2.print("{s}/still_denied.txt", .{outside_abs});
            const extra_roots = [_][]const u8{extra_abs};
            const granted_policy: SandboxPolicy = .{
                .scope = .workspace_write,
                .enforcement = .auto,
                .workspace_root = ws_abs,
                .extra_write_roots = &extra_roots,
                .private_tmp_dir = sb_dirs.tmp_dir,
                .private_cache_dir = sb_dirs.cache_dir,
            };
            const args = try std.json.Stringify.valueAlloc(l2, .{
                .command = try l2.print("printf 'GRANTED' > '{s}' && (echo bad > '{s}' 2>/dev/null && echo LEAKED || echo BLOCKED)", .{ extra_file, denied_file }),
            }, .{});
            var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
            try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
                .call_id = "extra_grant",
                .name = "bash",
                .args_json = args,
                .sandbox_policy = granted_policy,
            });
            const r = try sched.joinAll();
            try std.testing.expect(!r[0].is_error);
            try std.testing.expect(std.mem.indexOf(u8, r[0].content, "BLOCKED") != null);
            try std.testing.expect(std.mem.indexOf(u8, r[0].content, "LEAKED") == null);
            const gdata = try tmp.dir.readFileAlloc(io, "extra_ok/granted.txt", gpa, .limited(64));
            defer gpa.free(gdata);
            try std.testing.expectEqualStrings("GRANTED", gdata);
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, denied_file, .{}));
        }
    }
}

test "ADR-27: external tools preserve Backend.external identity across alphabetical freeze and propagate outcome_unknown" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    const id_call = try reg.addExternal(.{
        .name = "mcp_call",
        .description = "call mcp",
        .effect = .{ .exclusive = true, .required_perm = .danger },
    });
    const id_search = try reg.addExternal(.{
        .name = "mcp_search",
        .description = "search mcp",
        .effect = .{ .exclusive = false, .required_perm = .safe_read },
    });
    _ = try reg.freeze();

    // Alphabetically mcp_call (6) and mcp_search (7) sort below builtin count (9),
    // yet Backend.external must still route both to ext_cb with stable IDs!
    const idx_call = reg.findIndex("mcp_call").?;
    const idx_search = reg.findIndex("mcp_search").?;
    try std.testing.expect(idx_call < 9);
    try std.testing.expect(idx_search < 9);
    try std.testing.expectEqual(ToolBackend{ .external = id_call }, reg.findDef("mcp_call").?.backend);
    try std.testing.expectEqual(ToolBackend{ .external = id_search }, reg.findDef("mcp_search").?.backend);

    const ExtTestCtx = struct {
        id_call: u32,
        id_search: u32,
        seen_ids: [4]u32 = .{ 0, 0, 0, 0 },
        seen_n: usize = 0,

        fn cb(raw: *anyopaque, tool_id: u32, args_json: []const u8, out: *mem_mod.BoundedOutput) anyerror!ExternalHandle {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.seen_n < self.seen_ids.len) {
                self.seen_ids[self.seen_n] = tool_id;
                self.seen_n += 1;
            }
            if (tool_id == self.id_search) {
                out.append("search_ok");
                return .{ .status = .completed, .is_error = false };
            }
            if (tool_id == self.id_call) {
                if (std.mem.indexOf(u8, args_json, "crash") != null) {
                    out.append("ambiguous_crash");
                    return .{ .status = .completed, .is_error = true, .outcome_unknown = true };
                }
                out.append("call_ok");
                return .{ .status = .completed, .is_error = false };
            }
            out.append("unexpected");
            return .{ .status = .completed, .is_error = true };
        }
    };

    var ctx: ExtTestCtx = .{ .id_call = id_call, .id_search = id_search };
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, ExtTestCtx.cb, &ctx);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "c1", .name = "mcp_search", .args_json = "{}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "c2", .name = "mcp_call", .args_json = "{\"mode\":\"crash\"}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "c3", .name = "mcp_call", .args_json = "{\"mode\":\"ok\"}" });
    const res = try sched.joinAll();

    try std.testing.expectEqual(@as(usize, 3), res.len);
    try std.testing.expectEqual(@as(usize, 2), ctx.seen_n); // 3rd side-effecting call aborted after outcome_unknown!
    try std.testing.expectEqual(id_search, ctx.seen_ids[0]);
    try std.testing.expectEqual(id_call, ctx.seen_ids[1]);
    try std.testing.expect(!res[0].is_error);
    try std.testing.expectEqualStrings("search_ok", res[0].content);
    try std.testing.expect(res[1].is_error);
    try std.testing.expect(res[1].outcome_unknown);
    try std.testing.expect(res[2].is_error);
    try std.testing.expect(!res[2].outcome_unknown);
    try std.testing.expect(std.mem.indexOf(u8, res[2].content, "OUTCOME_UNKNOWN") != null);

    // Minimal registry rejects unregistered builtin 'read'
    var reg_min = try Registry.init(gpa, true);
    defer reg_min.deinit();
    _ = try reg_min.freeze();
    var sched_min = Scheduler.init(l2, io, &jobs, &reg_min, null, null);
    try sched_min.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "m1", .name = "read", .args_json = "{\"path\":\"a\"}" });
    const min_res = try sched_min.joinAll();
    try std.testing.expect(min_res[0].is_error);
    try std.testing.expect(std.mem.indexOf(u8, min_res[0].content, "Unknown or disabled tool") != null);
}

test "CancelScope epoch isolation, Scheduler.interruptSlot, and job wait -pgid cascade cleanup" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // 1. CancelScope epoch semantics: cancel issued for epoch 1 does not clear epoch 1, and does not affect epoch 2.
    var scope = CancelScope.init();
    var compat_flag: std.atomic.Value(bool) = .init(false);
    scope.attachCompatFlag(io, &compat_flag);

    const ep1 = scope.issueEpoch(io);
    // Cancel arrives right before beginEpoch(ep1) starts (turn-start race window):
    scope.cancelThrough(io, ep1);
    const tok1 = scope.beginEpoch(io, ep1);
    try std.testing.expect(tok1.isCancelled());
    try std.testing.expect(compat_flag.load(.acquire));

    const ep2 = scope.issueEpoch(io);
    const tok2 = scope.beginEpoch(io, ep2);
    try std.testing.expect(!tok2.isCancelled());
    try std.testing.expect(!compat_flag.load(.acquire));

    // 2. Scheduler.interruptSlot cancels foreground waitForJobOrTimeout and kills -pgid
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);
    const ws_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ws_rel, gpa);
    defer gpa.free(ws_abs);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    _ = try reg.freeze();

    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    jobs.sandbox_spawn_opts = .{
        .capability_override = .{ .backend = .none, .linux_landlock_abi = 0, .available = false, .reason = "unit test" },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        sched.attachCancelToken(tok2);
        const slot: ToolSlot = .{ .step_idx = 0, .tool_index = 0 };
        const args = try l2.print("{{\"command\":\"sleep 30\",\"timeout_ms\":30000,\"sandbox_unrestricted\":true}}", .{});
        try sched.submitAtSlot(slot, .{
            .call_id = "bash_slot_int",
            .name = "bash",
            .args_json = args,
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });

        const Interrupter = struct {
            io: std.Io,
            sched: *Scheduler,
            slot: ToolSlot,
            fn run(self: @This()) void {
                self.io.sleep(.fromMilliseconds(40), .awake) catch {};
                self.sched.interruptSlot(self.slot);
            }
        };
        var g: std.Io.Group = .init;
        try g.concurrent(io, Interrupter.run, .{Interrupter{ .io = io, .sched = &sched, .slot = slot }});
        const t0 = nowMonotonicMs(io);
        const res = try sched.joinAll();
        const elapsed = nowMonotonicMs(io) - t0;
        try g.await(io);

        try std.testing.expectEqual(@as(usize, 1), res.len);
        try std.testing.expect(res[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, res[0].content, "TOOL_CANCELLED") != null);
        try std.testing.expect(elapsed < 3_000);
        try std.testing.expectEqual(@as(usize, 0), jobs.activeCount());
    }

    // 3. CancelToken cancels job(action="wait") and kills -pgid
    {
        var sched_bg = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const bg_args = "{\"command\":\"sleep 30\",\"background\":true,\"sandbox_unrestricted\":true}";
        try sched_bg.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "bash_bg",
            .name = "bash",
            .args_json = bg_args,
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const bg_res = try sched_bg.joinAll();
        try std.testing.expect(!bg_res[0].is_error);
        try std.testing.expectEqual(@as(usize, 1), jobs.activeCount());

        var scope_wait = CancelScope.init();
        const ep_wait = scope_wait.issueEpoch(io);
        const tok_wait = scope_wait.beginEpoch(io, ep_wait);

        var sched_wait = Scheduler.init(l2, io, &jobs, &reg, null, null);
        sched_wait.attachCancelToken(tok_wait);
        try sched_wait.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "job_wait_1",
            .name = "job",
            .args_json = "{\"action\":\"wait\",\"job_id\":\"job_2\"}",
        });

        const WaitCanceller = struct {
            io: std.Io,
            scope: *CancelScope,
            jobs: *JobManager,
            fn run(self: @This()) void {
                self.io.sleep(.fromMilliseconds(40), .awake) catch {};
                self.scope.cancel(self.io);
                self.jobs.wakeWaiters();
            }
        };
        var g: std.Io.Group = .init;
        try g.concurrent(io, WaitCanceller.run, .{WaitCanceller{ .io = io, .scope = &scope_wait, .jobs = &jobs }});
        const t0 = nowMonotonicMs(io);
        const wres = try sched_wait.joinAll();
        const elapsed = nowMonotonicMs(io) - t0;
        try g.await(io);

        try std.testing.expectEqual(@as(usize, 1), wres.len);
        try std.testing.expect(wres[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, wres[0].content, "TOOL_CANCELLED") != null);
        try std.testing.expect(elapsed < 3_000);
        try std.testing.expectEqual(@as(usize, 0), jobs.activeCount());
    }
}

test "Registry.initFiltered blocks unlisted built-ins in both frozen schema and runtime executeCall" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hello\n" });
    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);

    var reg = try Registry.initFiltered(gpa, &.{ "read", "find", "grep" });
    defer reg.deinit();
    const schema = try reg.freeze();
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"name\":\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"name\":\"write\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"name\":\"bash\"") == null);

    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_rel);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "c_read", .name = "read", .args_json = "{\"path\":\"note.txt\"}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "c_write", .name = "write", .args_json = "{\"path\":\"pwn.txt\",\"content\":\"x\"}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "c_edit", .name = "edit", .args_json = "{\"path\":\"note.txt\",\"old_text\":\"hello\",\"new_text\":\"bye\"}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{ .call_id = "c_bash", .name = "bash", .args_json = "{\"command\":\"echo hi\"}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{ .call_id = "c_ask", .name = "ask_user_question", .args_json = "{\"question\":\"hi?\"}" });
    const res = try sched.joinAll();

    try std.testing.expectEqual(@as(usize, 5), res.len);
    try std.testing.expect(!res[0].is_error);
    try std.testing.expectEqualStrings("hello\n", res[0].content);
    for (res[1..]) |r| {
        try std.testing.expect(r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "TOOL_DENIED") != null);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "pwn.txt", .{}));
}

test "Independent workspace cwd resolves relative paths for read, write, edit, find, grep, bash, and approval preview" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    try tmp_a.dir.writeFile(io, .{ .sub_path = "shared_name.txt", .data = "ALPHA_ONE\n" });
    try tmp_b.dir.writeFile(io, .{ .sub_path = "shared_name.txt", .data = "BETA_TWO\n" });

    const rel_a = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp_a.sub_path });
    defer gpa.free(rel_a);
    const abs_a = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_a, gpa);
    defer gpa.free(abs_a);

    const rel_b = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp_b.sub_path });
    defer gpa.free(rel_b);
    const abs_b = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_b, gpa);
    defer gpa.free(abs_b);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    _ = try reg.freeze();

    var jobs_a = JobManager.init(gpa, io);
    defer jobs_a.deinit();
    try jobs_a.setWorkspaceRoot(abs_a);
    jobs_a.sandbox_spawn_opts = .{
        .capability_override = .{ .backend = .none, .linux_landlock_abi = 0, .available = false, .reason = "unit test" },
    };

    var jobs_b = JobManager.init(gpa, io);
    defer jobs_b.deinit();
    try jobs_b.setWorkspaceRoot(abs_b);
    jobs_b.sandbox_spawn_opts = .{
        .capability_override = .{ .backend = .none, .linux_landlock_abi = 0, .available = false, .reason = "unit test" },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // read + edit + write + find + grep + bash on relative paths in workspace A vs workspace B
    {
        var sched_a = Scheduler.init(l2, io, &jobs_a, &reg, null, null);
        try sched_a.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "ra", .name = "read", .args_json = "{\"path\":\"shared_name.txt\"}" });
        try sched_a.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "fa", .name = "find", .args_json = "{\"pattern\":\"*.txt\"}" });
        try sched_a.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "ga", .name = "grep", .args_json = "{\"pattern\":\"ALPHA_ONE\"}" });
        const ra = try sched_a.joinAll();
        try std.testing.expectEqualStrings("ALPHA_ONE\n", ra[0].content);
        try std.testing.expect(std.mem.indexOf(u8, ra[1].content, "shared_name.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, ra[2].content, "shared_name.txt:1:ALPHA_ONE") != null);

        var sched_a2 = Scheduler.init(l2, io, &jobs_a, &reg, null, null);
        try sched_a2.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "ea", .name = "edit", .args_json = "{\"path\":\"shared_name.txt\",\"old_text\":\"ALPHA_ONE\",\"new_text\":\"ALPHA_EDITED\"}" });
        try sched_a2.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{ .call_id = "wa", .name = "write", .args_json = "{\"path\":\"created_rel.txt\",\"content\":\"ws_a_new\"}" });
        try sched_a2.submitAtSlot(.{ .step_idx = 1, .tool_index = 2 }, .{
            .call_id = "ba",
            .name = "bash",
            .args_json = "{\"command\":\"pwd\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = abs_a },
        });
        const ra2 = try sched_a2.joinAll();
        try std.testing.expect(!ra2[0].is_error);
        try std.testing.expect(!ra2[1].is_error);
        try std.testing.expect(!ra2[2].is_error);
        try std.testing.expect(std.mem.indexOf(u8, ra2[2].content, abs_a) != null);
    }

    // Preview in workspace B sees BETA_TWO, not ALPHA_EDITED, and B's read/grep stay isolated from A
    const prev_b = (try buildApprovalPreviewJsonWithCwd(io, gpa, abs_b, "edit", "{\"path\":\"shared_name.txt\",\"old_text\":\"BETA_TWO\",\"new_text\":\"BETA_NEXT\"}")).?;
    defer gpa.free(prev_b);
    try std.testing.expect(std.mem.indexOf(u8, prev_b, "BETA_TWO") != null);

    {
        var sched_b = Scheduler.init(l2, io, &jobs_b, &reg, null, null);
        try sched_b.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "rb", .name = "read", .args_json = "{\"path\":\"shared_name.txt\"}" });
        try sched_b.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "gb", .name = "grep", .args_json = "{\"pattern\":\"BETA_TWO\"}" });
        const rb = try sched_b.joinAll();
        try std.testing.expectEqualStrings("BETA_TWO\n", rb[0].content);
        try std.testing.expect(std.mem.indexOf(u8, rb[1].content, "shared_name.txt:1:BETA_TWO") != null);
    }

    const disk_a = try tmp_a.dir.readFileAlloc(io, "shared_name.txt", gpa, .limited(256));
    defer gpa.free(disk_a);
    try std.testing.expectEqualStrings("ALPHA_EDITED\n", disk_a);
    const disk_b = try tmp_b.dir.readFileAlloc(io, "shared_name.txt", gpa, .limited(256));
    defer gpa.free(disk_b);
    try std.testing.expectEqualStrings("BETA_TWO\n", disk_b);
    try std.testing.expectError(error.FileNotFound, tmp_b.dir.access(io, "created_rel.txt", .{}));

    // Symlink semantics: `link/../target_file.txt` must traverse `link -> tmp_a/sub` then `..` to `tmp_a/target_file.txt`.
    try tmp_a.dir.createDirPath(io, "sub");
    try tmp_a.dir.writeFile(io, .{ .sub_path = "target_file.txt", .data = "FROM_TARGET\n" });
    try tmp_b.dir.writeFile(io, .{ .sub_path = "target_file.txt", .data = "FROM_WS_B\n" });
    const sub_a = try std.fs.path.join(gpa, &.{ abs_a, "sub" });
    defer gpa.free(sub_a);
    try tmp_b.dir.symLink(io, sub_a, "link", .{});
    {
        var sched_link = Scheduler.init(l2, io, &jobs_b, &reg, null, null);
        try sched_link.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "rl",
            .name = "read",
            .args_json = "{\"path\":\"link/../target_file.txt\"}",
        });
        const rl = try sched_link.joinAll();
        try std.testing.expect(!rl[0].is_error);
        try std.testing.expectEqualStrings("FROM_TARGET\n", rl[0].content);
    }
}

test "CancelScope idle cancel does not cancel future unissued epochs" {
    const io = std.testing.io;
    var compat: std.atomic.Value(bool) = .init(false);
    var scope = CancelScope.init();
    scope.attachCompatFlag(io, &compat);

    // Idle cancel before any turn epoch is issued must not pre-cancel epoch 1
    scope.cancel(io);
    const ep1 = scope.issueEpoch(io);
    const tok1 = scope.beginEpoch(io, ep1);
    try std.testing.expect(!tok1.isCancelled());
    try std.testing.expect(!compat.load(.acquire));
    scope.clearActiveEpoch(io, ep1);
}

test "Registry.addSubagentTools supports tiered L0 frozen exposure without reverse imports" {
    const gpa = std.testing.allocator;

    // 1. compact_task_only registers only `task` (no send_input / wait_agent)
    var reg_compact = try Registry.init(gpa, false);
    defer reg_compact.deinit();
    try reg_compact.addSubagentTools(.compact_task_only);
    const json_compact = try reg_compact.freeze();
    try std.testing.expect(reg_compact.contains("task"));
    try std.testing.expect(!reg_compact.contains("send_input"));
    try std.testing.expect(!reg_compact.contains("wait_agent"));
    try std.testing.expect(std.mem.indexOf(u8, json_compact, "\"name\":\"task\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_compact, "Run in background and return child id immediately") == null);
    try std.testing.expectError(error.Frozen, reg_compact.addSubagentTools(.full));

    // 2. full registers task + send_input + wait_agent, frozen deterministically
    var reg_full = try Registry.init(gpa, false);
    defer reg_full.deinit();
    try reg_full.addSubagentTools(.full);
    const json_full = try reg_full.freeze();
    try std.testing.expect(reg_full.contains("task"));
    try std.testing.expect(reg_full.contains("send_input"));
    try std.testing.expect(reg_full.contains("wait_agent"));
    try std.testing.expect(std.mem.indexOf(u8, json_full, "Run in background and return child id immediately") != null);
    try std.testing.expect(isSubagentMetaToolName("task"));
    try std.testing.expect(isSubagentMetaToolName("send_input"));
    try std.testing.expect(isSubagentMetaToolName("wait_agent"));
    try std.testing.expect(!isSubagentMetaToolName("read"));
}

test "D-4: per-call effect_override and job/todo classification drive batch scheduling and unknown fencing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    const id_call = try reg.addExternal(.{
        .name = "mcp_call",
        .description = "call mcp",
        .effect = .{ .exclusive = true, .required_perm = .danger },
    });
    const id_search = try reg.addExternal(.{
        .name = "mcp_search",
        .description = "search mcp",
        .effect = .{ .exclusive = false, .required_perm = .safe_read },
    });
    _ = try reg.freeze();

    // Registry & per-call effect classification
    try std.testing.expect(reg.effectOf("todo").exclusive);
    try std.testing.expectEqual(PermLevel.workspace_write, reg.effectOf("todo").required_perm);
    try std.testing.expect(reg.effectOf("job").exclusive);
    try std.testing.expectEqual(PermLevel.workspace_write, reg.effectOf("job").required_perm);
    try std.testing.expectEqual(PermLevel.safe_read, reg.effectOfCall(.{ .call_id = "jl", .name = "job", .args_json = "{\"action\":\"list\"}" }).required_perm);
    try std.testing.expect(!reg.effectOfCall(.{ .call_id = "jl", .name = "job", .args_json = "{\"action\":\"list\"}" }).exclusive);
    try std.testing.expectEqual(PermLevel.safe_read, reg.effectOfCall(.{ .call_id = "jw", .name = "job", .args_json = "{\"action\":\"wait\",\"job_id\":\"job_1\"}" }).required_perm);
    try std.testing.expectEqual(PermLevel.safe_read, reg.effectOfCall(.{ .call_id = "jt", .name = "job", .args_json = "{\"action\":\"tail\",\"job_id\":\"job_1\"}" }).required_perm);
    try std.testing.expectEqual(PermLevel.workspace_write, reg.effectOfCall(.{ .call_id = "jk", .name = "job", .args_json = "{\"action\":\"kill\",\"job_id\":\"job_1\"}" }).required_perm);
    try std.testing.expect(reg.effectOfCall(.{ .call_id = "jk", .name = "job", .args_json = "{\"action\":\"kill\",\"job_id\":\"job_1\"}" }).exclusive);

    const ExtFenceCtx = struct {
        id_call: u32,
        id_search: u32,
        search_calls: usize = 0,

        fn cb(raw: *anyopaque, tool_id: u32, _: []const u8, out: *mem_mod.BoundedOutput) anyerror!ExternalHandle {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (tool_id == self.id_call) {
                out.append("crash_unknown");
                return .{ .status = .completed, .is_error = true, .outcome_unknown = true };
            }
            if (tool_id == self.id_search) {
                self.search_calls += 1;
                out.append("local_search_ok");
                return .{ .status = .completed, .is_error = false };
            }
            return .{ .status = .completed, .is_error = true };
        }
    };

    var ctx: ExtFenceCtx = .{ .id_call = id_call, .id_search = id_search };
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // After outcome_unknown:
    // - mcp_search with effect_override (.workspace_write, simulating refresh=true) MUST be fenced
    // - job(kill) MUST be fenced
    // - todo MUST be fenced
    // - job(list) and cache-only mcp_search (default .safe_read) MUST still execute
    var sched = Scheduler.init(l2, io, &jobs, &reg, ExtFenceCtx.cb, &ctx);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "c_unk", .name = "mcp_call", .args_json = "{}" });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{
        .call_id = "c_refresh",
        .name = "mcp_search",
        .args_json = "{\"query\":\"x\",\"refresh\":true}",
        .effect_override = .{ .exclusive = true, .required_perm = .workspace_write },
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{
        .call_id = "c_kill",
        .name = "job",
        .args_json = "{\"action\":\"kill\",\"job_id\":\"job_1\"}",
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{
        .call_id = "c_todo",
        .name = "todo",
        .args_json = "{\"items\":[{\"title\":\"x\",\"status\":\"pending\"}]}",
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{
        .call_id = "c_list",
        .name = "job",
        .args_json = "{\"action\":\"list\"}",
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 5 }, .{
        .call_id = "c_search_ro",
        .name = "mcp_search",
        .args_json = "{\"query\":\"x\"}",
    });

    const res = try sched.joinAll();
    try std.testing.expectEqual(@as(usize, 6), res.len);
    try std.testing.expect(res[0].outcome_unknown);
    try std.testing.expect(res[1].is_error);
    try std.testing.expect(std.mem.indexOf(u8, res[1].content, "OUTCOME_UNKNOWN") != null);
    try std.testing.expect(res[2].is_error);
    try std.testing.expect(std.mem.indexOf(u8, res[2].content, "OUTCOME_UNKNOWN") != null);
    try std.testing.expect(res[3].is_error);
    try std.testing.expect(std.mem.indexOf(u8, res[3].content, "OUTCOME_UNKNOWN") != null);
    try std.testing.expect(!res[4].is_error);
    try std.testing.expectEqualStrings("(no jobs)\n", res[4].content);
    try std.testing.expect(!res[5].is_error);
    try std.testing.expectEqualStrings("local_search_ok", res[5].content);
    try std.testing.expectEqual(@as(usize, 1), ctx.search_calls);
}

test "BUG-01: invalid workspace root fails closed across file tools, preview, and unrestricted bash" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);
    const bad_ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "missing_ws_root" });
    defer gpa.free(bad_ws);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    _ = try reg.freeze();

    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // Approval preview with invalid cwd must fail closed (null), never reading process cwd
    try std.testing.expect((try buildApprovalPreviewJsonWithCwd(io, gpa, bad_ws, "write", "{\"path\":\"build.zig\",\"content\":\"x\"}")) == null);
    try std.testing.expect((try buildApprovalPreviewJsonWithCwd(io, gpa, "", "write", "{\"path\":\"build.zig\",\"content\":\"x\"}")) == null);

    // Invalid per-call cwd fails closed for read, write, find, grep, and unrestricted bash
    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
        .call_id = "r_bad",
        .name = "read",
        .args_json = "{\"path\":\"build.zig\"}",
        .cwd = bad_ws,
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{
        .call_id = "f_bad",
        .name = "find",
        .args_json = "{\"pattern\":\"*.zig\"}",
        .cwd = bad_ws,
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{
        .call_id = "g_bad",
        .name = "grep",
        .args_json = "{\"pattern\":\"std\"}",
        .cwd = bad_ws,
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{
        .call_id = "w_bad",
        .name = "write",
        .args_json = "{\"path\":\"should_not_exist.txt\",\"content\":\"x\"}",
        .cwd = "",
    });
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{
        .call_id = "b_bad_cwd",
        .name = "bash",
        .args_json = "{\"command\":\"pwd\"}",
        .cwd = bad_ws,
        .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = bad_ws },
    });
    const r = try sched.joinAll();
    try std.testing.expectEqual(@as(usize, 5), r.len);
    for (r) |res| {
        try std.testing.expect(res.is_error);
    }
    try std.testing.expect(std.mem.indexOf(u8, r[4].content, "INVALID_POLICY") != null);
    try std.testing.expectError(error.InvalidWorkspaceRoot, jobs.setWorkspaceRoot(""));
}

test "D-7b: CancelScope queued-epoch cancellation avoids poisoning subsequent turns and compat_flag" {
    const io = std.testing.io;
    var compat: std.atomic.Value(bool) = .init(false);
    var scope = CancelScope.init();
    scope.attachCompatFlag(io, &compat);

    try std.testing.expect(!scope.isCancelledFor(0));

    // Queue two unstarted turns (ep1, ep2) while idle (active_epoch == 0)
    const ep1 = scope.issueEpoch(io);
    const ep2 = scope.issueEpoch(io);
    try std.testing.expectEqual(ep2, scope.currentEpoch(io));
    try std.testing.expectEqual(@as(u64, 0), scope.activeEpoch(io));

    // Cancel only ep1 via cancelExactThrough -> ep1 cancelled, ep2 and compat_flag stay unpoisoned
    scope.cancelExactThrough(io, ep1);
    try std.testing.expect(scope.isCancelledFor(ep1));
    try std.testing.expect(!scope.isCancelledFor(ep2));
    try std.testing.expect(!compat.load(.acquire));

    scope.finishQueuedEpoch(io, ep1);
    const tok2 = scope.beginEpoch(io, ep2);
    try std.testing.expect(!tok2.isCancelled());
    try std.testing.expect(!compat.load(.acquire));
    scope.clearActiveEpoch(io, ep2);

    // Whole-scope cancel while ep3 is queued cancels ep3, finishQueuedEpoch resets compat_flag,
    // and unrelated ep4 starts clean
    const ep3 = scope.issueEpoch(io);
    scope.cancel(io);
    try std.testing.expect(scope.isCancelledFor(ep3));
    try std.testing.expect(compat.load(.acquire));
    scope.finishQueuedEpoch(io, ep3);
    try std.testing.expect(!compat.load(.acquire));

    const ep4 = scope.issueEpoch(io);
    const tok4 = scope.beginEpoch(io, ep4);
    try std.testing.expect(!tok4.isCancelled());
    try std.testing.expect(!compat.load(.acquire));
    scope.clearActiveEpoch(io, ep4);
}
