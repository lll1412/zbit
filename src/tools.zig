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

pub const ToolProfile = enum {
    core,
    full,
    minimal,
};

pub const Registry = struct {
    l0: std.mem.Allocator,
    profile: ToolProfile = .full,
    minimal: bool,
    filtered: bool = false,
    frozen: bool = false,
    next_external_id: u32 = 1,
    defs: std.ArrayList(ExternalToolDef) = .empty,
    tools_json_buf: []u8 = &.{},

    const bash_full_def: ExternalToolDef = .{
        .name = "bash",
        .description = "Run shell command in OS-sandboxed pgid=0 process group",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"},\"timeout\":{\"type\":\"number\",\"description\":\"Timeout in seconds (optional)\"},\"timeout_ms\":{\"type\":\"integer\",\"description\":\"Hard timeout in milliseconds (default: 120000)\"},\"idle_timeout_ms\":{\"type\":\"integer\",\"description\":\"Optional idle timeout in ms before detaching as a background job\"},\"background\":{\"type\":\"boolean\",\"description\":\"Start in background and return job_id immediately (default: false)\"},\"cwd\":{\"type\":\"string\",\"description\":\"Working directory (relative to workspace root or absolute)\"},\"sandbox_unrestricted\":{\"type\":\"boolean\",\"description\":\"Request unsandboxed execution (requires approval)\"},\"extra_write_roots\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Additional absolute writable paths (requires approval)\"}},\"required\":[\"command\"]}",
        .effect = .{ .exclusive = true, .required_perm = .danger },
    };

    const bash_core_def: ExternalToolDef = .{
        .name = "bash",
        .description = "Run shell command in OS-sandboxed pgid=0 process group",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"},\"timeout\":{\"type\":\"number\",\"description\":\"Timeout in seconds (optional)\"},\"timeout_ms\":{\"type\":\"integer\",\"description\":\"Hard timeout in milliseconds (default: 120000)\"},\"cwd\":{\"type\":\"string\",\"description\":\"Working directory (relative to workspace root or absolute)\"},\"sandbox_unrestricted\":{\"type\":\"boolean\",\"description\":\"Request unsandboxed execution (requires approval)\"},\"extra_write_roots\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Additional absolute writable paths (requires approval)\"}},\"required\":[\"command\"]}",
        .effect = .{ .exclusive = true, .required_perm = .danger },
    };

    /// Initializes a builtin tool `Registry` for the given `profile` (`core`, `full`, or `minimal`).
    /// In `.core`, `ask_user_question` is included only when `interactive == true`, and `bash` omits `background`.
    pub fn initProfile(l0: std.mem.Allocator, profile: ToolProfile, interactive: bool) !Registry {
        var r: Registry = .{
            .l0 = l0,
            .profile = profile,
            .minimal = profile == .minimal,
        };
        errdefer r.deinit();
        switch (profile) {
            .minimal => {
                try r.defs.append(l0, bash_full_def);
                for (allBuiltinDefs()) |b| {
                    if (std.mem.eql(u8, b.name, "job")) {
                        try r.defs.append(l0, b);
                        break;
                    }
                }
            },
            .full => {
                for (allBuiltinDefs()) |b| try r.defs.append(l0, b);
            },
            .core => {
                for (allBuiltinDefs()) |b| {
                    if (std.mem.eql(u8, b.name, "ask_user_question")) {
                        if (interactive) try r.defs.append(l0, b);
                    } else if (std.mem.eql(u8, b.name, "bash")) {
                        try r.defs.append(l0, bash_core_def);
                    } else if (std.mem.eql(u8, b.name, "edit") or
                        std.mem.eql(u8, b.name, "find") or
                        std.mem.eql(u8, b.name, "grep") or
                        std.mem.eql(u8, b.name, "read") or
                        std.mem.eql(u8, b.name, "write"))
                    {
                        try r.defs.append(l0, b);
                    }
                }
            },
        }
        return r;
    }

    pub fn init(l0: std.mem.Allocator, minimal: bool) !Registry {
        return initProfile(l0, if (minimal) .minimal else .full, true);
    }

    /// 构造仅包含白名单内置工具的子集 Registry（`allowed_builtins` 为 `borrowed_in_cb`）。
    pub fn initFiltered(l0: std.mem.Allocator, allowed_builtins: []const []const u8) !Registry {
        var r: Registry = .{ .l0 = l0, .profile = .full, .minimal = false, .filtered = true };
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
            .{
                .name = "ask_user_question",
                .description = "Ask the user a structured question with choices",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"question\":{\"type\":\"string\",\"description\":\"Question to present to the user\"},\"options\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional selectable choice labels\"},\"multi_select\":{\"type\":\"boolean\",\"description\":\"Allow selecting multiple options (default: false)\"}},\"required\":[\"question\"]}",
                .effect = .{ .exclusive = false, .required_perm = .safe_read },
            },
            bash_full_def,
            .{
                .name = "edit",
                .description = "Apply exact targeted replacements to a file (requires prior read; supports single old_text/new_text or edits[] batch)",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to edit (relative or absolute)\"},\"old_text\":{\"type\":\"string\",\"description\":\"Exact text to replace (single-edit mode; must not be empty)\"},\"new_text\":{\"type\":\"string\",\"description\":\"Replacement text (single-edit mode)\"},\"replace_all\":{\"type\":\"boolean\",\"description\":\"Replace all occurrences of old_text instead of requiring uniqueness (default: false)\"},\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"old_text\":{\"type\":\"string\",\"description\":\"Exact text to find in the original file\"},\"new_text\":{\"type\":\"string\",\"description\":\"Replacement text for this edit\"}},\"required\":[\"old_text\",\"new_text\"]},\"description\":\"One or more non-overlapping targeted replacements matched against the original file\"}},\"required\":[\"path\"]}",
                .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write },
            },
            .{
                .name = "find",
                .description = "Find files by glob pattern respecting .gitignore and ignore rules",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Glob pattern relative to path, e.g. '**/*.zig' or '*.ts'\"},\"path\":{\"type\":\"string\",\"description\":\"Directory to search in (default: '.')\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum number of results to return (default: 1000)\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Alias for limit\"}},\"required\":[\"pattern\"]}",
                .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read },
            },
            .{
                .name = "grep",
                .description = "Search file contents for a regex or literal pattern (respects .gitignore)",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Search pattern (regex by default, or literal string if literal=true)\"},\"path\":{\"type\":\"string\",\"description\":\"File or directory to search (default: '.')\"},\"glob\":{\"type\":\"string\",\"description\":\"Filter files by glob pattern, e.g. 'src/**/*.zig'\"},\"ignore_case\":{\"type\":\"boolean\",\"description\":\"Case-insensitive search (default: false)\"},\"literal\":{\"type\":\"boolean\",\"description\":\"Treat pattern as literal string instead of regex (default: false)\"},\"context\":{\"type\":\"integer\",\"description\":\"Lines of context before and after each match (0..20, default: 0)\"},\"output_mode\":{\"type\":\"string\",\"enum\":[\"content\",\"files_with_matches\",\"count\"],\"description\":\"Output mode (default: content)\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum matches to return (default: 100, max: 1000)\"},\"max_results\":{\"type\":\"integer\",\"description\":\"Alias for limit\"}},\"required\":[\"pattern\"]}",
                .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .required_perm = .safe_read },
            },
            .{
                .name = "job",
                .description = "Manage pgid=0 background jobs (list, wait, tail, kill)",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"list\",\"wait\",\"tail\",\"kill\"],\"description\":\"Job management action\"},\"job_id\":{\"type\":\"string\",\"description\":\"Target job id (e.g. 'job_1' or '1')\"},\"timeout_ms\":{\"type\":\"integer\",\"description\":\"Max wait duration in ms before returning current status (default: 30000)\"}},\"required\":[\"action\"]}",
                .effect = .{ .exclusive = true, .required_perm = .workspace_write },
            },
            .{
                .name = "read",
                .description = "Read file contents (up to 2000 lines or 50KB; use offset/limit for large files) or list directory entries",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to file or directory to read (relative or absolute)\"},\"offset\":{\"type\":\"integer\",\"description\":\"1-based line number (or entry index for directories) to start from\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum lines (default: 2000, max: 5000) or directory entries (default: 500) to return\"},\"line_numbers\":{\"type\":\"boolean\",\"description\":\"Prefix each output line with its 1-based line number (default: false)\"}},\"required\":[\"path\"]}",
                .effect = .{ .reads = .all, .exclusive = false, .speculative_ok = true, .retryable = true, .required_perm = .safe_read },
            },
            .{
                .name = "todo",
                .description = "Track structured multi-step task progress",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"description\":\"Ordered list of task items\",\"items\":{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Optional item identifier\"},\"title\":{\"type\":\"string\",\"description\":\"Task title\"},\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"completed\"],\"description\":\"Task status\"}},\"required\":[\"title\"]}}},\"required\":[\"items\"]}",
                .effect = .{ .exclusive = true, .required_perm = .workspace_write },
            },
            .{
                .name = "write",
                .description = "Create a new file or overwrite an entire file (creates parent directories)",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to write (relative or absolute)\"},\"content\":{\"type\":\"string\",\"description\":\"Full content to write\"}},\"required\":[\"path\",\"content\"]}",
                .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write },
            },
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
    root_exited: bool = false,
    active_kill: bool = false,
    stdout_done: bool = false,
    stderr_done: bool = false,
    pgid_killed: bool = false,
    exit_code: ?u8 = null,
    term_signal: bool = false,
    last_activity_ms: std.atomic.Value(i64),
    start_ms: i64,
    finished_ms: ?i64 = null,
    drain_group: std.Io.Group = .init,
    awaited: bool = false,
    spill_buf: std.ArrayList(u8) = .empty,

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
        self.spill_buf.deinit(self.l0);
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
    const edit_ops = parseEditOps(alloc, obj) catch return null;
    if (edit_ops.ops.len == 0) return null;
    const data = cur orelse return null;
    const outcome = try computeEdits(alloc, data, edit_ops.ops, edit_ops.replace_all);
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
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => v.integer,
        .float => |f| blk: {
            if (!std.math.isFinite(f) or @trunc(f) != f) break :blk null;
            if (f < -9223372036854775808.0 or f >= 9223372036854775808.0) break :blk null;
            break :blk @intFromFloat(f);
        },
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            break :blk std.fmt.parseInt(i64, trimmed, 10) catch null;
        },
        else => null,
    };
}

fn getOptFloat(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            const parsed = std.fmt.parseFloat(f64, trimmed) catch break :blk null;
            break :blk if (std.math.isFinite(parsed)) parsed else null;
        },
        else => null,
    };
}

fn getOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => v.bool,
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (std.ascii.eqlIgnoreCase(trimmed, "true")) break :blk true;
            if (std.ascii.eqlIgnoreCase(trimmed, "false")) break :blk false;
            break :blk null;
        },
        else => null,
    };
}

fn lexicalNormalizeAbsAlloc(alloc: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(alloc);
    var it = std.mem.splitScalar(u8, abs_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0) _ = segs.pop();
            continue;
        }
        try segs.append(alloc, seg);
    }
    if (segs.items.len == 0) return alloc.dupe(u8, "/");
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    for (segs.items) |seg| {
        try w.writer.writeByte('/');
        try w.writer.writeAll(seg);
    }
    return w.toOwnedSlice();
}

/// Canonicalizes a tool path for `file_states` (`./a.py`, `a.py`, `/abs/ws/a.py` share one key).
/// Resolves existing paths via `realPathFileAlloc`, otherwise canonicalizes the deepest existing parent
/// and applies lexical `.` / `..` normalization to remaining tail segments.
fn canonicalizeFileStatePathAlloc(
    io: std.Io,
    alloc: std.mem.Allocator,
    ws_root: ?[]const u8,
    raw_path: []const u8,
) ![]u8 {
    const resolved = try resolveToolPathAlloc(alloc, ws_root, raw_path);
    defer alloc.free(resolved);

    if (std.Io.Dir.cwd().realPathFileAlloc(io, resolved, alloc)) |real_z| {
        defer alloc.free(real_z);
        return alloc.dupe(u8, real_z);
    } else |_| {}

    const abs_candidate: []u8 = if (std.fs.path.isAbsolute(resolved))
        try alloc.dupe(u8, resolved)
    else blk: {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().realPath(io, &cwd_buf)) |n| {
            break :blk try std.fs.path.join(alloc, &.{ cwd_buf[0..n], resolved });
        } else |_| {
            break :blk try alloc.dupe(u8, resolved);
        }
    };
    defer alloc.free(abs_candidate);

    if (std.fs.path.isAbsolute(abs_candidate)) {
        var tail: std.ArrayList([]const u8) = .empty;
        defer tail.deinit(alloc);
        var cur: []const u8 = abs_candidate;
        while (true) {
            const dir_part = std.fs.path.dirname(cur) orelse break;
            const base_part = std.fs.path.basename(cur);
            if (base_part.len > 0) try tail.append(alloc, base_part);
            if (std.mem.eql(u8, dir_part, cur)) break;
            if (std.Io.Dir.cwd().realPathFileAlloc(io, dir_part, alloc)) |real_parent_z| {
                defer alloc.free(real_parent_z);
                var joined: std.Io.Writer.Allocating = .init(alloc);
                defer joined.deinit();
                try joined.writer.writeAll(real_parent_z);
                var i: usize = tail.items.len;
                while (i > 0) {
                    i -= 1;
                    try joined.writer.writeByte('/');
                    try joined.writer.writeAll(tail.items[i]);
                }
                return lexicalNormalizeAbsAlloc(alloc, joined.written());
            } else |_| {}
            cur = dir_part;
        }
        return lexicalNormalizeAbsAlloc(alloc, abs_candidate);
    }
    return alloc.dupe(u8, abs_candidate);
}

fn readWholeChunked(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) !struct { data: []u8, sha256: [32]u8, mtime_ns: i128, has_nul: bool } {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var first = true;
    var has_nul = false;

    while (out.written().len < max_bytes) {
        var tmp: [16 * 1024]u8 = undefined;
        const want = @min(tmp.len, max_bytes - out.written().len);
        var iov = [_][]u8{tmp[0..want]};
        const n = file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        const slice = tmp[0..n];
        if (first) {
            first = false;
            if (std.mem.indexOfScalar(u8, slice[0..@min(slice.len, 8192)], 0) != null) has_nul = true;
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

fn detectImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return "image/jpeg";
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

fn utf8TruncatePrefix(bytes: []const u8, max_bytes: usize) []const u8 {
    if (bytes.len <= max_bytes) return bytes;
    var end = max_bytes;
    var steps: usize = 0;
    while (end > 0 and steps < 4 and (bytes[end] & 0xC0) == 0x80) {
        end -= 1;
        steps += 1;
    }
    return bytes[0..end];
}

const ReadMaxBytes: usize = 50 * 1024;
const EditMaxBytes: usize = 32 * 1024 * 1024;

fn executeReadDirectory(
    self: *Scheduler,
    slot: ToolSlot,
    call: ToolCall,
    path: []const u8,
    open_path: []const u8,
    offset_1based: usize,
    dir_limit: usize,
) !ToolResult {
    var dir = std.Io.Dir.cwd().openDir(self.io, open_path, .{ .iterate = true }) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    defer dir.close(self.io);

    const explicit_git = std.mem.eql(u8, std.fs.path.basename(std.mem.trimEnd(u8, open_path, "/")), ".git");
    var entries: std.ArrayList([]u8) = .empty;
    var it = dir.iterate();
    while (true) {
        const entry_opt = it.next(self.io) catch |err| {
            return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        const entry = entry_opt orelse break;
        if (!explicit_git and std.mem.eql(u8, entry.name, ".git")) continue;
        const formatted = switch (entry.kind) {
            .directory => try self.l2.print("{s}/", .{entry.name}),
            .sym_link => try self.l2.print("{s}@", .{entry.name}),
            else => try self.l2.dupe(u8, entry.name),
        };
        try entries.append(self.l2, formatted);
    }

    if (entries.items.len == 0) {
        return makeOk(self.l2, slot, call, "(empty directory)\n");
    }

    std.mem.sort([]u8, entries.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    const total = entries.items.len;
    if (offset_1based > total) {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Offset {d} is beyond end of directory ({d} entries total).", .{ path, offset_1based, total });
    }

    const start_idx = offset_1based - 1;
    const end_cap = @min(total, start_idx + dir_limit);
    var out: std.Io.Writer.Allocating = .init(self.l2);
    var shown_end: usize = start_idx;
    var truncated_by_bytes = false;

    for (entries.items[start_idx..end_cap], start_idx..) |name, idx| {
        const needed = name.len + 1;
        if (out.written().len > 0 and out.written().len + needed > ReadMaxBytes) {
            truncated_by_bytes = true;
            break;
        }
        try out.writer.writeAll(name);
        try out.writer.writeByte('\n');
        shown_end = idx + 1;
    }

    if (shown_end < total) {
        if (truncated_by_bytes) {
            try out.writer.print("\n[Showing entries {d}-{d} of {d} (50KB limit). Use offset={d} to continue.]", .{ offset_1based, shown_end, total, shown_end + 1 });
        } else {
            try out.writer.print("\n[Showing entries {d}-{d} of {d}. Use offset={d} to continue.]", .{ offset_1based, shown_end, total, shown_end + 1 });
        }
    }
    return makeOk(self.l2, slot, call, try out.toOwnedSlice());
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
    const has_explicit_limit = getOptInt(obj, "limit") != null;
    const file_limit: usize = if (getOptInt(obj, "limit")) |v| @intCast(@max(1, @min(5000, v))) else 2000;
    const dir_limit: usize = if (getOptInt(obj, "limit")) |v| @intCast(@max(1, @min(5000, v))) else 500;
    const line_numbers = getOptBool(obj, "line_numbers") orelse false;
    const raw_has_range = obj.contains("offset") or has_explicit_limit;

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const open_path = try resolveToolPathAlloc(self.l2, ws_root, path);
    const st = std.Io.Dir.cwd().statFile(self.io, open_path, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };

    if (st.kind == .directory) {
        return executeReadDirectory(self, slot, call, path, open_path, offset_1based, dir_limit);
    }

    const canon_path = try canonicalizeFileStatePathAlloc(self.io, self.l2, ws_root, path);
    const file = std.Io.Dir.cwd().openFile(self.io, open_path, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    defer file.close(self.io);

    var header_buf: [8192]u8 = undefined;
    var header_len: usize = 0;
    while (header_len < header_buf.len) {
        var iov = [_][]u8{header_buf[header_len..]};
        const n = file.readStreaming(self.io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
        };
        if (n == 0) break;
        header_len += n;
    }
    const header = header_buf[0..header_len];

    if (detectImageMime(header)) |mime| {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(header);
        var total_bytes: u64 = header.len;
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            var iov = [_][]u8{&chunk};
            const n = file.readStreaming(self.io, &iov) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
            };
            if (n == 0) break;
            hasher.update(chunk[0..n]);
            total_bytes += n;
        }
        var sha: [32]u8 = undefined;
        hasher.final(&sha);
        try self.jobs.recordFileState(canon_path, .{
            .mtime_ns = st.mtime.toNanoseconds(),
            .size = total_bytes,
            .sha256 = sha,
        });
        return makeOk(self.l2, slot, call, try self.l2.print(
            "[IMAGE path=\"{s}\" mime=\"{s}\" bytes={d}] Image file verified (reference @path in user prompt to attach visually).",
            .{ path, mime, total_bytes },
        ));
    }

    if (std.mem.indexOfScalar(u8, header, 0) != null) {
        return makeError(self.l2, slot, call, "[BINARY_FILE path=\"{s}\"] Non-text binary content detected (NUL byte in first 8KB). Do not read as text; use metadata/size tools instead.", .{path});
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var total_bytes: u64 = 0;
    var total_lines: usize = 0;
    var cur_line: usize = 1;
    var cur_line_bytes: usize = 0;
    var last_byte_was_nl = false;

    var out: std.Io.Writer.Allocating = .init(self.l2);
    var cur_line_buf: std.ArrayList(u8) = .empty;
    var shown_start: usize = 0;
    var shown_end: usize = 0;
    var truncated_by_bytes = false;
    var first_line_truncated = false;
    var first_line_full_bytes: usize = 0;
    var stopped_by_bytes = false;

    const end_line_excl = offset_1based +| file_limit;

    const flushLine = struct {
        fn emit(
            alloc: std.mem.Allocator,
            writer: *std.Io.Writer,
            line_no: usize,
            raw_line: []const u8,
            full_line_bytes: usize,
            has_nl: bool,
            use_line_nums: bool,
            has_range: bool,
            out_shown_start: *usize,
            out_shown_end: *usize,
            out_trunc_bytes: *bool,
            out_first_trunc: *bool,
            out_first_full: *usize,
            out_stopped: *bool,
            written_len: usize,
        ) !void {
            var formatted_buf: std.Io.Writer.Allocating = .init(alloc);
            defer formatted_buf.deinit();

            const trimmed_cr = if (use_line_nums or has_range) std.mem.trimEnd(u8, raw_line, "\r") else raw_line;
            if (use_line_nums) {
                try formatted_buf.writer.print("{d}: {s}\n", .{ line_no, trimmed_cr });
            } else if (has_range) {
                try formatted_buf.writer.print("{s}\n", .{trimmed_cr});
            } else {
                try formatted_buf.writer.writeAll(raw_line);
                if (has_nl) try formatted_buf.writer.writeByte('\n');
            }
            const formatted = formatted_buf.written();

            if (written_len == 0 and (full_line_bytes > ReadMaxBytes or formatted.len > ReadMaxBytes)) {
                const max_prefix = if (has_nl and !use_line_nums and !has_range) ReadMaxBytes - 1 else ReadMaxBytes;
                const prefix = utf8TruncatePrefix(formatted, max_prefix);
                try writer.writeAll(prefix);
                if (prefix.len == 0 or prefix[prefix.len - 1] != '\n') try writer.writeByte('\n');
                out_shown_start.* = line_no;
                out_shown_end.* = line_no;
                out_trunc_bytes.* = true;
                out_first_trunc.* = true;
                out_first_full.* = full_line_bytes;
                out_stopped.* = true;
                return;
            }
            if (written_len + formatted.len > ReadMaxBytes) {
                out_trunc_bytes.* = true;
                out_stopped.* = true;
                return;
            }
            try writer.writeAll(formatted);
            if (out_shown_start.* == 0) out_shown_start.* = line_no;
            out_shown_end.* = line_no;
        }
    }.emit;

    var chunk_buf: [16 * 1024]u8 = undefined;
    var first_chunk = true;
    while (true) {
        const chunk: []const u8 = if (first_chunk) blk: {
            first_chunk = false;
            if (header.len > 0) break :blk header;
            var iov = [_][]u8{&chunk_buf};
            const n = file.readStreaming(self.io, &iov) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
            };
            if (n == 0) break;
            break :blk chunk_buf[0..n];
        } else blk: {
            var iov = [_][]u8{&chunk_buf};
            const n = file.readStreaming(self.io, &iov) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
            };
            if (n == 0) break;
            break :blk chunk_buf[0..n];
        };

        hasher.update(chunk);
        total_bytes += chunk.len;

        var pos: usize = 0;
        while (pos < chunk.len) {
            const nl_opt = std.mem.indexOfScalarPos(u8, chunk, pos, '\n');
            const end = nl_opt orelse chunk.len;
            const seg = chunk[pos..end];
            const collecting = cur_line >= offset_1based and cur_line < end_line_excl and !stopped_by_bytes;
            if (collecting and seg.len > 0 and cur_line_buf.items.len <= ReadMaxBytes) {
                const take = @min(seg.len, (ReadMaxBytes + 1) - cur_line_buf.items.len);
                try cur_line_buf.appendSlice(self.l2, seg[0..take]);
            }
            cur_line_bytes += seg.len;

            if (nl_opt) |nl| {
                total_lines = cur_line;
                last_byte_was_nl = true;
                if (collecting) {
                    try flushLine(
                        self.l2,
                        &out.writer,
                        cur_line,
                        cur_line_buf.items,
                        cur_line_bytes,
                        true,
                        line_numbers,
                        raw_has_range,
                        &shown_start,
                        &shown_end,
                        &truncated_by_bytes,
                        &first_line_truncated,
                        &first_line_full_bytes,
                        &stopped_by_bytes,
                        out.written().len,
                    );
                }
                cur_line_buf.clearRetainingCapacity();
                cur_line += 1;
                cur_line_bytes = 0;
                pos = nl + 1;
            } else {
                last_byte_was_nl = false;
                break;
            }
        }
    }

    if (total_bytes > 0 and !last_byte_was_nl) {
        total_lines = cur_line;
        const collecting = cur_line >= offset_1based and cur_line < end_line_excl and !stopped_by_bytes;
        if (collecting) {
            try flushLine(
                self.l2,
                &out.writer,
                cur_line,
                cur_line_buf.items,
                cur_line_bytes,
                false,
                line_numbers,
                raw_has_range,
                &shown_start,
                &shown_end,
                &truncated_by_bytes,
                &first_line_truncated,
                &first_line_full_bytes,
                &stopped_by_bytes,
                out.written().len,
            );
        }
    }

    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    try self.jobs.recordFileState(canon_path, .{
        .mtime_ns = st.mtime.toNanoseconds(),
        .size = total_bytes,
        .sha256 = sha,
    });

    if (total_lines == 0) {
        if (offset_1based > 1) {
            return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Offset {d} is beyond end of file (0 lines total).", .{ path, offset_1based });
        }
        return makeOk(self.l2, slot, call, "");
    }
    if (offset_1based > total_lines) {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Offset {d} is beyond end of file ({d} lines total).", .{ path, offset_1based, total_lines });
    }

    if (first_line_truncated) {
        try out.writer.print(
            "\n[Line {d} exceeds 50KB limit ({d} bytes total). Use offset={d} to continue.]",
            .{ shown_start, first_line_full_bytes, shown_end + 1 },
        );
    } else if (shown_end < total_lines) {
        if (truncated_by_bytes) {
            try out.writer.print(
                "\n[Showing lines {d}-{d} of {d} (50KB limit). Use offset={d} to continue.]",
                .{ shown_start, shown_end, total_lines, shown_end + 1 },
            );
        } else {
            try out.writer.print(
                "\n[Showing lines {d}-{d} of {d}. Use offset={d} to continue.]",
                .{ shown_start, shown_end, total_lines, shown_end + 1 },
            );
        }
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

const EditOp = struct {
    old_text: []const u8,
    new_text: []const u8,
};

const ParsedEditOps = struct {
    ops: []EditOp,
    replace_all: bool,
};

fn extractEditOpFromObj(eo: std.json.ObjectMap) ?EditOp {
    const old_text = getOptStr(eo, "old_text") orelse getOptStr(eo, "oldText") orelse return null;
    const new_text = getOptStr(eo, "new_text") orelse getOptStr(eo, "newText") orelse return null;
    return .{ .old_text = old_text, .new_text = new_text };
}

fn parseEditOps(alloc: std.mem.Allocator, obj: std.json.ObjectMap) !ParsedEditOps {
    var ops: std.ArrayList(EditOp) = .empty;
    errdefer ops.deinit(alloc);

    if (obj.get("edits")) |ev| {
        switch (ev) {
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) return error.MalformedEditArgs;
                    const op = extractEditOpFromObj(item.object) orelse return error.MalformedEditArgs;
                    try ops.append(alloc, op);
                }
            },
            .object => |eo| {
                const op = extractEditOpFromObj(eo) orelse return error.MalformedEditArgs;
                try ops.append(alloc, op);
            },
            .string => |s| {
                const sub = std.json.parseFromSlice(std.json.Value, alloc, s, .{ .ignore_unknown_fields = true }) catch return error.MalformedEditArgs;
                switch (sub.value) {
                    .array => |arr| {
                        for (arr.items) |item| {
                            if (item != .object) return error.MalformedEditArgs;
                            const op = extractEditOpFromObj(item.object) orelse return error.MalformedEditArgs;
                            try ops.append(alloc, op);
                        }
                    },
                    .object => |eo| {
                        const op = extractEditOpFromObj(eo) orelse return error.MalformedEditArgs;
                        try ops.append(alloc, op);
                    },
                    else => return error.MalformedEditArgs,
                }
            },
            else => return error.MalformedEditArgs,
        }
    }

    const has_top_old = obj.contains("old_text") or obj.contains("oldText");
    const has_top_new = obj.contains("new_text") or obj.contains("newText");
    if (has_top_old or has_top_new) {
        const op = extractEditOpFromObj(obj) orelse return error.MalformedEditArgs;
        try ops.append(alloc, op);
    }

    if (ops.items.len == 0) return error.MalformedEditArgs;
    for (ops.items) |op| {
        if (op.old_text.len == 0) return error.EmptyOldText;
    }

    return .{
        .ops = try ops.toOwnedSlice(alloc),
        .replace_all = getOptBool(obj, "replace_all") orelse false,
    };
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
    if (path.len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Empty 'path'.", .{});

    const parsed_ops = parseEditOps(self.l2, obj) catch |err| switch (err) {
        error.EmptyOldText => return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] 'old_text' must not be empty.", .{}),
        error.MalformedEditArgs => return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Provide 'edits' array or 'old_text' + 'new_text'.", .{}),
        else => return err,
    };

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const open_path = try resolveToolPathAlloc(self.l2, ws_root, path);
    const canon_path = try canonicalizeFileStatePathAlloc(self.io, self.l2, ws_root, path);

    const expected = self.jobs.getFileState(canon_path) orelse
        return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] You MUST call read(\"{s}\") before editing.", .{path});

    const st = std.Io.Dir.cwd().statFile(self.io, open_path, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (st.kind != .file) {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Target is not a regular file.", .{path});
    }
    if (st.size > EditMaxBytes) {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] File size ({d} bytes) exceeds 32 MiB edit limit.", .{ path, st.size });
    }

    const cur = readWholeChunked(self.io, self.l2, open_path, EditMaxBytes + 1) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (cur.data.len > EditMaxBytes) {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] File size exceeds 32 MiB edit limit.", .{path});
    }
    if (!std.mem.eql(u8, &expected.sha256, &cur.sha256)) {
        return makeError(
            self.l2,
            slot,
            call,
            "[STALE_FILE path=\"{s}\"] File changed on disk since last read (expected sha256={x}, found={x}). Call read(\"{s}\") before editing again.",
            .{ path, expected.sha256[0..4], cur.sha256[0..4], path },
        );
    }

    const new_bytes = switch (try computeEdits(self.l2, cur.data, parsed_ops.ops, parsed_ops.replace_all)) {
        .ok => |nb| nb,
        .not_found => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text not found.", .{path}),
        .multiple => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text matched multiple locations; provide more context or set replace_all=true.", .{path}),
        .overlap => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Overlapping edits detected; merge overlapping edits into one.", .{path}),
    };

    const snap_id = try replaceTracked(self, canon_path, cur.data, new_bytes);

    var res = if (snap_id) |bid|
        try makeOk(self.l2, slot, call, try self.l2.print("edited {s} ({d} bytes; blob_snapshot=blob_{d}.dat)", .{ path, new_bytes.len, bid }))
    else
        try makeOk(self.l2, slot, call, try self.l2.print("edited {s} ({d} bytes)", .{ path, new_bytes.len }));
    res.display_json = (buildDiffDisplayJson(self.l2, path, cur.data, new_bytes) catch null) orelse "";
    return res;
}

const EditOutcome = union(enum) { ok: []u8, not_found, multiple, overlap };

const EditSpan = struct {
    start: usize,
    len: usize,
    new_text: []const u8,
};

const LineSpan = struct {
    start: usize,
    end: usize,
};

fn normalizeToLfAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try w.writer.writeByte('\n');
        } else {
            try w.writer.writeByte(text[i]);
        }
    }
    return w.toOwnedSlice();
}

fn fuzzyNormalizeAlloc(alloc: std.mem.Allocator, lf_text: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    var line_it = std.mem.splitScalar(u8, lf_text, '\n');
    var first_line = true;
    while (line_it.next()) |raw_line| {
        if (!first_line) try w.writer.writeByte('\n');
        first_line = false;
        var line_buf: std.Io.Writer.Allocating = .init(alloc);
        defer line_buf.deinit();
        var i: usize = 0;
        while (i < raw_line.len) {
            const b = raw_line[i];
            if (b < 0x80) {
                try line_buf.writer.writeByte(b);
                i += 1;
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (i + seq_len > raw_line.len) {
                try line_buf.writer.writeByte(b);
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(raw_line[i .. i + seq_len]) catch {
                try line_buf.writer.writeByte(b);
                i += 1;
                continue;
            };
            switch (cp) {
                0x2018, 0x2019, 0x201A, 0x201B => try line_buf.writer.writeByte('\''),
                0x201C, 0x201D, 0x201E, 0x201F => try line_buf.writer.writeByte('"'),
                0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212 => try line_buf.writer.writeByte('-'),
                0x00A0, 0x2002...0x200A, 0x202F, 0x205F, 0x3000 => try line_buf.writer.writeByte(' '),
                else => try line_buf.writer.writeAll(raw_line[i .. i + seq_len]),
            }
            i += seq_len;
        }
        const trimmed = std.mem.trimEnd(u8, line_buf.written(), " \t\r");
        try w.writer.writeAll(trimmed);
    }
    return w.toOwnedSlice();
}

fn collectLineSpans(alloc: std.mem.Allocator, text: []const u8) ![]LineSpan {
    var spans: std.ArrayList(LineSpan) = .empty;
    errdefer spans.deinit(alloc);
    var start: usize = 0;
    while (start < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const end = if (nl) |p| p + 1 else text.len;
        try spans.append(alloc, .{ .start = start, .end = end });
        start = end;
    }
    if (text.len == 0) try spans.append(alloc, .{ .start = 0, .end = 0 });
    return spans.toOwnedSlice(alloc);
}

fn widenReplacementsToLines(
    alloc: std.mem.Allocator,
    norm_body: []const u8,
    fuzzy_body: []const u8,
    fuzzy_spans: []const EditSpan,
) ![]EditSpan {
    const norm_lines = try collectLineSpans(alloc, norm_body);
    defer alloc.free(norm_lines);
    const fuzzy_lines = try collectLineSpans(alloc, fuzzy_body);
    defer alloc.free(fuzzy_lines);
    if (norm_lines.len != fuzzy_lines.len) return error.LineCountMismatch;

    const Group = struct {
        start_line: usize,
        end_line: usize,
        spans: std.ArrayList(EditSpan),
    };
    var groups: std.ArrayList(Group) = .empty;
    defer {
        for (groups.items) |*g| g.spans.deinit(alloc);
        groups.deinit(alloc);
    }

    for (fuzzy_spans) |sp| {
        const sp_end = sp.start + sp.len;
        var s_line: ?usize = null;
        for (fuzzy_lines, 0..) |fl, li| {
            if (sp.start >= fl.start and sp.start < fl.end) {
                s_line = li;
                break;
            }
        }
        const start_line = s_line orelse return error.LineSpanOutOfBounds;
        var end_line = start_line;
        while (end_line < fuzzy_lines.len and fuzzy_lines[end_line].end < sp_end) {
            end_line += 1;
        }
        if (end_line >= fuzzy_lines.len) return error.LineSpanOutOfBounds;
        const end_excl = end_line + 1;

        if (groups.items.len > 0 and start_line < groups.items[groups.items.len - 1].end_line) {
            var cur = &groups.items[groups.items.len - 1];
            cur.end_line = @max(cur.end_line, end_excl);
            try cur.spans.append(alloc, sp);
        } else {
            var new_spans: std.ArrayList(EditSpan) = .empty;
            errdefer new_spans.deinit(alloc);
            try new_spans.append(alloc, sp);
            try groups.append(alloc, .{
                .start_line = start_line,
                .end_line = end_excl,
                .spans = new_spans,
            });
        }
    }

    var out: std.ArrayList(EditSpan) = .empty;
    errdefer out.deinit(alloc);
    for (groups.items) |g| {
        const f_start = fuzzy_lines[g.start_line].start;
        const f_end = fuzzy_lines[g.end_line - 1].end;
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        var cursor = f_start;
        for (g.spans.items) |sp| {
            try w.writer.writeAll(fuzzy_body[cursor..sp.start]);
            try w.writer.writeAll(sp.new_text);
            cursor = sp.start + sp.len;
        }
        try w.writer.writeAll(fuzzy_body[cursor..f_end]);
        const n_start = norm_lines[g.start_line].start;
        const n_end = norm_lines[g.end_line - 1].end;
        try out.append(alloc, .{
            .start = n_start,
            .len = n_end - n_start,
            .new_text = try w.toOwnedSlice(),
        });
    }
    return out.toOwnedSlice(alloc);
}

fn lineEndingAtOffset(orig_body: []const u8, offset: usize) []const u8 {
    const pos = @min(offset, orig_body.len);
    const lf = std.mem.indexOfScalarPos(u8, orig_body, pos, '\n') orelse
        std.mem.lastIndexOfScalar(u8, orig_body[0..pos], '\n') orelse {
        return if (std.mem.indexOfScalar(u8, orig_body, '\r') != null) "\r" else "\n";
    };
    return if (lf > 0 and orig_body[lf - 1] == '\r') "\r\n" else "\n";
}

fn applyReplacementsToOriginal(alloc: std.mem.Allocator, bom: []const u8, orig_body: []const u8, norm_spans: []const EditSpan) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(bom);

    var ends_with_cr = false;
    const pushPart = struct {
        fn call(writer: *std.Io.Writer, cr_flag: *bool, part: []const u8) !void {
            if (part.len == 0) return;
            if (cr_flag.* and part[0] == '\n') try writer.writeByte('\n');
            try writer.writeAll(part);
            cr_flag.* = (part[part.len - 1] == '\r');
        }
    }.call;

    if (std.mem.indexOfScalar(u8, orig_body, '\r') == null) {
        var pos: usize = 0;
        for (norm_spans) |sp| {
            try w.writer.writeAll(orig_body[pos..sp.start]);
            try w.writer.writeAll(sp.new_text);
            pos = sp.start + sp.len;
        }
        try w.writer.writeAll(orig_body[pos..]);
        return w.toOwnedSlice();
    }

    var orig_cursor: usize = 0;
    var norm_cursor: usize = 0;
    const toOriginal = struct {
        fn call(body: []const u8, oc: *usize, nc: *usize, target_norm: usize) usize {
            while (nc.* < target_norm and oc.* < body.len) {
                if (oc.* + 1 < body.len and body[oc.*] == '\r' and body[oc.* + 1] == '\n') {
                    oc.* += 2;
                    nc.* += 1;
                } else {
                    oc.* += 1;
                    nc.* += 1;
                }
            }
            return oc.*;
        }
    }.call;

    var pos: usize = 0;
    for (norm_spans) |sp| {
        const orig_start = toOriginal(orig_body, &orig_cursor, &norm_cursor, sp.start);
        try pushPart(&w.writer, &ends_with_cr, orig_body[pos..orig_start]);
        const ending = lineEndingAtOffset(orig_body, orig_start);
        if (std.mem.eql(u8, ending, "\n")) {
            try pushPart(&w.writer, &ends_with_cr, sp.new_text);
        } else {
            const converted = if (std.mem.eql(u8, ending, "\r\n"))
                try replaceLfWithCrlf(alloc, sp.new_text)
            else blk: {
                const dup = try alloc.dupe(u8, sp.new_text);
                for (dup) |*c| if (c.* == '\n') {
                    c.* = '\r';
                };
                break :blk dup;
            };
            defer alloc.free(converted);
            try pushPart(&w.writer, &ends_with_cr, converted);
        }
        pos = toOriginal(orig_body, &orig_cursor, &norm_cursor, sp.start + sp.len);
    }
    try pushPart(&w.writer, &ends_with_cr, orig_body[pos..]);
    return w.toOwnedSlice();
}

/// Multi-edit replacement engine shared by `edit` and approval preview (BOM/CRLF preserving + fuzzy fallback).
fn computeEdits(alloc: std.mem.Allocator, data: []const u8, ops: []const EditOp, replace_all: bool) !EditOutcome {
    const bom: []const u8 = if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) data[0..3] else "";
    const orig_body = data[bom.len..];
    const norm_body = try normalizeToLfAlloc(alloc, orig_body);
    defer alloc.free(norm_body);

    var norm_ops: std.ArrayList(EditOp) = .empty;
    defer {
        for (norm_ops.items) |op| {
            alloc.free(op.old_text);
            alloc.free(op.new_text);
        }
        norm_ops.deinit(alloc);
    }
    for (ops) |op| {
        try norm_ops.append(alloc, .{
            .old_text = try normalizeToLfAlloc(alloc, op.old_text),
            .new_text = try normalizeToLfAlloc(alloc, op.new_text),
        });
    }

    var spans: std.ArrayList(EditSpan) = .empty;
    defer spans.deinit(alloc);
    var used_fuzzy = false;

    for (norm_ops.items) |op| {
        const first_opt = std.mem.indexOf(u8, norm_body, op.old_text);
        const first = first_opt orelse {
            used_fuzzy = true;
            break;
        };
        if (!replace_all) {
            if (std.mem.indexOfPos(u8, norm_body, first + op.old_text.len, op.old_text) != null) return .multiple;
            try spans.append(alloc, .{ .start = first, .len = op.old_text.len, .new_text = op.new_text });
        } else {
            var pos: usize = first;
            while (true) {
                try spans.append(alloc, .{ .start = pos, .len = op.old_text.len, .new_text = op.new_text });
                pos = std.mem.indexOfPos(u8, norm_body, pos + op.old_text.len, op.old_text) orelse break;
            }
        }
    }

    var fuzzy_body: []u8 = &.{};
    defer if (fuzzy_body.len > 0) alloc.free(fuzzy_body);

    if (used_fuzzy) {
        spans.clearRetainingCapacity();
        fuzzy_body = try fuzzyNormalizeAlloc(alloc, norm_body);
        for (norm_ops.items) |op| {
            const f_old = try fuzzyNormalizeAlloc(alloc, op.old_text);
            defer alloc.free(f_old);
            if (f_old.len == 0) return .not_found;
            const first = std.mem.indexOf(u8, fuzzy_body, f_old) orelse return .not_found;
            if (!replace_all) {
                if (std.mem.indexOfPos(u8, fuzzy_body, first + f_old.len, f_old) != null) return .multiple;
                try spans.append(alloc, .{ .start = first, .len = f_old.len, .new_text = op.new_text });
            } else {
                var pos: usize = first;
                while (true) {
                    try spans.append(alloc, .{ .start = pos, .len = f_old.len, .new_text = op.new_text });
                    pos = std.mem.indexOfPos(u8, fuzzy_body, pos + f_old.len, f_old) orelse break;
                }
            }
        }
    }

    std.mem.sort(EditSpan, spans.items, {}, struct {
        fn lt(_: void, a: EditSpan, b: EditSpan) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.len < b.len;
        }
    }.lt);

    for (1..spans.items.len) |i| {
        const prev = spans.items[i - 1];
        const cur = spans.items[i];
        if (prev.start + prev.len > cur.start) return .overlap;
    }

    const final_spans: []EditSpan = if (used_fuzzy)
        try widenReplacementsToLines(alloc, norm_body, fuzzy_body, spans.items)
    else
        spans.items;
    defer if (used_fuzzy) {
        for (final_spans) |sp| alloc.free(sp.new_text);
        alloc.free(final_spans);
    };

    return .{ .ok = try applyReplacementsToOriginal(alloc, bom, orig_body, final_spans) };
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
    if (path.len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Empty 'path'.", .{});
    const content = getOptStr(obj, "content") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Missing 'content'.", .{});

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const open_path = try resolveToolPathAlloc(self.l2, ws_root, path);
    const canon_path = try canonicalizeFileStatePathAlloc(self.io, self.l2, ws_root, path);

    var prev_content: ?[]const u8 = null;
    if (std.Io.Dir.cwd().statFile(self.io, open_path, .{})) |st| {
        if (st.kind != .file) {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Target exists and is not a regular file.", .{path});
        }
        if (st.size <= EditMaxBytes) {
            const cur = readWholeChunked(self.io, self.l2, open_path, EditMaxBytes + 1) catch |err| {
                return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
            };
            if (cur.data.len <= EditMaxBytes) prev_content = cur.data;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
    }

    _ = try replaceTracked(self, canon_path, prev_content, content);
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

fn shouldSkipWalkDir(name: []const u8) bool {
    const skipped = [_][]const u8{
        ".git",
        "node_modules",
        ".zig-cache",
        "zig-out",
        ".zbit",
        ".venv",
        "venv",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        "target",
        "dist",
        "build",
        ".next",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn matchGlobCharClass(pat: []const u8, ch: u8) ?struct { matched: bool, next_pos: usize } {
    if (pat.len < 2 or pat[0] != '[') return null;
    var i: usize = 1;
    var negated = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negated = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pat.len) {
        if (pat[i] == ']' and !first) {
            return .{ .matched = if (negated) !matched else matched, .next_pos = i + 1 };
        }
        first = false;
        var c1 = pat[i];
        if (c1 == '\\' and i + 1 < pat.len) {
            i += 1;
            c1 = pat[i];
        }
        i += 1;
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            i += 1;
            var c2 = pat[i];
            if (c2 == '\\' and i + 1 < pat.len) {
                i += 1;
                c2 = pat[i];
            }
            i += 1;
            if (c1 <= c2 and ch >= c1 and ch <= c2) matched = true;
        } else {
            if (ch == c1) matched = true;
        }
    }
    return null;
}

fn matchGlobSegment(pat: []const u8, seg: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < seg.len) {
        if (p < pat.len) {
            if (pat[p] == '*') {
                star_p = p;
                star_t = t;
                p += 1;
                continue;
            }
            if (pat[p] == '?') {
                const seq_len = std.unicode.utf8ByteSequenceLength(seg[t]) catch 1;
                p += 1;
                t += @min(seq_len, seg.len - t);
                continue;
            }
            if (pat[p] == '[') {
                if (matchGlobCharClass(pat[p..], seg[t])) |cc| {
                    if (cc.matched) {
                        p += cc.next_pos;
                        t += 1;
                        continue;
                    }
                } else if (pat[p] == seg[t]) {
                    p += 1;
                    t += 1;
                    continue;
                }
            } else if (pat[p] == '\\' and p + 1 < pat.len) {
                if (pat[p + 1] == seg[t]) {
                    p += 2;
                    t += 1;
                    continue;
                }
            } else if (pat[p] == seg[t]) {
                p += 1;
                t += 1;
                continue;
            }
        }
        if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            if (star_t > seg.len) return false;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pat.len and pat[p] == '*') : (p += 1) {}
    return p == pat.len;
}

fn matchGlobSegments(pat_segs: []const []const u8, path_segs: []const []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < path_segs.len) {
        if (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) {
            star_p = p;
            star_t = t;
            p += 1;
            continue;
        }
        if (p < pat_segs.len and matchGlobSegment(pat_segs[p], path_segs[t])) {
            p += 1;
            t += 1;
            continue;
        }
        if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pat_segs.len and std.mem.eql(u8, pat_segs[p], "**")) : (p += 1) {}
    return p == pat_segs.len;
}

fn stripLeadingDotSlash(raw: []const u8) []const u8 {
    var s = raw;
    while (std.mem.startsWith(u8, s, "./")) {
        s = s[2..];
    }
    return s;
}

fn matchGlobNoBraces(alloc: std.mem.Allocator, raw_pattern: []const u8, rel_path: []const u8) bool {
    const pat = stripLeadingDotSlash(raw_pattern);
    const path = stripLeadingDotSlash(rel_path);
    if (pat.len == 0) return false;

    if (std.mem.indexOfScalar(u8, pat, '/') == null) {
        const base = std.fs.path.basename(path);
        return matchGlobSegment(pat, base);
    }

    const trimmed_pat = if (pat.len > 1 and pat[0] == '/') pat[1..] else pat;
    var pat_segs: std.ArrayList([]const u8) = .empty;
    defer pat_segs.deinit(alloc);
    var pit = std.mem.splitScalar(u8, trimmed_pat, '/');
    while (pit.next()) |s| {
        if (s.len > 0) pat_segs.append(alloc, s) catch return false;
    }

    var path_segs: std.ArrayList([]const u8) = .empty;
    defer path_segs.deinit(alloc);
    var tit = std.mem.splitScalar(u8, path, '/');
    while (tit.next()) |s| {
        if (s.len > 0) path_segs.append(alloc, s) catch return false;
    }

    // Trailing `/**` must match at least one segment beneath the prefix directory.
    if (pat_segs.items.len >= 2 and std.mem.eql(u8, pat_segs.items[pat_segs.items.len - 1], "**")) {
        if (path_segs.items.len < pat_segs.items.len) return false;
    }
    return matchGlobSegments(pat_segs.items, path_segs.items);
}

fn matchGlobPath(alloc: std.mem.Allocator, pattern: []const u8, rel_path: []const u8) bool {
    return matchGlobBraced(alloc, pattern, rel_path, 0);
}

fn matchGlobBraced(alloc: std.mem.Allocator, pattern: []const u8, rel_path: []const u8, depth: usize) bool {
    if (depth >= 8) return matchGlobNoBraces(alloc, pattern, rel_path);

    var open_idx: ?usize = null;
    var brace_depth: usize = 0;
    var close_idx: ?usize = null;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\' and i + 1 < pattern.len) {
            i += 1;
            continue;
        }
        if (pattern[i] == '{') {
            if (brace_depth == 0) open_idx = i;
            brace_depth += 1;
        } else if (pattern[i] == '}' and brace_depth > 0) {
            brace_depth -= 1;
            if (brace_depth == 0) {
                close_idx = i;
                break;
            }
        }
    }

    const oi = open_idx orelse return matchGlobNoBraces(alloc, pattern, rel_path);
    const ci = close_idx orelse return matchGlobNoBraces(alloc, pattern, rel_path);

    const prefix = pattern[0..oi];
    const body = pattern[oi + 1 .. ci];
    const suffix = pattern[ci + 1 ..];

    var start: usize = 0;
    var sub_depth: usize = 0;
    var j: usize = 0;
    while (j <= body.len) : (j += 1) {
        const at_sep = if (j == body.len) true else blk: {
            if (body[j] == '\\' and j + 1 < body.len) {
                j += 1;
                break :blk false;
            }
            if (body[j] == '{') {
                sub_depth += 1;
            } else if (body[j] == '}' and sub_depth > 0) {
                sub_depth -= 1;
            } else if (body[j] == ',' and sub_depth == 0) {
                break :blk true;
            }
            break :blk false;
        };
        if (at_sep) {
            const alt = body[start..j];
            const expanded = alloc.print("{s}{s}{s}", .{ prefix, alt, suffix }) catch return false;
            defer alloc.free(expanded);
            if (matchGlobBraced(alloc, expanded, rel_path, depth + 1)) return true;
            start = j + 1;
        }
    }
    return false;
}

const IgnoreRule = struct {
    /// Directory prefix relative to walk root (`""` for walk root or ancestor rules).
    scope_prefix: []const u8,
    pattern: []const u8,
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

fn trimIgnoreLine(raw_line: []const u8) []const u8 {
    var s = std.mem.trimEnd(u8, raw_line, "\r");
    while (s.len > 0 and (s[s.len - 1] == ' ' or s[s.len - 1] == '\t')) {
        if (s.len >= 2 and s[s.len - 2] == '\\') break;
        s = s[0 .. s.len - 1];
    }
    return s;
}

fn parseIgnoreFileInto(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    file_name: []const u8,
    scope_prefix: []const u8,
    out_rules: *std.ArrayList(IgnoreRule),
) void {
    const data = dir.readFileAlloc(io, file_name, alloc, .limited(512 * 1024)) catch return;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = trimIgnoreLine(raw);
        if (line.len == 0) continue;
        if (line[0] == '#') continue;

        var pat = line;
        var negated = false;
        if (pat[0] == '!') {
            negated = true;
            pat = pat[1..];
        }
        if (pat.len == 0) continue;

        var dir_only = false;
        if (pat[pat.len - 1] == '/') {
            dir_only = true;
            pat = std.mem.trimEnd(u8, pat, "/");
        }
        if (pat.len == 0) continue;

        var anchored = false;
        if (pat[0] == '/') {
            anchored = true;
            pat = pat[1..];
        } else if (std.mem.indexOfScalar(u8, pat, '/') != null) {
            anchored = true;
        }
        if (pat.len == 0) continue;

        out_rules.append(alloc, .{
            .scope_prefix = scope_prefix,
            .pattern = pat,
            .negated = negated,
            .dir_only = dir_only,
            .anchored = anchored,
        }) catch return;
    }
}

fn isIgnoredByRules(alloc: std.mem.Allocator, rules: []const IgnoreRule, rel_path: []const u8, name: []const u8, is_dir: bool) bool {
    var ignored = false;
    for (rules) |rule| {
        if (rule.dir_only and !is_dir) continue;
        const sub_rel: []const u8 = if (rule.scope_prefix.len == 0)
            rel_path
        else if (std.mem.startsWith(u8, rel_path, rule.scope_prefix) and
            rel_path.len > rule.scope_prefix.len and
            rel_path[rule.scope_prefix.len] == '/')
            rel_path[rule.scope_prefix.len + 1 ..]
        else
            continue;

        const matched = if (rule.anchored) blk: {
            if (std.mem.indexOfScalar(u8, rule.pattern, '/') == null) {
                break :blk matchGlobSegment(rule.pattern, sub_rel);
            }
            break :blk matchGlobPath(alloc, rule.pattern, sub_rel);
        } else matchGlobSegment(rule.pattern, name);

        if (matched) ignored = !rule.negated;
    }
    return ignored;
}

fn loadAncestorIgnoreRules(
    io: std.Io,
    alloc: std.mem.Allocator,
    root_abs: []const u8,
    out_rules: *std.ArrayList(IgnoreRule),
) void {
    var ancestors: std.ArrayList([]const u8) = .empty;
    defer ancestors.deinit(alloc);

    var cur: []const u8 = root_abs;
    while (true) {
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        ancestors.append(alloc, parent) catch break;
        var pdir = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch break;
        const has_git = blk: {
            pdir.access(io, ".git", .{}) catch break :blk false;
            break :blk true;
        };
        pdir.close(io);
        if (has_git) break;
        cur = parent;
    }

    var idx = ancestors.items.len;
    while (idx > 0) {
        idx -= 1;
        var d = std.Io.Dir.openDirAbsolute(io, ancestors.items[idx], .{}) catch continue;
        defer d.close(io);
        parseIgnoreFileInto(io, alloc, d, ".gitignore", "", out_rules);
        parseIgnoreFileInto(io, alloc, d, ".ignore", "", out_rules);
    }
}

const WalkDirFrame = struct {
    rel_prefix: []const u8,
    rule_base_len: usize,
};

fn walkStreamingFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    root_open_path: []const u8,
    ctx: anytype,
    comptime onFile: fn (ctx: @TypeOf(ctx), root_dir: std.Io.Dir, rel_path: []const u8) anyerror!bool,
) !void {
    var root_dir = try std.Io.Dir.cwd().openDir(io, root_open_path, .{ .iterate = true });
    defer root_dir.close(io);

    var visited_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer visited_dirs.deinit(alloc);

    var rules: std.ArrayList(IgnoreRule) = .empty;
    defer rules.deinit(alloc);

    if (std.Io.Dir.cwd().realPathFileAlloc(io, root_open_path, alloc)) |root_real_z| {
        const root_real = try alloc.dupe(u8, root_real_z);
        alloc.free(root_real_z);
        try visited_dirs.put(alloc, root_real, {});
        loadAncestorIgnoreRules(io, alloc, root_real, &rules);
    } else |_| {}

    var stack: std.ArrayList(WalkDirFrame) = .empty;
    defer stack.deinit(alloc);
    try stack.append(alloc, .{ .rel_prefix = "", .rule_base_len = rules.items.len });

    const ChildEntry = struct {
        name: []const u8,
        kind: std.Io.File.Kind,
    };

    while (stack.items.len > 0) {
        const frame = stack.pop().?;
        rules.items.len = frame.rule_base_len;

        var d = if (frame.rel_prefix.len == 0)
            root_dir
        else
            root_dir.openDir(io, frame.rel_prefix, .{ .iterate = true }) catch continue;
        defer if (frame.rel_prefix.len != 0) d.close(io);

        parseIgnoreFileInto(io, alloc, d, ".gitignore", frame.rel_prefix, &rules);
        parseIgnoreFileInto(io, alloc, d, ".ignore", frame.rel_prefix, &rules);
        const child_rule_len = rules.items.len;

        var children: std.ArrayList(ChildEntry) = .empty;
        var it = d.iterate();
        while (it.next(io) catch null) |entry| {
            try children.append(alloc, .{
                .name = try alloc.dupe(u8, entry.name),
                .kind = entry.kind,
            });
        }
        std.mem.sort(ChildEntry, children.items, {}, struct {
            fn lt(_: void, a: ChildEntry, b: ChildEntry) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);

        var subdirs: std.ArrayList([]const u8) = .empty;
        for (children.items) |entry| {
            var kind = entry.kind;
            var is_symlink_dir = false;
            if (kind == .sym_link) {
                const st = d.statFile(io, entry.name, .{ .follow_symlinks = true }) catch continue;
                kind = st.kind;
                if (kind == .directory) is_symlink_dir = true;
            }

            const rel_path = if (frame.rel_prefix.len == 0)
                entry.name
            else
                try alloc.print("{s}/{s}", .{ frame.rel_prefix, entry.name });

            if (kind == .directory) {
                if (shouldSkipWalkDir(entry.name)) continue;
                if (isIgnoredByRules(alloc, rules.items, rel_path, entry.name, true)) continue;
                if (is_symlink_dir) {
                    const real_sub_z = d.realPathFileAlloc(io, entry.name, alloc) catch continue;
                    const real_sub = try alloc.dupe(u8, real_sub_z);
                    alloc.free(real_sub_z);
                    if (visited_dirs.contains(real_sub)) continue;
                    try visited_dirs.put(alloc, real_sub, {});
                }
                try subdirs.append(alloc, rel_path);
            } else if (kind == .file) {
                if (std.mem.eql(u8, entry.name, ".gitignore") or std.mem.eql(u8, entry.name, ".ignore")) {
                    // Still allow explicit searches for ignore files if not ignored by rules
                }
                if (isIgnoredByRules(alloc, rules.items, rel_path, entry.name, false)) continue;
                const keep_going = try onFile(ctx, root_dir, rel_path);
                if (!keep_going) return;
            }
        }

        // Push subdirectories in reverse order so DFS pops them alphabetically.
        var si = subdirs.items.len;
        while (si > 0) {
            si -= 1;
            try stack.append(alloc, .{ .rel_prefix = subdirs.items[si], .rule_base_len = child_rule_len });
        }
    }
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
    if (pattern.len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"find\"] Empty 'pattern'.", .{});
    const root = getOptStr(obj, "path") orelse ".";
    const raw_limit = getOptInt(obj, "limit") orelse getOptInt(obj, "max_results");
    const max_res: usize = if (raw_limit) |v| @intCast(@max(1, @min(5000, v))) else 1000;

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };
    const root_open = try resolveToolPathAlloc(self.l2, ws_root, root);
    const root_st = std.Io.Dir.cwd().statFile(self.io, root_open, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Path not found: {s}", .{ root, @errorName(err) });
    };
    if (root_st.kind != .directory) {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Not a directory.", .{root});
    }

    const FindCtx = struct {
        alloc: std.mem.Allocator,
        pattern: []const u8,
        matches: std.ArrayList([]const u8) = .empty,
        collect_cap: usize = 100_000,

        fn onFile(c: *@This(), _: std.Io.Dir, rel_path: []const u8) !bool {
            if (matchGlobPath(c.alloc, c.pattern, rel_path)) {
                if (c.matches.items.len >= c.collect_cap) return false;
                try c.matches.append(c.alloc, rel_path);
            }
            return true;
        }
    };

    var fctx: FindCtx = .{ .alloc = self.l2, .pattern = pattern };
    walkStreamingFiles(self.io, self.l2, root_open, &fctx, FindCtx.onFile) catch |err| {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };

    if (fctx.matches.items.len == 0) {
        return makeOk(self.l2, slot, call, "(no matches)\n");
    }

    std.mem.sort([]const u8, fctx.matches.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var out: std.Io.Writer.Allocating = .init(self.l2);
    var count: usize = 0;
    var limit_reached = false;
    var bytes_truncated = false;
    const max_bytes: usize = 50 * 1024;

    for (fctx.matches.items) |mpath| {
        if (count >= max_res) {
            limit_reached = true;
            break;
        }
        if (out.written().len > 0 and out.written().len + mpath.len + 1 > max_bytes) {
            bytes_truncated = true;
            break;
        }
        try out.writer.writeAll(mpath);
        try out.writer.writeByte('\n');
        count += 1;
    }

    if (limit_reached) {
        try out.writer.print("[Truncated at {d} results; narrow 'path' or 'pattern']\n", .{max_res});
    } else if (bytes_truncated) {
        try out.writer.print("[Truncated at 50KB limit ({d} of {d} matches shown); narrow 'path' or 'pattern']\n", .{ count, fctx.matches.items.len });
    }
    return makeOk(self.l2, slot, call, try out.toOwnedSlice());
}

// ── Pure-Zig SIMD Literal Fast Path & Bounded Thompson NFA Regex Engine ──

const GrepOutputMode = enum { content, files_with_matches, count };

fn asciiLowerByte(b: u8) u8 {
    return if (b >= 'A' and b <= 'Z') b + 32 else b;
}

fn containsLiteralFast(haystack: []const u8, needle: []const u8, ignore_case: bool) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    if (!ignore_case) return std.mem.indexOf(u8, haystack, needle) != null;

    const first = asciiLowerByte(needle[0]);
    const is_alpha = first >= 'a' and first <= 'z';
    const limit = haystack.len - needle.len + 1;

    if (is_alpha) {
        const vec_len = 16;
        const Vec = @Vector(vec_len, u8);
        const mask_vec: Vec = @splat(0x20);
        const target_vec: Vec = @splat(first);
        var i: usize = 0;
        while (i + vec_len <= limit) : (i += vec_len) {
            const chunk: Vec = haystack[i..][0..vec_len].*;
            const lowered = chunk | mask_vec;
            const eq = lowered == target_vec;
            var mask: u16 = @bitCast(eq);
            while (mask != 0) {
                const k: usize = @ctz(mask);
                mask &= mask - 1;
                if (std.ascii.eqlIgnoreCase(haystack[i + k ..][0..needle.len], needle)) {
                    return true;
                }
            }
        }
        while (i < limit) : (i += 1) {
            if (asciiLowerByte(haystack[i]) == first and std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) {
                return true;
            }
        }
        return false;
    }

    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, haystack[0..limit], i, needle[0])) |pos| {
        if (std.ascii.eqlIgnoreCase(haystack[pos..][0..needle.len], needle)) return true;
        i = pos + 1;
    }
    return false;
}

fn hasRegexMetachars(pat: []const u8) bool {
    for (pat) |c| {
        switch (c) {
            '^', '$', '.', '*', '+', '?', '[', ']', '(', ')', '|', '{', '}', '\\' => return true,
            else => {},
        }
    }
    return false;
}

const RegexNfa = struct {
    const max_states: usize = 2048;
    const State = union(enum) {
        match,
        split: struct { a: u16, b: u16 },
        char: struct { byte: u8, next: u16 },
        any: u16,
        class: struct { bits: [4]u64, next: u16 },
        anchor_start: u16,
        anchor_end: u16,
        word_boundary: struct { negated: bool, next: u16 },
    };

    states: []State,
    start: u16,
    ignore_case: bool,
    anchored_start: bool,

    const Frag = struct {
        start: u16,
        outs: std.ArrayList(u16),
    };

    const Compiler = struct {
        alloc: std.mem.Allocator,
        pat: []const u8,
        pos: usize = 0,
        ignore_case: bool,
        states: std.ArrayList(State) = .empty,
        depth: usize = 0,

        fn addState(self: *Compiler, s: State) !u16 {
            if (self.states.items.len >= max_states) return error.PatternTooComplex;
            const id: u16 = @intCast(self.states.items.len);
            try self.states.append(self.alloc, s);
            return id;
        }

        fn patchOut(self: *Compiler, state_id: u16, target: u16) void {
            switch (self.states.items[state_id]) {
                .split => |*sp| {
                    if (sp.a == std.math.maxInt(u16)) sp.a = target;
                    if (sp.b == std.math.maxInt(u16)) sp.b = target;
                },
                .char => |*ch| ch.next = target,
                .any => |*nx| nx.* = target,
                .class => |*cl| cl.next = target,
                .anchor_start => |*nx| nx.* = target,
                .anchor_end => |*nx| nx.* = target,
                .word_boundary => |*wb| wb.next = target,
                .match => {},
            }
        }

        fn patchList(self: *Compiler, outs: *const std.ArrayList(u16), target: u16) void {
            for (outs.items) |sid| self.patchOut(sid, target);
        }

        fn setBit(bits: *[4]u64, b: u8) void {
            bits[b >> 6] |= (@as(u64, 1) << @as(u6, @intCast(b & 63)));
        }

        fn setClassByte(bits: *[4]u64, b: u8, ignore_case: bool) void {
            setBit(bits, b);
            if (ignore_case) {
                if (b >= 'a' and b <= 'z') setBit(bits, b - 32);
                if (b >= 'A' and b <= 'Z') setBit(bits, b + 32);
            }
        }

        fn shorthandBits(esc: u8) ?[4]u64 {
            var bits: [4]u64 = @splat(0);
            switch (esc) {
                'd', 'D' => {
                    for ('0'..'9' + 1) |c| setBit(&bits, @intCast(c));
                    if (esc == 'D') for (&bits) |*w| {
                        w.* = ~w.*;
                    };
                    return bits;
                },
                'w', 'W' => {
                    for ('0'..'9' + 1) |c| setBit(&bits, @intCast(c));
                    for ('a'..'z' + 1) |c| setBit(&bits, @intCast(c));
                    for ('A'..'Z' + 1) |c| setBit(&bits, @intCast(c));
                    setBit(&bits, '_');
                    if (esc == 'W') for (&bits) |*w| {
                        w.* = ~w.*;
                    };
                    return bits;
                },
                's', 'S' => {
                    for ([_]u8{ ' ', '\t', '\r', '\n', 0x0b, 0x0c }) |c| setBit(&bits, c);
                    if (esc == 'S') for (&bits) |*w| {
                        w.* = ~w.*;
                    };
                    return bits;
                },
                else => return null,
            }
        }

        fn emptyFrag(self: *Compiler) !Frag {
            const sid = try self.addState(.{ .split = .{ .a = std.math.maxInt(u16), .b = std.math.maxInt(u16) } });
            var outs: std.ArrayList(u16) = .empty;
            try outs.append(self.alloc, sid);
            return .{ .start = sid, .outs = outs };
        }

        fn cloneFrag(self: *Compiler, src_slice: []const u8) !Frag {
            var sub: Compiler = .{
                .alloc = self.alloc,
                .pat = src_slice,
                .ignore_case = self.ignore_case,
                .states = self.states,
                .depth = self.depth + 1,
            };
            const f = try sub.parseAlt();
            self.states = sub.states;
            return f;
        }

        fn parseAlt(self: *Compiler) anyerror!Frag {
            if (self.depth > 32) return error.PatternTooComplex;
            self.depth += 1;
            defer self.depth -= 1;

            var lhs = try self.parseConcat();
            while (self.pos < self.pat.len and self.pat[self.pos] == '|') {
                self.pos += 1;
                var rhs = try self.parseConcat();
                const sid = try self.addState(.{ .split = .{ .a = lhs.start, .b = rhs.start } });
                try lhs.outs.appendSlice(self.alloc, rhs.outs.items);
                rhs.outs.deinit(self.alloc);
                lhs.start = sid;
            }
            return lhs;
        }

        fn parseConcat(self: *Compiler) anyerror!Frag {
            var acc: ?Frag = null;
            while (self.pos < self.pat.len) {
                const c = self.pat[self.pos];
                if (c == '|' or c == ')') break;
                const next = try self.parseQuantified();
                if (acc) |*prev| {
                    self.patchList(&prev.outs, next.start);
                    prev.outs.deinit(self.alloc);
                    prev.outs = next.outs;
                } else {
                    acc = next;
                }
            }
            return acc orelse self.emptyFrag();
        }

        fn parseRepeatBounds(self: *Compiler) !?struct { min: usize, max: ?usize } {
            if (self.pos >= self.pat.len or self.pat[self.pos] != '{') return null;
            const save = self.pos;
            var p = self.pos + 1;
            const min_start = p;
            while (p < self.pat.len and self.pat[p] >= '0' and self.pat[p] <= '9') : (p += 1) {}
            if (p == min_start) {
                self.pos = save;
                return null;
            }
            const min_val = std.fmt.parseInt(usize, self.pat[min_start..p], 10) catch return error.InvalidRegex;
            var max_val: ?usize = min_val;
            if (p < self.pat.len and self.pat[p] == ',') {
                p += 1;
                const max_start = p;
                while (p < self.pat.len and self.pat[p] >= '0' and self.pat[p] <= '9') : (p += 1) {}
                if (p == max_start) {
                    max_val = null;
                } else {
                    max_val = std.fmt.parseInt(usize, self.pat[max_start..p], 10) catch return error.InvalidRegex;
                    if (max_val.? < min_val) return error.InvalidRegex;
                }
            }
            if (p >= self.pat.len or self.pat[p] != '}') return error.InvalidRegex;
            if (min_val > 64 or (max_val != null and max_val.? > 64)) return error.PatternTooComplex;
            self.pos = p + 1;
            return .{ .min = min_val, .max = max_val };
        }

        fn parseQuantified(self: *Compiler) anyerror!Frag {
            const atom_start_pos = self.pos;
            var frag = try self.parseAtom();
            const atom_slice = self.pat[atom_start_pos..self.pos];

            if (self.pos < self.pat.len) {
                const q = self.pat[self.pos];
                if (q == '*' or q == '+' or q == '?') {
                    self.pos += 1;
                    if (self.pos < self.pat.len and self.pat[self.pos] == '?') self.pos += 1;
                    if (self.pos < self.pat.len and (self.pat[self.pos] == '*' or self.pat[self.pos] == '+' or self.pat[self.pos] == '?')) {
                        return error.InvalidRegex;
                    }
                    switch (q) {
                        '?' => {
                            const sid = try self.addState(.{ .split = .{ .a = frag.start, .b = std.math.maxInt(u16) } });
                            try frag.outs.append(self.alloc, sid);
                            frag.start = sid;
                            return frag;
                        },
                        '*' => {
                            const sid = try self.addState(.{ .split = .{ .a = frag.start, .b = std.math.maxInt(u16) } });
                            self.patchList(&frag.outs, sid);
                            frag.outs.clearRetainingCapacity();
                            try frag.outs.append(self.alloc, sid);
                            frag.start = sid;
                            return frag;
                        },
                        '+' => {
                            const sid = try self.addState(.{ .split = .{ .a = frag.start, .b = std.math.maxInt(u16) } });
                            self.patchList(&frag.outs, sid);
                            frag.outs.clearRetainingCapacity();
                            try frag.outs.append(self.alloc, sid);
                            return frag;
                        },
                        else => unreachable,
                    }
                } else if (try self.parseRepeatBounds()) |bounds| {
                    if (self.pos < self.pat.len and self.pat[self.pos] == '?') self.pos += 1;
                    if (bounds.min == 0 and bounds.max != null and bounds.max.? == 0) {
                        frag.outs.deinit(self.alloc);
                        return self.emptyFrag();
                    }
                    var acc: ?Frag = null;
                    if (bounds.min > 0) {
                        acc = frag;
                        for (1..bounds.min) |_| {
                            const rep = try self.cloneFrag(atom_slice);
                            self.patchList(&acc.?.outs, rep.start);
                            acc.?.outs.deinit(self.alloc);
                            acc.?.outs = rep.outs;
                        }
                    } else {
                        frag.outs.deinit(self.alloc);
                    }
                    if (bounds.max) |mx| {
                        for (bounds.min..mx) |_| {
                            var opt_f = try self.cloneFrag(atom_slice);
                            const sid = try self.addState(.{ .split = .{ .a = opt_f.start, .b = std.math.maxInt(u16) } });
                            try opt_f.outs.append(self.alloc, sid);
                            opt_f.start = sid;
                            if (acc) |*prev| {
                                self.patchList(&prev.outs, opt_f.start);
                                prev.outs.deinit(self.alloc);
                                prev.outs = opt_f.outs;
                            } else {
                                acc = opt_f;
                            }
                        }
                    } else {
                        var star_f = try self.cloneFrag(atom_slice);
                        const sid = try self.addState(.{ .split = .{ .a = star_f.start, .b = std.math.maxInt(u16) } });
                        self.patchList(&star_f.outs, sid);
                        star_f.outs.clearRetainingCapacity();
                        try star_f.outs.append(self.alloc, sid);
                        star_f.start = sid;
                        if (acc) |*prev| {
                            self.patchList(&prev.outs, star_f.start);
                            prev.outs.deinit(self.alloc);
                            prev.outs = star_f.outs;
                        } else {
                            acc = star_f;
                        }
                    }
                    return acc orelse self.emptyFrag();
                }
            }
            return frag;
        }

        fn parseCharClass(self: *Compiler) !Frag {
            self.pos += 1; // skip '['
            var bits: [4]u64 = @splat(0);
            var negated = false;
            if (self.pos < self.pat.len and self.pat[self.pos] == '^') {
                negated = true;
                self.pos += 1;
            }
            var first = true;
            while (self.pos < self.pat.len) {
                if (self.pat[self.pos] == ']' and !first) {
                    self.pos += 1;
                    if (negated) {
                        for (&bits) |*w| w.* = ~w.*;
                        bits[0] &= ~(@as(u64, 1) << '\n');
                    }
                    const sid = try self.addState(.{ .class = .{ .bits = bits, .next = std.math.maxInt(u16) } });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                }
                first = false;
                if (self.pat[self.pos] == '\\') {
                    self.pos += 1;
                    if (self.pos >= self.pat.len) return error.InvalidRegex;
                    const esc = self.pat[self.pos];
                    self.pos += 1;
                    if (shorthandBits(esc)) |sbits| {
                        for (&bits, sbits) |*dst, src| dst.* |= src;
                        continue;
                    }
                    const lit: u8 = switch (esc) {
                        't' => '\t',
                        'n' => '\n',
                        'r' => '\r',
                        else => esc,
                    };
                    setClassByte(&bits, lit, self.ignore_case);
                    continue;
                }
                const c1 = self.pat[self.pos];
                self.pos += 1;
                if (self.pos + 1 < self.pat.len and self.pat[self.pos] == '-' and self.pat[self.pos + 1] != ']') {
                    self.pos += 1; // skip '-'
                    var c2 = self.pat[self.pos];
                    if (c2 == '\\') {
                        self.pos += 1;
                        if (self.pos >= self.pat.len) return error.InvalidRegex;
                        c2 = switch (self.pat[self.pos]) {
                            't' => '\t',
                            'n' => '\n',
                            'r' => '\r',
                            else => self.pat[self.pos],
                        };
                    }
                    self.pos += 1;
                    if (c1 > c2) return error.InvalidRegex;
                    var ch: usize = c1;
                    while (ch <= c2) : (ch += 1) {
                        setClassByte(&bits, @intCast(ch), self.ignore_case);
                    }
                } else {
                    setClassByte(&bits, c1, self.ignore_case);
                }
            }
            return error.InvalidRegex;
        }

        fn parseAtom(self: *Compiler) anyerror!Frag {
            if (self.pos >= self.pat.len) return error.InvalidRegex;
            const c = self.pat[self.pos];
            switch (c) {
                '*', '+', '?', '{' => return error.InvalidRegex,
                '^' => {
                    self.pos += 1;
                    const sid = try self.addState(.{ .anchor_start = std.math.maxInt(u16) });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                },
                '$' => {
                    self.pos += 1;
                    const sid = try self.addState(.{ .anchor_end = std.math.maxInt(u16) });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                },
                '.' => {
                    self.pos += 1;
                    const sid = try self.addState(.{ .any = std.math.maxInt(u16) });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                },
                '(' => {
                    self.pos += 1;
                    if (self.pos + 1 < self.pat.len and self.pat[self.pos] == '?' and self.pat[self.pos + 1] == ':') {
                        self.pos += 2;
                    }
                    const inner = try self.parseAlt();
                    if (self.pos >= self.pat.len or self.pat[self.pos] != ')') return error.InvalidRegex;
                    self.pos += 1;
                    return inner;
                },
                '[' => return self.parseCharClass(),
                '\\' => {
                    self.pos += 1;
                    if (self.pos >= self.pat.len) return error.InvalidRegex;
                    const esc = self.pat[self.pos];
                    self.pos += 1;
                    if (esc == 'b' or esc == 'B') {
                        const sid = try self.addState(.{ .word_boundary = .{ .negated = esc == 'B', .next = std.math.maxInt(u16) } });
                        var outs: std.ArrayList(u16) = .empty;
                        try outs.append(self.alloc, sid);
                        return .{ .start = sid, .outs = outs };
                    }
                    if (shorthandBits(esc)) |sbits| {
                        const sid = try self.addState(.{ .class = .{ .bits = sbits, .next = std.math.maxInt(u16) } });
                        var outs: std.ArrayList(u16) = .empty;
                        try outs.append(self.alloc, sid);
                        return .{ .start = sid, .outs = outs };
                    }
                    const lit: u8 = switch (esc) {
                        't' => '\t',
                        'n' => '\n',
                        'r' => '\r',
                        else => esc,
                    };
                    const sid = try self.addState(.{ .char = .{ .byte = if (self.ignore_case) asciiLowerByte(lit) else lit, .next = std.math.maxInt(u16) } });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                },
                else => {
                    self.pos += 1;
                    const sid = try self.addState(.{ .char = .{ .byte = if (self.ignore_case) asciiLowerByte(c) else c, .next = std.math.maxInt(u16) } });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                },
            }
        }
    };

    fn compile(alloc: std.mem.Allocator, pat: []const u8, ignore_case: bool) !RegexNfa {
        var comp: Compiler = .{ .alloc = alloc, .pat = pat, .ignore_case = ignore_case };
        var frag = try comp.parseAlt();
        if (comp.pos != pat.len) {
            frag.outs.deinit(alloc);
            return error.InvalidRegex;
        }
        const m_id = try comp.addState(.match);
        comp.patchList(&frag.outs, m_id);
        frag.outs.deinit(alloc);
        return .{
            .states = try comp.states.toOwnedSlice(alloc),
            .start = frag.start,
            .ignore_case = ignore_case,
            .anchored_start = pat.len > 0 and pat[0] == '^' and std.mem.indexOfScalar(u8, pat, '|') == null,
        };
    }

    const Scratch = struct {
        curr: std.ArrayList(u16) = .empty,
        next: std.ArrayList(u16) = .empty,
        visited: []u32,
        gen: u32 = 1,

        fn init(alloc: std.mem.Allocator, num_states: usize) !Scratch {
            const v = try alloc.alloc(u32, num_states);
            @memset(v, 0);
            return .{ .visited = v };
        }
    };

    fn isWordByte(b: u8) bool {
        return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_';
    }

    fn addStateEps(
        self: *const RegexNfa,
        alloc: std.mem.Allocator,
        sid: u16,
        pos: usize,
        line: []const u8,
        list: *std.ArrayList(u16),
        scratch: *Scratch,
        matched: *bool,
    ) !void {
        if (scratch.visited[sid] == scratch.gen) return;
        scratch.visited[sid] = scratch.gen;
        switch (self.states[sid]) {
            .match => matched.* = true,
            .split => |sp| {
                try self.addStateEps(alloc, sp.a, pos, line, list, scratch, matched);
                try self.addStateEps(alloc, sp.b, pos, line, list, scratch, matched);
            },
            .anchor_start => |nx| {
                if (pos == 0) try self.addStateEps(alloc, nx, pos, line, list, scratch, matched);
            },
            .anchor_end => |nx| {
                if (pos == line.len) try self.addStateEps(alloc, nx, pos, line, list, scratch, matched);
            },
            .word_boundary => |wb| {
                const prev_w = if (pos > 0) isWordByte(line[pos - 1]) else false;
                const curr_w = if (pos < line.len) isWordByte(line[pos]) else false;
                const at_boundary = (prev_w != curr_w);
                if (at_boundary != wb.negated) {
                    try self.addStateEps(alloc, wb.next, pos, line, list, scratch, matched);
                }
            },
            .char, .any, .class => try list.append(alloc, sid),
        }
    }

    fn matches(self: *const RegexNfa, alloc: std.mem.Allocator, line: []const u8, scratch: *Scratch) !bool {
        scratch.curr.clearRetainingCapacity();
        scratch.gen +%= 1;
        if (scratch.gen == 0) {
            @memset(scratch.visited, 0);
            scratch.gen = 1;
        }
        var matched = false;
        try self.addStateEps(alloc, self.start, 0, line, &scratch.curr, scratch, &matched);
        if (matched) return true;

        for (line, 0..) |b, pos| {
            scratch.next.clearRetainingCapacity();
            scratch.gen +%= 1;
            if (scratch.gen == 0) {
                @memset(scratch.visited, 0);
                scratch.gen = 1;
            }
            const cmp_b = if (self.ignore_case) asciiLowerByte(b) else b;
            for (scratch.curr.items) |sid| {
                switch (self.states[sid]) {
                    .char => |ch| {
                        if (cmp_b == ch.byte) {
                            try self.addStateEps(alloc, ch.next, pos + 1, line, &scratch.next, scratch, &matched);
                        }
                    },
                    .any => |nx| {
                        if (b != '\n') {
                            try self.addStateEps(alloc, nx, pos + 1, line, &scratch.next, scratch, &matched);
                        }
                    },
                    .class => |cl| {
                        if ((cl.bits[b >> 6] & (@as(u64, 1) << @as(u6, @intCast(b & 63)))) != 0) {
                            try self.addStateEps(alloc, cl.next, pos + 1, line, &scratch.next, scratch, &matched);
                        }
                    },
                    else => {},
                }
            }
            if (!self.anchored_start) {
                try self.addStateEps(alloc, self.start, pos + 1, line, &scratch.next, scratch, &matched);
            }
            if (matched) return true;
            std.mem.swap(std.ArrayList(u16), &scratch.curr, &scratch.next);
            if (self.anchored_start and scratch.curr.items.len == 0) break;
        }
        return false;
    }
};

const GrepMatcher = union(enum) {
    literal: struct { pat: []const u8, ignore_case: bool },
    regex: struct { nfa: RegexNfa, scratch: RegexNfa.Scratch },

    fn matches(self: *GrepMatcher, alloc: std.mem.Allocator, line: []const u8) !bool {
        return switch (self.*) {
            .literal => |l| containsLiteralFast(line, l.pat, l.ignore_case),
            .regex => |*r| r.nfa.matches(alloc, line, &r.scratch),
        };
    }
};

fn formatGrepDisplayLine(alloc: std.mem.Allocator, line: []const u8, any_truncated: *bool) ![]const u8 {
    const max_line_bytes: usize = 500;
    if (line.len <= max_line_bytes) return line;
    any_truncated.* = true;
    const prefix = utf8TruncatePrefix(line, max_line_bytes);
    return alloc.print("{s}... [truncated]", .{prefix});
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
    const ignore_case = getOptBool(obj, "ignore_case") orelse getOptBool(obj, "case_insensitive") orelse false;
    const is_literal = getOptBool(obj, "literal") orelse false;
    const context_lines: usize = if (getOptInt(obj, "context")) |v| @intCast(@max(0, @min(20, v))) else 0;
    const raw_limit = getOptInt(obj, "limit") orelse getOptInt(obj, "max_results");
    const max_res: usize = if (raw_limit) |v| @intCast(@max(1, @min(1000, v))) else 100;

    const output_mode: GrepOutputMode = blk: {
        const mode_str = getOptStr(obj, "output_mode") orelse break :blk .content;
        if (std.mem.eql(u8, mode_str, "content")) break :blk .content;
        if (std.mem.eql(u8, mode_str, "files_with_matches")) break :blk .files_with_matches;
        if (std.mem.eql(u8, mode_str, "count")) break :blk .count;
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"grep\"] Invalid 'output_mode' (expected content|files_with_matches|count).", .{});
    };

    var matcher: GrepMatcher = if (is_literal or !hasRegexMetachars(pattern))
        .{ .literal = .{ .pat = pattern, .ignore_case = ignore_case } }
    else blk: {
        const nfa = RegexNfa.compile(self.l2, pattern, ignore_case) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR pattern=\"{s}\"] Invalid regex ({s}).", .{ pattern, @errorName(err) });
        };
        const scratch = try RegexNfa.Scratch.init(self.l2, nfa.states.len);
        break :blk .{ .regex = .{ .nfa = nfa, .scratch = scratch } };
    };

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };
    const root_open = try resolveToolPathAlloc(self.l2, ws_root, root);
    const root_st = std.Io.Dir.cwd().statFile(self.io, root_open, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path not found: {s}", .{ root, @errorName(err) });
    };

    const GrepState = struct {
        io: std.Io,
        alloc: std.mem.Allocator,
        matcher: *GrepMatcher,
        glob_pat: ?[]const u8,
        output_mode: GrepOutputMode,
        context_lines: usize,
        max_res: usize,
        out: std.Io.Writer.Allocating,
        matches: usize = 0,
        limit_reached: bool = false,
        bytes_truncated: bool = false,
        lines_truncated: bool = false,
        files_matched: usize = 0,

        const max_output_bytes: usize = 50 * 1024;
        const max_line_buf: usize = 16 * 1024 * 1024;

        fn pushOutputLine(s: *@This(), text: []const u8) !bool {
            if (s.out.written().len > 0 and s.out.written().len + text.len > max_output_bytes) {
                s.bytes_truncated = true;
                return false;
            }
            try s.out.writer.writeAll(text);
            return true;
        }

        fn scanFile(s: *@This(), file: std.Io.File, display_path: []const u8) !bool {
            const PrevLine = struct { no: usize, text: []const u8 };
            var prev_ring: std.ArrayList(PrevLine) = .empty;
            var line_buf: std.ArrayList(u8) = .empty;
            var chunk: [64 * 1024]u8 = undefined;

            var line_no: usize = 1;
            var total_read: usize = 0;
            var checked_bin = false;
            var after_rem: usize = 0;
            var last_printed_line: usize = 0;
            var file_matches: usize = 0;
            var stop_file = false;
            var hit_file_limit = false;

            const processLine = struct {
                fn run(
                    gs: anytype,
                    disp_path: []const u8,
                    lno: usize,
                    raw_line: []const u8,
                    ring: *std.ArrayList(PrevLine),
                    after_r: *usize,
                    last_p: *usize,
                    f_matches: *usize,
                    hit_lim: *bool,
                ) !bool {
                    const line = std.mem.trimEnd(u8, raw_line, "\r");
                    const is_match = try gs.matcher.matches(gs.alloc, line);

                    switch (gs.output_mode) {
                        .files_with_matches => {
                            if (is_match) {
                                if (gs.matches >= gs.max_res) {
                                    gs.limit_reached = true;
                                    return false;
                                }
                                const row = try gs.alloc.print("{s}\n", .{disp_path});
                                if (!(try gs.pushOutputLine(row))) return false;
                                gs.matches += 1;
                                gs.files_matched += 1;
                                return false;
                            }
                            return true;
                        },
                        .count => {
                            if (is_match) f_matches.* += 1;
                            return true;
                        },
                        .content => {
                            if (is_match) {
                                if (gs.matches >= gs.max_res) {
                                    if (after_r.* > 0) {
                                        const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                        const row = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, lno, disp });
                                        if (!(try gs.pushOutputLine(row))) return false;
                                        after_r.* -= 1;
                                        last_p.* = lno;
                                        gs.limit_reached = true;
                                        hit_lim.* = true;
                                        if (after_r.* == 0) return false;
                                        return true;
                                    }
                                    gs.limit_reached = true;
                                    hit_lim.* = true;
                                    return false;
                                }
                                if (last_p.* > 0 and ring.items.len > 0 and ring.items[0].no > last_p.* + 1) {
                                    if (!(try gs.pushOutputLine("--\n"))) return false;
                                } else if (last_p.* > 0 and ring.items.len == 0 and lno > last_p.* + 1) {
                                    if (!(try gs.pushOutputLine("--\n"))) return false;
                                }
                                for (ring.items) |pl| {
                                    if (pl.no > last_p.*) {
                                        const row = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, pl.no, pl.text });
                                        if (!(try gs.pushOutputLine(row))) return false;
                                        last_p.* = pl.no;
                                    }
                                }
                                ring.clearRetainingCapacity();

                                const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                const row = try gs.alloc.print("{s}:{d}:{s}\n", .{ disp_path, lno, disp });
                                if (!(try gs.pushOutputLine(row))) return false;
                                gs.matches += 1;
                                if (f_matches.* == 0) gs.files_matched += 1;
                                f_matches.* += 1;
                                last_p.* = lno;
                                after_r.* = gs.context_lines;
                                if (gs.matches >= gs.max_res and gs.context_lines == 0) {
                                    // Keep scanning just enough to detect if another match exists? No, check next match only if needed,
                                    // or mark hit_lim if we encounter another match.
                                }
                            } else if (after_r.* > 0) {
                                const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                const row = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, lno, disp });
                                if (!(try gs.pushOutputLine(row))) return false;
                                last_p.* = lno;
                                after_r.* -= 1;
                                if (gs.matches >= gs.max_res and after_r.* == 0) {
                                    return true;
                                }
                            } else if (gs.context_lines > 0) {
                                const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                const stored = try gs.alloc.dupe(u8, disp);
                                if (ring.items.len >= gs.context_lines) {
                                    _ = ring.orderedRemove(0);
                                }
                                try ring.append(gs.alloc, .{ .no = lno, .text = stored });
                            }
                            return true;
                        },
                    }
                }
            }.run;

            while (!stop_file) {
                var iov = [_][]u8{&chunk};
                const n = file.readStreaming(s.io, &iov) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return true,
                };
                if (n == 0) break;
                const slice = chunk[0..n];
                if (!checked_bin) {
                    const check_end = @min(slice.len, 8192 - @min(total_read, 8192));
                    if (std.mem.indexOfScalar(u8, slice[0..check_end], 0) != null) return true;
                    total_read += n;
                    if (total_read >= 8192) checked_bin = true;
                }

                var pos: usize = 0;
                while (pos < slice.len) {
                    const nl_opt = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
                    if (nl_opt) |nl| {
                        const seg = slice[pos..nl];
                        const full_line = if (line_buf.items.len == 0) seg else blk: {
                            const take = @min(seg.len, max_line_buf -| line_buf.items.len);
                            try line_buf.appendSlice(s.alloc, seg[0..take]);
                            break :blk line_buf.items;
                        };
                        const keep = try processLine(s, display_path, line_no, full_line, &prev_ring, &after_rem, &last_printed_line, &file_matches, &hit_file_limit);
                        line_buf.clearRetainingCapacity();
                        line_no += 1;
                        pos = nl + 1;
                        if (!keep) {
                            stop_file = true;
                            break;
                        }
                    } else {
                        const seg = slice[pos..];
                        const take = @min(seg.len, max_line_buf -| line_buf.items.len);
                        try line_buf.appendSlice(s.alloc, seg[0..take]);
                        break;
                    }
                }
            }

            if (!stop_file and line_buf.items.len > 0) {
                _ = try processLine(s, display_path, line_no, line_buf.items, &prev_ring, &after_rem, &last_printed_line, &file_matches, &hit_file_limit);
            }

            if (s.output_mode == .count and file_matches > 0) {
                if (s.matches >= s.max_res) {
                    s.limit_reached = true;
                    return false;
                }
                const row = try s.alloc.print("{s}:{d}\n", .{ display_path, file_matches });
                if (!(try s.pushOutputLine(row))) return false;
                s.matches += 1;
                s.files_matched += 1;
            }

            if (s.bytes_truncated or hit_file_limit) return false;
            return true;
        }

        fn onWalkFile(st: *@This(), root_dir: std.Io.Dir, rel_path: []const u8) !bool {
            if (st.glob_pat) |gp| {
                if (!matchGlobPath(st.alloc, gp, rel_path)) return true;
            }
            const file = root_dir.openFile(st.io, rel_path, .{}) catch return true;
            defer file.close(st.io);
            return st.scanFile(file, rel_path);
        }
    };

    var state: GrepState = .{
        .io = self.io,
        .alloc = self.l2,
        .matcher = &matcher,
        .glob_pat = glob_pat,
        .output_mode = output_mode,
        .context_lines = context_lines,
        .max_res = max_res,
        .out = .init(self.l2),
    };

    if (root_st.kind == .file) {
        const file = std.Io.Dir.cwd().openFile(self.io, root_open, .{}) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
        defer file.close(self.io);
        const disp = std.fs.path.basename(root);
        _ = try state.scanFile(file, if (disp.len > 0) disp else root);
    } else if (root_st.kind == .directory) {
        walkStreamingFiles(self.io, self.l2, root_open, &state, GrepState.onWalkFile) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
    } else {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Unsupported path kind.", .{root});
    }

    if (state.matches == 0) {
        return makeOk(self.l2, slot, call, "(no matches)\n");
    }

    if (state.limit_reached) {
        try state.out.writer.print("[Truncated at {d} matches; narrow 'path' or 'glob']\n", .{max_res});
    } else if (state.bytes_truncated) {
        try state.out.writer.writeAll("[Truncated at 50KB output limit; narrow 'path' or 'glob']\n");
    }
    if (state.lines_truncated) {
        try state.out.writer.writeAll("[Some lines truncated to 500 bytes; use read tool for full lines]\n");
    }
    return makeOk(self.l2, slot, call, try state.out.toOwnedSlice());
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

const job_spill_max_bytes: usize = 4 * 1024 * 1024;

const ProcStatEntry = struct {
    pid: std.posix.pid_t,
    ppid: std.posix.pid_t,
    pgrp: std.posix.pid_t,
    ticks: u64,
};

fn readProcStatEntryLinux(io: std.Io, pid: std.posix.pid_t) ?ProcStatEntry {
    if (comptime builtin.os.tag != .linux) return null;
    if (pid <= 0) return null;
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/proc/{d}/stat", .{pid}) catch return null;
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    var raw: [512]u8 = undefined;
    const n: usize = blk: {
        while (true) {
            const rc = std.os.linux.read(f.handle, &raw, raw.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => break :blk @intCast(rc),
                .INTR => continue,
                else => return null,
            }
        }
    };
    const slice = raw[0..n];
    const rparen = std.mem.lastIndexOfScalar(u8, slice, ')') orelse return null;
    var tok = std.mem.tokenizeScalar(u8, slice[rparen + 1 ..], ' ');
    var field: usize = 3;
    var ppid: std.posix.pid_t = 0;
    var pgrp: std.posix.pid_t = 0;
    var total_ticks: u64 = 0;
    while (tok.next()) |part| : (field += 1) {
        switch (field) {
            4 => ppid = std.fmt.parseInt(std.posix.pid_t, part, 10) catch 0,
            5 => pgrp = std.fmt.parseInt(std.posix.pid_t, part, 10) catch 0,
            14, 15 => total_ticks += std.fmt.parseInt(u64, part, 10) catch 0,
            else => {},
        }
        if (field > 15) break;
    }
    return .{ .pid = pid, .ppid = ppid, .pgrp = pgrp, .ticks = total_ticks };
}

fn scanProcTreeLinux(
    io: std.Io,
    root_pid: std.posix.pid_t,
    pgid: std.posix.pid_t,
    out_pids: ?*[64]std.posix.pid_t,
    out_pid_n: ?*usize,
    out_pgids: ?*[64]std.posix.pid_t,
    out_pgid_n: ?*usize,
) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    if (root_pid <= 0 and pgid <= 0) return null;

    var proc_dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch {
        const single = readProcStatEntryLinux(io, root_pid) orelse return null;
        return single.ticks;
    };
    defer proc_dir.close(io);

    var entries: [1024]ProcStatEntry = undefined;
    var in_tree: [1024]bool = @splat(false);
    var count: usize = 0;

    var it = proc_dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (count >= entries.len) break;
        if (entry.name.len == 0 or entry.name[0] < '0' or entry.name[0] > '9') continue;
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        const st = readProcStatEntryLinux(io, pid) orelse continue;
        entries[count] = st;
        if (st.pid == root_pid or (pgid > 0 and st.pgrp == pgid)) {
            in_tree[count] = true;
        }
        count += 1;
    }
    if (count == 0) return null;

    var changed = true;
    var pass: usize = 0;
    while (changed and pass < 16) : (pass += 1) {
        changed = false;
        for (entries[0..count], 0..) |e, i| {
            if (in_tree[i] or e.ppid <= 1) continue;
            for (entries[0..count], 0..) |p, j| {
                if (in_tree[j] and p.pid == e.ppid) {
                    in_tree[i] = true;
                    changed = true;
                    break;
                }
            }
        }
    }

    var total_ticks: u64 = 0;
    var found_any = false;
    for (entries[0..count], 0..) |e, i| {
        if (!in_tree[i]) continue;
        found_any = true;
        total_ticks +|= e.ticks;
        if (out_pids) |pids| {
            if (out_pid_n) |pn| {
                if (e.pid != root_pid and pn.* < pids.len) {
                    pids[pn.*] = e.pid;
                    pn.* += 1;
                }
            }
        }
        if (out_pgids) |pgids| {
            if (out_pgid_n) |pgn| {
                if (e.pgrp > 0 and e.pgrp != pgid and pgn.* < pgids.len) {
                    var dup = false;
                    for (pgids[0..pgn.*]) |existing| {
                        if (existing == e.pgrp) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        pgids[pgn.*] = e.pgrp;
                        pgn.* += 1;
                    }
                }
            }
        }
    }
    return if (found_any) total_ticks else null;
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
    var extra_pids: [64]std.posix.pid_t = undefined;
    var extra_pgids: [64]std.posix.pid_t = undefined;
    var extra_pid_n: usize = 0;
    var extra_pgid_n: usize = 0;

    job.mutex.lockUncancelable(io);
    const should_kill = !job.isCompleteUnlocked() and !job.pgid_killed and job.pgid > 0;
    var can_signal = false;
    if (should_kill) {
        job.pgid_killed = true;
        can_signal = !job.root_exited and !job.reaped;
        if (can_signal) {
            job.active_kill = true;
            if (comptime builtin.os.tag == .linux) {
                _ = scanProcTreeLinux(io, job.pgid, job.pgid, &extra_pids, &extra_pid_n, &extra_pgids, &extra_pgid_n);
            }
        }
    }
    const pgid = job.pgid;
    job.mutex.unlock(io);

    if (can_signal) {
        defer {
            job.mutex.lockUncancelable(io);
            job.active_kill = false;
            job.state_cond.broadcast(io);
            job.mutex.unlock(io);
        }
        std.posix.kill(-pgid, .TERM) catch {};
        for (extra_pgids[0..extra_pgid_n]) |epg| std.posix.kill(-epg, .TERM) catch {};
        for (extra_pids[0..extra_pid_n]) |epid| std.posix.kill(epid, .TERM) catch {};
        io.sleep(.fromMilliseconds(40), .awake) catch {};
        std.posix.kill(-pgid, .KILL) catch {};
        for (extra_pgids[0..extra_pgid_n]) |epg| std.posix.kill(-epg, .KILL) catch {};
        for (extra_pids[0..extra_pid_n]) |epid| std.posix.kill(epid, .KILL) catch {};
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

fn appendJobOutputChunk(job: *ManagedJob, chunk: []const u8) void {
    job.mutex.lockUncancelable(job.io);
    defer job.mutex.unlock(job.io);

    const will_truncate = job.output.truncated or (job.output.total_bytes + chunk.len > mem_mod.BoundedOutput.preview_cap);
    if (will_truncate and job.spill_buf.items.len < job_spill_max_bytes) {
        if (job.spill_buf.items.len == 0 and job.output.headSlice().len > 0) {
            const head = job.output.headSlice();
            const take_head = @min(head.len, job_spill_max_bytes);
            job.spill_buf.appendSlice(job.l0, head[0..take_head]) catch {};
        }
        const rem = job_spill_max_bytes -| job.spill_buf.items.len;
        if (rem > 0) {
            const take = @min(chunk.len, rem);
            job.spill_buf.appendSlice(job.l0, chunk[0..take]) catch {};
        }
    }
    job.output.append(chunk);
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

    if (comptime builtin.os.tag != .windows) {
        const fd = file.handle;
        while (true) {
            var pfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfds, 100) catch break;
            if (ready == 0) {
                job.mutex.lockUncancelable(job.io);
                const should_exit = job.reaped or job.pgid_killed;
                job.mutex.unlock(job.io);
                if (should_exit) break;
                continue;
            }
            if ((pfds[0].revents & std.posix.POLL.IN) != 0) {
                var iov = [_][]u8{&buf};
                const n = file.readStreaming(job.io, &iov) catch break;
                if (n == 0) break;
                appendJobOutputChunk(job, buf[0..n]);
                job.last_activity_ms.store(nowMonotonicMs(job.io), .release);
            } else if ((pfds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                break;
            }
        }
        return;
    }

    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(job.io, &iov) catch break;
        if (n == 0) break;
        appendJobOutputChunk(job, buf[0..n]);
        job.last_activity_ms.store(nowMonotonicMs(job.io), .release);
    }
}

fn reapChildTask(job: *ManagedJob) void {
    if (comptime builtin.os.tag == .linux) {
        var siginfo: std.os.linux.siginfo_t = std.mem.zeroes(std.os.linux.siginfo_t);
        while (true) {
            const rc = std.os.linux.waitid(.PID, job.pgid, &siginfo, std.os.linux.W.EXITED | std.os.linux.W.NOWAIT, null);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS, .CHILD => break,
                .INTR => continue,
                else => break,
            }
        }
        job.mutex.lockUncancelable(job.io);
        while (job.active_kill) {
            job.state_cond.waitUncancelable(job.io, &job.mutex);
        }
        job.root_exited = true;
        job.mutex.unlock(job.io);
    }
    const term = job.child.wait(job.io) catch null;
    job.mutex.lockUncancelable(job.io);
    if (term) |t| switch (t) {
        .exited => |c| job.exit_code = @intCast(c),
        else => job.term_signal = true,
    };
    job.root_exited = true;
    job.reaped = true;
    job.notifyProgressAndUnlock();
}

fn sampleProcCpuTicks(io: std.Io, pgid: std.posix.pid_t) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    return scanProcTreeLinux(io, pgid, pgid, null, null, null, null);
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

    const hard_ms: u64 = if (obj.contains("timeout_ms")) blk: {
        const v = getOptInt(obj, "timeout_ms") orelse
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'timeout_ms'.", .{});
        break :blk @intCast(@max(50, v));
    } else if (obj.contains("timeout")) blk: {
        const secs = getOptFloat(obj, "timeout") orelse
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'timeout'.", .{});
        if (secs <= 0) {
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] 'timeout' must be > 0.", .{});
        }
        break :blk @intFromFloat(@max(50.0, @min(@as(f64, 86_400_000.0), secs * 1000.0)));
    } else self.jobs.default_hard_timeout_ms;

    const idle_ms: ?u64 = if (obj.contains("idle_timeout_ms")) blk: {
        const v = getOptInt(obj, "idle_timeout_ms") orelse
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'idle_timeout_ms'.", .{});
        break :blk @intCast(@max(50, v));
    } else null;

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

    const cwd_path: ?[]const u8 = if (obj.contains("cwd")) blk: {
        const req_cwd = getOptStr(obj, "cwd") orelse
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid 'cwd'; refusing execution.", .{});
        if (req_cwd.len == 0 or std.mem.indexOfScalar(u8, req_cwd, 0) != null) {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid 'cwd'; refusing execution.", .{});
        }
        const joined_cwd = try resolveToolPathAlloc(self.l2, effective_policy.workspace_root, req_cwd);
        const real_cwd_z = std.Io.Dir.cwd().realPathFileAlloc(self.io, joined_cwd, self.l2) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid or nonexistent cwd '{s}'; refusing execution.", .{req_cwd});
        };
        const real_cwd = try self.l2.dupe(u8, real_cwd_z);
        self.l2.free(real_cwd_z);
        ensureExistingDir(self.io, real_cwd) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] cwd '{s}' is not a directory; refusing execution.", .{req_cwd});
        };
        break :blk real_cwd;
    } else effective_policy.workspace_root;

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
        killProcessGroup(self.io, pgid);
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
        killJobGroupOnce(self.io, job);
        joinJobOnce(self.io, job);
        return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled by interrupt.", .{ job.label, job.pgid });
    }

    const sandbox_restricted: ?SandboxScope = if (effective_policy.enforcement != .off and effective_policy.scope != .unrestricted)
        effective_policy.scope
    else
        null;

    if (background) {
        return makeOk(self.l2, slot, call, try self.l2.print("started background job {s} (pgid={d})", .{ job.label, job.pgid }));
    }

    return waitForJobOrTimeout(self, slot, call, job, idle_ms, hard_ms, guard_note, sandbox_restricted, effective_policy.private_tmp_dir);
}

const JobWaitOutcome = enum { completed, hard_timeout, idle_timeout, cancelled };

fn awaitJobWithCancelAndTimeouts(
    self: *Scheduler,
    slot: ToolSlot,
    job: *ManagedJob,
    idle_ms: ?u64,
    hard_ms: ?u64,
    kill_on_hard_timeout: bool,
) !JobWaitOutcome {
    var last_cpu = sampleProcCpuTicks(self.io, job.pgid) orelse 0;
    const wait_start_ms = nowMonotonicMs(self.io);
    const poll_tick_ms: u64 = 20;

    while (true) {
        if (isSlotCancelled(self, slot)) {
            killJobGroupOnce(self.io, job);
            joinJobOnce(self.io, job);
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
        if (still_alive and idle_ms != null) {
            if (sampleProcCpuTicks(self.io, job.pgid)) |ticks| {
                if (ticks > last_cpu) {
                    last_cpu = ticks;
                    job.last_activity_ms.store(cur_ms, .release);
                }
            }
        }

        var wait_ms: u64 = poll_tick_ms;
        if (hard_ms) |hms| {
            const base_ms = if (kill_on_hard_timeout) job.start_ms else wait_start_ms;
            const elapsed_ms: u64 = @intCast(@max(0, cur_ms - base_ms));
            if (elapsed_ms >= hms) {
                if (kill_on_hard_timeout) {
                    killJobGroupOnce(self.io, job);
                    joinJobOnce(self.io, job);
                }
                return .hard_timeout;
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
                killJobGroupOnce(self.io, job);
                joinJobOnce(self.io, job);
                return error.Canceled;
            },
        };
        if (isSlotCancelled(self, slot)) {
            killJobGroupOnce(self.io, job);
            joinJobOnce(self.io, job);
            return .cancelled;
        }
        if (completed_now) return .completed;
    }
}

fn resolveSpillDir(self: *Scheduler, explicit_tmp: ?[]const u8) []const u8 {
    if (explicit_tmp) |t| if (t.len > 0) return t;
    self.jobs.state_mutex.lockUncancelable(self.io);
    defer self.jobs.state_mutex.unlock(self.io);
    if (self.jobs.sandbox_dirs) |dirs| if (dirs.tmp_dir.len > 0) return dirs.tmp_dir;
    return "/tmp";
}

fn formatJobOutputWithSpill(io: std.Io, alloc: std.mem.Allocator, job: *ManagedJob, spill_dir: []const u8) ![]u8 {
    if (!job.output.truncated) {
        return alloc.dupe(u8, job.output.headSlice());
    }
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try w.writer.writeAll(job.output.headSlice());
    var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
    const tn = job.output.copyTail(&tail_buf);
    if (tn > 0) {
        try w.writer.writeAll("\n... [truncated middle] ...\n");
        try w.writer.writeAll(tail_buf[0..tn]);
    }
    const clean_dir = std.mem.trimEnd(u8, spill_dir, "/");
    const base_dir = if (clean_dir.len > 0) clean_dir else "/tmp";
    const log_path = try alloc.print("{s}/zbit-bash-{s}.log", .{ base_dir, job.label });
    const full_data = if (job.spill_buf.items.len > 0) job.spill_buf.items else job.output.headSlice();
    const write_ok = blk: {
        var f = std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true }) catch break :blk false;
        defer f.close(io);
        f.writeStreamingAll(io, full_data) catch break :blk false;
        break :blk true;
    };
    if (write_ok) {
        const cap_note = if (job.output.total_bytes > job_spill_max_bytes) " (first 4MB saved)" else "";
        try w.writer.print("\n[Output truncated: full log ({d} bytes{s}) at {s}]", .{ job.output.total_bytes, cap_note, log_path });
    } else {
        try w.writer.print("\n[Output truncated: total {d} bytes]", .{job.output.total_bytes});
    }
    return w.toOwnedSlice();
}

fn waitForJobOrTimeout(
    self: *Scheduler,
    slot: ToolSlot,
    call: ToolCall,
    job: *ManagedJob,
    idle_ms: ?u64,
    hard_ms: u64,
    guard_note: []const u8,
    sandbox_restricted: ?SandboxScope,
    spill_tmp_dir: ?[]const u8,
) !ToolResult {
    switch (try awaitJobWithCancelAndTimeouts(self, slot, job, idle_ms, hard_ms, true)) {
        .completed => {},
        .hard_timeout => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.", .{ job.label, job.pgid, hard_ms }),
        .idle_timeout => return makeOk(self.l2, slot, call, try self.l2.print(
            "[SUSPECTED_HANG job_id=\"{s}\" pgid={d}] No output or CPU progress for {d}ms. Process remains tracked; call job(action=\"wait\"|\"tail\"|\"kill\", job_id=\"{s}\").",
            .{ job.label, job.pgid, idle_ms orelse 0, job.label },
        )),
        .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled by interrupt.", .{ job.label, job.pgid }),
    }

    joinJobOnce(self.io, job);

    const spill_dir = resolveSpillDir(self, spill_tmp_dir);
    try job.mutex.lock(self.io);
    defer job.mutex.unlock(self.io);

    const text = try formatJobOutputWithSpill(self.io, self.l2, job, spill_dir);
    const code = job.exit_code orelse 1;
    const was_truncated = job.output.truncated;
    const is_err = (code != 0);
    const hint = if (is_err) try formatSandboxDenialHint(self.l2, sandbox_restricted, text) else "";

    const content = if (guard_note.len > 0)
        try self.l2.print("[guard_observe: {s}]\nexit={d}\n{s}{s}", .{ guard_note, code, text, hint })
    else if (is_err)
        try self.l2.print("exit={d}\n{s}{s}", .{ code, text, hint })
    else
        text;

    return .{
        .slot = slot,
        .call_id = try self.l2.dupe(u8, call.call_id),
        .name = try self.l2.dupe(u8, call.name),
        .content = content,
        .is_error = is_err,
        .exit_code = code,
        .output_truncated = was_truncated,
    };
}

fn retainJobByLabelLocked(jobs: *JobManager, raw_id: []const u8) ?*ManagedJob {
    for (jobs.jobs.items) |j| {
        if (std.mem.eql(u8, j.label, raw_id)) return j.retain();
    }
    const parsed_num = std.fmt.parseInt(u64, raw_id, 10) catch return null;
    for (jobs.jobs.items) |j| {
        if (j.id_num == parsed_num) return j.retain();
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
        killJobGroupOnce(self.io, job);
        joinJobOnce(self.io, job);
        return makeOk(self.l2, slot, call, try self.l2.print("killed {s} (pgid=-{d})", .{ job.label, job.pgid }));
    }

    if (std.mem.eql(u8, action, "wait")) {
        bindSlotJob(self, slot, job);
        const wait_window_ms: u64 = if (getOptInt(obj, "timeout_ms")) |v| @intCast(@max(50, v)) else 30_000;
        switch (try awaitJobWithCancelAndTimeouts(self, slot, job, null, wait_window_ms, false)) {
            .completed => {},
            .hard_timeout => {
                const now_ms = nowMonotonicMs(self.io);
                try job.mutex.lock(self.io);
                defer job.mutex.unlock(self.io);
                const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), now_ms - job.start_ms));
                var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
                const recent: []const u8 = if (!job.output.truncated)
                    job.output.headSlice()
                else blk: {
                    const tn = job.output.copyTail(&tail_buf);
                    break :blk tail_buf[0..tn];
                };
                return makeOk(self.l2, slot, call, try self.l2.print(
                    "[JOB_RUNNING job_id=\"{s}\" pgid={d} elapsed_ms={d}] Still running after {d}ms wait window. Recent output:\n{s}",
                    .{ job.label, job.pgid, elapsed_ms, wait_window_ms, recent },
                ));
            },
            .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled while waiting for job.", .{ job.label, job.pgid }),
            .idle_timeout => unreachable,
        }
        joinJobOnce(self.io, job);
        const spill_dir = resolveSpillDir(self, null);
        try job.mutex.lock(self.io);
        defer job.mutex.unlock(self.io);
        const text = try formatJobOutputWithSpill(self.io, self.l2, job, spill_dir);
        const code = job.exit_code orelse 1;
        return .{
            .slot = slot,
            .call_id = try self.l2.dupe(u8, call.call_id),
            .name = try self.l2.dupe(u8, call.name),
            .content = try self.l2.print("exit={d}\n{s}", .{ code, text }),
            .is_error = (code != 0),
            .exit_code = code,
            .output_truncated = job.output.truncated,
        };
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
        if (entry == .string) {
            try self.jobs.todos.append(self.jobs.l0, .{
                .id = try self.jobs.l0.print("{d}", .{idx + 1}),
                .title = try self.jobs.l0.dupe(u8, entry.string),
                .status = .pending,
            });
            continue;
        }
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

fn isExecutableFileAbsolute(io: std.Io, abs_path: []const u8) bool {
    if (!std.fs.path.isAbsolute(abs_path)) return false;
    std.Io.Dir.accessAbsolute(io, abs_path, .{ .execute = true }) catch return false;
    const st = std.Io.Dir.cwd().statFile(io, abs_path, .{}) catch return false;
    return st.kind == .file;
}

fn resolveShellPathAlloc(
    io: std.Io,
    alloc: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
) ![]u8 {
    if (isExecutableFileAbsolute(io, "/bin/bash")) return alloc.dupe(u8, "/bin/bash");
    if (isExecutableFileAbsolute(io, "/usr/bin/bash")) return alloc.dupe(u8, "/usr/bin/bash");
    if (env_map.get("PATH")) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
            const candidate = try std.fs.path.join(alloc, &.{ dir, "bash" });
            if (isExecutableFileAbsolute(io, candidate)) return candidate;
            alloc.free(candidate);
        }
    }
    return alloc.dupe(u8, "/bin/sh");
}

fn spawnDirectShell(
    io: std.Io,
    alloc: std.mem.Allocator,
    command: []const u8,
    cwd_path: ?[]const u8,
    env_map: *const std.process.Environ.Map,
    opts: SandboxSpawnOptions,
) !std.process.Child {
    const shell = try resolveShellPathAlloc(io, alloc, env_map);
    defer alloc.free(shell);
    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = shell } },
        .argv = &.{ shell, "-c", command },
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
        return spawnDirectShell(io, alloc, command, cwd_path, &sanitized, opts);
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

    const shell = try resolveShellPathAlloc(io, alloc, env_map);
    defer alloc.free(shell);

    try argv.append(alloc, "/usr/bin/sandbox-exec");
    try argv.append(alloc, "-p");
    try argv.append(alloc, plan.profile);
    for (plan.params) |param_kv| {
        try argv.append(alloc, "-D");
        try argv.append(alloc, param_kv);
    }
    try argv.append(alloc, shell);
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

    const shell = try resolveShellPathAlloc(io, alloc, env_map);
    defer alloc.free(shell);

    const argv = [_][]const u8{
        "zbit",
        "--internal-sandbox",
        "--policy-fd",
        pfd_str,
        "--err-fd",
        efd_str,
        "--",
        shell,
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

test "ToolProfile initProfile (.core/.full/.minimal) and upgraded schemas" {
    const gpa = std.testing.allocator;

    // .core interactive=true has 6 core tools + ask_user_question, omits job & todo, and bash omits background
    var reg_core_int = try Registry.initProfile(gpa, .core, true);
    defer reg_core_int.deinit();
    try std.testing.expectEqual(ToolProfile.core, reg_core_int.profile);
    try std.testing.expect(!reg_core_int.minimal);
    const core_int_json = try reg_core_int.freeze();
    for ([_][]const u8{ "ask_user_question", "bash", "edit", "find", "grep", "read", "write" }) |name| {
        try std.testing.expect(reg_core_int.contains(name));
    }
    try std.testing.expect(!reg_core_int.contains("job"));
    try std.testing.expect(!reg_core_int.contains("todo"));
    const bash_core_def = reg_core_int.findDef("bash").?;
    try std.testing.expect(std.mem.indexOf(u8, bash_core_def.parameters_json, "\"background\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, bash_core_def.parameters_json, "\"timeout\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bash_core_def.parameters_json, "\"cwd\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, core_int_json, "\"description\"") != null);

    // .core interactive=false omits ask_user_question as well
    var reg_core_headless = try Registry.initProfile(gpa, .core, false);
    defer reg_core_headless.deinit();
    try std.testing.expect(!reg_core_headless.contains("ask_user_question"));
    try std.testing.expectEqual(@as(usize, 6), reg_core_headless.defs.items.len);

    // .minimal has bash + job only
    var reg_min = try Registry.initProfile(gpa, .minimal, false);
    defer reg_min.deinit();
    try std.testing.expectEqual(ToolProfile.minimal, reg_min.profile);
    try std.testing.expect(reg_min.minimal);
    try std.testing.expectEqual(@as(usize, 2), reg_min.defs.items.len);
    try std.testing.expect(reg_min.contains("bash"));
    try std.testing.expect(reg_min.contains("job"));

    // .full has all 9 builtins, and job/todo/read schemas match contract
    var reg_full = try Registry.initProfile(gpa, .full, true);
    defer reg_full.deinit();
    try std.testing.expectEqual(ToolProfile.full, reg_full.profile);
    try std.testing.expectEqual(@as(usize, 9), reg_full.defs.items.len);
    const job_def = reg_full.findDef("job").?;
    try std.testing.expect(std.mem.indexOf(u8, job_def.parameters_json, "\"enum\":[\"list\",\"wait\",\"tail\",\"kill\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, job_def.parameters_json, "\"timeout_ms\"") != null);
    const todo_def = reg_full.findDef("todo").?;
    try std.testing.expect(std.mem.indexOf(u8, todo_def.parameters_json, "\"items\":{\"type\":\"object\"") != null);

    // Every builtin tool schema parses as valid JSON and every property has a description
    for (reg_full.defs.items) |def| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, def.parameters_json, .{});
        defer parsed.deinit();
        const props = parsed.value.object.get("properties").?.object;
        var pit = props.iterator();
        while (pit.next()) |entry| {
            const p_obj = entry.value_ptr.object;
            try std.testing.expect(p_obj.get("description") != null);
        }
    }
}

test "type coercion (getOptInt/getOptBool) and todo string items" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const parsed = try std.json.parseFromSlice(
        std.json.Value,
        gpa,
        "{\"s_int\":\"50\",\"f_int\":12.0,\"f_bad\":12.5,\"s_true\":\"true\",\"s_false\":\"FALSE\"}",
        .{},
    );
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(?i64, 50), getOptInt(obj, "s_int"));
    try std.testing.expectEqual(@as(?i64, 12), getOptInt(obj, "f_int"));
    try std.testing.expectEqual(@as(?i64, null), getOptInt(obj, "f_bad"));
    try std.testing.expectEqual(@as(?bool, true), getOptBool(obj, "s_true"));
    try std.testing.expectEqual(@as(?bool, false), getOptBool(obj, "s_false"));

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
        .call_id = "td_str",
        .name = "todo",
        .args_json = "{\"items\":[\"first plain task\",{\"title\":\"second task\",\"status\":\"completed\"}]}",
    });
    const r = try sched.joinAll();
    try std.testing.expect(!r[0].is_error);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"first plain task\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"status\":\"pending\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r[0].todo_items_json, "\"second task\"") != null);
}

test "canonical path tracking, directory read, image read, 50KB/2000-line read, and >2MB read->edit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, "empty_dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.py", .data = "x = 1\ny = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "logo.png", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" });
    try tmp.dir.symLink(io, "a.py", "link_a.py", .{});

    // >2.5 MiB file to verify full SHA-256 read -> edit without STALE_FILE deadlock
    {
        var big: std.Io.Writer.Allocating = .init(gpa);
        defer big.deinit();
        for (0..40_000) |i| {
            try big.writer.print("line_{d:0>5}_payload_padding_0123456789abcdefghijklmnopqrstuvwxyz\n", .{i});
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = big.written() });
    }

    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);
    const ws_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ws_rel, gpa);
    defer gpa.free(ws_abs);
    const abs_a = try std.fs.path.join(gpa, &.{ ws_abs, "a.py" });
    defer gpa.free(abs_a);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. Read via "./a.py", edit via abs path "/abs/.../a.py" -> shares canonical FileReadState
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "r_rel",
            .name = "read",
            .args_json = "{\"path\":\"./a.py\",\"line_numbers\":\"true\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "1: x = 1") != null);
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const eargs = try std.json.Stringify.valueAlloc(l2, .{ .path = abs_a, .old_text = "x = 1", .new_text = "x = 42" }, .{});
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "e_abs", .name = "edit", .args_json = eargs });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
    }

    // 2. Directory listing skips .git unless explicitly reading .git, formats dirs/symlinks, handles empty dir
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{ .call_id = "d1", .name = "read", .args_json = "{\"path\":\".\"}" });
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 1 }, .{ .call_id = "d2", .name = "read", .args_json = "{\"path\":\".git\"}" });
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 2 }, .{ .call_id = "d3", .name = "read", .args_json = "{\"path\":\"empty_dir\"}" });
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 3 }, .{ .call_id = "img", .name = "read", .args_json = "{\"path\":\"logo.png\"}" });
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 4 }, .{ .call_id = "miss", .name = "read", .args_json = "{\"path\":\"missing.txt\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "sub/") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "link_a.py@") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, ".git") == null);
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "HEAD") != null);
        try std.testing.expectEqualStrings("(empty directory)\n", r[2].content);
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "mime=\"image/png\"") != null);
        try std.testing.expect(r[4].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "[READ_ERROR") != null);
    }

    // 3. >2.5 MiB file: read truncates at 50KB with offset=, yet hashes 100% so edit succeeds without STALE_FILE
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "rbig", .name = "read", .args_json = "{\"path\":\"big.txt\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].content.len <= 52 * 1024);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "of 40000") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "offset=") != null);
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "ebig",
            .name = "edit",
            .args_json = "{\"path\":\"big.txt\",\"old_text\":\"line_39999_payload_padding\",\"new_text\":\"line_39999_EDITED_padding\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
    }
}

test "edit multi-edits, replace_all, BOM/CRLF preservation, fuzzy fallback, overlap, and write overwrite without prior read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // File with UTF-8 BOM, CRLF endings, trailing whitespace, smart quotes, em-dash, and NBSP
    const initial_bytes = "\xEF\xBB\xBFalpha  \r\n“hello” — world\u{00A0}!\r\nbeta\r\nuniq_overlap\r\nfoo\r\nfoo\r\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "bom_crlf.txt", .data = initial_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "unread_write.txt", .data = "old content\n" });

    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);
    const blob_dir = try std.fs.path.join(gpa, &.{ ws_rel, "blobs" });
    defer gpa.free(blob_dir);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var blobs = store.BlobStore.init(blob_dir);
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    jobs.attachBlobStore(&blobs);
    try jobs.setWorkspaceRoot(ws_rel);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // Read bom_crlf.txt first (edit requires prior read)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "r0", .name = "read", .args_json = "{\"path\":\"bom_crlf.txt\"}" });
        _ = try sched.joinAll();
    }

    // Empty old_text rejected
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "e_empty",
            .name = "edit",
            .args_json = "{\"path\":\"bom_crlf.txt\",\"old_text\":\"\",\"new_text\":\"x\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "old_text' must not be empty") != null);
    }

    // Overlapping edits rejected
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "e_ov",
            .name = "edit",
            .args_json = "{\"path\":\"bom_crlf.txt\",\"edits\":[{\"old_text\":\"beta\\nuniq\",\"new_text\":\"X\"},{\"old_text\":\"uniq_overlap\",\"new_text\":\"Y\"}]}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "Overlapping edits") != null);
    }

    // Approval preview supports edits[] + camelCase + fuzzy
    {
        const pv = (try buildApprovalPreviewJsonWithCwd(
            io,
            gpa,
            ws_rel,
            "edit",
            "{\"path\":\"bom_crlf.txt\",\"edits\":[{\"oldText\":\"\\\"hello\\\" - world !\",\"newText\":\"hi\"},{\"oldText\":\"beta\",\"newText\":\"BETA\"}]}",
        )).?;
        defer gpa.free(pv);
        try std.testing.expect(std.mem.indexOf(u8, pv, "\"op\":\"+\",\"text\":\"BETA\"") != null);
    }

    // Multi-edit with JSON-stringified edits + fuzzy match + BOM/CRLF preservation
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "e_multi",
            .name = "edit",
            .args_json = "{\"path\":\"bom_crlf.txt\",\"edits\":\"[{\\\"oldText\\\":\\\"\\\\\\\"hello\\\\\\\" - world !\\\",\\\"newText\\\":\\\"hi\\\"},{\\\"old_text\\\":\\\"beta\\\",\\\"new_text\\\":\\\"BETA\\\"}]\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        const disk = try tmp.dir.readFileAlloc(io, "bom_crlf.txt", gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expect(std.mem.startsWith(u8, disk, "\xEF\xBB\xBF"));
        try std.testing.expect(std.mem.indexOf(u8, disk, "alpha  \r\nhi\r\nBETA\r\nuniq_overlap\r\nfoo\r\nfoo\r\n") != null);
    }

    // replace_all replaces both "foo" occurrences while keeping BOM + CRLF
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "e_all",
            .name = "edit",
            .args_json = "{\"path\":\"bom_crlf.txt\",\"old_text\":\"foo\",\"new_text\":\"BAR\",\"replace_all\":\"true\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        const disk = try tmp.dir.readFileAlloc(io, "bom_crlf.txt", gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expect(std.mem.indexOf(u8, disk, "BAR\r\nBAR\r\n") != null);
    }

    // write overwrites existing unread file WITHOUT UNREAD_FILE, captures BlobStore snapshot, and updates file_states
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{
            .call_id = "w_over",
            .name = "write",
            .args_json = "{\"path\":\"unread_write.txt\",\"content\":\"new content\\n\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].display_json, "\"op\":\"-\",\"text\":\"old content\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].display_json, "\"op\":\"+\",\"text\":\"new content\"") != null);
        try std.testing.expect(jobs.edit_snapshots.items.len >= 1);
    }
}

test "pure-Zig find and grep: globs, gitignore, symlinks, >4096 files, long lines, regex, context, and modes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, "many");
    try tmp.dir.createDirPath(io, "ignored_dir");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\nignored_dir/\n!keep.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.py", .data = "def root_fn(): pass\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/mod.py", .data = "line1\nTargetWord 123\nline3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/skip.log", .data = "TargetWord ignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.log", .data = "TargetWord kept\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored_dir/nope.py", .data = "TargetWord nope\n" });

    // Create >4100 files in many/ to prove no 4096 pre-cutoff drops src/deep/mod.py
    for (0..4100) |i| {
        var name_buf: [64]u8 = undefined;
        const sub = try std.fmt.bufPrint(&name_buf, "many/f_{d:0>4}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "filler\n" });
    }

    // Long line > 16 KiB + binary file + broken symlink + cyclic dir symlink
    {
        const long_line = try gpa.alloc(u8, 20_000);
        defer gpa.free(long_line);
        @memset(long_line, 'a');
        @memcpy(long_line[18_000..18_006], "NEEDLE");
        long_line[19_999] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "long.txt", .data = long_line });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "bin.dat", .data = "abc\x00TargetWord" });
    try tmp.dir.symLink(io, "nonexistent_target", "broken_link.py", .{});
    try tmp.dir.symLink(io, "..", "src/cycle_link", .{});
    try tmp.dir.symLink(io, "../root.py", "src/sym_root.py", .{});

    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_rel);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. find: **/mod.py, *.{py,log}, ./src/**/*.py, missing root error, >4096 files
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "f1", .name = "find", .args_json = "{\"pattern\":\"**/root.py\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "f2", .name = "find", .args_json = "{\"pattern\":\"./src/**/mod.py\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "f3", .name = "find", .args_json = "{\"pattern\":\"*.{py,log}\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{ .call_id = "f4", .name = "find", .args_json = "{\"pattern\":\"*.py\",\"path\":\"no_such_dir\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "root.py") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "src/deep/mod.py") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "keep.log") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "src/sym_root.py") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "skip.log") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "ignored_dir") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "broken_link.py") == null);
        try std.testing.expect(r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "[FIND_ERROR") != null);
    }

    // 2. grep: single file, long line >16KB truncated at 500 bytes, regex + ignore_case + context, modes, invalid regex
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "g_single",
            .name = "grep",
            .args_json = "{\"pattern\":\"^Target\\\\w+\\\\s+\\\\d{3}$\",\"path\":\"src/deep/mod.py\",\"context\":1}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{
            .call_id = "g_long",
            .name = "grep",
            .args_json = "{\"pattern\":\"needle\",\"path\":\"long.txt\",\"ignore_case\":true,\"literal\":true}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 2 }, .{
            .call_id = "g_files",
            .name = "grep",
            .args_json = "{\"pattern\":\"targetword\",\"ignore_case\":\"true\",\"output_mode\":\"files_with_matches\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 3 }, .{
            .call_id = "g_count",
            .name = "grep",
            .args_json = "{\"pattern\":\"TargetWord\",\"output_mode\":\"count\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 4 }, .{
            .call_id = "g_bad_re",
            .name = "grep",
            .args_json = "{\"pattern\":\"(unclosed\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 5 }, .{
            .call_id = "g_miss",
            .name = "grep",
            .args_json = "{\"pattern\":\"x\",\"path\":\"does_not_exist\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "mod.py-1-line1") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "mod.py:2:TargetWord 123") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "mod.py-3-line3") != null);

        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "... [truncated]") != null);

        try std.testing.expect(!r[2].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "keep.log") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "bin.dat") == null);

        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "src/deep/mod.py:1") != null);

        try std.testing.expect(r[4].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "[GREP_ERROR") != null);
        try std.testing.expect(r[5].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[5].content, "[GREP_ERROR") != null);
    }
}

test "bash & job: cwd, timeout secs, quiet pipe drain, timeout descendant kill, spill log, guard_note error, non-destructive job wait" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sub_cwd");
    try tmp.dir.createDirPath(io, "sb_base");
    const ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(ws_rel);
    const ws_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ws_rel, gpa);
    defer gpa.free(ws_abs);
    const sb_base_abs = try std.fs.path.join(gpa, &.{ ws_abs, "sb_base" });
    defer gpa.free(sb_base_abs);

    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    const sb_dirs = try jobs.ensureSandboxDirs(sb_base_abs, "bash-fixes");
    // Lower default_idle_timeout_ms to prove omitted idle_timeout_ms does NOT falsely trigger SUSPECTED_HANG
    jobs.default_idle_timeout_ms = 60;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const l2 = arena.allocator();

    // 1. Omitted idle_timeout_ms must NOT falsely detach with [SUSPECTED_HANG]
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const args = try std.json.Stringify.valueAlloc(l2, .{ .command = "sleep 0.15 && echo NO_FALSE_HANG" }, .{});
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "b_no_hang",
            .name = "bash",
            .args_json = args,
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "NO_FALSE_HANG") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "SUSPECTED_HANG") == null);
    }

    // 2. bash cwd valid vs nonexistent ([SANDBOX_ERROR])
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "b_cwd_ok",
            .name = "bash",
            .args_json = "{\"command\":\"pwd\",\"cwd\":\"sub_cwd\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{
            .call_id = "b_cwd_bad",
            .name = "bash",
            .args_json = "{\"command\":\"pwd\",\"cwd\":\"missing_cwd\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "sub_cwd") != null);
        try std.testing.expect(r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "[SANDBOX_ERROR") != null);
    }

    // 3. Orphaned quiet pipe holder "(sleep 5) & echo PIPE_FAST" returns quickly (~100ms, not 5000ms)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const t0 = nowMonotonicMs(io);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "b_orphan_pipe",
            .name = "bash",
            .args_json = "{\"command\":\"(sleep 5 >/dev/null 2>&1) & echo PIPE_FAST\",\"timeout\":5}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const r = try sched.joinAll();
        const elapsed = nowMonotonicMs(io) - t0;
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "PIPE_FAST") != null);
        try std.testing.expect(elapsed < 2_500);
    }

    // 4. Nested `timeout 7 sleep 4` killed cleanly by hard timeout (< 2s)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const t0 = nowMonotonicMs(io);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "b_nested_timeout",
            .name = "bash",
            .args_json = "{\"command\":\"timeout 7 sleep 4\",\"timeout\":0.12}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const r = try sched.joinAll();
        const elapsed = nowMonotonicMs(io) - t0;
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "HARD_TIMEOUT") != null);
        try std.testing.expect(elapsed < 2_500);
    }

    // 5. Truncation spill writes full overflow stream (>32 KiB) to <private_tmp_dir>/zbit-bash-<job_id>.log
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "b_spill",
            .name = "bash",
            .args_json = "{\"command\":\"seq 1 12000\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);
        const marker = "zbit-bash-";
        const mpos = std.mem.indexOf(u8, r[0].content, marker).?;
        const path_start = std.mem.lastIndexOfScalar(u8, r[0].content[0..mpos], ' ').? + 1;
        const path_end = std.mem.indexOfScalarPos(u8, r[0].content, mpos, ']').?;
        const spill_path = r[0].content[path_start..path_end];
        const spill_data = try std.Io.Dir.cwd().readFileAlloc(io, spill_path, gpa, .limited(512 * 1024));
        defer gpa.free(spill_data);
        try std.testing.expect(spill_data.len > 40_000);
        try std.testing.expect(std.mem.indexOf(u8, spill_data, "\n12000\n") != null);
    }

    // 6. guard_note observe branch with non-zero exit still sets is_error = true (and appends [sandbox_hint] when sandboxed)
    {
        const cap = probeSandboxCapability(io);
        const enf: SandboxEnforcement = if (cap.available) .auto else .off;
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{
            .call_id = "b_guard",
            .name = "bash",
            .args_json = "{\"command\":\"echo Permission denied >&2; false # tail -f\"}",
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
        try std.testing.expectEqual(@as(?i32, 1), r[0].exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[guard_observe:") != null);
        if (cap.available) {
            try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[sandbox_hint]") != null);
        }
    }

    // 7. job accepts numeric id, non-destructive wait returns [JOB_RUNNING] without killing, and non-zero completion sets is_error=true
    {
        var sched_bg = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_bg.submitAtSlot(.{ .step_idx = 6, .tool_index = 0 }, .{
            .call_id = "b_bg_wait",
            .name = "bash",
            .args_json = "{\"command\":\"echo STEP1; sleep 0.25; exit 4\",\"background\":true}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs, .private_tmp_dir = sb_dirs.tmp_dir },
        });
        const bg_res = try sched_bg.joinAll();
        try std.testing.expect(!bg_res[0].is_error);
        const jnum = jobs.next_job_id - 1;
        const numeric_id = try l2.print("{d}", .{jnum});

        // Short wait window expires non-destructively while job keeps running
        var sched_w1 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const w1_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = numeric_id, .timeout_ms = 60 }, .{});
        try sched_w1.submitAtSlot(.{ .step_idx = 7, .tool_index = 0 }, .{ .call_id = "jw1", .name = "job", .args_json = w1_args });
        const w1 = try sched_w1.joinAll();
        try std.testing.expect(!w1[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, w1[0].content, "[JOB_RUNNING") != null);
        try std.testing.expect(jobs.activeCount() >= 1);

        // Second wait finishes with exit=4 -> is_error = true and exit_code = 4
        var sched_w2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const w2_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = numeric_id, .timeout_ms = 5000 }, .{});
        try sched_w2.submitAtSlot(.{ .step_idx = 8, .tool_index = 0 }, .{ .call_id = "jw2", .name = "job", .args_json = w2_args });
        const w2 = try sched_w2.joinAll();
        try std.testing.expect(w2[0].is_error);
        try std.testing.expectEqual(@as(?i32, 4), w2[0].exit_code);
        try std.testing.expect(std.mem.indexOf(u8, w2[0].content, "STEP1") != null);
    }
}
