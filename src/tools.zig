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
    dev: u64 = 0,
    inode: u64 = 0,
    mtime_ns: i128,
    size: u64,
    sha256: [32]u8,
    written_by_mutation: bool = false,
    mutation_batch_id: u64 = 0,
    metadata_only: bool = false,
};

pub const EditSnapshotRef = struct {
    path: []const u8,
    prev_blob_id: ?u64 = null,
    prev_sha256: ?[32]u8 = null,
    prev_dev: ?u64 = null,
    prev_inode: ?u64 = null,
    written_sha256: [32]u8,
    written_dev: ?u64 = null,
    written_inode: ?u64 = null,
    created_new: bool = false,
    parent_dev: ?u64 = null,
    parent_inode: ?u64 = null,
};

/// POSIX file identity (`dev`, `ino`, `uid`, `mode`) obtained via `statx` on Linux or `fstat`/`fstatat` on other POSIX systems.
pub const PosixFileIdentity = struct {
    dev: u64,
    ino: u64,
    uid: u32,
    mode: u32,

    pub fn isDir(self: PosixFileIdentity) bool {
        return (self.mode & 0o170000) == 0o040000;
    }

    pub fn isRegular(self: PosixFileIdentity) bool {
        return (self.mode & 0o170000) == 0o100000;
    }

    pub fn isSymlink(self: PosixFileIdentity) bool {
        return (self.mode & 0o170000) == 0o120000;
    }

    pub fn sameNode(self: PosixFileIdentity, other: PosixFileIdentity) bool {
        return self.dev == other.dev and self.ino == other.ino;
    }
};

/// Queries POSIX file identity (`dev`, `ino`, `uid`, `mode`) for an open file/dir descriptor `fd` without following paths.
pub fn statFdIdentity(fd: std.posix.fd_t) !PosixFileIdentity {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
        const mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true };
        while (true) {
            const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, mask, &stx);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return .{
                    .dev = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
                    .ino = stx.ino,
                    .uid = stx.uid,
                    .mode = stx.mode,
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .ACCES => return error.AccessDenied,
                else => return error.StatFailed,
            }
        }
    } else if (comptime builtin.os.tag != .windows) {
        const fstat_sym = if (std.posix.lfs64_abi) std.posix.system.fstat64 else std.posix.system.fstat;
        while (true) {
            var st: std.posix.Stat = std.mem.zeroes(std.posix.Stat);
            switch (std.posix.errno(fstat_sym(fd, &st))) {
                .SUCCESS => return .{
                    .dev = @bitCast(@as(i64, @intCast(st.dev))),
                    .ino = @intCast(st.ino),
                    .uid = @intCast(st.uid),
                    .mode = @intCast(st.mode),
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .ACCES => return error.AccessDenied,
                else => return error.StatFailed,
            }
        }
    } else {
        return error.Unsupported;
    }
}

/// Queries POSIX file identity (`dev`, `ino`, `uid`, `mode`) for entry `name_z` (`borrowed`) under open `dir_fd` without following final symlinks.
pub fn statAtIdentity(dir_fd: std.posix.fd_t, name_z: [*:0]const u8) !PosixFileIdentity {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
        const mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .INO = true };
        while (true) {
            const rc = std.os.linux.statx(dir_fd, name_z, std.os.linux.AT.SYMLINK_NOFOLLOW, mask, &stx);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return .{
                    .dev = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
                    .ino = stx.ino,
                    .uid = stx.uid,
                    .mode = stx.mode,
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .ACCES => return error.AccessDenied,
                else => return error.StatFailed,
            }
        }
    } else if (comptime builtin.os.tag != .windows) {
        const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
        while (true) {
            var st: std.posix.Stat = std.mem.zeroes(std.posix.Stat);
            switch (std.posix.errno(fstatat_sym(dir_fd, name_z, &st, std.posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => return .{
                    .dev = @bitCast(@as(i64, @intCast(st.dev))),
                    .ino = @intCast(st.ino),
                    .uid = @intCast(st.uid),
                    .mode = @intCast(st.mode),
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .ACCES => return error.AccessDenied,
                else => return error.StatFailed,
            }
        }
    } else {
        return error.Unsupported;
    }
}

/// Opens a regular file at `sub_path` (`borrowed`) without blocking on FIFOs/device nodes and (when `follow_symlinks` is false) without following symlinks.
/// Caller owns the returned `std.Io.File` and must close it.
pub fn openRegularFileNonBlocking(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, follow_symlinks: bool) !std.Io.File {
    if (comptime builtin.os.tag == .windows) {
        const f = try dir.openFile(io, sub_path, .{});
        errdefer f.close(io);
        const st = try f.stat(io);
        if (st.kind != .file) return error.NotRegularFile;
        return f;
    }
    const fd = std.posix.openat(dir.handle, sub_path, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = !follow_symlinks,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkNotAllowed,
        else => return err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotRegularFile;
    const cur_fl = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (cur_fl >= 0) {
        const nonblock_bit = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
        if (comptime builtin.os.tag == .linux) {
            const cleared: usize = @as(usize, @intCast(cur_fl)) & ~nonblock_bit;
            _ = std.os.linux.fcntl(fd, std.os.linux.F.SETFL, cleared);
        } else {
            const cleared: c_int = @as(c_int, @intCast(cur_fl)) & ~@as(c_int, @intCast(nonblock_bit));
            _ = std.posix.system.fcntl(fd, std.posix.F.SETFL, cleared);
        }
    }
    return file;
}

/// Pinned workspace/anchor/leaf identity captured when an `edit`/`write` call enters approval.
/// Slice fields (`anchor_abs`, `anchor_rel`, `missing_rel`, `expected_base`) are `owned_transfer` when non-empty and freed via `deinit(alloc)`.
pub const ApprovedTargetBinding = struct {
    inside_workspace: bool = true,
    ws_dev: u64 = 0,
    ws_inode: u64 = 0,
    anchor_abs: []const u8 = "",
    anchor_rel: []const u8 = "",
    missing_rel: []const u8 = "",
    expected_base: []const u8 = "",
    anchor_dev: u64,
    anchor_inode: u64,
    leaf_exists: bool = false,
    leaf_dev: ?u64 = null,
    leaf_inode: ?u64 = null,

    pub fn deinit(self: ApprovedTargetBinding, alloc: std.mem.Allocator) void {
        if (self.anchor_abs.len > 0) alloc.free(self.anchor_abs);
        if (self.anchor_rel.len > 0) alloc.free(self.anchor_rel);
        if (self.missing_rel.len > 0) alloc.free(self.missing_rel);
        if (self.expected_base.len > 0) alloc.free(self.expected_base);
    }
};

/// Pinned POSIX `(dev, inode)` pair for workspace identity checks.
pub const WorkspaceNodeId = struct { dev: u64, inode: u64 };

/// Resolves and pins deepest existing non-symlink anchor (+ optional workspace and leaf) POSIX identities for `edit`/`write` approval binding (`C2`).
/// `ws_root` and `raw_path` are `borrowed`; returned slice fields are `owned_transfer` (owned by `alloc`, freed via `ApprovedTargetBinding.deinit`).
/// Propagates non-`FileNotFound` errors instead of dropping target protection.
pub fn captureApprovedTargetBinding(
    io: std.Io,
    alloc: std.mem.Allocator,
    ws_root: []const u8,
    raw_path: []const u8,
) !ApprovedTargetBinding {
    if (comptime builtin.os.tag == .windows) return error.Unsupported;
    var scratch_arena: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const res = try resolveNonSymlinkTargetImpl(io, scratch, ws_root, raw_path, .{
        .allow_dir_target = false,
        .check_symlink_target_containment = false,
    });
    const parent_str = std.fs.path.dirname(res.canonical_path) orelse "/";
    const base = std.fs.path.basename(res.canonical_path);
    if (base.len == 0) return error.InvalidPath;

    const inside_ws_parent = res.inside_workspace and res.canonical_ws_root.len > 0 and pathHasWorkspacePrefix(parent_str, res.canonical_ws_root);
    var ws_id: PosixFileIdentity = .{ .dev = 0, .ino = 0, .uid = 0, .mode = 0 };
    var cur_dir: std.Io.Dir = undefined;
    var has_dir = false;
    defer if (has_dir) cur_dir.close(io);

    var anchor_id: PosixFileIdentity = undefined;
    var anchor_abs_slice: []const u8 = "";
    var anchor_rel_buf: std.Io.Writer.Allocating = .init(scratch);
    defer anchor_rel_buf.deinit();
    var missing_rel_buf: std.Io.Writer.Allocating = .init(scratch);
    defer missing_rel_buf.deinit();
    var reached_full_parent = true;

    if (inside_ws_parent) {
        cur_dir = try std.Io.Dir.openDirAbsolute(io, res.canonical_ws_root, .{ .iterate = true, .follow_symlinks = false });
        has_dir = true;
        ws_id = try statFdIdentity(cur_dir.handle);
        if (!ws_id.isDir()) return error.NotDir;
        anchor_id = ws_id;

        const rel = workspaceRelativeSuffix(parent_str, res.canonical_ws_root);
        var seg_it = std.mem.splitScalar(u8, rel, '/');
        while (seg_it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => {
                    reached_full_parent = false;
                    try missing_rel_buf.writer.writeAll(seg);
                    while (seg_it.next()) |rem_seg| {
                        if (rem_seg.len == 0) continue;
                        try missing_rel_buf.writer.writeByte('/');
                        try missing_rel_buf.writer.writeAll(rem_seg);
                    }
                    break;
                },
                else => return err,
            };
            const next_id = statFdIdentity(next_dir.handle) catch |err| {
                var tmp = next_dir;
                tmp.close(io);
                return err;
            };
            if (!next_id.isDir()) {
                var tmp = next_dir;
                tmp.close(io);
                return error.NotDir;
            }
            cur_dir.close(io);
            cur_dir = next_dir;
            anchor_id = next_id;
            if (anchor_rel_buf.written().len > 0) try anchor_rel_buf.writer.writeByte('/');
            try anchor_rel_buf.writer.writeAll(seg);
        }
    } else {
        var tail_start: usize = parent_str.len;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        while (true) {
            const prefix = if (tail_start == 0) "/" else parent_str[0..tail_start];
            if (std.Io.Dir.openDirAbsolute(io, prefix, .{ .iterate = true, .follow_symlinks = false })) |d| {
                const pn = d.realPath(io, &pbuf) catch |err| {
                    var tmp = d;
                    tmp.close(io);
                    return err;
                };
                if (!std.mem.eql(u8, pbuf[0..pn], prefix)) {
                    var tmp = d;
                    tmp.close(io);
                    return error.SymlinkNotAllowed;
                }
                const nid = statFdIdentity(d.handle) catch |err| {
                    var tmp = d;
                    tmp.close(io);
                    return err;
                };
                if (!nid.isDir()) {
                    var tmp = d;
                    tmp.close(io);
                    return error.NotDir;
                }
                cur_dir = d;
                has_dir = true;
                anchor_id = nid;
                anchor_abs_slice = prefix;
                const rem = std.mem.trimStart(u8, parent_str[tail_start..], "/");
                if (rem.len > 0) {
                    reached_full_parent = false;
                    try missing_rel_buf.writer.writeAll(rem);
                }
                break;
            } else |err| switch (err) {
                error.FileNotFound => {
                    if (tail_start <= 1) return err;
                    const slash = std.mem.lastIndexOfScalar(u8, parent_str[0..tail_start], '/') orelse 0;
                    tail_start = slash;
                },
                else => return err,
            }
        }
    }

    var leaf_exists = false;
    var leaf_dev: ?u64 = null;
    var leaf_inode: ?u64 = null;
    if (reached_full_parent) {
        const base_z = try scratch.dupeSentinel(u8, base, 0);
        if (statAtIdentity(cur_dir.handle, base_z.ptr)) |lst| {
            if (lst.isSymlink()) return error.SymlinkNotAllowed;
            leaf_exists = true;
            leaf_dev = lst.dev;
            leaf_inode = lst.ino;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    const owned_abs = if (anchor_abs_slice.len > 0) try alloc.dupe(u8, anchor_abs_slice) else "";
    errdefer if (owned_abs.len > 0) alloc.free(owned_abs);
    const owned_rel = if (anchor_rel_buf.written().len > 0) try alloc.dupe(u8, anchor_rel_buf.written()) else "";
    errdefer if (owned_rel.len > 0) alloc.free(owned_rel);
    const owned_missing = if (missing_rel_buf.written().len > 0) try alloc.dupe(u8, missing_rel_buf.written()) else "";
    errdefer if (owned_missing.len > 0) alloc.free(owned_missing);
    const owned_base = try alloc.dupe(u8, base);
    return .{
        .inside_workspace = inside_ws_parent,
        .ws_dev = ws_id.dev,
        .ws_inode = ws_id.ino,
        .anchor_abs = owned_abs,
        .anchor_rel = owned_rel,
        .missing_rel = owned_missing,
        .expected_base = owned_base,
        .anchor_dev = anchor_id.dev,
        .anchor_inode = anchor_id.ino,
        .leaf_exists = leaf_exists,
        .leaf_dev = leaf_dev,
        .leaf_inode = leaf_inode,
    };
}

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
    // A normal turn can overtake an older queued follow-up. A targeted
    // interrupt must not advance the whole-queue cancellation boundary.
    cancelled_single: std.atomic.Value(u64) = .init(0),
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
        const already_cancelled = self.isCancelledFor(eff_epoch);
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

    pub fn cancelMatchingActive(self: *CancelScope, io: std.Io, epoch: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (epoch == 0 or self.active_epoch != epoch) return false;
        self.cancelled_single.store(epoch, .release);
        if (self.compat_flag) |cf| cf.store(true, .release);
        self.wakeLocked(io, epoch);
        return true;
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
        self.wakeLocked(io, target);
    }

    fn wakeLocked(self: *CancelScope, io: std.Io, target: u64) void {
        if (self.wake_cb) |cb| {
            if (self.wake_ctx) |ctx| cb(ctx, target);
        }
        self.cond.broadcast(io);
    }

    pub fn isCancelledFor(self: *const CancelScope, epoch: u64) bool {
        if (epoch == 0) return false;
        return self.cancelled_through.load(.acquire) >= epoch or self.cancelled_single.load(.acquire) == epoch;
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
    /// When true, `edit`/`write` verify workspace containment on the opened parent directory immediately before mutation.
    require_inside_workspace: bool = false,
    /// Optional approved canonical `cwd` (`borrowed_in_cb`) & directory identity bound at `bash` approval time.
    approved_cwd_canon: ?[]const u8 = null,
    approved_cwd_dev: ?u64 = null,
    approved_cwd_inode: ?u64 = null,
    /// Optional approved workspace/anchor/leaf inode binding for `edit`/`write` (`borrowed_in_cb`).
    approved_target: ?ApprovedTargetBinding = null,
    /// Per-batch identifier assigned by `Scheduler.joinAll` (or caller) to isolate same-batch mutation provenance.
    batch_id: u64 = 0,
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
    telemetry_lock: u8 = 0,
    telemetry: ?*mem_mod.MemoryTelemetry = null,
    published_tools_json_bytes: usize = 0,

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
        var has_job = false;
        for (allowed_builtins) |name| {
            if (std.mem.eql(u8, name, "job")) {
                has_job = true;
                break;
            }
        }
        for (allBuiltinDefs()) |b| {
            for (allowed_builtins) |name| {
                if (std.mem.eql(u8, b.name, name)) {
                    const chosen = if (std.mem.eql(u8, b.name, "bash") and !has_job) bash_core_def else b;
                    try r.defs.append(l0, chosen);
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
                .description = "Create a new file or overwrite an existing file (existing files require prior read; creates parent directories)",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to write (relative or absolute)\"},\"content\":{\"type\":\"string\",\"description\":\"Full content to write\"}},\"required\":[\"path\",\"content\"]}",
                .effect = .{ .writes = .all, .exclusive = true, .required_perm = .workspace_write },
            },
        };
    }

    fn lockTelemetryState(self: *Registry) void {
        while (@cmpxchgWeak(u8, &self.telemetry_lock, 0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlockTelemetryState(self: *Registry) void {
        @atomicStore(u8, &self.telemetry_lock, 0, .release);
    }

    pub fn deinit(self: *Registry) void {
        self.lockTelemetryState();
        const tel_opt = self.telemetry;
        const pub_bytes = self.published_tools_json_bytes;
        self.published_tools_json_bytes = 0;
        self.telemetry = null;
        self.unlockTelemetryState();
        if (tel_opt) |tel| {
            if (pub_bytes > 0) {
                tel.subRegistryToolsBytes(pub_bytes);
            }
        }
        self.defs.deinit(self.l0);
        if (self.tools_json_buf.len > 0) self.l0.free(self.tools_json_buf);
    }

    pub fn attachTelemetry(self: *Registry, telemetry: *mem_mod.MemoryTelemetry) void {
        self.lockTelemetryState();
        defer self.unlockTelemetryState();
        if (self.telemetry != null) return;
        self.telemetry = telemetry;
        if (self.frozen and self.tools_json_buf.len > 0 and self.published_tools_json_bytes == 0) {
            telemetry.addRegistryToolsBytes(self.tools_json_buf.len);
            self.published_tools_json_bytes = self.tools_json_buf.len;
        }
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
        self.lockTelemetryState();
        defer self.unlockTelemetryState();
        self.frozen = true;
        if (self.telemetry) |tel| {
            if (self.published_tools_json_bytes == 0 and self.tools_json_buf.len > 0) {
                tel.addRegistryToolsBytes(self.tools_json_buf.len);
                self.published_tools_json_bytes = self.tools_json_buf.len;
            }
        }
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
    // Only the reaper and the signal sender acquire this mutex. Never
    // hold the manager or output locks while waiting for either one.
    signal_mutex: std.Io.Mutex = .init,
    reaping: bool = false,
    pgid_killed: bool = false,
    cancel_pending: bool = false,
    exit_code: ?u8 = null,
    term_signal: bool = false,
    last_activity_ms: std.atomic.Value(i64),
    start_ms: i64,
    finished_ms: ?i64 = null,
    drain_group: std.Io.Group = .init,
    awaited: bool = false,
    spill_dir: []const u8 = "",
    spill_dir_handle: ?std.Io.Dir = null,
    spill_dir_dev: ?u64 = null,
    spill_dir_inode: ?u64 = null,
    spill_fd: ?std.Io.File = null,
    spill_path: ?[]u8 = null,
    spill_bytes: usize = 0,
    spill_failed: bool = false,
    start_ticks: u64 = 0,
    hard_deadline_ms: i64 = 0,
    timed_out: bool = false,
    descendant_alive: bool = false,
    descendant_unresolved: bool = false,
    allow_background_descendants: bool = false,
    pidfd: ?std.posix.fd_t = null,

    pub fn isCompleteUnlocked(self: *const ManagedJob) bool {
        return self.reaped and self.stdout_done and self.stderr_done and !self.descendant_alive;
    }

    // Called under mutex by the reaper and both drainers. A surviving pipe writer
    // still belongs to this session even after the shell itself has exited.
    fn notifyProgressAndUnlock(self: *ManagedJob) void {
        const finished = self.isCompleteUnlocked();
        if (finished) {
            self.finished_ms = nowMonotonicMs(self.io);
            if (self.spill_fd) |f| {
                f.close(self.io);
                self.spill_fd = null;
            }
            if (self.pidfd) |pfd| {
                if (comptime builtin.os.tag == .linux) _ = std.os.linux.close(pfd);
                self.pidfd = null;
            }
        }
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

    fn cleanupOwnedResources(self: *ManagedJob) void {
        if (self.spill_fd) |f| {
            f.close(self.io);
            self.spill_fd = null;
        }
        if (self.pidfd) |pfd| {
            if (comptime builtin.os.tag == .linux) _ = std.os.linux.close(pfd);
            self.pidfd = null;
        }
        if (self.spill_path) |p| {
            if (self.spill_dir_handle) |sd| {
                var dir_ok = true;
                if (comptime builtin.os.tag != .windows) {
                    const exp_dev = self.spill_dir_dev orelse null;
                    const exp_ino = self.spill_dir_inode orelse null;
                    if (exp_dev == null or exp_ino == null) {
                        dir_ok = false;
                    } else if (statFdIdentity(sd.handle) catch null) |sid| {
                        if (!sid.isDir() or sid.dev != exp_dev.? or sid.ino != exp_ino.?) dir_ok = false;
                    } else {
                        dir_ok = false;
                    }
                }
                if (dir_ok) {
                    const bname = std.fs.path.basename(p);
                    sd.deleteFile(self.io, bname) catch {};
                    self.manager.unregisterHostSpillFile(bname);
                }
            }
            self.l0.free(p);
            self.spill_path = null;
        }
        self.l0.free(self.label);
        self.l0.free(self.command);
        self.l0.destroy(self);
    }

    fn release(self: *ManagedJob) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.awaited);
        self.cleanupOwnedResources();
    }
};

pub const JobManager = struct {
    const completed_limit = 64;
    const max_active_jobs = 32;

    l0: std.mem.Allocator,
    io: std.Io,
    jobs: std.ArrayList(*ManagedJob) = .empty,
    // Non-owning FIFO in completion order. The jobs list retains its display order.
    completed: [completed_limit]?*ManagedJob = @splat(null),
    completed_next: usize = 0,
    next_job_id: u64 = 1,
    next_batch_id: std.atomic.Value(u64) = .init(1),
    guard_mode: GuardMode = .observe,
    // Retained for caller/config compatibility; omitted `idle_timeout_ms` keeps foreground bash synchronous (no auto-detach).
    default_idle_timeout_ms: u64 = 30_000,
    default_hard_timeout_ms: u64 = 120_000,
    blobs: ?*store.BlobStore = null,
    state_mutex: std.Io.Mutex = .init,
    mutation_mutex: std.Io.Mutex = .init,
    spill_mutex: std.Io.Mutex = .init,
    file_states: std.StringHashMapUnmanaged(FileReadState) = .empty,
    reserved_file_state_slots: u32 = 0,
    edit_snapshots: std.ArrayList(EditSnapshotRef) = .empty,
    todos: std.ArrayList(TodoItem) = .empty,
    guard_warnings: usize = 0,
    workspace_root: ?[]u8 = null,
    workspace_canon: ?[]u8 = null,
    workspace_dev: ?u64 = null,
    workspace_inode: ?u64 = null,
    sandbox_dirs: ?SandboxDirs = null,
    sandbox_cleanup_dirs: bool = false,
    sandbox_root_dev: ?u64 = null,
    sandbox_root_inode: ?u64 = null,
    host_spill_dir: ?[]u8 = null,
    host_spill_dir_handle: ?std.Io.Dir = null,
    host_spill_dir_dev: ?u64 = null,
    host_spill_dir_inode: ?u64 = null,
    host_spill_dir_owned_separate: bool = false,
    host_spill_files: std.ArrayList([]u8) = .empty,
    /// immutable_shared optional host environment map (sanitized before every child spawn).
    host_env: ?*const std.process.Environ.Map = null,
    sandbox_spawn_opts: SandboxSpawnOptions = .{},

    pub fn init(l0: std.mem.Allocator, io: std.Io) JobManager {
        return .{ .l0 = l0, .io = io };
    }

    /// Sets the workspace root bound to this `JobManager`. `path` is `copied_by_callee` into `self.l0`.
    pub fn setWorkspaceRoot(self: *JobManager, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidWorkspaceRoot;
        var ws_dev: ?u64 = null;
        var ws_ino: ?u64 = null;
        if (comptime builtin.os.tag != .windows) {
            var dd = std.Io.Dir.cwd().openDir(self.io, path, .{ .follow_symlinks = false }) catch return error.InvalidWorkspaceRoot;
            defer dd.close(self.io);
            const id = statFdIdentity(dd.handle) catch return error.InvalidWorkspaceRoot;
            if (!id.isDir()) return error.InvalidWorkspaceRoot;
            ws_dev = id.dev;
            ws_ino = id.ino;
        } else {
            var dd = std.Io.Dir.cwd().openDir(self.io, path, .{}) catch return error.InvalidWorkspaceRoot;
            dd.close(self.io);
        }
        const ws_real_z = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.l0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidWorkspaceRoot,
        };
        defer self.l0.free(ws_real_z);
        const ws_canon = if (comptime builtin.os.tag == .macos)
            canonicalizeMacosPathImpl(self.l0, ws_real_z) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidWorkspaceRoot,
            }
        else
            try self.l0.dupe(u8, ws_real_z);
        errdefer self.l0.free(ws_canon);

        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const dup = try self.l0.dupe(u8, path);
        if (self.workspace_root) |old| self.l0.free(old);
        if (self.workspace_canon) |old_c| self.l0.free(old_c);
        self.workspace_root = dup;
        self.workspace_canon = ws_canon;
        self.workspace_dev = ws_dev;
        self.workspace_inode = ws_ino;
    }

    pub fn getWorkspaceIdentity(self: *JobManager) ?WorkspaceNodeId {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const d = self.workspace_dev orelse return null;
        const i = self.workspace_inode orelse return null;
        return .{ .dev = d, .inode = i };
    }

    /// Returns the pinned workspace `(dev, inode)` when `ws_root` (`borrowed`, nullable) is null or refers to the bound workspace root/canonical path.
    pub fn getWorkspaceIdentityFor(self: *JobManager, ws_root: ?[]const u8) ?WorkspaceNodeId {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const d = self.workspace_dev orelse return null;
        const i = self.workspace_inode orelse return null;
        if (ws_root) |wr| {
            const matches_raw = if (self.workspace_root) |b| std.mem.eql(u8, wr, b) else false;
            const matches_canon = if (self.workspace_canon) |c| std.mem.eql(u8, wr, c) else false;
            if (!matches_raw and !matches_canon) return null;
        }
        return .{ .dev = d, .inode = i };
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
        var root_dev: ?u64 = null;
        var root_ino: ?u64 = null;
        if (std.Io.Dir.openDirAbsolute(self.io, dirs.root_dir, .{ .follow_symlinks = false })) |d| {
            var dd = d;
            defer dd.close(self.io);
            if (statFdIdentity(dd.handle)) |id| {
                if (id.isDir()) {
                    root_dev = id.dev;
                    root_ino = id.ino;
                }
            } else |_| {}
        } else |_| {}
        self.sandbox_dirs = dirs;
        self.sandbox_cleanup_dirs = if (comptime builtin.os.tag == .windows) true else (root_dev != null and root_ino != null);
        self.sandbox_root_dev = root_dev;
        self.sandbox_root_inode = root_ino;
        return dirs;
    }

    pub const HostSpillDirInfo = struct {
        path: []const u8,
        dir: ?std.Io.Dir,
        dev: ?u64 = null,
        inode: ?u64 = null,
    };

    fn unregisterHostSpillFile(self: *JobManager, fname: []const u8) void {
        self.spill_mutex.lockUncancelable(self.io);
        defer self.spill_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.host_spill_files.items.len) {
            if (std.mem.eql(u8, self.host_spill_files.items[i], fname)) {
                const removed = self.host_spill_files.swapRemove(i);
                self.l0.free(removed);
            } else {
                i += 1;
            }
        }
    }

    fn isPathDisjointFromRoots(io: std.Io, alloc: std.mem.Allocator, candidate: []const u8, ws_opt: ?[]const u8, sb_opt: ?SandboxDirs, extra_roots: []const []const u8) bool {
        if (ws_opt) |ws| {
            if (ws.len > 0) {
                const ws_c = canonicalizeExistingPath(io, alloc, ws) catch return false;
                defer alloc.free(ws_c);
                if (pathHasWorkspacePrefix(candidate, ws_c) or pathHasWorkspacePrefix(ws_c, candidate)) return false;
            }
        }
        if (sb_opt) |sb| {
            if (sb.root_dir.len > 0 and (pathHasWorkspacePrefix(candidate, sb.root_dir) or pathHasWorkspacePrefix(sb.root_dir, candidate))) return false;
            if (sb.tmp_dir.len > 0 and (pathHasWorkspacePrefix(candidate, sb.tmp_dir) or pathHasWorkspacePrefix(sb.tmp_dir, candidate))) return false;
            if (sb.cache_dir.len > 0 and (pathHasWorkspacePrefix(candidate, sb.cache_dir) or pathHasWorkspacePrefix(sb.cache_dir, candidate))) return false;
        }
        for (extra_roots) |er| {
            if (er.len > 0) {
                const er_c = canonicalizeExistingPath(io, alloc, er) catch return false;
                defer alloc.free(er_c);
                if (pathHasWorkspacePrefix(candidate, er_c) or pathHasWorkspacePrefix(er_c, candidate)) return false;
            }
        }
        return true;
    }

    fn verifyPrivateOwnedDir(d: std.Io.Dir, expected_uid: u32) ?PosixFileIdentity {
        if (comptime builtin.os.tag == .windows) return null;
        const id = statFdIdentity(d.handle) catch return null;
        if (!id.isDir()) return null;
        if (id.uid != expected_uid) return null;
        if ((id.mode & 0o777) != 0o700) return null;
        return id;
    }

    fn removeCreatedEmptyDirChecked(io: std.Io, alloc: std.mem.Allocator, abs_path: []const u8, expected_dev: ?u64, expected_ino: ?u64) void {
        if (comptime builtin.os.tag != .windows) {
            if (expected_dev == null or expected_ino == null) return;
        }
        const parent_path = std.fs.path.dirname(abs_path) orelse return;
        const base = std.fs.path.basename(abs_path);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return;
        var parent_dir = std.Io.Dir.openDirAbsolute(io, parent_path, .{ .follow_symlinks = false }) catch return;
        defer parent_dir.close(io);
        if (comptime builtin.os.tag != .windows) {
            const base_z = alloc.dupeSentinel(u8, base, 0) catch return;
            defer alloc.free(base_z);
            const st = statAtIdentity(parent_dir.handle, base_z.ptr) catch return;
            if (!st.isDir() or st.dev != expected_dev.? or st.ino != expected_ino.?) return;
        }
        parent_dir.deleteDir(io, base) catch {};
    }

    fn deleteDirContentsVerified(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, depth: usize) void {
        if (depth > 32) return;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            if (entry.kind == .directory) {
                if (dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false })) |sub| {
                    var sub_mut = sub;
                    var sub_ok = true;
                    if (comptime builtin.os.tag != .windows) {
                        const sub_id = statFdIdentity(sub_mut.handle) catch null;
                        if (sub_id == null or !sub_id.?.isDir()) sub_ok = false;
                    }
                    if (sub_ok) {
                        deleteDirContentsVerified(io, alloc, sub_mut, depth + 1);
                    }
                    sub_mut.close(io);
                    if (sub_ok) dir.deleteDir(io, entry.name) catch {};
                } else |_| {}
            } else {
                dir.deleteFile(io, entry.name) catch {};
            }
        }
    }

    fn deleteVerifiedOwnedDirTree(io: std.Io, alloc: std.mem.Allocator, abs_path: []const u8, expected_dev: ?u64, expected_ino: ?u64) void {
        if (comptime builtin.os.tag != .windows) {
            if (expected_dev == null or expected_ino == null) return;
        }
        var dir = std.Io.Dir.openDirAbsolute(io, abs_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
        var closed = false;
        defer if (!closed) dir.close(io);

        if (comptime builtin.os.tag != .windows) {
            const id = statFdIdentity(dir.handle) catch return;
            if (!id.isDir()) return;
            if (id.dev != expected_dev.? or id.ino != expected_ino.?) return;
        }
        deleteDirContentsVerified(io, alloc, dir, 0);
        dir.close(io);
        closed = true;
        removeCreatedEmptyDirChecked(io, alloc, abs_path, expected_dev, expected_ino);
    }

    /// Lazily prepares a fresh host-only `0700` spill log directory NOT writable by sandboxed children.
    /// Returned slices/handles are `immutable_shared` until `JobManager.deinit()`.
    pub fn ensureHostSpillDirInfo(self: *JobManager, extra_roots: []const []const u8) !HostSpillDirInfo {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const uid: u32 = if (comptime builtin.os.tag == .linux)
            @intCast(std.os.linux.getuid())
        else if (comptime builtin.os.tag != .windows)
            @intCast(std.c.getuid())
        else
            0;
        const pid: u64 = if (comptime builtin.os.tag == .linux)
            @intCast(std.os.linux.getpid())
        else if (comptime builtin.os.tag != .windows)
            @intCast(std.c.getpid())
        else
            0;

        if (self.host_spill_dir) |d| {
            if (!isPathDisjointFromRoots(self.io, self.l0, d, self.workspace_root, self.sandbox_dirs, extra_roots)) {
                return error.SpillDirNotIsolated;
            }
            if (self.host_spill_dir_handle) |dh| {
                if (comptime builtin.os.tag != .windows) {
                    const id = verifyPrivateOwnedDir(dh, uid) orelse return error.SpillDirNotIsolated;
                    const exp_dev = self.host_spill_dir_dev orelse return error.SpillDirNotIsolated;
                    const exp_ino = self.host_spill_dir_inode orelse return error.SpillDirNotIsolated;
                    if (id.dev != exp_dev or id.ino != exp_ino) return error.SpillDirNotIsolated;
                    var path_dir = std.Io.Dir.openDirAbsolute(self.io, d, .{ .follow_symlinks = false }) catch return error.SpillDirNotIsolated;
                    defer path_dir.close(self.io);
                    const path_id = statFdIdentity(path_dir.handle) catch return error.SpillDirNotIsolated;
                    if (!path_id.isDir() or path_id.dev != exp_dev or path_id.ino != exp_ino) {
                        return error.SpillDirNotIsolated;
                    }
                }
            } else return error.SpillDirNotIsolated;
            return .{ .path = d, .dir = self.host_spill_dir_handle, .dev = self.host_spill_dir_dev, .inode = self.host_spill_dir_inode };
        }

        const base_candidates = [_][]const u8{ "/tmp", "/var/tmp" };
        for (base_candidates) |base_cand| {
            const base_canon = canonicalizeExistingPath(self.io, self.l0, base_cand) catch continue;
            defer self.l0.free(base_canon);
            var tries: usize = 0;
            while (tries < 16) : (tries += 1) {
                var rbytes: [8]u8 = undefined;
                self.io.random(&rbytes);
                const hex = std.fmt.bytesToHex(rbytes, .lower);
                const dir_path = try self.l0.print("{s}/zbit-host-spill-{d}-{d}-{s}", .{ base_canon, uid, pid, &hex });
                const perms: std.Io.Dir.Permissions = if (comptime builtin.os.tag != .windows) .fromMode(0o700) else .default_dir;
                std.Io.Dir.createDirAbsolute(self.io, dir_path, perms) catch {
                    self.l0.free(dir_path);
                    continue;
                };
                var d = std.Io.Dir.openDirAbsolute(self.io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch {
                    removeCreatedEmptyDirChecked(self.io, self.l0, dir_path, null, null);
                    self.l0.free(dir_path);
                    continue;
                };
                if (comptime builtin.os.tag != .windows) {
                    d.setPermissions(self.io, perms) catch {
                        d.close(self.io);
                        removeCreatedEmptyDirChecked(self.io, self.l0, dir_path, null, null);
                        self.l0.free(dir_path);
                        continue;
                    };
                }
                const fd_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows)
                    verifyPrivateOwnedDir(d, uid) orelse {
                        d.close(self.io);
                        removeCreatedEmptyDirChecked(self.io, self.l0, dir_path, null, null);
                        self.l0.free(dir_path);
                        continue;
                    }
                else
                    null;

                var pbuf: [std.fs.max_path_bytes]u8 = undefined;
                const d_real_len = d.realPath(self.io, &pbuf) catch {
                    d.close(self.io);
                    removeCreatedEmptyDirChecked(self.io, self.l0, dir_path, if (fd_id) |id| id.dev else null, if (fd_id) |id| id.ino else null);
                    self.l0.free(dir_path);
                    continue;
                };
                const dir_canon = self.l0.dupe(u8, pbuf[0..d_real_len]) catch |err| {
                    d.close(self.io);
                    removeCreatedEmptyDirChecked(self.io, self.l0, dir_path, if (fd_id) |id| id.dev else null, if (fd_id) |id| id.ino else null);
                    self.l0.free(dir_path);
                    return err;
                };
                self.l0.free(dir_path);
                if (!isPathDisjointFromRoots(self.io, self.l0, dir_canon, self.workspace_root, self.sandbox_dirs, extra_roots)) {
                    d.close(self.io);
                    removeCreatedEmptyDirChecked(self.io, self.l0, dir_canon, if (fd_id) |id| id.dev else null, if (fd_id) |id| id.ino else null);
                    self.l0.free(dir_canon);
                    break;
                }
                self.host_spill_dir = dir_canon;
                self.host_spill_dir_handle = d;
                self.host_spill_dir_dev = if (fd_id) |id| id.dev else null;
                self.host_spill_dir_inode = if (fd_id) |id| id.ino else null;
                self.host_spill_dir_owned_separate = true;
                return .{ .path = dir_canon, .dir = d, .dev = self.host_spill_dir_dev, .inode = self.host_spill_dir_inode };
            }
        }
        return error.SpillDirCreateFailed;
    }

    pub fn ensureHostSpillDir(self: *JobManager) ![]const u8 {
        return (try self.ensureHostSpillDirInfo(&.{})).path;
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
        if (self.workspace_canon) |wsc| {
            self.l0.free(wsc);
            self.workspace_canon = null;
        }
        self.spill_mutex.lockUncancelable(self.io);
        defer self.spill_mutex.unlock(self.io);
        if (self.host_spill_dir_handle) |*sd| {
            var dir_matches_path = true;
            if (self.host_spill_dir_owned_separate) {
                var clean_ok = true;
                if (comptime builtin.os.tag != .windows) {
                    const exp_dev = self.host_spill_dir_dev orelse null;
                    const exp_ino = self.host_spill_dir_inode orelse null;
                    if (exp_dev == null or exp_ino == null) {
                        clean_ok = false;
                    } else if (statFdIdentity(sd.handle) catch null) |id| {
                        if (!id.isDir() or id.dev != exp_dev.? or id.ino != exp_ino.?) {
                            clean_ok = false;
                        } else if (self.host_spill_dir) |sdir| {
                            var rp_buf: [std.fs.max_path_bytes]u8 = undefined;
                            const rpn = sd.realPath(self.io, &rp_buf) catch 0;
                            if (rpn == 0 or !std.mem.eql(u8, rp_buf[0..rpn], sdir)) dir_matches_path = false;
                        }
                    } else {
                        clean_ok = false;
                    }
                }
                if (clean_ok) {
                    for (self.host_spill_files.items) |fname| {
                        sd.deleteFile(self.io, fname) catch {};
                    }
                } else {
                    dir_matches_path = false;
                }
            }
            for (self.host_spill_files.items) |fname| self.l0.free(fname);
            self.host_spill_files.deinit(self.l0);
            sd.close(self.io);
            self.host_spill_dir_handle = null;
            if (self.host_spill_dir) |sdir| {
                if (self.host_spill_dir_owned_separate and dir_matches_path and sdir.len > 0) {
                    removeCreatedEmptyDirChecked(self.io, self.l0, sdir, self.host_spill_dir_dev, self.host_spill_dir_inode);
                }
                self.l0.free(sdir);
                self.host_spill_dir = null;
            }
        } else {
            for (self.host_spill_files.items) |fname| self.l0.free(fname);
            self.host_spill_files.deinit(self.l0);
            if (self.host_spill_dir) |sdir| {
                self.l0.free(sdir);
                self.host_spill_dir = null;
            }
        }
        if (self.sandbox_dirs) |*dirs| {
            if (self.sandbox_cleanup_dirs and dirs.root_dir.len > 0) {
                deleteVerifiedOwnedDirTree(self.io, self.l0, dirs.root_dir, self.sandbox_root_dev, self.sandbox_root_inode);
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

    /// Records last observed file identity and SHA-256 for `path` (`copied_by_callee` into `self.l0`). Thread-safe via `state_mutex`.
    pub fn recordFileState(self: *JobManager, path: []const u8, st: FileReadState) !void {
        try self.state_mutex.lock(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.file_states.getPtr(path)) |ptr| {
            var next_st = st;
            if (!next_st.written_by_mutation and ptr.written_by_mutation and
                next_st.inode != 0 and ptr.dev == next_st.dev and ptr.inode == next_st.inode and
                std.mem.eql(u8, &ptr.sha256, &next_st.sha256))
            {
                next_st.written_by_mutation = true;
                next_st.mutation_batch_id = ptr.mutation_batch_id;
            }
            ptr.* = next_st;
            return;
        }
        try self.file_states.ensureUnusedCapacity(self.l0, 1 + self.reserved_file_state_slots);
        const key = try self.l0.dupe(u8, path);
        self.file_states.putAssumeCapacityNoClobber(key, st);
    }

    pub fn removeFileState(self: *JobManager, path: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.file_states.fetchRemove(path)) |kv| {
            self.l0.free(kv.key);
        }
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

    /// Serializes active and completed job summaries as JSON into `alloc` (`owned_transfer`).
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
            const timed_out = job.timed_out;
            const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), (job.finished_ms orelse now_ms) - job.start_ms));
            job.mutex.unlock(self.io);

            try w.writer.print("{{\"id\":{d},\"pgid\":{d},\"running\":{},\"timed_out\":{},\"exit_code\":{d},\"elapsed_ms\":{d},\"label\":", .{
                job.id_num,
                pgid,
                running,
                timed_out,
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

    /// owned_transfer. Snapshot only bounded process output, never reopen or close a spill file.
    pub fn tailJobJson(self: *JobManager, alloc: std.mem.Allocator, id: u64) !?[]u8 {
        const job = blk: {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            for (self.jobs.items) |job| if (job.id_num == id) break :blk job.retain();
            return null;
        };
        defer job.release();
        var buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
        job.mutex.lockUncancelable(self.io);
        const total = job.output.total_bytes;
        const tail = job.output.copyTail(&buf);
        const head = job.output.headSlice();
        const prefix = @min(head.len, buf.len - tail);
        if (prefix > 0) {
            std.mem.copyBackwards(u8, buf[prefix..][0..tail], buf[0..tail]);
            @memcpy(buf[0..prefix], head[head.len - prefix ..]);
        }
        const running = !job.isCompleteUnlocked();
        job.mutex.unlock(self.io);
        const clean = try sanitizeUtf8Alloc(alloc, utf8TrimLeadingContinuation(buf[0 .. tail + prefix]));
        defer alloc.free(clean);
        return try std.json.Stringify.valueAlloc(alloc, .{
            .job_id = id,
            .running = running,
            .total_bytes = total,
            .truncated = total > buf.len,
            .text = clean,
        }, .{});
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

        const default_batch_id = self.jobs.next_batch_id.fetchAdd(1, .monotonic);
        for (items) |*p| {
            if (p.call.batch_id == 0) p.call.batch_id = default_batch_id;
        }

        var all_parallel_safe = items.len > 1;
        for (items) |p| {
            if (self.reg.effectOfCall(p.call).exclusive) {
                all_parallel_safe = false;
                break;
            }
        }

        try self.active_slots.ensureTotalCapacity(self.l2, self.active_slots.items.len + items.len);
        try self.results.ensureUnusedCapacity(self.l2, items.len);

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
            for (out_slots) |r| self.results.appendAssumeCapacity(r);
        } else {
            var saw_outcome_unknown = false;
            for (items) |p| {
                if (saw_outcome_unknown and self.reg.effectOfCall(p.call).required_perm != .safe_read) {
                    const abort_cid = try self.l2.dupe(u8, p.call.call_id);
                    const abort_name = try self.l2.dupe(u8, p.call.name);
                    self.results.appendAssumeCapacity(.{
                        .slot = p.slot,
                        .call_id = abort_cid,
                        .name = abort_name,
                        .content = "[TOOL_DENIED code=OUTCOME_UNKNOWN source=durable_recovery] Aborted remaining side-effecting call in batch after prior outcome_unknown.",
                        .is_error = true,
                    });
                    continue;
                }
                const res = executeCallSafe(self, p.slot, p.call);
                if (res.outcome_unknown) saw_outcome_unknown = true;
                self.results.appendAssumeCapacity(res);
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
    /// Optional already-opened verified working directory (`borrowed_in_cb`); preferred over `cwd_path` via `fchdir`.
    cwd_dir: ?std.Io.Dir = null,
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

pub const EditMaxBytes: usize = 32 * 1024 * 1024;

pub const ResolveTargetOptions = struct {
    allow_dir_target: bool = false,
    check_symlink_target_containment: bool = false,
};

pub const ResolvedTarget = struct {
    /// Canonical parent directory + exact non-dereferenced final basename (`owned_transfer`).
    canonical_path: []u8,
    /// True when `canonical_path` (and symlink target when requested) lies inside `canonical_ws_root`.
    inside_workspace: bool,
    /// True if the target leaf itself exists and is a symbolic link.
    leaf_is_symlink: bool,
    /// Canonicalized workspace root (`owned_transfer`, empty if `ws_root == null`).
    canonical_ws_root: []u8,

    pub fn deinit(self: ResolvedTarget, alloc: std.mem.Allocator) void {
        alloc.free(self.canonical_path);
        alloc.free(self.canonical_ws_root);
    }
};

/// Single filesystem-aware non-symlink path resolver shared by auth, preview, execution, and tracking.
/// `ws_root` and `raw_path` are `borrowed_in_cb`; result fields are `owned_transfer` (free with `.deinit(alloc)`).
pub fn resolveNonSymlinkTargetAlloc(
    io: std.Io,
    alloc: std.mem.Allocator,
    ws_root: ?[]const u8,
    raw_path: []const u8,
    opts: ResolveTargetOptions,
) !ResolvedTarget {
    return resolveNonSymlinkTargetImpl(io, alloc, ws_root, raw_path, opts);
}

/// Canonicalizes a file target path (canonical parent + exact non-symlink leaf) for state tracking and execution.
/// Rejects NUL bytes, trailing slashes, `.`/`..` leaves, and `..` traversal in missing suffixes.
/// `ws_root` and `raw_path` are `borrowed_in_cb`; returned slice is `owned_transfer`.
pub fn canonicalizeNonSymlinkTargetAlloc(
    io: std.Io,
    alloc: std.mem.Allocator,
    ws_root: ?[]const u8,
    raw_path: []const u8,
) ![]u8 {
    const res = try resolveNonSymlinkTargetImpl(io, alloc, ws_root, raw_path, .{
        .allow_dir_target = false,
        .check_symlink_target_containment = false,
    });
    alloc.free(res.canonical_ws_root);
    return res.canonical_path;
}

/// Returns true iff `target_raw` resolves inside `cwd_raw` without lexical `..` bypass across symlinks or missing components.
/// Does NOT trim whitespace from `target_raw`; rejects NUL bytes. `cwd_raw` and `target_raw` are `borrowed_in_cb`.
pub fn isPathInsideWorkspace(
    io: std.Io,
    alloc: std.mem.Allocator,
    cwd_raw: []const u8,
    target_raw: []const u8,
) bool {
    if (std.mem.indexOfScalar(u8, target_raw, 0) != null) return false;
    if (target_raw.len == 0) return true;
    const ws = if (cwd_raw.len > 0) cwd_raw else ".";
    const res = resolveNonSymlinkTargetImpl(io, alloc, ws, target_raw, .{
        .allow_dir_target = true,
        .check_symlink_target_containment = true,
    }) catch return false;
    defer res.deinit(alloc);
    return res.inside_workspace;
}

/// Pre-validates builtin tool call arguments using the exact same coercion & rejection rules as runtime execution.
/// `tool_name` is `borrowed_in_cb`; returns null when valid or `owned_transfer` `[MALFORMED_TOOL_CALL ...]` message.
pub fn validateBuiltinToolArgsJson(
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    obj: std.json.ObjectMap,
) !?[]u8 {
    return validateBuiltinToolArgsImpl(alloc, tool_name, obj);
}

/// Profile-aware pre-validation for builtin tool arguments (`reg` is `borrowed_in_cb`).
/// Rejects core-profile-disallowed `bash` options (`background` / `idle_timeout_ms`) before approval & WAL dispatch (`M13`).
/// Returns null when valid or `owned_transfer` error message.
pub fn validateBuiltinToolArgsForProfile(
    alloc: std.mem.Allocator,
    reg: *const Registry,
    tool_name: []const u8,
    obj: std.json.ObjectMap,
) !?[]u8 {
    if (try validateBuiltinToolArgsImpl(alloc, tool_name, obj)) |err_msg| return err_msg;
    if (std.mem.eql(u8, tool_name, "bash") and !reg.contains("job")) {
        const bg = getOptBool(obj, "background") orelse false;
        const has_idle = if (obj.get("idle_timeout_ms")) |iv| iv != .null else false;
        if (bg or has_idle) {
            return try alloc.dupe(
                u8,
                "[TOOL_DENIED tool=\"bash\" code=CORE_FOREGROUND_ONLY] Background execution and idle_timeout_ms require the 'job' tool (unavailable in core profile).",
            );
        }
    }
    return null;
}

pub const BashSandboxRequest = struct {
    /// owned_transfer command string (empty slice if omitted or empty).
    command: []const u8 = "",
    has_command: bool = false,
    sandbox_unrestricted: bool = false,
    /// owned_transfer validated absolute extra write roots (`&.{}` if omitted or invalid).
    extra_write_roots: []const []const u8 = &.{},
    invalid_extra_roots: bool = false,
    /// owned_transfer requested working directory (`""` if omitted or null).
    cwd: []const u8 = "",
    has_cwd: bool = false,
    invalid_cwd: bool = false,
};

pub const BashSandboxPrefixStyle = enum {
    preview_multiline,
    summary_inline,
};

fn isValidBashCwdString(s: []const u8) bool {
    if (s.len == 0 or s.len > sandbox_max_path_bytes) return false;
    for (s) |c| {
        if (c == 0 or c == '\r' or c == '\n') return false;
    }
    return true;
}

/// Parses `bash` tool JSON arguments for command, cwd, and sandbox escalation fields (`sandbox_unrestricted`, `extra_write_roots`).
/// `args_json` is `borrowed_in_cb`. Returned `BashSandboxRequest` owns `command`, `cwd`, and `extra_write_roots`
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
    if (getOptBool(obj, "sandbox_unrestricted")) |su| {
        out.sandbox_unrestricted = su;
    }
    if (obj.get("cwd")) |cwv| {
        if (cwv == .null) {
            // null treated identically to omitted
        } else if (cwv == .string and isValidBashCwdString(cwv.string)) {
            out.cwd = try alloc.dupe(u8, cwv.string);
            out.has_cwd = true;
        } else {
            out.invalid_cwd = true;
        }
    }
    if (obj.get("extra_write_roots")) |rv| {
        if (rv == .null) {
            // null treated identically to omitted
        } else if (rv != .array or rv.array.items.len > sandbox_max_extra_roots) {
            out.invalid_extra_roots = true;
            return out;
        } else {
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
    }
    return out;
}

/// Releases slices owned by `req` (`owned_transfer` from `parseBashSandboxRequest`).
pub fn freeBashSandboxRequest(alloc: std.mem.Allocator, req: BashSandboxRequest) void {
    if (req.command.len > 0) alloc.free(req.command);
    if (req.cwd.len > 0) alloc.free(req.cwd);
    for (req.extra_write_roots) |r| alloc.free(r);
    if (req.extra_write_roots.len > 0) alloc.free(req.extra_write_roots);
}

fn writeJoinedRoots(writer: *std.Io.Writer, roots: []const []const u8) !void {
    for (roots, 0..) |root, idx| {
        if (idx > 0) try writer.writeAll(", ");
        try writer.writeAll(root);
    }
}

/// Writes the sandbox escalation and cwd prefix (if any) for `req` into `writer`.
/// `writer` and `req` slices are `borrowed_in_cb`.
pub fn formatBashSandboxPrefix(
    writer: *std.Io.Writer,
    req: BashSandboxRequest,
    style: BashSandboxPrefixStyle,
) !void {
    if (req.has_cwd) {
        try writer.writeAll("[cwd: ");
        try writer.writeAll(req.cwd);
        try writer.writeAll(switch (style) {
            .preview_multiline => "]\n",
            .summary_inline => "] ",
        });
    } else if (req.invalid_cwd) {
        try writer.writeAll(switch (style) {
            .preview_multiline => "[cwd: <invalid>]\n",
            .summary_inline => "[cwd: <invalid>] ",
        });
    }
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

pub const diff_max_lines: usize = 400;

/// Builds the `{"kind":"diff",...}` display object for old (null = new file) -> new content, in memory.
/// Returns null for binary / non-UTF-8 content (no display). `path`, `old`, `new` are `borrowed_in_cb`; result is `owned_transfer` (`alloc`).
/// Builds a bounded unified-diff JSON preview (`{"kind":"diff",...}`) between `old` and `new`.
/// `path`, `old`, and `new` are `borrowed_in_cb`. Returns null for binary/non-UTF-8 content; result is `owned_transfer` (`alloc`).
pub fn buildDiffDisplayJson(alloc: std.mem.Allocator, path: []const u8, old: ?[]const u8, new: []const u8) !?[]u8 {
    return buildDiffDisplayJsonImpl(alloc, path, old, new);
}

/// Approval preview for a pending tool call, computed in memory (never writes):
/// edit/write -> diff object against the current file; bash -> `{"kind":"command","text":...}`.
/// `tool_name` and `args_json` are `borrowed_in_cb`; returns null when no preview applies. Result is `owned_transfer` (`alloc`).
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
    return buildApprovalPreviewForPlan(io, alloc, cwd, tool_name, args_json, null);
}

/// Like buildApprovalPreviewJsonWithCwd, with the canonical directory already
/// bound to the execution plan. All inputs borrowed_in_cb, result owned_transfer.
pub fn buildApprovalPreviewForPlan(
    io: std.Io,
    alloc: std.mem.Allocator,
    cwd: ?[]const u8,
    tool_name: []const u8,
    args_json: []const u8,
    bash_cwd: ?[]const u8,
) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const out = (try buildApprovalPreviewScratch(io, arena.allocator(), cwd, tool_name, args_json, bash_cwd)) orelse return null;
    return try alloc.dupe(u8, out);
}

// ════════════════ § 2 内部执行、8 工具实现、JobManager 与全面测试 ════════════════

// ── Diff display / approval preview (§ 2 private helpers) ──

const diff_context: usize = 3;
const diff_dp_cell_cap: usize = 2_000_000;
const diff_max_split_lines: usize = 100_000;
const diff_max_line_chars: usize = 4096;
const diff_max_serialized_bytes: usize = 256 * 1024;

const DiffOp = struct { op: u8, a: u32, b: u32 };
const DiffLine = struct {
    text: []const u8,
    is_marker: bool = false,

    fn eql(x: DiffLine, y: DiffLine) bool {
        return x.is_marker == y.is_marker and std.mem.eql(u8, x.text, y.text);
    }
};

fn splitDiffLines(alloc: std.mem.Allocator, data: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    if (data.len == 0) return out.toOwnedSlice(alloc);
    const nl_count = std.mem.count(u8, data, "\n");
    const est_lines = if (data[data.len - 1] == '\n') nl_count else nl_count + 1;
    try out.ensureTotalCapacity(alloc, est_lines);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        // A trailing '\n' yields one final empty piece that is not a line.
        if (it.peek() == null and line.len == 0) break;
        try out.append(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}

/// Line-level edit script (common prefix/suffix trim + LCS table on the middle). Oversized middles degrade to replace-all.
fn diffOps(alloc: std.mem.Allocator, a: []const DiffLine, b: []const DiffLine) ![]DiffOp {
    var ops: std.ArrayList(DiffOp) = .empty;
    errdefer ops.deinit(alloc);
    var p: usize = 0;
    while (p < a.len and p < b.len and a[p].eql(b[p])) p += 1;
    var sfx: usize = 0;
    while (sfx < a.len - p and sfx < b.len - p and a[a.len - 1 - sfx].eql(b[b.len - 1 - sfx])) sfx += 1;

    const am = a[p .. a.len - sfx];
    const bm = b[p .. b.len - sfx];
    const n = am.len;
    const m = bm.len;
    try ops.ensureTotalCapacity(alloc, p + sfx + n + m);

    var i: usize = 0;
    while (i < p) : (i += 1) try ops.append(alloc, .{ .op = ' ', .a = @intCast(i), .b = @intCast(i) });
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
                t[ii * w + jj] = if (am[ii].eql(bm[jj]))
                    t[(ii + 1) * w + jj + 1] + 1
                else
                    @max(t[(ii + 1) * w + jj], t[ii * w + jj + 1]);
            }
        }
        var x: usize = 0;
        var y: usize = 0;
        while (x < n or y < m) {
            if (x < n and y < m and am[x].eql(bm[y])) {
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

fn writeDiffLine(w: *std.Io.Writer, op: u8, text: []const u8, truncated: *bool) !void {
    const raw_shown = if (text.len > 0 and text[text.len - 1] == '\r') text[0 .. text.len - 1] else text;
    try w.print("{{\"op\":\"{c}\",\"text\":", .{op});
    if (raw_shown.len <= diff_max_line_chars) {
        try std.json.Stringify.encodeJsonString(raw_shown, .{}, w);
    } else {
        truncated.* = true;
        const prefix = utf8TruncatePrefix(raw_shown, diff_max_line_chars);
        try std.json.Stringify.encodeJsonString(prefix, .{}, w);
    }
    try w.writeByte('}');
}

fn exceedsDiffLineCap(data: []const u8, cap: usize) bool {
    var lines: usize = 0;
    for (data) |c| {
        if (c == '\n') {
            lines += 1;
            if (lines > cap) return true;
        }
    }
    return false;
}

/// Builds the `{"kind":"diff",...}` display object for old (null = new file) → new content, in memory.
/// Returns null for binary / non-UTF-8 content (no display). Result is owned by `alloc`.
fn buildDiffDisplayJsonImpl(alloc: std.mem.Allocator, path: []const u8, old: ?[]const u8, new: []const u8) !?[]u8 {
    const old_data = old orelse "";
    if (std.mem.indexOfScalar(u8, old_data, 0) != null or std.mem.indexOfScalar(u8, new, 0) != null) return null;
    if (!std.unicode.utf8ValidateSlice(old_data) or !std.unicode.utf8ValidateSlice(new)) return null;

    if (exceedsDiffLineCap(old_data, diff_max_split_lines) or exceedsDiffLineCap(new, diff_max_split_lines)) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.writeAll("{\"kind\":\"diff\",\"path\":");
        try std.json.Stringify.encodeJsonString(path, .{}, &out.writer);
        try out.writer.print(
            ",\"new_file\":{},\"added\":0,\"removed\":0,\"truncated\":true,\"hunks\":[]}}",
            .{old == null},
        );
        return try out.toOwnedSlice();
    }

    const a_base = try splitDiffLines(alloc, old_data);
    defer alloc.free(a_base);
    const b_base = try splitDiffLines(alloc, new);
    defer alloc.free(b_base);

    const old_has_nl = old_data.len > 0 and old_data[old_data.len - 1] == '\n';
    const new_has_nl = new.len > 0 and new[new.len - 1] == '\n';
    const show_nl_marker = (old != null and old_has_nl != new_has_nl);

    var a_list: std.ArrayList(DiffLine) = .empty;
    defer a_list.deinit(alloc);
    for (a_base) |line| try a_list.append(alloc, .{ .text = line });
    if (show_nl_marker and old_data.len > 0 and !old_has_nl) {
        try a_list.append(alloc, .{ .text = "\\ No newline at end of file", .is_marker = true });
    }
    var b_list: std.ArrayList(DiffLine) = .empty;
    defer b_list.deinit(alloc);
    for (b_base) |line| try b_list.append(alloc, .{ .text = line });
    if (show_nl_marker and new.len > 0 and !new_has_nl) {
        try b_list.append(alloc, .{ .text = "\\ No newline at end of file", .is_marker = true });
    }

    const a = a_list.items;
    const b = b_list.items;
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
    var line_buf: std.Io.Writer.Allocating = .init(alloc);
    defer line_buf.deinit();
    var path_enc_w: std.Io.Writer.Allocating = .init(alloc);
    defer path_enc_w.deinit();
    try std.json.Stringify.encodeJsonString(path, .{}, &path_enc_w.writer);
    // Reserve exact outer JSON frame + number formatting headroom + per-hunk wrapper overhead.
    const outer_overhead = path_enc_w.written().len + 160;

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
                '+' => b[o.b].text,
                else => a[o.a].text,
            };
            line_buf.clearRetainingCapacity();
            if (!first_line) try line_buf.writer.writeByte(',');
            var line_trunc = false;
            try writeDiffLine(&line_buf.writer, o.op, text, &line_trunc);
            const hunk_frame_pad: usize = 96;
            if (outer_overhead + hunks.written().len + body.written().len + line_buf.written().len + hunk_frame_pad > diff_max_serialized_bytes) {
                truncated = true;
                cut = true;
                break;
            }
            if (line_trunc) truncated = true;
            first_line = false;
            try body.writer.writeAll(line_buf.written());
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
    try out.writer.writeAll(path_enc_w.written());
    try out.writer.print(
        ",\"new_file\":{},\"added\":{d},\"removed\":{d},\"truncated\":{},\"hunks\":[{s}]}}",
        .{ old == null, added, removed, truncated, hunks.written() },
    );
    if (out.written().len > diff_max_serialized_bytes) {
        out.deinit();
        var fallback_out: std.Io.Writer.Allocating = .init(alloc);
        errdefer fallback_out.deinit();
        try fallback_out.writer.writeAll("{\"kind\":\"diff\",\"path\":");
        try fallback_out.writer.writeAll(path_enc_w.written());
        try fallback_out.writer.print(
            ",\"new_file\":{},\"added\":{d},\"removed\":{d},\"truncated\":true,\"hunks\":[]}}",
            .{ old == null, added, removed },
        );
        return try fallback_out.toOwnedSlice();
    }
    return try out.toOwnedSlice();
}

/// `alloc` is a scratch arena (L2/L3 style); nothing is freed individually.
fn buildApprovalPreviewScratch(io: std.Io, alloc: std.mem.Allocator, cwd: ?[]const u8, tool_name: []const u8, args_json: []const u8, bash_cwd: ?[]const u8) !?[]u8 {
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
        if (req.has_cwd) {
            try w.writer.writeAll(",\"cwd\":");
            try std.json.Stringify.encodeJsonString(req.cwd, .{}, &w.writer);
            if (bash_cwd) |resolved| {
                try w.writer.writeAll(",\"resolved_cwd\":");
                try std.json.Stringify.encodeJsonString(resolved, .{}, &w.writer);
            }
        }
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
    if (std.mem.trim(u8, path, " \t\r\n").len == 0) return null;

    if (cwd) |c| {
        if (c.len == 0 or std.mem.indexOfScalar(u8, c, 0) != null) return null;
        ensureExistingWorkspaceDir(io, c) catch return null;
    }

    // Absent file => new file. Anything else we cannot read faithfully (symlink, non-regular, unreadable, >= cap) => no preview,
    // so the panel never shows a bogus diff against a truncated/missing copy.
    const resolved_path = canonicalizeNonSymlinkTargetAlloc(io, alloc, cwd, path) catch return null;
    const preview_read_cap: usize = 4 * 1024 * 1024;
    const cur: ?[]const u8 = blk: {
        const st = std.Io.Dir.cwd().statFile(io, resolved_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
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
            if (std.mem.eql(u8, call.name, "ask_user_question")) return makeError(
                self.l2,
                slot,
                call,
                "[QUESTION_UNAVAILABLE] Interactive user prompt is unavailable in headless mode; proceed with your best judgment.",
                .{},
            );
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

fn parseArgsObj(parse_alloc: std.mem.Allocator, err_alloc: std.mem.Allocator, slot: ToolSlot, call: ToolCall) union(enum) { ok: std.json.Parsed(std.json.Value), err: ToolResult } {
    const parsed = std.json.parseFromSlice(std.json.Value, parse_alloc, call.args_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .err = .{
            .slot = slot,
            .call_id = err_alloc.dupe(u8, call.call_id) catch call.call_id,
            .name = err_alloc.dupe(u8, call.name) catch call.name,
            .content = err_alloc.print("[MALFORMED_TOOL_CALL tool=\"{s}\"] Invalid JSON/schema. Re-emit valid arguments matching the schema.", .{call.name}) catch "[MALFORMED_TOOL_CALL]",
            .is_error = true,
        } };
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return .{ .err = .{
            .slot = slot,
            .call_id = err_alloc.dupe(u8, call.call_id) catch call.call_id,
            .name = err_alloc.dupe(u8, call.name) catch call.name,
            .content = err_alloc.print("[MALFORMED_TOOL_CALL tool=\"{s}\"] Root arguments must be a JSON object.", .{call.name}) catch "[MALFORMED_TOOL_CALL]",
            .is_error = true,
        } };
    }
    return .{ .ok = parsed };
}

fn isNonEmptyTrimmedStr(v: std.json.Value) bool {
    return v == .string and std.mem.trim(u8, v.string, " \t\r\n").len > 0;
}

fn isValidCoercedIntVal(v: std.json.Value) bool {
    return switch (v) {
        .integer, .null => true,
        .float => |f| std.math.isFinite(f) and @trunc(f) == f and f >= -9223372036854775808.0 and f < 9223372036854775808.0,
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) break :blk false;
            _ = std.fmt.parseInt(i64, t, 10) catch break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn isValidCoercedNumberVal(v: std.json.Value) bool {
    return switch (v) {
        .integer, .null => true,
        .float => |f| std.math.isFinite(f),
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) break :blk false;
            const parsed = std.fmt.parseFloat(f64, t) catch break :blk false;
            break :blk std.math.isFinite(parsed);
        },
        else => false,
    };
}

fn isValidCoercedBoolVal(v: std.json.Value) bool {
    return switch (v) {
        .bool, .null => true,
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            break :blk std.ascii.eqlIgnoreCase(t, "true") or std.ascii.eqlIgnoreCase(t, "false");
        },
        else => false,
    };
}

fn isStringArrayVal(v: std.json.Value) bool {
    if (v != .array) return false;
    for (v.array.items) |it| {
        if (it != .string) return false;
    }
    return true;
}

fn isValidEditItemVal(v: std.json.Value) bool {
    if (v != .object) return false;
    const eo = v.object;
    const old_v = eo.get("old_text") orelse eo.get("oldText") orelse return false;
    if (old_v != .string or old_v.string.len == 0) return false;
    const new_v = eo.get("new_text") orelse eo.get("newText") orelse return false;
    return new_v == .string;
}

fn validateBuiltinToolArgsImpl(
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    obj: std.json.ObjectMap,
) !?[]u8 {
    if (std.mem.eql(u8, tool_name, "read")) {
        const pv = obj.get("path") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'path'. Re-emit valid arguments matching the schema.",
                .{tool_name},
            );
        };
        if (!isNonEmptyTrimmedStr(pv)) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'path' must be a non-empty string.",
                .{tool_name},
            );
        }
        if (obj.get("offset")) |ov| {
            if (!isValidCoercedIntVal(ov)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'offset' must be an integer.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("limit")) |lv| {
            if (!isValidCoercedIntVal(lv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'limit' must be an integer.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("line_numbers")) |lnv| {
            if (!isValidCoercedBoolVal(lnv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'line_numbers' must be a boolean.",
                    .{tool_name},
                );
            }
        }
    } else if (std.mem.eql(u8, tool_name, "write")) {
        const pv = obj.get("path") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'path'. Re-emit valid arguments matching the schema.",
                .{tool_name},
            );
        };
        if (!isNonEmptyTrimmedStr(pv)) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'path' must be a non-empty string.",
                .{tool_name},
            );
        }
        const cv = obj.get("content") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'content'. Re-emit valid arguments matching the schema.",
                .{tool_name},
            );
        };
        if (cv != .string) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'content' must be a string.",
                .{tool_name},
            );
        }
    } else if (std.mem.eql(u8, tool_name, "edit")) {
        const pv = obj.get("path") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'path'. Re-emit valid arguments matching the schema.",
                .{tool_name},
            );
        };
        if (!isNonEmptyTrimmedStr(pv)) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'path' must be a non-empty string.",
                .{tool_name},
            );
        }
        if (obj.get("replace_all")) |rav| {
            if (!isValidCoercedBoolVal(rav)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'replace_all' must be a boolean.",
                    .{tool_name},
                );
            }
        }
        const has_top_edit = obj.contains("old_text") or obj.contains("oldText") or obj.contains("new_text") or obj.contains("newText");
        if (obj.get("edits")) |ev| {
            if (has_top_edit) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Do not mix 'edits' with top-level 'old_text'/'new_text'.",
                    .{tool_name},
                );
            }
            if (ev == .array) {
                if (ev.array.items.len == 0) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' must be a non-empty array of {{old_text, new_text}} edits.",
                        .{tool_name},
                    );
                }
                for (ev.array.items) |item| {
                    if (!isValidEditItemVal(item)) {
                        return try alloc.print(
                            "[MALFORMED_TOOL_CALL tool=\"{s}\"] Each entry in 'edits' must be an object with non-empty string 'old_text' and string 'new_text'.",
                            .{tool_name},
                        );
                    }
                }
                return null;
            } else if (ev == .object) {
                if (!isValidEditItemVal(ev)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Object 'edits' must have non-empty string 'old_text' and string 'new_text'.",
                        .{tool_name},
                    );
                }
                return null;
            } else if (ev == .string) {
                const te = std.mem.trim(u8, ev.string, " \t\r\n");
                if (te.len == 0) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' JSON string must not be empty.",
                        .{tool_name},
                    );
                }
                const pe = std.json.parseFromSlice(std.json.Value, alloc, te, .{ .ignore_unknown_fields = true }) catch {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' must be a non-empty array or valid JSON string of edits.",
                        .{tool_name},
                    );
                };
                defer pe.deinit();
                if (pe.value == .array) {
                    if (pe.value.array.items.len == 0) {
                        return try alloc.print(
                            "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' must be a non-empty array of {{old_text, new_text}} edits.",
                            .{tool_name},
                        );
                    }
                    for (pe.value.array.items) |item| {
                        if (!isValidEditItemVal(item)) {
                            return try alloc.print(
                                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Each entry in 'edits' must have non-empty string 'old_text' and string 'new_text'.",
                                .{tool_name},
                            );
                        }
                    }
                    return null;
                } else if (pe.value == .object) {
                    if (!isValidEditItemVal(pe.value)) {
                        return try alloc.print(
                            "[MALFORMED_TOOL_CALL tool=\"{s}\"] Object 'edits' must have non-empty string 'old_text' and string 'new_text'.",
                            .{tool_name},
                        );
                    }
                    return null;
                }
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' must decode to an array or object of edits.",
                    .{tool_name},
                );
            } else {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'edits' must be an array, object, or JSON string.",
                    .{tool_name},
                );
            }
        }
        const old_v = obj.get("old_text") orelse obj.get("oldText") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing 'edits' or required string field 'old_text'.",
                .{tool_name},
            );
        };
        if (old_v != .string or old_v.string.len == 0) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'old_text' must be a non-empty string.",
                .{tool_name},
            );
        }
        const new_v = obj.get("new_text") orelse obj.get("newText") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'new_text'.",
                .{tool_name},
            );
        };
        if (new_v != .string) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'new_text' must be a string.",
                .{tool_name},
            );
        }
    } else if (std.mem.eql(u8, tool_name, "find")) {
        const pv = obj.get("pattern") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'pattern'.",
                .{tool_name},
            );
        };
        if (pv != .string or pv.string.len == 0) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'pattern' must be a non-empty string.",
                .{tool_name},
            );
        }
        if (obj.get("path")) |path_v| {
            if (path_v != .null and path_v != .string) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'path' must be a string.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("max_results")) |mv| {
            if (!isValidCoercedIntVal(mv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'max_results' must be an integer.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("limit")) |lv| {
            if (!isValidCoercedIntVal(lv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'limit' must be an integer.",
                    .{tool_name},
                );
            }
        }
    } else if (std.mem.eql(u8, tool_name, "grep")) {
        const pv = obj.get("pattern") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'pattern'.",
                .{tool_name},
            );
        };
        if (pv != .string or pv.string.len == 0) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'pattern' must be a non-empty string.",
                .{tool_name},
            );
        }
        for ([_][]const u8{ "path", "glob", "output_mode" }) |skey| {
            if (obj.get(skey)) |sv| {
                if (sv != .null and sv != .string) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field '{s}' must be a string.",
                        .{ tool_name, skey },
                    );
                }
            }
        }
        if (obj.get("output_mode")) |omv| {
            if (omv == .string and
                !std.mem.eql(u8, omv.string, "content") and
                !std.mem.eql(u8, omv.string, "files_with_matches") and
                !std.mem.eql(u8, omv.string, "count"))
            {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Invalid 'output_mode' (expected content|files_with_matches|count).",
                    .{tool_name},
                );
            }
        }
        for ([_][]const u8{ "max_results", "limit", "context" }) |ikey| {
            if (obj.get(ikey)) |iv| {
                if (!isValidCoercedIntVal(iv)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field '{s}' must be an integer.",
                        .{ tool_name, ikey },
                    );
                }
            }
        }
        for ([_][]const u8{ "ignore_case", "case_insensitive", "literal" }) |bkey| {
            if (obj.get(bkey)) |bv| {
                if (!isValidCoercedBoolVal(bv)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field '{s}' must be a boolean.",
                        .{ tool_name, bkey },
                    );
                }
            }
        }
    } else if (std.mem.eql(u8, tool_name, "bash")) {
        const cv = obj.get("command") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'command'.",
                .{tool_name},
            );
        };
        if (!isNonEmptyTrimmedStr(cv) or std.mem.indexOfScalar(u8, cv.string, 0) != null) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'command' must be a non-empty string without NUL bytes.",
                .{tool_name},
            );
        }
        if (obj.get("timeout")) |tv| {
            if (!isValidCoercedNumberVal(tv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'timeout' must be a number.",
                    .{tool_name},
                );
            }
            if (tv != .null) {
                const secs = getOptFloat(obj, "timeout") orelse 0;
                if (secs <= 0) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'timeout' must be > 0.",
                        .{tool_name},
                    );
                }
            }
        }
        for ([_][]const u8{ "timeout_ms", "idle_timeout_ms" }) |ikey| {
            if (obj.get(ikey)) |iv| {
                if (!isValidCoercedIntVal(iv)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field '{s}' must be an integer.",
                        .{ tool_name, ikey },
                    );
                }
            }
        }
        for ([_][]const u8{ "background", "sandbox_unrestricted" }) |bkey| {
            if (obj.get(bkey)) |bv| {
                if (!isValidCoercedBoolVal(bv)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field '{s}' must be a boolean.",
                        .{ tool_name, bkey },
                    );
                }
            }
        }
        if (obj.get("cwd")) |cwd_v| {
            if (cwd_v != .null) {
                if (cwd_v != .string or !isValidBashCwdString(cwd_v.string)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'cwd' must be a non-empty valid path string without control characters.",
                        .{tool_name},
                    );
                }
            }
        }
        if (obj.get("extra_write_roots")) |ev| {
            if (ev != .null) {
                if (!isStringArrayVal(ev)) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'extra_write_roots' must be an array of strings.",
                        .{tool_name},
                    );
                }
                if (ev.array.items.len > sandbox_max_extra_roots) {
                    return try alloc.print(
                        "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'extra_write_roots' exceeds maximum ({d}) entries.",
                        .{ tool_name, sandbox_max_extra_roots },
                    );
                }
                for (ev.array.items) |it| {
                    if (!isValidSandboxPath(it.string)) {
                        return try alloc.print(
                            "[MALFORMED_TOOL_CALL tool=\"{s}\"] Each 'extra_write_roots' entry must be a valid absolute path.",
                            .{tool_name},
                        );
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, tool_name, "job")) {
        const av = obj.get("action") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'action' (list|wait|tail|kill).",
                .{tool_name},
            );
        };
        if (av != .string or (!std.mem.eql(u8, av.string, "list") and
            !std.mem.eql(u8, av.string, "wait") and
            !std.mem.eql(u8, av.string, "tail") and
            !std.mem.eql(u8, av.string, "kill")))
        {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'action' must be one of: list, wait, tail, kill.",
                .{tool_name},
            );
        }
        if (!std.mem.eql(u8, av.string, "list")) {
            const jv = obj.get("job_id") orelse {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'job_id' for action '{s}'.",
                    .{ tool_name, av.string },
                );
            };
            if (!isNonEmptyTrimmedStr(jv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'job_id' must be a non-empty string.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("timeout_ms")) |tv| {
            if (!isValidCoercedIntVal(tv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'timeout_ms' must be an integer.",
                    .{tool_name},
                );
            }
        }
    } else if (std.mem.eql(u8, tool_name, "todo")) {
        const iv = obj.get("items") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required array field 'items'.",
                .{tool_name},
            );
        };
        if (iv != .array) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'items' must be an array.",
                .{tool_name},
            );
        }
        for (iv.array.items) |it| {
            if (it != .object and it != .string) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Every item in 'items' must be an object or string.",
                    .{tool_name},
                );
            }
        }
    } else if (std.mem.eql(u8, tool_name, "ask_user_question")) {
        const qv = obj.get("question") orelse {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Missing required string field 'question'.",
                .{tool_name},
            );
        };
        if (!isNonEmptyTrimmedStr(qv)) {
            return try alloc.print(
                "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'question' must be a non-empty string.",
                .{tool_name},
            );
        }
        if (obj.get("options")) |ov| {
            if (ov != .null and !isStringArrayVal(ov)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'options' must be an array of strings.",
                    .{tool_name},
                );
            }
        }
        if (obj.get("multi_select")) |mv| {
            if (!isValidCoercedBoolVal(mv)) {
                return try alloc.print(
                    "[MALFORMED_TOOL_CALL tool=\"{s}\"] Field 'multi_select' must be a boolean.",
                    .{tool_name},
                );
            }
        }
    }
    return null;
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

fn pathHasWorkspacePrefix(norm_target: []const u8, ws_norm: []const u8) bool {
    if (std.mem.eql(u8, ws_norm, "/")) return true;
    if (std.mem.eql(u8, norm_target, ws_norm)) return true;
    if (norm_target.len > ws_norm.len and std.mem.startsWith(u8, norm_target, ws_norm)) {
        return norm_target[ws_norm.len] == '/';
    }
    return false;
}

fn popLastPathComponent(buf: *std.ArrayList(u8)) void {
    if (buf.items.len <= 1) return;
    if (std.mem.lastIndexOfScalar(u8, buf.items, '/')) |slash| {
        if (slash == 0) {
            buf.items.len = 1;
        } else {
            buf.items.len = slash;
        }
    }
}

fn appendPathComponent(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), seg: []const u8) !void {
    if (buf.items.len > 1 or (buf.items.len == 1 and buf.items[0] != '/')) {
        try buf.append(alloc, '/');
    } else if (buf.items.len == 0) {
        try buf.append(alloc, '/');
    }
    try buf.appendSlice(alloc, seg);
}

/// Filesystem-aware component-by-component resolver (never trims whitespace, never lexically collapses `..`
/// over symlinks or nonexistent segments, and preserves the final basename without dereferencing leaf symlinks).
fn resolveNonSymlinkTargetImpl(
    io: std.Io,
    alloc: std.mem.Allocator,
    ws_root: ?[]const u8,
    raw_path: []const u8,
    opts: ResolveTargetOptions,
) !ResolvedTarget {
    if (raw_path.len == 0 or std.mem.indexOfScalar(u8, raw_path, 0) != null) {
        return error.InvalidTargetPath;
    }

    const ws_real: []u8 = if (ws_root) |ws| blk: {
        if (ws.len == 0 or std.mem.indexOfScalar(u8, ws, 0) != null) return error.InvalidWorkspaceRoot;
        const rz = std.Io.Dir.cwd().realPathFileAlloc(io, ws, alloc) catch return error.InvalidWorkspaceRoot;
        defer alloc.free(rz);
        break :blk try alloc.dupe(u8, rz);
    } else &.{};
    errdefer if (ws_real.len > 0) alloc.free(ws_real);

    const base_abs: []u8 = if (ws_real.len > 0)
        try alloc.dupe(u8, ws_real)
    else blk: {
        const cz = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
        defer alloc.free(cz);
        break :blk try alloc.dupe(u8, cz);
    };
    defer alloc.free(base_abs);

    const ends_with_slash = raw_path[raw_path.len - 1] == '/';
    if (ends_with_slash and !opts.allow_dir_target) {
        return error.InvalidTargetPath;
    }

    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(alloc);
    var it = std.mem.splitScalar(u8, raw_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        try segs.append(alloc, seg);
    }

    const is_abs = raw_path[0] == '/';
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(alloc);
    try cur.appendSlice(alloc, if (is_abs) "/" else base_abs);

    if (segs.items.len == 0) {
        // Only reachable for "/" (or "///") when allow_dir_target == true.
        if (!opts.allow_dir_target) return error.InvalidTargetPath;
        const inside = if (ws_real.len > 0) pathHasWorkspacePrefix(cur.items, ws_real) else false;
        return .{
            .canonical_path = try alloc.dupe(u8, cur.items),
            .inside_workspace = inside,
            .leaf_is_symlink = false,
            .canonical_ws_root = ws_real,
        };
    }

    var in_missing_suffix = false;
    const cwd = std.Io.Dir.cwd();

    // Walk all parent segments against the real filesystem before handling the leaf.
    for (segs.items[0 .. segs.items.len - 1]) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (in_missing_suffix) return error.InvalidPathTraversal;
            popLastPathComponent(&cur);
            continue;
        }
        try appendPathComponent(alloc, &cur, seg);
        if (in_missing_suffix) continue;

        const st = cwd.statFile(io, cur.items, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                in_missing_suffix = true;
                continue;
            },
            else => return err,
        };
        if (st.kind == .sym_link) {
            const real_z = cwd.realPathFileAlloc(io, cur.items, alloc) catch return error.BrokenSymlink;
            defer alloc.free(real_z);
            const target_st = cwd.statFile(io, real_z, .{ .follow_symlinks = true }) catch return error.NotDir;
            if (target_st.kind != .directory) return error.NotDir;
            cur.clearRetainingCapacity();
            try cur.appendSlice(alloc, real_z);
        } else if (st.kind != .directory) {
            return error.NotDir;
        }
    }

    const leaf = segs.items[segs.items.len - 1];
    if (std.mem.eql(u8, leaf, ".")) {
        if (!opts.allow_dir_target or in_missing_suffix) return error.InvalidTargetPath;
        const inside = if (ws_real.len > 0) pathHasWorkspacePrefix(cur.items, ws_real) else false;
        return .{
            .canonical_path = try alloc.dupe(u8, cur.items),
            .inside_workspace = inside,
            .leaf_is_symlink = false,
            .canonical_ws_root = ws_real,
        };
    }
    if (std.mem.eql(u8, leaf, "..")) {
        if (!opts.allow_dir_target or in_missing_suffix) return error.InvalidPathTraversal;
        popLastPathComponent(&cur);
        const inside = if (ws_real.len > 0) pathHasWorkspacePrefix(cur.items, ws_real) else false;
        return .{
            .canonical_path = try alloc.dupe(u8, cur.items),
            .inside_workspace = inside,
            .leaf_is_symlink = false,
            .canonical_ws_root = ws_real,
        };
    }

    try appendPathComponent(alloc, &cur, leaf);

    var leaf_is_symlink = false;
    var leaf_inside = if (ws_real.len > 0) pathHasWorkspacePrefix(cur.items, ws_real) else false;
    if (!in_missing_suffix) {
        if (cwd.statFile(io, cur.items, .{ .follow_symlinks = false })) |lst| {
            if (lst.kind == .sym_link) {
                leaf_is_symlink = true;
                if (opts.check_symlink_target_containment and ws_real.len > 0) {
                    if (cwd.realPathFileAlloc(io, cur.items, alloc)) |real_leaf_z| {
                        defer alloc.free(real_leaf_z);
                        leaf_inside = pathHasWorkspacePrefix(real_leaf_z, ws_real);
                    } else |_| {
                        leaf_inside = false;
                    }
                }
            }
        } else |_| {}
    }

    return .{
        .canonical_path = try alloc.dupe(u8, cur.items),
        .inside_workspace = leaf_inside,
        .leaf_is_symlink = leaf_is_symlink,
        .canonical_ws_root = ws_real,
    };
}

const ChunkedFileData = struct { data: []u8, sha256: [32]u8, mtime_ns: i128, has_nul: bool };

fn readWholeChunkedFile(io: std.Io, alloc: std.mem.Allocator, file: std.Io.File, max_bytes: usize) !ChunkedFileData {
    const stat = file.stat(io) catch null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (stat) |st| {
        const hint = @min(@as(usize, @intCast(st.size)), max_bytes);
        if (hint > 0) try out.ensureTotalCapacity(alloc, hint);
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var first = true;
    var has_nul = false;

    while (out.items.len < max_bytes) {
        var tmp: [16 * 1024]u8 = undefined;
        const want = @min(tmp.len, max_bytes - out.items.len);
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
        try out.appendSlice(alloc, slice);
    }

    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    return .{
        .data = try out.toOwnedSlice(alloc),
        .sha256 = sha,
        .mtime_ns = if (stat) |st| st.mtime.toNanoseconds() else 0,
        .has_nul = has_nul,
    };
}

fn verifyFileSha256Streaming(io: std.Io, file: std.Io.File, max_bytes: usize, expected: [32]u8) !bool {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var total: usize = 0;
    while (total <= max_bytes) {
        var tmp: [16 * 1024]u8 = undefined;
        const want: usize = @min(tmp.len, (max_bytes + 1) - total);
        var iov = [_][]u8{tmp[0..want]};
        const n = file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(tmp[0..n]);
        total += n;
    }
    if (total > max_bytes) return false;
    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    return std.mem.eql(u8, &sha, &expected);
}

fn readWholeChunked(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) !ChunkedFileData {
    const file = try openRegularFileNonBlocking(io, std.Io.Dir.cwd(), path, false);
    defer file.close(io);
    return readWholeChunkedFile(io, alloc, file, max_bytes);
}

fn detectImageMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 16 and std.mem.eql(u8, bytes[0..16], "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")) {
        if (bytes.len >= 24) {
            const w = std.mem.readInt(u32, bytes[16..20], .big);
            const h = std.mem.readInt(u32, bytes[20..24], .big);
            if (w == 0 or h == 0) return null;
        }
        return "image/png";
    }
    if (bytes.len >= 4 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF and bytes[3] >= 0xC0) return "image/jpeg";
    if (bytes.len >= 10 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) {
        const w = std.mem.readInt(u16, bytes[6..8], .little);
        const h = std.mem.readInt(u16, bytes[8..10], .little);
        if (w == 0 or h == 0) return null;
        return "image/gif";
    }
    if (bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP") and std.mem.eql(u8, bytes[12..15], "VP8")) {
        const riff_size = std.mem.readInt(u32, bytes[4..8], .little);
        if (riff_size >= 12) return "image/webp";
    }
    if (bytes.len >= 26 and std.mem.eql(u8, bytes[0..2], "BM")) {
        const fsize = std.mem.readInt(u32, bytes[2..6], .little);
        const reserved1 = std.mem.readInt(u16, bytes[6..8], .little);
        const reserved2 = std.mem.readInt(u16, bytes[8..10], .little);
        const pixel_offset = std.mem.readInt(u32, bytes[10..14], .little);
        const dib_size = std.mem.readInt(u32, bytes[14..18], .little);
        const valid_dib = (dib_size == 12 or dib_size == 40 or dib_size == 52 or dib_size == 56 or dib_size == 64 or dib_size == 108 or dib_size == 124);
        if (valid_dib and reserved1 == 0 and reserved2 == 0 and pixel_offset >= 14 + dib_size and fsize >= pixel_offset) {
            if (dib_size == 12) {
                const w = std.mem.readInt(u16, bytes[18..20], .little);
                const h = std.mem.readInt(u16, bytes[20..22], .little);
                if (w > 0 and h > 0) return "image/bmp";
            } else {
                const w = std.mem.readInt(i32, bytes[18..22], .little);
                const h = std.mem.readInt(i32, bytes[22..26], .little);
                if (w > 0 and h != 0) return "image/bmp";
            }
        }
    }
    return null;
}

const ImageDimensions = struct { width: u32, height: u32 };

fn detectImageDimensions(bytes: []const u8, mime: []const u8) ?ImageDimensions {
    if (std.mem.eql(u8, mime, "image/png") and bytes.len >= 24) {
        const w = std.mem.readInt(u32, bytes[16..20], .big);
        const h = std.mem.readInt(u32, bytes[20..24], .big);
        if (w > 0 and h > 0) return .{ .width = w, .height = h };
    } else if (std.mem.eql(u8, mime, "image/gif") and bytes.len >= 10) {
        const w = std.mem.readInt(u16, bytes[6..8], .little);
        const h = std.mem.readInt(u16, bytes[8..10], .little);
        if (w > 0 and h > 0) return .{ .width = w, .height = h };
    } else if (std.mem.eql(u8, mime, "image/bmp") and bytes.len >= 26) {
        const dib_size = std.mem.readInt(u32, bytes[14..18], .little);
        if (dib_size == 12) {
            const w = std.mem.readInt(u16, bytes[18..20], .little);
            const h = std.mem.readInt(u16, bytes[20..22], .little);
            if (w > 0 and h > 0) return .{ .width = w, .height = h };
        } else {
            const w = std.mem.readInt(i32, bytes[18..22], .little);
            const h = std.mem.readInt(i32, bytes[22..26], .little);
            if (w > 0 and h != 0) {
                const abs_h: u32 = @intCast(if (h < 0) -@as(i64, h) else h);
                return .{ .width = @intCast(w), .height = abs_h };
            }
        }
    } else if (std.mem.eql(u8, mime, "image/jpeg") and bytes.len >= 4) {
        var i: usize = 2;
        while (i + 3 < bytes.len) {
            if (bytes[i] != 0xFF) break;
            while (i < bytes.len and bytes[i] == 0xFF) i += 1;
            if (i >= bytes.len) break;
            const marker = bytes[i];
            i += 1;
            if (marker == 0xD8 or marker == 0xD9 or marker == 0x00 or (marker >= 0xD0 and marker <= 0xD7)) continue;
            if (i + 1 >= bytes.len) break;
            const seg_len = std.mem.readInt(u16, bytes[i..][0..2], .big);
            if (seg_len < 2 or i + seg_len > bytes.len) break;
            if ((marker >= 0xC0 and marker <= 0xC3) and seg_len >= 7) {
                const h = std.mem.readInt(u16, bytes[i + 3 ..][0..2], .big);
                const w = std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big);
                if (w > 0 and h > 0) return .{ .width = w, .height = h };
                break;
            }
            i += seg_len;
        }
    } else if (std.mem.eql(u8, mime, "image/webp") and bytes.len >= 24) {
        if (std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
            const fourcc = bytes[12..16];
            if (std.mem.eql(u8, fourcc, "VP8 ") and bytes.len >= 30) {
                // VP8 keyframe: bit 0 of 24-bit frame tag at [20..23] is 0; start code 0x9d 0x01 0x2a at [23..26].
                if ((bytes[20] & 0x01) == 0 and bytes[23] == 0x9D and bytes[24] == 0x01 and bytes[25] == 0x2A) {
                    const raw_w = std.mem.readInt(u16, bytes[26..28], .little);
                    const raw_h = std.mem.readInt(u16, bytes[28..30], .little);
                    const w: u32 = @intCast(raw_w & 0x3FFF);
                    const h: u32 = @intCast(raw_h & 0x3FFF);
                    if (w > 0 and h > 0) return .{ .width = w, .height = h };
                }
            } else if (std.mem.eql(u8, fourcc, "VP8L") and bytes.len >= 25) {
                // VP8L lossless signature byte 0x2F at offset 20, followed by 14-bit (width-1), (height-1).
                if (bytes[20] == 0x2F) {
                    const bits = std.mem.readInt(u32, bytes[21..25], .little);
                    const w: u32 = (bits & 0x3FFF) + 1;
                    const h: u32 = ((bits >> 14) & 0x3FFF) + 1;
                    if (w > 0 and h > 0) return .{ .width = w, .height = h };
                }
            } else if (std.mem.eql(u8, fourcc, "VP8X") and bytes.len >= 30) {
                // VP8X extended header stores 24-bit (canvas_width-1) at [24..27] and (canvas_height-1) at [27..30].
                const w: u32 = @as(u32, std.mem.readInt(u24, bytes[24..27], .little)) + 1;
                const h: u32 = @as(u32, std.mem.readInt(u24, bytes[27..30], .little)) + 1;
                if (w > 0 and h > 0) return .{ .width = w, .height = h };
            }
        }
    }
    return null;
}

fn utf8TruncatePrefix(bytes: []const u8, max_bytes: usize) []const u8 {
    var end = @min(bytes.len, max_bytes);
    if (end == 0) return bytes[0..0];
    if (end < bytes.len) {
        var steps: usize = 0;
        while (end > 0 and steps < 4 and (bytes[end] & 0xC0) == 0x80) {
            end -= 1;
            steps += 1;
        }
    }
    // Also drop any incomplete multi-byte UTF-8 sequence at the tail of `bytes[0..end]`.
    var i: usize = end;
    while (i > 0 and end - i < 4) {
        i -= 1;
        const b = bytes[i];
        if (b < 0x80) break;
        if ((b & 0xC0) != 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (i + seq_len > end) {
                end = i;
            }
            break;
        }
    }
    return bytes[0..end];
}

fn utf8TrimLeadingContinuation(bytes: []const u8) []const u8 {
    var start: usize = 0;
    while (start < bytes.len and start < 4 and (bytes[start] & 0xC0) == 0x80) {
        start += 1;
    }
    return bytes[start..];
}

fn writeSanitizedUtf8(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        try writer.writeAll(bytes);
        return;
    }
    var i: usize = 0;
    var valid_start: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            if (i > valid_start) try writer.writeAll(bytes[valid_start..i]);
            try writer.writeAll("\xEF\xBF\xBD");
            i += 1;
            valid_start = i;
            continue;
        };
        if (i + seq_len > bytes.len or (std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch null) == null) {
            if (i > valid_start) try writer.writeAll(bytes[valid_start..i]);
            try writer.writeAll("\xEF\xBF\xBD");
            i += 1;
            valid_start = i;
            continue;
        }
        i += seq_len;
    }
    if (valid_start < bytes.len) try writer.writeAll(bytes[valid_start..]);
}

fn sanitizeUtf8Alloc(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return alloc.dupe(u8, bytes);
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    try writeSanitizedUtf8(&w.writer, bytes);
    return w.toOwnedSlice();
}

const ReadMaxBytes: usize = 50 * 1024;

fn executeReadDirectory(
    self: *Scheduler,
    slot: ToolSlot,
    call: ToolCall,
    path: []const u8,
    open_path: []const u8,
    offset_1based: usize,
    dir_limit: usize,
) !ToolResult {
    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var dir = std.Io.Dir.cwd().openDir(self.io, open_path, .{ .iterate = true }) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    defer dir.close(self.io);

    const explicit_git = std.mem.eql(u8, std.fs.path.basename(std.mem.trimEnd(u8, open_path, "/")), ".git");
    const dir_scan_cap: usize = 50_000;
    var entries: std.ArrayList([]u8) = .empty;
    var dir_scan_capped = false;
    var it = dir.iterate();
    while (true) {
        if (isSlotCancelled(self, slot)) {
            return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled while listing '{s}'.", .{path});
        }
        const entry_opt = it.next(self.io) catch |err| {
            return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        const entry = entry_opt orelse break;
        if (!explicit_git and std.mem.eql(u8, entry.name, ".git")) continue;
        if (entries.items.len >= dir_scan_cap) {
            dir_scan_capped = true;
            break;
        }
        const clean_name = try sanitizeUtf8Alloc(scratch, entry.name);
        const formatted = switch (entry.kind) {
            .directory => try scratch.print("{s}/", .{clean_name}),
            .sym_link => try scratch.print("{s}@", .{clean_name}),
            else => clean_name,
        };
        try entries.append(scratch, formatted);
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
    var out: std.Io.Writer.Allocating = .init(scratch);
    var shown_end: usize = start_idx;
    var truncated_by_bytes = false;

    for (entries.items[start_idx..end_cap], start_idx..) |name, idx| {
        const needed = name.len + 1;
        if (out.written().len == 0 and needed > ReadMaxBytes) {
            const clipped = utf8TruncatePrefix(name, ReadMaxBytes -| 1);
            try out.writer.writeAll(clipped);
            try out.writer.writeByte('\n');
            shown_end = idx + 1;
            truncated_by_bytes = true;
            break;
        }
        if (out.written().len > 0 and out.written().len + needed > ReadMaxBytes) {
            truncated_by_bytes = true;
            break;
        }
        try out.writer.writeAll(name);
        try out.writer.writeByte('\n');
        shown_end = idx + 1;
    }

    if (shown_end < total or dir_scan_capped) {
        var fbuf: [320]u8 = undefined;
        while (true) {
            const footer = if (dir_scan_capped and shown_end >= total)
                try std.fmt.bufPrint(&fbuf, "\n[Showing entries {d}-{d} of {d}+ (directory scan capped at {d} entries; listing truncated).]", .{ offset_1based, shown_end, total, dir_scan_cap })
            else if (dir_scan_capped)
                try std.fmt.bufPrint(&fbuf, "\n[Showing entries {d}-{d} of {d}+ (directory scan capped at {d} entries). Use offset={d} to continue.]", .{ offset_1based, shown_end, total, dir_scan_cap, shown_end + 1 })
            else if (truncated_by_bytes)
                try std.fmt.bufPrint(&fbuf, "\n[Showing entries {d}-{d} of {d} (50KB limit). Use offset={d} to continue.]", .{ offset_1based, shown_end, total, shown_end + 1 })
            else
                try std.fmt.bufPrint(&fbuf, "\n[Showing entries {d}-{d} of {d}. Use offset={d} to continue.]", .{ offset_1based, shown_end, total, shown_end + 1 });

            if (out.written().len + footer.len <= ReadMaxBytes) {
                try out.writer.writeAll(footer);
                break;
            }
            if (shown_end > offset_1based) {
                const cur = out.written();
                const search_end = if (cur.len > 0 and cur[cur.len - 1] == '\n') cur.len - 1 else cur.len;
                const prev_nl = std.mem.lastIndexOfScalar(u8, cur[0..search_end], '\n');
                out.writer.end = if (prev_nl) |nl| nl + 1 else 0;
                shown_end -= 1;
                truncated_by_bytes = true;
            } else {
                const clip_cap = ReadMaxBytes -| (footer.len + 1);
                const clipped = utf8TruncatePrefix(out.written(), clip_cap);
                out.writer.end = clipped.len;
                try out.writer.writeByte('\n');
                try out.writer.writeAll(footer);
                truncated_by_bytes = true;
                break;
            }
        }
    }
    var res = try makeOk(self.l2, slot, call, try self.l2.dupe(u8, out.written()));
    res.output_truncated = truncated_by_bytes or dir_scan_capped or (shown_end < total);
    return res;
}

// ── Read/Write/Edit helpers ──

fn executeRead(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"read\"] Missing string field 'path'.", .{});
    if (std.mem.trim(u8, path, " \t\r\n").len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"read\"] Empty 'path'.", .{});

    const offset_1based: usize = if (getOptInt(obj, "offset")) |v| @intCast(@max(1, v)) else 1;
    const has_explicit_limit = getOptInt(obj, "limit") != null;
    const file_limit: usize = if (getOptInt(obj, "limit")) |v| @intCast(@max(1, @min(5000, v))) else 2000;
    const dir_limit: usize = if (getOptInt(obj, "limit")) |v| @intCast(@max(1, @min(5000, v))) else 500;
    if (obj.get("line_numbers")) |lnv| {
        if (lnv != .null and getOptBool(obj, "line_numbers") == null) {
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"read\"] Field 'line_numbers' must be a boolean.", .{});
        }
    }
    const line_numbers = getOptBool(obj, "line_numbers") orelse false;
    const raw_has_range = obj.contains("offset") or has_explicit_limit;

    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const resolved_target = resolveNonSymlinkTargetImpl(self.io, scratch, ws_root, path, .{
        .allow_dir_target = true,
        .check_symlink_target_containment = false,
    }) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    const open_path = resolved_target.canonical_path;
    const st = std.Io.Dir.cwd().statFile(self.io, open_path, .{ .follow_symlinks = true }) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };

    if (st.kind == .directory) {
        return executeReadDirectory(self, slot, call, path, open_path, offset_1based, dir_limit);
    }
    if (st.kind != .file) {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Target is not a regular file ({s}).", .{ path, @tagName(st.kind) });
    }

    const state_key: []const u8 = if (resolved_target.leaf_is_symlink) blk: {
        const real_z = std.Io.Dir.cwd().realPathFileAlloc(self.io, open_path, scratch) catch |err| {
            return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        break :blk real_z;
    } else open_path;

    const file = openRegularFileNonBlocking(self.io, std.Io.Dir.cwd(), open_path, resolved_target.leaf_is_symlink) catch |err| switch (err) {
        error.NotRegularFile => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Opened target is not a regular file.", .{path}),
        else => return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
    };
    defer file.close(self.io);

    const fstat = file.stat(self.io) catch |err| {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (fstat.kind != .file) {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Opened target is not a regular file ({s}).", .{ path, @tagName(fstat.kind) });
    }
    const read_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows) statFdIdentity(file.handle) catch null else null;

    var header_buf: [8192]u8 = undefined;
    var header_len: usize = 0;
    while (header_len < header_buf.len) {
        if (isSlotCancelled(self, slot)) {
            return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled while reading '{s}'.", .{path});
        }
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
            if (isSlotCancelled(self, slot)) {
                return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled while reading '{s}'.", .{path});
            }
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
        try self.jobs.recordFileState(state_key, .{
            .dev = if (read_id) |rid| rid.dev else 0,
            .inode = if (read_id) |rid| rid.ino else fstat.inode,
            .mtime_ns = fstat.mtime.toNanoseconds(),
            .size = total_bytes,
            .sha256 = sha,
            .metadata_only = true,
        });
        if (detectImageDimensions(header, mime)) |dims| {
            return makeOk(self.l2, slot, call, try self.l2.print(
                "[IMAGE path=\"{s}\" mime=\"{s}\" bytes={d} dimensions={d}x{d}] Image format detected (reference @path in user prompt to attach visually).",
                .{ path, mime, total_bytes, dims.width, dims.height },
            ));
        }
        return makeOk(self.l2, slot, call, try self.l2.print(
            "[IMAGE path=\"{s}\" mime=\"{s}\" bytes={d}] Image format detected (reference @path in user prompt to attach visually).",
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

    var out: std.Io.Writer.Allocating = .init(scratch);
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
            _ = has_range;
            var num_buf: [32]u8 = undefined;
            const prefix: []const u8 = if (use_line_nums)
                std.fmt.bufPrint(&num_buf, "{d}: ", .{line_no}) catch ""
            else
                "";
            const body = if (use_line_nums) std.mem.trimEnd(u8, raw_line, "\r") else raw_line;
            var san_stack: [4096]u8 = undefined;
            var san_fb = std.heap.BufferFirstAllocator.init(&san_stack, std.heap.page_allocator);
            const clean_body = try sanitizeUtf8Alloc(san_fb.allocator(), body);
            defer san_fb.allocator().free(clean_body);
            const trailing_nl: usize = if (use_line_nums or has_nl) 1 else 0;
            const est_len = prefix.len + clean_body.len + trailing_nl;

            if (written_len == 0 and (full_line_bytes > ReadMaxBytes or est_len > ReadMaxBytes)) {
                const avail_body = ReadMaxBytes -| (prefix.len + 1);
                const clipped = utf8TruncatePrefix(clean_body, avail_body);
                if (prefix.len > 0) try writer.writeAll(prefix);
                try writer.writeAll(clipped);
                try writer.writeByte('\n');
                out_shown_start.* = line_no;
                out_shown_end.* = line_no;
                out_trunc_bytes.* = true;
                out_first_trunc.* = true;
                out_first_full.* = full_line_bytes;
                out_stopped.* = true;
                return;
            }
            if (written_len + est_len > ReadMaxBytes) {
                out_trunc_bytes.* = true;
                out_stopped.* = true;
                return;
            }
            if (prefix.len > 0) try writer.writeAll(prefix);
            try writer.writeAll(clean_body);
            if (trailing_nl == 1) try writer.writeByte('\n');
            if (out_shown_start.* == 0) {
                out_shown_start.* = line_no;
                out_first_full.* = full_line_bytes;
            }
            out_shown_end.* = line_no;
        }
    }.emit;

    var chunk_buf: [16 * 1024]u8 = undefined;
    var first_chunk = true;
    while (true) {
        if (isSlotCancelled(self, slot)) {
            return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled while reading '{s}'.", .{path});
        }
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
                try cur_line_buf.appendSlice(scratch, seg[0..take]);
            }
            cur_line_bytes += seg.len;

            if (nl_opt) |nl| {
                total_lines = cur_line;
                last_byte_was_nl = true;
                if (collecting) {
                    try flushLine(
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

    if (total_lines == 0) {
        if (offset_1based > 1) {
            return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Offset {d} is beyond end of file (0 lines total).", .{ path, offset_1based });
        }
        var sha_empty: [32]u8 = undefined;
        hasher.final(&sha_empty);
        try self.jobs.recordFileState(state_key, .{
            .dev = if (read_id) |rid| rid.dev else 0,
            .inode = if (read_id) |rid| rid.ino else fstat.inode,
            .mtime_ns = fstat.mtime.toNanoseconds(),
            .size = total_bytes,
            .sha256 = sha_empty,
        });
        return makeOk(self.l2, slot, call, "");
    }
    if (offset_1based > total_lines) {
        return makeError(self.l2, slot, call, "[READ_ERROR path=\"{s}\"] Offset {d} is beyond end of file ({d} lines total).", .{ path, offset_1based, total_lines });
    }

    var sha: [32]u8 = undefined;
    hasher.final(&sha);
    try self.jobs.recordFileState(state_key, .{
        .dev = if (read_id) |rid| rid.dev else 0,
        .inode = if (read_id) |rid| rid.ino else fstat.inode,
        .mtime_ns = fstat.mtime.toNanoseconds(),
        .size = total_bytes,
        .sha256 = sha,
    });

    if (first_line_truncated or shown_end < total_lines) {
        var fbuf: [320]u8 = undefined;
        while (true) {
            const footer = if (first_line_truncated)
                try std.fmt.bufPrint(&fbuf, "\n[Line {d} exceeds 50KB limit ({d} bytes total); single line exceeds 50 KiB — narrow with head/python/grep.]", .{ shown_start, first_line_full_bytes })
            else if (truncated_by_bytes)
                try std.fmt.bufPrint(&fbuf, "\n[Showing lines {d}-{d} of {d} (50KB limit). Use offset={d} to continue.]", .{ shown_start, shown_end, total_lines, shown_end + 1 })
            else
                try std.fmt.bufPrint(&fbuf, "\n[Showing lines {d}-{d} of {d}. Use offset={d} to continue.]", .{ shown_start, shown_end, total_lines, shown_end + 1 });

            if (out.written().len + footer.len <= ReadMaxBytes) {
                try out.writer.writeAll(footer);
                break;
            }
            if (!first_line_truncated and shown_end > shown_start) {
                const cur = out.written();
                const search_end = if (cur.len > 0 and cur[cur.len - 1] == '\n') cur.len - 1 else cur.len;
                const prev_nl = std.mem.lastIndexOfScalar(u8, cur[0..search_end], '\n');
                out.writer.end = if (prev_nl) |nl| nl + 1 else 0;
                shown_end -= 1;
                truncated_by_bytes = true;
            } else if (!first_line_truncated and shown_end == shown_start) {
                first_line_truncated = true;
                truncated_by_bytes = true;
                continue;
            } else {
                const clip_cap = ReadMaxBytes -| (footer.len + 1);
                const clipped = utf8TruncatePrefix(out.written(), clip_cap);
                out.writer.end = clipped.len;
                try out.writer.writeByte('\n');
                try out.writer.writeAll(footer);
                truncated_by_bytes = true;
                break;
            }
        }
    }
    var res = try makeOk(self.l2, slot, call, try self.l2.dupe(u8, out.written()));
    res.output_truncated = first_line_truncated or truncated_by_bytes or (shown_end < total_lines);
    return res;
}

const OpenedMutationParent = struct {
    dir: std.Io.Dir,
    canon_target: []const u8,
    base: []const u8,
    parent_dev: u64,
    parent_inode: u64,
};

fn workspaceRelativeSuffix(parent_str: []const u8, ws_root: []const u8) []const u8 {
    if (std.mem.eql(u8, ws_root, "/")) {
        return std.mem.trimStart(u8, parent_str, "/");
    }
    if (parent_str.len > ws_root.len and std.mem.startsWith(u8, parent_str, ws_root)) {
        return std.mem.trimStart(u8, parent_str[ws_root.len..], "/");
    }
    return "";
}

fn openParentDirForMutation(
    io: std.Io,
    scratch: std.mem.Allocator,
    ws_root: ?[]const u8,
    raw_path: []const u8,
    create_missing_parents: bool,
    require_inside_workspace: bool,
    expected_ws_id: ?WorkspaceNodeId,
    approved_target: ?ApprovedTargetBinding,
    jobs: ?*JobManager,
    batch_id: u64,
) !OpenedMutationParent {
    const res = try resolveNonSymlinkTargetImpl(io, scratch, ws_root, raw_path, .{
        .allow_dir_target = false,
        .check_symlink_target_containment = false,
    });
    if (require_inside_workspace and (!res.inside_workspace or res.canonical_ws_root.len == 0)) {
        return error.OutsideWorkspace;
    }

    const parent_str = std.fs.path.dirname(res.canonical_path) orelse "/";
    const base = std.fs.path.basename(res.canonical_path);

    var cur_dir: std.Io.Dir = undefined;
    var has_dir = false;
    errdefer if (has_dir) cur_dir.close(io);

    const inside_ws_parent = res.inside_workspace and res.canonical_ws_root.len > 0 and pathHasWorkspacePrefix(parent_str, res.canonical_ws_root);
    if (approved_target) |bt| {
        if (bt.inside_workspace != inside_ws_parent) return error.TargetIdentityMismatch;
        if (bt.expected_base.len > 0 and !std.mem.eql(u8, base, bt.expected_base)) return error.TargetIdentityMismatch;
        if (bt.inside_workspace) {
            cur_dir = try std.Io.Dir.openDirAbsolute(io, res.canonical_ws_root, .{ .iterate = true, .follow_symlinks = false });
            has_dir = true;
            if (comptime builtin.os.tag != .windows) {
                const ws_id = try statFdIdentity(cur_dir.handle);
                if (!ws_id.isDir()) return error.NotDir;
                if (expected_ws_id) |ew| {
                    if (ws_id.dev != ew.dev or ws_id.ino != ew.inode) return error.WorkspaceIdentityMismatch;
                }
                if (ws_id.dev != bt.ws_dev or ws_id.ino != bt.ws_inode) return error.TargetIdentityMismatch;
            }
            if (bt.anchor_rel.len > 0) {
                var a_it = std.mem.splitScalar(u8, bt.anchor_rel, '/');
                while (a_it.next()) |seg| {
                    if (seg.len == 0) continue;
                    const next_dir = cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false }) catch return error.TargetIdentityMismatch;
                    cur_dir.close(io);
                    cur_dir = next_dir;
                }
            }
            if (comptime builtin.os.tag != .windows) {
                const aid = statFdIdentity(cur_dir.handle) catch return error.TargetIdentityMismatch;
                if (!aid.isDir() or aid.dev != bt.anchor_dev or aid.ino != bt.anchor_inode) {
                    return error.TargetIdentityMismatch;
                }
            }
        } else {
            if (require_inside_workspace or bt.anchor_abs.len == 0) return error.TargetIdentityMismatch;
            cur_dir = std.Io.Dir.openDirAbsolute(io, bt.anchor_abs, .{ .iterate = true, .follow_symlinks = false }) catch return error.TargetIdentityMismatch;
            has_dir = true;
            var abuf: [std.fs.max_path_bytes]u8 = undefined;
            const an = cur_dir.realPath(io, &abuf) catch return error.TargetIdentityMismatch;
            if (!std.mem.eql(u8, abuf[0..an], bt.anchor_abs)) return error.TargetIdentityMismatch;
            if (comptime builtin.os.tag != .windows) {
                const aid = statFdIdentity(cur_dir.handle) catch return error.TargetIdentityMismatch;
                if (!aid.isDir() or aid.dev != bt.anchor_dev or aid.ino != bt.anchor_inode) {
                    return error.TargetIdentityMismatch;
                }
            }
        }
        var rem_it = std.mem.splitScalar(u8, bt.missing_rel, '/');
        while (rem_it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    if (!create_missing_parents) return error.FileNotFound;
                    cur_dir.createDir(io, seg, .default_dir) catch |cerr| switch (cerr) {
                        error.PathAlreadyExists => {},
                        else => return cerr,
                    };
                    break :blk try cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false });
                },
                else => return err,
            };
            cur_dir.close(io);
            cur_dir = next_dir;
        }
    } else if (inside_ws_parent) {
        cur_dir = try std.Io.Dir.openDirAbsolute(io, res.canonical_ws_root, .{ .iterate = true, .follow_symlinks = false });
        has_dir = true;
        if (comptime builtin.os.tag != .windows) {
            const ws_id = try statFdIdentity(cur_dir.handle);
            if (!ws_id.isDir()) return error.NotDir;
            if (expected_ws_id) |ew| {
                if (ws_id.dev != ew.dev or ws_id.ino != ew.inode) return error.WorkspaceIdentityMismatch;
            }
        }
        const rel = workspaceRelativeSuffix(parent_str, res.canonical_ws_root);
        var seg_it = std.mem.splitScalar(u8, rel, '/');
        while (seg_it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    if (!create_missing_parents) return error.FileNotFound;
                    cur_dir.createDir(io, seg, .default_dir) catch |cerr| switch (cerr) {
                        error.PathAlreadyExists => {},
                        else => return cerr,
                    };
                    break :blk try cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false });
                },
                else => return err,
            };
            cur_dir.close(io);
            cur_dir = next_dir;
        }
    } else {
        if (require_inside_workspace) return error.OutsideWorkspace;
        // Walk from the deepest existing ancestor of canonical parent_str without following newly created symlinks.
        var tail_start: usize = parent_str.len;
        while (true) {
            const prefix = if (tail_start == 0) "/" else parent_str[0..tail_start];
            if (std.Io.Dir.openDirAbsolute(io, prefix, .{ .iterate = true, .follow_symlinks = false })) |d| {
                cur_dir = d;
                has_dir = true;
                break;
            } else |err| switch (err) {
                error.FileNotFound => {
                    if (!create_missing_parents or tail_start <= 1) return err;
                    const slash = std.mem.lastIndexOfScalar(u8, parent_str[0..tail_start], '/') orelse 0;
                    tail_start = slash;
                },
                else => return err,
            }
        }
        if (tail_start < parent_str.len) {
            const rem = std.mem.trimStart(u8, parent_str[tail_start..], "/");
            var seg_it = std.mem.splitScalar(u8, rem, '/');
            while (seg_it.next()) |seg| {
                if (seg.len == 0) continue;
                const next_dir = cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => blk: {
                        cur_dir.createDir(io, seg, .default_dir) catch |cerr| switch (cerr) {
                            error.PathAlreadyExists => {},
                            else => return cerr,
                        };
                        break :blk try cur_dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false });
                    },
                    else => return err,
                };
                cur_dir.close(io);
                cur_dir = next_dir;
            }
        }
    }

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const pn = try cur_dir.realPath(io, &pbuf);
    const actual_parent_canon = pbuf[0..pn];
    if (require_inside_workspace and !pathHasWorkspacePrefix(actual_parent_canon, res.canonical_ws_root)) {
        return error.OutsideWorkspace;
    }

    var parent_dev: u64 = 0;
    var parent_ino: u64 = 0;
    if (comptime builtin.os.tag != .windows) {
        const pid = try statFdIdentity(cur_dir.handle);
        parent_dev = pid.dev;
        parent_ino = pid.ino;
    } else {
        const dir_st = try cur_dir.stat(io);
        parent_ino = dir_st.inode;
    }
    const canon_target = try std.fs.path.join(scratch, &.{ actual_parent_canon, base });
    if (approved_target) |bt| {
        if (comptime builtin.os.tag != .windows) {
            const base_z = try scratch.dupeSentinel(u8, base, 0);
            if (statAtIdentity(cur_dir.handle, base_z.ptr)) |lst| {
                if (lst.isSymlink()) return error.SymlinkNotAllowed;
                const matches_bound = bt.leaf_exists and
                    (bt.leaf_dev == null or lst.dev == bt.leaf_dev.?) and
                    (bt.leaf_inode == null or lst.ino == bt.leaf_inode.?);
                const matches_session = if (jobs) |jm| blk: {
                    const fs = jm.getFileState(canon_target) orelse break :blk false;
                    break :blk fs.written_by_mutation and batch_id != 0 and fs.mutation_batch_id == batch_id and
                        fs.inode != 0 and fs.dev == lst.dev and fs.inode == lst.ino;
                } else false;
                if (!matches_bound and !matches_session) return error.TargetIdentityMismatch;
            } else |err| switch (err) {
                error.FileNotFound => if (bt.leaf_exists) return error.TargetIdentityMismatch,
                else => return error.TargetIdentityMismatch,
            }
        }
    }
    return .{
        .dir = cur_dir,
        .canon_target = canon_target,
        .base = try scratch.dupe(u8, base),
        .parent_dev = parent_dev,
        .parent_inode = parent_ino,
    };
}

const TrackedReplaceOutcome = struct {
    prev_blob_id: ?u64 = null,
    dir_sync_failed: bool = false,
    ok_msg: []const u8,
    warn_msg: []const u8,
};

// Reserve ALL L0 bookkeeping and staged L2 response BEFORE atomic commit so post-rename OOM/fsync cannot drop snapshots, file_states, or tool results.
fn replaceTrackedInDir(
    self: *Scheduler,
    parent_dir: std.Io.Dir,
    canon_target: []const u8,
    base: []const u8,
    parent_dev: u64,
    parent_inode: u64,
    before: ?[]const u8,
    expected_prev_sha256: ?[32]u8,
    expected_prev_dev: ?u64,
    expected_prev_inode: ?u64,
    after: []const u8,
    display_path: []const u8,
    action_verb: []const u8,
    include_blob_ref: bool,
    sync_noun: []const u8,
    call_batch_id: u64,
) !TrackedReplaceOutcome {
    const alloc = self.jobs.l0;
    const created_new = (before == null);
    var prev_blob_id: ?u64 = null;
    var prev_sha256: ?[32]u8 = null;

    if (before) |bytes| {
        if (self.jobs.blobs) |bs| {
            const blob = try bs.writeAtomicWithSha256(self.io, bytes, "text/plain");
            prev_blob_id = blob.id;
            prev_sha256 = blob.sha256;
        } else if (expected_prev_sha256) |es| {
            prev_sha256 = es;
        }
    }

    var written_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(after, &written_sha, .{});

    var owned_snap_path: ?[]u8 = if (prev_blob_id != null or created_new) try alloc.dupe(u8, canon_target) else null;
    errdefer if (owned_snap_path) |p| alloc.free(p);
    if (owned_snap_path != null) {
        try self.jobs.edit_snapshots.ensureUnusedCapacity(alloc, 1);
    }

    // Always reserve both key memory and map capacity BEFORE atomic commit (R5) so concurrent resetTracking/removeFileState cannot panic post-commit.
    const reserved_state_key = try alloc.dupe(u8, canon_target);
    var state_key_owned = true;
    defer if (state_key_owned) alloc.free(reserved_state_key);
    var reserved_slot = false;
    errdefer if (reserved_slot) {
        self.jobs.state_mutex.lockUncancelable(self.io);
        self.jobs.reserved_file_state_slots -= 1;
        self.jobs.state_mutex.unlock(self.io);
    };
    {
        try self.jobs.state_mutex.lock(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        try self.jobs.file_states.ensureUnusedCapacity(alloc, 1 + self.jobs.reserved_file_state_slots);
        self.jobs.reserved_file_state_slots += 1;
        reserved_slot = true;
    }

    const pre_msg_ok = if (include_blob_ref and prev_blob_id != null)
        try self.l2.print("{s} {s} ({d} bytes; blob_snapshot=blob_{d}.dat)", .{ action_verb, display_path, after.len, prev_blob_id.? })
    else
        try self.l2.print("{s} {s} ({d} bytes)", .{ action_verb, display_path, after.len });
    const pre_msg_warn = try self.l2.print("{s}\n[DIR_SYNC_FAILED] Parent directory fsync failed; file {s} but directory durability is unconfirmed.", .{ pre_msg_ok, sync_noun });

    var atomic = try parent_dir.createFileAtomic(self.io, base, .{
        .make_path = false,
        .replace = !created_new,
    });
    defer atomic.deinit(self.io);

    try atomic.file.writeStreamingAll(self.io, after);
    try atomic.file.sync(self.io);
    const written_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows) statFdIdentity(atomic.file.handle) catch null else null;

    const base_z: ?[:0]u8 = if (comptime builtin.os.tag != .windows) try alloc.dupeSentinel(u8, base, 0) else null;
    defer if (base_z) |bz| alloc.free(bz);

    if (expected_prev_sha256) |exp_sha| {
        var pre_digest_id: ?PosixFileIdentity = null;
        if (base_z) |bz| {
            const lst = statAtIdentity(parent_dir.handle, bz.ptr) catch return error.ConcurrentModification;
            if (!lst.isRegular()) return error.ConcurrentModification;
            if (expected_prev_dev) |ed| if (lst.dev != ed) return error.ConcurrentModification;
            if (expected_prev_inode) |ei| if (lst.ino != ei) return error.ConcurrentModification;
            pre_digest_id = lst;
        }
        const cur_st = parent_dir.statFile(self.io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.ConcurrentModification,
            else => return err,
        };
        if (cur_st.kind != .file) return error.ConcurrentModification;
        if (cur_st.size > EditMaxBytes) return error.ConcurrentModification;
        const cur_file = openRegularFileNonBlocking(self.io, parent_dir, base, false) catch return error.ConcurrentModification;
        defer cur_file.close(self.io);
        const cur_fstat = cur_file.stat(self.io) catch return error.ConcurrentModification;
        if (cur_fstat.kind != .file) return error.ConcurrentModification;
        const opened_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows)
            statFdIdentity(cur_file.handle) catch return error.ConcurrentModification
        else
            null;
        if (opened_id) |oid| {
            if (expected_prev_dev) |ed| if (oid.dev != ed) return error.ConcurrentModification;
            if (expected_prev_inode) |ei| if (oid.ino != ei) return error.ConcurrentModification;
        }
        if (!(try verifyFileSha256Streaming(self.io, cur_file, EditMaxBytes, exp_sha))) {
            return error.ConcurrentModification;
        }
        // Re-verify target directory entry identity right before atomic.replace() to close post-digest swaps (H1).
        if (base_z) |bz| {
            const post_digest_lst = statAtIdentity(parent_dir.handle, bz.ptr) catch return error.ConcurrentModification;
            if (!post_digest_lst.isRegular()) return error.ConcurrentModification;
            const check_id = opened_id orelse pre_digest_id;
            if (check_id) |cid| {
                if (post_digest_lst.dev != cid.dev or post_digest_lst.ino != cid.ino) return error.ConcurrentModification;
            }
        }
    }

    // Single filesystem commit point. Bookkeeping immediately follows infallibly before fsync(dir).
    if (created_new) {
        try atomic.link(self.io);
    } else {
        try atomic.replace(self.io);
    }

    const post_id: ?PosixFileIdentity = if (written_id) |wid|
        wid
    else if (base_z) |bz|
        statAtIdentity(parent_dir.handle, bz.ptr) catch null
    else
        null;

    if (owned_snap_path) |snap_path| {
        self.jobs.edit_snapshots.appendAssumeCapacity(.{
            .path = snap_path,
            .prev_blob_id = prev_blob_id,
            .prev_sha256 = prev_sha256,
            .prev_dev = expected_prev_dev,
            .prev_inode = expected_prev_inode,
            .written_sha256 = written_sha,
            .written_dev = if (post_id) |pid| pid.dev else null,
            .written_inode = if (post_id) |pid| pid.ino else null,
            .created_new = created_new,
            .parent_dev = parent_dev,
            .parent_inode = parent_inode,
        });
        owned_snap_path = null;
    }

    const new_state: FileReadState = .{
        .dev = if (post_id) |pid| pid.dev else parent_dev,
        .inode = if (post_id) |pid| pid.ino else 0,
        .mtime_ns = std.Io.Timestamp.now(self.io, .real).nanoseconds,
        .size = after.len,
        .sha256 = written_sha,
        .written_by_mutation = true,
        .mutation_batch_id = call_batch_id,
    };
    {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        if (reserved_slot) {
            self.jobs.reserved_file_state_slots -= 1;
            reserved_slot = false;
        }
        if (self.jobs.file_states.getPtr(canon_target)) |ptr| {
            ptr.* = new_state;
        } else {
            self.jobs.file_states.putAssumeCapacityNoClobber(reserved_state_key, new_state);
            state_key_owned = false;
        }
    }

    var dir_sync_failed = false;
    const os_tag = @import("builtin").os.tag;
    if (os_tag == .linux or os_tag.isDarwin()) {
        while (true) {
            const rc = std.posix.system.fsync(parent_dir.handle);
            switch (std.posix.errno(rc)) {
                .SUCCESS => break,
                .INTR => continue,
                .INVAL, .ROFS => break,
                else => {
                    dir_sync_failed = true;
                    break;
                },
            }
        }
    }
    return .{
        .prev_blob_id = prev_blob_id,
        .dir_sync_failed = dir_sync_failed,
        .ok_msg = pre_msg_ok,
        .warn_msg = pre_msg_warn,
    };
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

    if (obj.get("replace_all")) |rav| {
        if (rav != .null and getOptBool(obj, "replace_all") == null) return error.MalformedEditArgs;
    }

    const has_top_any = obj.contains("old_text") or obj.contains("oldText") or obj.contains("new_text") or obj.contains("newText");
    if (obj.get("edits")) |ev| {
        if (has_top_any) return error.MalformedEditArgs;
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
    } else if (has_top_any) {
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
    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var parsed = switch (parseArgsObj(scratch, self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Missing 'path'.", .{});
    if (std.mem.trim(u8, path, " \t\r\n").len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Empty 'path'.", .{});

    const parsed_ops = parseEditOps(scratch, obj) catch |err| switch (err) {
        error.EmptyOldText => return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] 'old_text' must not be empty.", .{}),
        error.MalformedEditArgs => return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"edit\"] Provide 'edits' array or 'old_text' + 'new_text'.", .{}),
        else => return err,
    };

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    try self.jobs.mutation_mutex.lock(self.io);
    defer self.jobs.mutation_mutex.unlock(self.io);

    const pinned_ws_id = self.jobs.getWorkspaceIdentityFor(ws_root);
    const opened = openParentDirForMutation(self.io, scratch, ws_root, path, false, call.require_inside_workspace, pinned_ws_id, call.approved_target, self.jobs, call.batch_id) catch |err| switch (err) {
        error.OutsideWorkspace => return makeError(self.l2, slot, call, "[TOOL_DENIED code=OUTSIDE_WORKSPACE] Refusing edit outside approved workspace for '{s}'.", .{path}),
        error.WorkspaceIdentityMismatch, error.TargetIdentityMismatch => return makeError(self.l2, slot, call, "[TOOL_DENIED code=TARGET_MISMATCH] Workspace or ancestor directory identity changed between approval and execution for '{s}'.", .{path}),
        error.FileNotFound => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] FileNotFound", .{path}),
        else => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Invalid path ({s}).", .{ path, @errorName(err) }),
    };
    defer opened.dir.close(self.io);
    const target_path = opened.canon_target;

    var file_found = true;
    const st_opt: ?std.Io.File.Stat = opened.dir.statFile(self.io, opened.base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            file_found = false;
            break :blk null;
        },
        else => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
    };
    if (st_opt) |st| {
        if (st.kind != .file) {
            return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Target is a symbolic link or not a regular file ({s}).", .{ path, @tagName(st.kind) });
        }
        if (st.size > EditMaxBytes) {
            return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] File size ({d} bytes) exceeds 32 MiB edit limit.", .{ path, st.size });
        }
    }

    const expected = self.jobs.getFileState(target_path) orelse
        return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] You MUST call read(\"{s}\") before editing.", .{path});
    if (expected.metadata_only) {
        return makeError(self.l2, slot, call, "[BINARY_FILE path=\"{s}\"] Image/binary metadata read cannot authorize text edit.", .{path});
    }
    if (!file_found) {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] FileNotFound", .{path});
    }

    const cur_file = openRegularFileNonBlocking(self.io, opened.dir, opened.base, false) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    defer cur_file.close(self.io);
    const cur_fstat = cur_file.stat(self.io) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    if (cur_fstat.kind != .file) {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Opened target is not a regular file ({s}).", .{ path, @tagName(cur_fstat.kind) });
    }
    const prev_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows) statFdIdentity(cur_file.handle) catch null else null;
    if (expected.inode != 0) {
        if (prev_id) |pid| {
            if (pid.dev != expected.dev or pid.ino != expected.inode) {
                return makeError(
                    self.l2,
                    slot,
                    call,
                    "[STALE_FILE path=\"{s}\"] File inode changed on disk since last read. Call read(\"{s}\") before editing again.",
                    .{ path, path },
                );
            }
        } else if (cur_fstat.inode != expected.inode) {
            return makeError(
                self.l2,
                slot,
                call,
                "[STALE_FILE path=\"{s}\"] File inode changed on disk since last read. Call read(\"{s}\") before editing again.",
                .{ path, path },
            );
        }
    }
    const l0 = self.jobs.l0;
    const cur = readWholeChunkedFile(self.io, l0, cur_file, EditMaxBytes + 1) catch |err| {
        return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    defer l0.free(cur.data);
    if (cur.has_nul) {
        return makeError(self.l2, slot, call, "[BINARY_FILE path=\"{s}\"] Binary content containing NUL byte cannot be text-edited.", .{path});
    }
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

    const new_bytes = switch (try computeEdits(l0, cur.data, parsed_ops.ops, parsed_ops.replace_all)) {
        .ok => |nb| nb,
        .not_found => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text not found.", .{path}),
        .multiple => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] old_text matched multiple locations; provide more context or set replace_all=true.", .{path}),
        .overlap => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Overlapping edits detected; merge overlapping edits into one.", .{path}),
        .too_large => return makeError(self.l2, slot, call, "[EDIT_ERROR path=\"{s}\"] Edit exceeds maximum span count or 32 MiB size limit.", .{path}),
    };
    defer l0.free(new_bytes);

    // Pre-allocate display diff and result metadata BEFORE atomic commit so post-commit OOM cannot fail.
    const pre_dj: ?[]u8 = if (buildDiffDisplayJson(l0, path, cur.data, new_bytes) catch null) |dj| blk: {
        defer l0.free(dj);
        break :blk try self.l2.dupe(u8, dj);
    } else null;
    const pre_call_id = try self.l2.dupe(u8, call.call_id);
    const pre_name = try self.l2.dupe(u8, call.name);

    const outcome = replaceTrackedInDir(
        self,
        opened.dir,
        target_path,
        opened.base,
        opened.parent_dev,
        opened.parent_inode,
        cur.data,
        cur.sha256,
        if (prev_id) |pid| pid.dev else null,
        if (prev_id) |pid| pid.ino else cur_fstat.inode,
        new_bytes,
        path,
        "edited",
        true,
        "modified",
        call.batch_id,
    ) catch |err| switch (err) {
        error.ConcurrentModification => return makeError(self.l2, slot, call, "[STALE_FILE path=\"{s}\"] File changed concurrently before atomic commit. Call read(\"{s}\") before editing again.", .{ path, path }),
        else => return err,
    };

    return .{
        .slot = slot,
        .call_id = pre_call_id,
        .name = pre_name,
        .content = if (outcome.dir_sync_failed) outcome.warn_msg else outcome.ok_msg,
        .is_error = false,
        .display_json = pre_dj orelse "",
    };
}

const max_edit_spans: usize = 500_000;

const EditOutcome = union(enum) { ok: []u8, not_found, multiple, overlap, too_large };

const EditSpan = struct {
    start: usize,
    len: usize,
    new_text: []const u8,
    op_idx: usize = 0,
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

const fuzzy_checkpoint_stride: usize = 64;

const FuzzyCheckpoint = struct {
    out_pos: u32,
    orig_pos: u32,
    line_has_non_ws: bool = false,
};

const FuzzyNormResult = struct {
    text: []u8,
    ckpts: []FuzzyCheckpoint,

    fn deinit(self: FuzzyNormResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        if (self.ckpts.len > 0) alloc.free(self.ckpts);
    }
};

fn mapFuzzyCodepoint(cp: u21) ?u8 {
    return switch (cp) {
        0x2018, 0x2019, 0x201A, 0x201B => '\'',
        0x201C, 0x201D, 0x201E, 0x201F => '"',
        0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212 => '-',
        0x00A0, 0x2002...0x200A, 0x202F, 0x205F, 0x3000 => ' ',
        else => null,
    };
}

fn fuzzyNormalizeImpl(alloc: std.mem.Allocator, lf_text: []const u8, record_ckpts: bool) !FuzzyNormResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, lf_text.len);
    var ckpts: std.ArrayList(FuzzyCheckpoint) = .empty;
    errdefer ckpts.deinit(alloc);

    var pos: usize = 0;
    var line_it = std.mem.splitScalar(u8, lf_text, '\n');
    var first_line = true;
    while (line_it.next()) |raw_line| {
        if (!first_line) {
            const nl_pos = pos - 1;
            if (record_ckpts and (ckpts.items.len == 0 or out.items.len - ckpts.items[ckpts.items.len - 1].out_pos >= fuzzy_checkpoint_stride)) {
                try ckpts.append(alloc, .{ .out_pos = @intCast(out.items.len), .orig_pos = @intCast(nl_pos), .line_has_non_ws = false });
            }
            try out.append(alloc, '\n');
        }
        first_line = false;
        const line_base = pos;
        pos += raw_line.len + 1;

        const base_out_len = out.items.len;
        var line_has_non_ws = false;
        var i: usize = 0;
        while (i < raw_line.len) {
            const cur_lf = line_base + i;
            if (record_ckpts and (ckpts.items.len == 0 or out.items.len - ckpts.items[ckpts.items.len - 1].out_pos >= fuzzy_checkpoint_stride)) {
                try ckpts.append(alloc, .{ .out_pos = @intCast(out.items.len), .orig_pos = @intCast(cur_lf), .line_has_non_ws = line_has_non_ws });
            }
            const b = raw_line[i];
            if (b < 0x80) {
                try out.append(alloc, b);
                if (b != ' ' and b != '\t' and b != '\r') line_has_non_ws = true;
                i += 1;
                continue;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            if (i + seq_len > raw_line.len) {
                try out.append(alloc, b);
                line_has_non_ws = true;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(raw_line[i .. i + seq_len]) catch {
                try out.append(alloc, b);
                line_has_non_ws = true;
                i += 1;
                continue;
            };
            if (mapFuzzyCodepoint(cp)) |ch| {
                try out.append(alloc, ch);
                if (ch != ' ') line_has_non_ws = true;
            } else {
                try out.appendSlice(alloc, raw_line[i .. i + seq_len]);
                line_has_non_ws = true;
            }
            i += seq_len;
        }
        // Only trim trailing horizontal whitespace before an actual '\n' on lines that contain non-whitespace content
        // so whitespace-only fragments (e.g. " \n") never collapse into "\n".
        if (line_it.index != null and line_has_non_ws) {
            while (out.items.len > base_out_len) {
                const last = out.items[out.items.len - 1];
                if (last == ' ' or last == '\t' or last == '\r') {
                    out.items.len -= 1;
                    while (ckpts.items.len > 0 and ckpts.items[ckpts.items.len - 1].out_pos >= out.items.len) {
                        ckpts.items.len -= 1;
                    }
                } else break;
            }
        }
    }

    const text = try out.toOwnedSlice(alloc);
    errdefer alloc.free(text);
    return .{
        .text = text,
        .ckpts = if (record_ckpts) try ckpts.toOwnedSlice(alloc) else &.{},
    };
}

fn fuzzyNormalizeAlloc(alloc: std.mem.Allocator, lf_text: []const u8) ![]u8 {
    const res = try fuzzyNormalizeImpl(alloc, lf_text, false);
    return res.text;
}

fn decodeFuzzyUnit(lf_text: []const u8, pos: usize) struct { end: usize, out_len: usize, is_trim_ws: bool } {
    const b = lf_text[pos];
    if (b < 0x80) {
        return .{
            .end = pos + 1,
            .out_len = 1,
            .is_trim_ws = (b == ' ' or b == '\t' or b == '\r'),
        };
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
    if (pos + seq_len > lf_text.len) {
        return .{ .end = pos + 1, .out_len = 1, .is_trim_ws = false };
    }
    // Never treat a sequence containing '\n' as multi-byte UTF-8.
    for (lf_text[pos + 1 .. pos + seq_len]) |c| {
        if (c == '\n') return .{ .end = pos + 1, .out_len = 1, .is_trim_ws = false };
    }
    const cp = std.unicode.utf8Decode(lf_text[pos .. pos + seq_len]) catch {
        return .{ .end = pos + 1, .out_len = 1, .is_trim_ws = false };
    };
    if (mapFuzzyCodepoint(cp)) |ch| {
        return .{
            .end = pos + seq_len,
            .out_len = 1,
            .is_trim_ws = (ch == ' '),
        };
    }
    return .{ .end = pos + seq_len, .out_len = seq_len, .is_trim_ws = false };
}

const FuzzyLookupCursor = struct {
    out_pos: usize = 0,
    orig_pos: usize = 0,
    line_has_non_ws: bool = false,
    kept_ws_until: usize = 0,
};

fn lookupFuzzyOrigSpan(
    lf_text: []const u8,
    ckpts: []const FuzzyCheckpoint,
    fuzzy_start: usize,
    fuzzy_len: usize,
    cursor_opt: ?*FuzzyLookupCursor,
) struct { start: usize, len: usize } {
    const fuzzy_end = fuzzy_start + fuzzy_len;
    var local_cur: FuzzyLookupCursor = if (cursor_opt) |cp|
        if (fuzzy_start >= cp.out_pos) cp.* else .{}
    else
        .{};
    if (local_cur.out_pos == 0 and local_cur.orig_pos == 0 and ckpts.len > 0 and fuzzy_start >= ckpts[0].out_pos) {
        var lo: usize = 0;
        var hi: usize = ckpts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ckpts[mid].out_pos <= fuzzy_start) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        local_cur.out_pos = ckpts[lo].out_pos;
        local_cur.orig_pos = ckpts[lo].orig_pos;
        local_cur.line_has_non_ws = ckpts[lo].line_has_non_ws;
        local_cur.kept_ws_until = 0;
    }

    var out_pos = local_cur.out_pos;
    var orig_pos = local_cur.orig_pos;
    var line_has_non_ws = local_cur.line_has_non_ws;
    var kept_ws_until = local_cur.kept_ws_until;

    var orig_start: ?usize = null;
    var orig_end: usize = lf_text.len;

    while (orig_pos < lf_text.len) {
        if (lf_text[orig_pos] == '\n') {
            if (orig_start == null and out_pos + 1 > fuzzy_start) {
                orig_start = orig_pos;
                if (cursor_opt) |cp| cp.* = .{
                    .out_pos = out_pos,
                    .orig_pos = orig_pos,
                    .line_has_non_ws = line_has_non_ws,
                    .kept_ws_until = kept_ws_until,
                };
            }
            if (out_pos + 1 >= fuzzy_end) {
                orig_end = orig_pos + 1;
                break;
            }
            out_pos += 1;
            orig_pos += 1;
            kept_ws_until = 0;
            line_has_non_ws = false;
            continue;
        }
        const u = decodeFuzzyUnit(lf_text, orig_pos);
        if (u.is_trim_ws and orig_pos >= kept_ws_until) {
            var peek = u.end;
            var hits_line_end = true;
            while (peek < lf_text.len and lf_text[peek] != '\n') {
                const pu = decodeFuzzyUnit(lf_text, peek);
                if (!pu.is_trim_ws) {
                    hits_line_end = false;
                    break;
                }
                peek = pu.end;
            }
            if (line_has_non_ws and hits_line_end and peek < lf_text.len and lf_text[peek] == '\n') {
                orig_pos = peek;
                continue;
            }
            // Also cache through EOF (`peek == lf_text.len`) or blank lines so long trailing whitespace runs stay O(N).
            kept_ws_until = peek;
        }
        if (!u.is_trim_ws) line_has_non_ws = true;
        if (orig_start == null and out_pos + u.out_len > fuzzy_start) {
            orig_start = orig_pos;
            if (cursor_opt) |cp| cp.* = .{
                .out_pos = out_pos,
                .orig_pos = orig_pos,
                .line_has_non_ws = line_has_non_ws,
                .kept_ws_until = kept_ws_until,
            };
        }
        if (out_pos + u.out_len >= fuzzy_end) {
            orig_end = u.end;
            break;
        }
        out_pos += u.out_len;
        orig_pos = u.end;
    }
    const s = orig_start orelse orig_pos;
    return .{ .start = s, .len = orig_end -| s };
}

fn mapFuzzySpansToNorm(
    alloc: std.mem.Allocator,
    lf_text: []const u8,
    fuzzy_map: FuzzyNormResult,
    fuzzy_spans: []const EditSpan,
) ![]EditSpan {
    var out = try alloc.alloc(EditSpan, fuzzy_spans.len);
    var cur: FuzzyLookupCursor = .{};
    for (fuzzy_spans, 0..) |sp, idx| {
        std.debug.assert(sp.len > 0 and sp.start + sp.len <= fuzzy_map.text.len);
        const mapped = lookupFuzzyOrigSpan(lf_text, fuzzy_map.ckpts, sp.start, sp.len, &cur);
        out[idx] = .{
            .start = mapped.start,
            .len = mapped.len,
            .new_text = sp.new_text,
            .op_idx = sp.op_idx,
        };
    }
    return out;
}

fn applyReplacementsToOriginal(alloc: std.mem.Allocator, bom: []const u8, orig_body: []const u8, norm_spans: []const EditSpan) !?[]u8 {
    if (std.mem.indexOfScalar(u8, orig_body, '\r') == null) {
        var total_len: usize = bom.len;
        var pos: usize = 0;
        for (norm_spans) |sp| {
            total_len = std.math.add(usize, total_len, sp.start - pos) catch return null;
            total_len = std.math.add(usize, total_len, sp.new_text.len) catch return null;
            pos = sp.start + sp.len;
        }
        total_len = std.math.add(usize, total_len, orig_body.len - pos) catch return null;
        if (total_len > EditMaxBytes) return null;

        var buf = try alloc.alloc(u8, total_len);
        var out_pos: usize = 0;
        @memcpy(buf[out_pos .. out_pos + bom.len], bom);
        out_pos += bom.len;
        pos = 0;
        for (norm_spans) |sp| {
            const unch = orig_body[pos..sp.start];
            @memcpy(buf[out_pos .. out_pos + unch.len], unch);
            out_pos += unch.len;
            @memcpy(buf[out_pos .. out_pos + sp.new_text.len], sp.new_text);
            out_pos += sp.new_text.len;
            pos = sp.start + sp.len;
        }
        const tail = orig_body[pos..];
        @memcpy(buf[out_pos .. out_pos + tail.len], tail);
        return buf;
    }

    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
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

    // Monotonic cursor + cached next '\n' position for O(orig_body.len) total line-ending lookup.
    var le_scan_pos: usize = 0;
    var cached_nl_pos: ?usize = std.mem.indexOfScalar(u8, orig_body, '\n');
    var no_more_nl = (cached_nl_pos == null);
    var last_ending: []const u8 = if (cached_nl_pos) |nl|
        if (nl > 0 and orig_body[nl - 1] == '\r') "\r\n" else "\n"
    else
        "\r";
    const endingAtMonotonic = struct {
        fn call(body: []const u8, scan_pos: *usize, nl_cache: *?usize, no_nl: *bool, cur_end: *[]const u8, offset: usize) []const u8 {
            const p = @min(offset, body.len);
            while (scan_pos.* < body.len and scan_pos.* < p) {
                if (body[scan_pos.*] == '\n') {
                    cur_end.* = if (scan_pos.* > 0 and body[scan_pos.* - 1] == '\r') "\r\n" else "\n";
                }
                scan_pos.* += 1;
            }
            if (!no_nl.*) {
                if (nl_cache.* == null or nl_cache.*.? < p) {
                    nl_cache.* = std.mem.indexOfScalarPos(u8, body, p, '\n');
                    if (nl_cache.* == null) no_nl.* = true;
                }
                if (nl_cache.*) |nl| {
                    return if (nl > 0 and body[nl - 1] == '\r') "\r\n" else "\n";
                }
            }
            return cur_end.*;
        }
    }.call;

    var orig_cursor: usize = 0;
    var norm_cursor: usize = 0;
    var pos: usize = 0;
    for (norm_spans) |sp| {
        const orig_start = toOriginal(orig_body, &orig_cursor, &norm_cursor, sp.start);
        if (w.written().len + (orig_start - pos) > EditMaxBytes) return null;
        try pushPart(&w.writer, &ends_with_cr, orig_body[pos..orig_start]);
        const ending = endingAtMonotonic(orig_body, &le_scan_pos, &cached_nl_pos, &no_more_nl, &last_ending, orig_start);
        if (std.mem.eql(u8, ending, "\n")) {
            if (w.written().len + sp.new_text.len > EditMaxBytes) return null;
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
            if (w.written().len + converted.len > EditMaxBytes) return null;
            try pushPart(&w.writer, &ends_with_cr, converted);
        }
        pos = toOriginal(orig_body, &orig_cursor, &norm_cursor, sp.start + sp.len);
    }
    if (w.written().len + (orig_body.len - pos) > EditMaxBytes) return null;
    try pushPart(&w.writer, &ends_with_cr, orig_body[pos..]);
    if (w.written().len > EditMaxBytes) return null;
    return try w.toOwnedSlice();
}

/// Multi-edit replacement engine shared by `edit` and approval preview (BOM/CRLF preserving + per-op fuzzy fallback).
fn computeEdits(alloc: std.mem.Allocator, data: []const u8, ops: []const EditOp, replace_all: bool) !EditOutcome {
    const bom: []const u8 = if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) data[0..3] else "";
    const orig_body = data[bom.len..];
    const has_cr = std.mem.indexOfScalar(u8, orig_body, '\r') != null;
    const norm_body_owned: ?[]u8 = if (has_cr) try normalizeToLfAlloc(alloc, orig_body) else null;
    defer if (norm_body_owned) |nb| alloc.free(nb);
    const norm_body: []const u8 = norm_body_owned orelse orig_body;

    var norm_ops: std.ArrayList(EditOp) = .empty;
    defer {
        for (norm_ops.items) |op| {
            alloc.free(op.old_text);
            alloc.free(op.new_text);
        }
        norm_ops.deinit(alloc);
    }
    for (ops) |op| {
        const old_lf = try normalizeToLfAlloc(alloc, op.old_text);
        errdefer alloc.free(old_lf);
        const new_lf = try normalizeToLfAlloc(alloc, op.new_text);
        errdefer alloc.free(new_lf);
        try norm_ops.append(alloc, .{
            .old_text = old_lf,
            .new_text = new_lf,
        });
    }

    var final_spans_list: std.ArrayList(EditSpan) = .empty;
    defer final_spans_list.deinit(alloc);
    const matched_exact = try alloc.alloc(bool, norm_ops.items.len);
    defer alloc.free(matched_exact);
    @memset(matched_exact, false);

    var need_fuzzy = false;
    var running_bytes: i128 = @intCast(norm_body.len);
    var exact_total_matches: usize = 0;

    // Pass 0/1: exact pre-count & validation (signed net delta across both growing & shrinking ops).
    for (norm_ops.items, 0..) |op, oi| {
        if (op.old_text.len == 0) {
            need_fuzzy = true;
            continue;
        }
        const first = std.mem.indexOf(u8, norm_body, op.old_text) orelse {
            need_fuzzy = true;
            continue;
        };
        matched_exact[oi] = true;
        const op_delta: i128 = @as(i128, @intCast(op.new_text.len)) - @as(i128, @intCast(op.old_text.len));
        if (!replace_all) {
            if (std.mem.indexOfPos(u8, norm_body, first + 1, op.old_text) != null) return .multiple;
            exact_total_matches += 1;
            if (exact_total_matches > max_edit_spans) return .too_large;
            running_bytes += op_delta;
        } else {
            var pos: usize = first;
            while (true) {
                exact_total_matches += 1;
                if (exact_total_matches > max_edit_spans) return .too_large;
                running_bytes += op_delta;
                pos = std.mem.indexOfPos(u8, norm_body, pos + op.old_text.len, op.old_text) orelse break;
            }
        }
    }
    if (replace_all) need_fuzzy = true;
    const single_positive = (norm_ops.items.len == 1 and
        (!matched_exact[0] or norm_ops.items[0].new_text.len >= norm_ops.items[0].old_text.len));
    if ((!need_fuzzy or single_positive) and running_bytes > @as(i128, EditMaxBytes)) return .too_large;

    if (exact_total_matches > 0) {
        try final_spans_list.ensureTotalCapacity(alloc, exact_total_matches);
        for (norm_ops.items, 0..) |op, oi| {
            if (!matched_exact[oi]) continue;
            const first = std.mem.indexOf(u8, norm_body, op.old_text).?;
            if (!replace_all) {
                final_spans_list.appendAssumeCapacity(.{ .start = first, .len = op.old_text.len, .new_text = op.new_text, .op_idx = oi });
            } else {
                var pos: usize = first;
                while (true) {
                    final_spans_list.appendAssumeCapacity(.{ .start = pos, .len = op.old_text.len, .new_text = op.new_text, .op_idx = oi });
                    pos = std.mem.indexOfPos(u8, norm_body, pos + op.old_text.len, op.old_text) orelse break;
                }
            }
        }
    }

    if (need_fuzzy) {
        const fuzzy_map = try fuzzyNormalizeImpl(alloc, norm_body, true);
        defer fuzzy_map.deinit(alloc);
        const fuzzy_body = fuzzy_map.text;

        var fuzzy_spans: std.ArrayList(EditSpan) = .empty;
        defer fuzzy_spans.deinit(alloc);

        for (norm_ops.items, 0..) |op, oi| {
            if (matched_exact[oi] and !replace_all) continue;
            const f_old = try fuzzyNormalizeAlloc(alloc, op.old_text);
            defer alloc.free(f_old);
            if (f_old.len == 0) {
                if (!matched_exact[oi]) return .not_found;
                continue;
            }
            const first = std.mem.indexOf(u8, fuzzy_body, f_old) orelse {
                if (!matched_exact[oi]) return .not_found;
                continue;
            };
            if (!replace_all) {
                if (std.mem.indexOfPos(u8, fuzzy_body, first + 1, f_old) != null) return .multiple;
                if (fuzzy_spans.items.len >= max_edit_spans * 2) return .too_large;
                try fuzzy_spans.append(alloc, .{ .start = first, .len = f_old.len, .new_text = op.new_text, .op_idx = oi });
            } else {
                var pos: usize = first;
                while (true) {
                    if (fuzzy_spans.items.len >= max_edit_spans * 2) return .too_large;
                    try fuzzy_spans.append(alloc, .{ .start = pos, .len = f_old.len, .new_text = op.new_text, .op_idx = oi });
                    pos = std.mem.indexOfPos(u8, fuzzy_body, pos + f_old.len, f_old) orelse break;
                }
            }
        }
        if (fuzzy_spans.items.len > 0) {
            const mapped = try mapFuzzySpansToNorm(alloc, norm_body, fuzzy_map, fuzzy_spans.items);
            defer alloc.free(mapped);
            const exact_base = final_spans_list.items.len;
            if (exact_base == 0) {
                if (mapped.len > max_edit_spans) return .too_large;
                try final_spans_list.appendSlice(alloc, mapped);
            } else {
                const cmpFn = struct {
                    fn lt(_: void, a: EditSpan, b: EditSpan) bool {
                        if (a.start != b.start) return a.start < b.start;
                        if (a.len != b.len) return a.len < b.len;
                        return a.op_idx < b.op_idx;
                    }
                }.lt;
                std.mem.sort(EditSpan, final_spans_list.items[0..exact_base], {}, cmpFn);
                std.mem.sort(EditSpan, mapped, {}, cmpFn);
                try final_spans_list.ensureUnusedCapacity(alloc, mapped.len);
                var ei: usize = 0;
                for (mapped) |ms| {
                    while (ei < exact_base and final_spans_list.items[ei].start + final_spans_list.items[ei].len <= ms.start) {
                        ei += 1;
                    }
                    // Suppress ONLY exact duplicate spans from the SAME edit op; cross-op or partial overlaps are retained and rejected below (H10).
                    var is_same_op_dup = false;
                    var ej = ei;
                    while (ej < exact_base and final_spans_list.items[ej].start < ms.start + ms.len) : (ej += 1) {
                        const ex = final_spans_list.items[ej];
                        if (ex.op_idx == ms.op_idx and ex.start == ms.start and ex.len == ms.len) {
                            is_same_op_dup = true;
                            break;
                        }
                    }
                    if (!is_same_op_dup) {
                        if (final_spans_list.items.len >= max_edit_spans) return .too_large;
                        final_spans_list.appendAssumeCapacity(ms);
                    }
                }
            }
        }
    }

    const final_spans = final_spans_list.items;

    std.mem.sort(EditSpan, final_spans, {}, struct {
        fn lt(_: void, a: EditSpan, b: EditSpan) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.len < b.len;
        }
    }.lt);

    for (1..final_spans.len) |i| {
        const prev = final_spans[i - 1];
        const cur = final_spans[i];
        if (prev.start + prev.len > cur.start) return .overlap;
    }

    // Pre-check checked output length before allocating final replacement buffers.
    var est_norm_len: usize = bom.len;
    var cursor: usize = 0;
    for (final_spans) |sp| {
        est_norm_len = std.math.add(usize, est_norm_len, sp.start - cursor) catch return .too_large;
        est_norm_len = std.math.add(usize, est_norm_len, sp.new_text.len) catch return .too_large;
        cursor = sp.start + sp.len;
    }
    est_norm_len = std.math.add(usize, est_norm_len, norm_body.len - cursor) catch return .too_large;
    if (est_norm_len > EditMaxBytes) return .too_large;

    const out_bytes = (try applyReplacementsToOriginal(alloc, bom, orig_body, final_spans)) orelse return .too_large;
    return .{ .ok = out_bytes };
}

fn executeWrite(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var parsed = switch (parseArgsObj(scratch, self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const path = getOptStr(obj, "path") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Missing 'path'.", .{});
    if (std.mem.trim(u8, path, " \t\r\n").len == 0)
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Empty 'path'.", .{});
    const content = getOptStr(obj, "content") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"write\"] Missing 'content'.", .{});
    if (content.len > EditMaxBytes) {
        return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Content size ({d} bytes) exceeds 32 MiB write/rewind limit.", .{ path, content.len });
    }

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
    };
    try self.jobs.mutation_mutex.lock(self.io);
    defer self.jobs.mutation_mutex.unlock(self.io);

    const pinned_ws_id = self.jobs.getWorkspaceIdentityFor(ws_root);
    const opened = openParentDirForMutation(self.io, scratch, ws_root, path, true, call.require_inside_workspace, pinned_ws_id, call.approved_target, self.jobs, call.batch_id) catch |err| switch (err) {
        error.OutsideWorkspace => return makeError(self.l2, slot, call, "[TOOL_DENIED code=OUTSIDE_WORKSPACE] Refusing write outside approved workspace for '{s}'.", .{path}),
        error.WorkspaceIdentityMismatch, error.TargetIdentityMismatch => return makeError(self.l2, slot, call, "[TOOL_DENIED code=TARGET_MISMATCH] Workspace or ancestor directory identity changed between approval and execution for '{s}'.", .{path}),
        else => return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Invalid path ({s}).", .{ path, @errorName(err) }),
    };
    defer opened.dir.close(self.io);
    const target_path = opened.canon_target;

    var prev_content: ?[]const u8 = null;
    var expected_prev_sha256: ?[32]u8 = null;
    var expected_prev_dev: ?u64 = null;
    var expected_prev_inode: ?u64 = null;
    if (opened.dir.statFile(self.io, opened.base, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file) {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Target exists and is a symbolic link or not a regular file ({s}).", .{ path, @tagName(st.kind) });
        }
        if (st.size > EditMaxBytes) {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Existing file size ({d} bytes) exceeds 32 MiB snapshot/rewind limit.", .{ path, st.size });
        }
        const expected = self.jobs.getFileState(target_path) orelse {
            return makeError(
                self.l2,
                slot,
                call,
                "[TOOL_DENIED code=UNREAD_FILE] Existing file '{s}' must be read before overwriting. Call read(\"{s}\") first.",
                .{ path, path },
            );
        };
        if (expected.metadata_only) {
            return makeError(
                self.l2,
                slot,
                call,
                "[BINARY_FILE path=\"{s}\"] File was read as image metadata only; refusing text overwrite.",
                .{path},
            );
        }
        const cur_file = openRegularFileNonBlocking(self.io, opened.dir, opened.base, false) catch |err| {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        defer cur_file.close(self.io);
        const cur_fstat = cur_file.stat(self.io) catch |err| {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        if (cur_fstat.kind != .file) {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Opened target is not a regular file ({s}).", .{ path, @tagName(cur_fstat.kind) });
        }
        const prev_id: ?PosixFileIdentity = if (comptime builtin.os.tag != .windows) statFdIdentity(cur_file.handle) catch null else null;
        if (expected.inode != 0) {
            if (prev_id) |pid| {
                if (pid.dev != expected.dev or pid.ino != expected.inode) {
                    return makeError(
                        self.l2,
                        slot,
                        call,
                        "[STALE_FILE path=\"{s}\"] Existing file inode changed on disk since last read. Call read(\"{s}\") before overwriting.",
                        .{ path, path },
                    );
                }
            } else if (cur_fstat.inode != expected.inode) {
                return makeError(
                    self.l2,
                    slot,
                    call,
                    "[STALE_FILE path=\"{s}\"] Existing file inode changed on disk since last read. Call read(\"{s}\") before overwriting.",
                    .{ path, path },
                );
            }
        }
        const cur = readWholeChunkedFile(self.io, scratch, cur_file, EditMaxBytes + 1) catch |err| {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) });
        };
        if (cur.data.len > EditMaxBytes) {
            return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] Existing file size exceeds 32 MiB snapshot/rewind limit.", .{path});
        }
        if (!std.mem.eql(u8, &expected.sha256, &cur.sha256)) {
            return makeError(
                self.l2,
                slot,
                call,
                "[STALE_FILE path=\"{s}\"] File changed on disk since last read (expected sha256={x}, found={x}). Call read(\"{s}\") before overwriting.",
                .{ path, expected.sha256[0..4], cur.sha256[0..4], path },
            );
        }
        prev_content = cur.data;
        expected_prev_sha256 = cur.sha256;
        expected_prev_dev = if (prev_id) |pid| pid.dev else null;
        expected_prev_inode = if (prev_id) |pid| pid.ino else cur_fstat.inode;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return makeError(self.l2, slot, call, "[WRITE_ERROR path=\"{s}\"] {s}", .{ path, @errorName(err) }),
    }

    // Pre-allocate display diff and result metadata BEFORE atomic commit so post-commit OOM cannot fail.
    const pre_dj: ?[]u8 = if (buildDiffDisplayJson(scratch, path, prev_content, content) catch null) |dj|
        try self.l2.dupe(u8, dj)
    else
        null;
    const pre_call_id = try self.l2.dupe(u8, call.call_id);
    const pre_name = try self.l2.dupe(u8, call.name);

    const outcome = replaceTrackedInDir(
        self,
        opened.dir,
        target_path,
        opened.base,
        opened.parent_dev,
        opened.parent_inode,
        prev_content,
        expected_prev_sha256,
        expected_prev_dev,
        expected_prev_inode,
        content,
        path,
        "wrote",
        false,
        "written",
        call.batch_id,
    ) catch |err| switch (err) {
        error.PathAlreadyExists => return makeError(self.l2, slot, call, "[TOOL_DENIED code=UNREAD_FILE] Concurrent creation detected for '{s}'; call read(\"{s}\") before overwriting.", .{ path, path }),
        error.ConcurrentModification => return makeError(self.l2, slot, call, "[STALE_FILE path=\"{s}\"] File changed concurrently before atomic commit. Call read(\"{s}\") before overwriting.", .{ path, path }),
        else => return err,
    };
    return .{
        .slot = slot,
        .call_id = pre_call_id,
        .name = pre_name,
        .content = if (outcome.dir_sync_failed) outcome.warn_msg else outcome.ok_msg,
        .is_error = false,
        .display_json = pre_dj orelse "",
    };
}

fn replaceLfWithCrlf(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    for (s) |ch| {
        if (ch == '\n') try w.writer.writeAll("\r\n") else try w.writer.writeByte(ch);
    }
    return w.toOwnedSlice();
}

fn shouldSkipVcsOrCacheDir(name: []const u8) bool {
    const skipped = [_][]const u8{
        ".git",
        ".hg",
        ".svn",
        ".jj",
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
        ".next",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn isDefaultBuildOutputDir(name: []const u8) bool {
    return std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "dist") or
        std.mem.eql(u8, name, "build");
}

fn hasNegationRuleForDir(alloc: std.mem.Allocator, rules: []const IgnoreRule, dir_name: []const u8, rel_path: []const u8) bool {
    for (rules) |r| {
        if (!r.negated) continue;
        if (std.mem.eql(u8, r.pattern, dir_name) or std.mem.eql(u8, r.pattern, "*")) return true;
        if (std.mem.startsWith(u8, r.pattern, dir_name) and
            r.pattern.len > dir_name.len and
            r.pattern[dir_name.len] == '/')
        {
            return true;
        }
        if (std.mem.indexOfScalar(u8, r.pattern, '/') == null) {
            if (matchGlobSegment(r.pattern, dir_name)) return true;
        } else if (matchGlobPath(alloc, r.pattern, rel_path) or std.mem.indexOf(u8, r.pattern, dir_name) != null) {
            return true;
        }
    }
    return false;
}

fn decodeGlobUtf8Step(slice: []const u8) struct { cp: u21, len: usize } {
    const b0 = slice[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0x110000 + @as(u21, b0), .len = 1 };
    if (seq_len > slice.len) return .{ .cp = 0x110000 + @as(u21, b0), .len = 1 };
    const cp = std.unicode.utf8Decode(slice[0..seq_len]) catch return .{ .cp = 0x110000 + @as(u21, b0), .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

fn matchGlobCharClass(pat: []const u8, ch: u21) ?struct { matched: bool, next_pos: usize } {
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
        if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
        const step1 = decodeGlobUtf8Step(pat[i..]);
        const c1 = step1.cp;
        i += step1.len;
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            i += 1;
            if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
            const step2 = decodeGlobUtf8Step(pat[i..]);
            const c2 = step2.cp;
            i += step2.len;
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
                const step = decodeGlobUtf8Step(seg[t..]);
                p += 1;
                t += step.len;
                continue;
            }
            if (pat[p] == '[') {
                const seg_step = decodeGlobUtf8Step(seg[t..]);
                if (matchGlobCharClass(pat[p..], seg_step.cp)) |cc| {
                    if (cc.matched) {
                        p += cc.next_pos;
                        t += seg_step.len;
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
            if (star_t >= seg.len) return false;
            star_t += decodeGlobUtf8Step(seg[star_t..]).len;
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

fn matchGlobSegmentsStrictTrailing(pat_slice: []const []const u8, path_slice: []const []const u8) bool {
    // Trailing `/**` requires at least one segment beneath the matched prefix (so `**/foo/**` does not match `a/foo`).
    if (pat_slice.len >= 2 and std.mem.eql(u8, pat_slice[pat_slice.len - 1], "**")) {
        if (path_slice.len < 2) return false;
        const prefix_pat = pat_slice[0 .. pat_slice.len - 1];
        var split_k: usize = 1;
        while (split_k < path_slice.len) : (split_k += 1) {
            if (matchGlobSegments(prefix_pat, path_slice[0..split_k])) return true;
        }
        return false;
    }
    return matchGlobSegments(pat_slice, path_slice);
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
    var pat_stack: [64][]const u8 = undefined;
    var pat_heap: std.ArrayList([]const u8) = .empty;
    defer pat_heap.deinit(alloc);
    var pat_len: usize = 0;
    var pit = std.mem.splitScalar(u8, trimmed_pat, '/');
    while (pit.next()) |s| {
        if (s.len == 0) continue;
        if (pat_heap.items.len == 0 and pat_len < pat_stack.len) {
            pat_stack[pat_len] = s;
            pat_len += 1;
        } else {
            if (pat_heap.items.len == 0) {
                pat_heap.appendSlice(alloc, pat_stack[0..pat_len]) catch return false;
            }
            pat_heap.append(alloc, s) catch return false;
        }
    }
    const pat_slice: []const []const u8 = if (pat_heap.items.len > 0) pat_heap.items else pat_stack[0..pat_len];

    var path_stack: [64][]const u8 = undefined;
    var path_heap: std.ArrayList([]const u8) = .empty;
    defer path_heap.deinit(alloc);
    var path_len: usize = 0;
    var tit = std.mem.splitScalar(u8, path, '/');
    while (tit.next()) |s| {
        if (s.len == 0) continue;
        if (path_heap.items.len == 0 and path_len < path_stack.len) {
            path_stack[path_len] = s;
            path_len += 1;
        } else {
            if (path_heap.items.len == 0) {
                path_heap.appendSlice(alloc, path_stack[0..path_len]) catch return false;
            }
            path_heap.append(alloc, s) catch return false;
        }
    }
    const path_slice: []const []const u8 = if (path_heap.items.len > 0) path_heap.items else path_stack[0..path_len];
    return matchGlobSegmentsStrictTrailing(pat_slice, path_slice);
}

const max_glob_brace_expansions: usize = 256;
const max_glob_brace_work: usize = 4096;

const CompiledGlobBranch = union(enum) {
    basename_pat: []const u8,
    segments: []const []const u8,
};

const CompiledGlob = struct {
    branches: []const CompiledGlobBranch,
    exhausted: bool = false,

    fn maxBraceNestingDepth(pattern: []const u8) usize {
        var cur: usize = 0;
        var max_d: usize = 0;
        var i: usize = 0;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '\\' and i + 1 < pattern.len) {
                i += 1;
                continue;
            }
            if (pattern[i] == '{') {
                cur += 1;
                if (cur > max_d) max_d = cur;
            } else if (pattern[i] == '}' and cur > 0) {
                cur -= 1;
            }
        }
        return max_d;
    }

    fn compile(alloc: std.mem.Allocator, pattern: []const u8) !CompiledGlob {
        if (maxBraceNestingDepth(pattern) >= 8) return error.GlobPatternTooComplex;
        var list: std.ArrayList(CompiledGlobBranch) = .empty;
        var budget: usize = max_glob_brace_expansions;
        var work_budget: usize = max_glob_brace_work;
        var exhausted = false;
        try expandBranch(alloc, pattern, 0, &budget, &work_budget, &exhausted, &list);
        return .{ .branches = try list.toOwnedSlice(alloc), .exhausted = exhausted };
    }

    fn expandBranch(
        alloc: std.mem.Allocator,
        pattern: []const u8,
        depth: usize,
        budget: *usize,
        work_budget: *usize,
        exhausted: *bool,
        out: *std.ArrayList(CompiledGlobBranch),
    ) !void {
        if (exhausted.* or budget.* == 0 or work_budget.* == 0 or depth >= 64) {
            exhausted.* = true;
            return;
        }
        work_budget.* -= 1;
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
        if (open_idx == null or close_idx == null) {
            budget.* -= 1;
            const pat = stripLeadingDotSlash(pattern);
            if (pat.len == 0) return;
            if (std.mem.indexOfScalar(u8, pat, '/') == null) {
                try out.append(alloc, .{ .basename_pat = try alloc.dupe(u8, pat) });
            } else {
                const trimmed = if (pat.len > 1 and pat[0] == '/') pat[1..] else pat;
                var segs: std.ArrayList([]const u8) = .empty;
                var pit = std.mem.splitScalar(u8, trimmed, '/');
                while (pit.next()) |s| {
                    if (s.len == 0) continue;
                    try segs.append(alloc, try alloc.dupe(u8, s));
                }
                try out.append(alloc, .{ .segments = try segs.toOwnedSlice(alloc) });
            }
            return;
        }

        const oi = open_idx.?;
        const ci = close_idx.?;
        const prefix = pattern[0..oi];
        const body = pattern[oi + 1 .. ci];
        const suffix = pattern[ci + 1 ..];

        var start: usize = 0;
        var sub_depth: usize = 0;
        var j: usize = 0;
        while (j <= body.len) : (j += 1) {
            if (exhausted.* or budget.* == 0 or work_budget.* == 0) {
                exhausted.* = true;
                return;
            }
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
                const expanded = try alloc.print("{s}{s}{s}", .{ prefix, alt, suffix });
                defer alloc.free(expanded);
                try expandBranch(alloc, expanded, depth + 1, budget, work_budget, exhausted, out);
                if (exhausted.*) return;
                start = j + 1;
            }
        }
    }

    fn matches(self: CompiledGlob, alloc: std.mem.Allocator, rel_path: []const u8) bool {
        const path = stripLeadingDotSlash(rel_path);
        const base = std.fs.path.basename(path);
        var path_segs_built = false;
        var path_stack: [64][]const u8 = undefined;
        var path_heap: std.ArrayList([]const u8) = .empty;
        defer path_heap.deinit(alloc);
        var path_len: usize = 0;

        for (self.branches) |br| {
            switch (br) {
                .basename_pat => |bp| {
                    if (matchGlobSegment(bp, base)) return true;
                },
                .segments => |pat_segs| {
                    if (!path_segs_built) {
                        var tit = std.mem.splitScalar(u8, path, '/');
                        while (tit.next()) |s| {
                            if (s.len == 0) continue;
                            if (path_heap.items.len == 0 and path_len < path_stack.len) {
                                path_stack[path_len] = s;
                                path_len += 1;
                            } else {
                                if (path_heap.items.len == 0) {
                                    path_heap.appendSlice(alloc, path_stack[0..path_len]) catch return false;
                                }
                                path_heap.append(alloc, s) catch return false;
                            }
                        }
                        path_segs_built = true;
                    }
                    const path_slice: []const []const u8 = if (path_heap.items.len > 0) path_heap.items else path_stack[0..path_len];
                    if (matchGlobSegmentsStrictTrailing(pat_segs, path_slice)) return true;
                },
            }
        }
        return false;
    }
};

fn matchGlobPath(alloc: std.mem.Allocator, pattern: []const u8, rel_path: []const u8) bool {
    var budget: usize = max_glob_brace_expansions;
    return matchGlobBraced(alloc, pattern, rel_path, 0, &budget);
}

fn matchGlobBraced(alloc: std.mem.Allocator, pattern: []const u8, rel_path: []const u8, depth: usize, budget: *usize) bool {
    if (budget.* == 0) return false;
    if (depth >= 8) {
        budget.* -= 1;
        return matchGlobNoBraces(alloc, pattern, rel_path);
    }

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

    const oi = open_idx orelse {
        budget.* -= 1;
        return matchGlobNoBraces(alloc, pattern, rel_path);
    };
    const ci = close_idx orelse {
        budget.* -= 1;
        return matchGlobNoBraces(alloc, pattern, rel_path);
    };

    const prefix = pattern[0..oi];
    const body = pattern[oi + 1 .. ci];
    const suffix = pattern[ci + 1 ..];

    var start: usize = 0;
    var sub_depth: usize = 0;
    var j: usize = 0;
    while (j <= body.len) : (j += 1) {
        if (budget.* == 0) return false;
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
            if (matchGlobBraced(alloc, expanded, rel_path, depth + 1, budget)) return true;
            start = j + 1;
        }
    }
    return false;
}

const IgnoreRule = struct {
    /// Non-empty for ancestor ignore files above walk root: path from ancestor dir down to walk root.
    anc_to_root: []const u8 = "",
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
        var bs: usize = 0;
        var k: usize = s.len - 1;
        while (k > 0 and s[k - 1] == '\\') {
            bs += 1;
            k -= 1;
        }
        if ((bs & 1) == 1) break; // odd backslashes escape this trailing space
        s = s[0 .. s.len - 1];
    }
    return s;
}

fn freeIgnoreRule(rule_alloc: std.mem.Allocator, rule: IgnoreRule) void {
    if (rule.pattern.len > 0) rule_alloc.free(rule.pattern);
}

fn parseIgnoreFileInto(
    io: std.Io,
    rule_alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    file_name: []const u8,
    anc_to_root: []const u8,
    scope_prefix: []const u8,
    out_rules: *std.ArrayList(IgnoreRule),
    ignore_truncated: ?*bool,
) void {
    const file = openRegularFileNonBlocking(io, dir, file_name, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => {
            if (ignore_truncated) |tr| tr.* = true;
            return;
        },
    };
    defer file.close(io);
    const max_ignore_bytes: usize = 512 * 1024;
    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(rule_alloc);
    var tmp: [8192]u8 = undefined;
    var truncated_here = false;
    while (raw_buf.items.len <= max_ignore_bytes) {
        const want = @min(tmp.len, (max_ignore_bytes + 1) - raw_buf.items.len);
        var iov = [_][]u8{tmp[0..want]};
        const n = file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                if (ignore_truncated) |tr| tr.* = true;
                return;
            },
        };
        if (n == 0) break;
        raw_buf.appendSlice(rule_alloc, tmp[0..n]) catch {
            if (ignore_truncated) |tr| tr.* = true;
            return;
        };
        if (raw_buf.items.len > max_ignore_bytes) {
            truncated_here = true;
            break;
        }
    }
    var data: []const u8 = if (truncated_here) blk: {
        if (ignore_truncated) |tr| tr.* = true;
        const capped = raw_buf.items[0..max_ignore_bytes];
        const last_nl = std.mem.lastIndexOfScalar(u8, capped, '\n') orelse 0;
        break :blk capped[0..last_nl];
    } else raw_buf.items;

    if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) {
        data = data[3..];
    }
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = trimIgnoreLine(raw);
        if (line.len == 0) continue;
        if (line[0] == '#') continue;
        const escaped_prefix = (line.len >= 2 and line[0] == '\\' and (line[1] == '#' or line[1] == '!'));

        var pat = if (escaped_prefix) line[1..] else line;
        var negated = false;
        if (!escaped_prefix and pat[0] == '!') {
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

        const pat_owned = rule_alloc.dupe(u8, pat) catch {
            if (ignore_truncated) |tr| tr.* = true;
            return;
        };
        out_rules.append(rule_alloc, .{
            .anc_to_root = anc_to_root,
            .scope_prefix = scope_prefix,
            .pattern = pat_owned,
            .negated = negated,
            .dir_only = dir_only,
            .anchored = anchored,
        }) catch {
            rule_alloc.free(pat_owned);
            if (ignore_truncated) |tr| tr.* = true;
            return;
        };
    }
}

fn isIgnoredByRules(alloc: std.mem.Allocator, rules: []const IgnoreRule, rel_path: []const u8, name: []const u8, is_dir: bool) bool {
    var ignored = false;
    var join_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (rules) |rule| {
        if (rule.dir_only and !is_dir) continue;
        const sub_rel: []const u8 = if (rule.anc_to_root.len > 0) blk: {
            if (rule.anc_to_root.len + 1 + rel_path.len <= join_buf.len) {
                @memcpy(join_buf[0..rule.anc_to_root.len], rule.anc_to_root);
                join_buf[rule.anc_to_root.len] = '/';
                @memcpy(join_buf[rule.anc_to_root.len + 1 ..][0..rel_path.len], rel_path);
                break :blk join_buf[0 .. rule.anc_to_root.len + 1 + rel_path.len];
            }
            break :blk alloc.print("{s}/{s}", .{ rule.anc_to_root, rel_path }) catch continue;
        } else if (rule.scope_prefix.len == 0)
            rel_path
        else if (std.mem.startsWith(u8, rel_path, rule.scope_prefix) and
            rel_path.len > rule.scope_prefix.len and
            rel_path[rule.scope_prefix.len] == '/')
            rel_path[rule.scope_prefix.len + 1 ..]
        else
            continue;

        const matched = if (rule.anchored) blk: {
            if (std.mem.indexOfScalar(u8, rule.pattern, '/') == null) {
                if (std.mem.indexOfScalar(u8, sub_rel, '/') != null) break :blk false;
                break :blk matchGlobSegment(rule.pattern, sub_rel);
            }
            break :blk matchGlobNoBraces(alloc, rule.pattern, sub_rel);
        } else matchGlobSegment(rule.pattern, name);

        if (matched) ignored = !rule.negated;
    }
    return ignored;
}

fn loadAncestorIgnoreRules(
    io: std.Io,
    scratch: std.mem.Allocator,
    rule_alloc: std.mem.Allocator,
    root_dir: std.Io.Dir,
    root_abs: []const u8,
    out_rules: *std.ArrayList(IgnoreRule),
    ignore_truncated: ?*bool,
) void {
    // Do not leak unrelated parent repository rules when the search root itself is a repository root.
    if (root_dir.access(io, ".git", .{})) |_| {
        return;
    } else |_| {}

    const AncestorEntry = struct {
        dir_abs: []const u8,
        anc_to_root: []const u8,
    };
    var ancestors: std.ArrayList(AncestorEntry) = .empty;
    defer ancestors.deinit(scratch);

    var cur: []const u8 = root_abs;
    while (true) {
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const suffix_raw = root_abs[parent.len..];
        const anc_to_root = std.mem.trimStart(u8, suffix_raw, "/");
        ancestors.append(scratch, .{ .dir_abs = parent, .anc_to_root = anc_to_root }) catch {
            if (ignore_truncated) |tr| tr.* = true;
            break;
        };
        var pdir = std.Io.Dir.openDirAbsolute(io, parent, .{}) catch |err| {
            if (err != error.FileNotFound) {
                if (ignore_truncated) |tr| tr.* = true;
            }
            break;
        };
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
        const anc = ancestors.items[idx];
        var d = std.Io.Dir.openDirAbsolute(io, anc.dir_abs, .{}) catch |err| {
            if (err != error.FileNotFound) {
                if (ignore_truncated) |tr| tr.* = true;
            }
            continue;
        };
        defer d.close(io);
        parseIgnoreFileInto(io, rule_alloc, d, ".gitignore", anc.anc_to_root, "", out_rules, ignore_truncated);
        parseIgnoreFileInto(io, rule_alloc, d, ".ignore", anc.anc_to_root, "", out_rules, ignore_truncated);
    }
}

const WalkChildEntry = struct {
    name_off: u32,
    name_len: u16,
    kind: std.Io.File.Kind,
    is_symlink: bool,

    fn slice(self: WalkChildEntry, names_buf: []const u8) []const u8 {
        return names_buf[self.name_off..][0..self.name_len];
    }
};

const WalkChildrenPack = struct {
    entries: []WalkChildEntry,
    names_buf: []u8,

    fn deinit(self: WalkChildrenPack, backing: std.mem.Allocator) void {
        if (self.entries.len > 0) backing.free(self.entries);
        if (self.names_buf.len > 0) backing.free(self.names_buf);
    }
};

const WalkDirFrame = struct {
    dir: std.Io.Dir,
    is_root: bool,
    rel_prefix: []u8,
    canon_key: []const u8 = "",
    rule_base_len: usize,
    children: WalkChildrenPack,
    next_idx: usize = 0,

    fn deinit(self: *WalkDirFrame, io: std.Io, backing: std.mem.Allocator, rules: *std.ArrayList(IgnoreRule)) void {
        while (rules.items.len > self.rule_base_len) {
            const r = rules.pop().?;
            freeIgnoreRule(backing, r);
        }
        self.children.deinit(backing);
        if (self.rel_prefix.len > 0) backing.free(self.rel_prefix);
        if (!self.is_root) self.dir.close(io);
    }
};

fn buildWalkFrameChildren(
    io: std.Io,
    backing: std.mem.Allocator,
    scratch: std.mem.Allocator,
    d: std.Io.Dir,
    boundary_root: []const u8,
    cancel_sched: ?*Scheduler,
    cancel_slot: ToolSlot,
) !WalkChildrenPack {
    var list: std.ArrayList(WalkChildEntry) = .empty;
    defer list.deinit(backing);
    var names: std.ArrayList(u8) = .empty;
    errdefer names.deinit(backing);
    try list.ensureTotalCapacity(backing, 64);
    try names.ensureTotalCapacity(backing, 1024);

    var it = d.iterate();
    var entry_idx: usize = 0;
    while (try it.next(io)) |entry| : (entry_idx += 1) {
        if ((entry_idx & 0xff) == 0) {
            if (cancel_sched) |cs| {
                if (isSlotCancelled(cs, cancel_slot)) return error.ToolCancelled;
            }
        }
        var kind = entry.kind;
        var is_symlink = false;
        if (kind == .sym_link) {
            is_symlink = true;
            const real_target_z = d.realPathFileAlloc(io, entry.name, scratch) catch continue;
            if (!pathHasWorkspacePrefix(real_target_z, boundary_root)) continue;
            const st = d.statFile(io, entry.name, .{ .follow_symlinks = true }) catch continue;
            kind = st.kind;
        }
        if (kind != .directory and kind != .file) continue;
        if (entry.name.len > std.math.maxInt(u16) or names.items.len > std.math.maxInt(u32)) return error.NameTooLong;
        const off: u32 = @intCast(names.items.len);
        try names.appendSlice(backing, entry.name);
        try list.append(backing, .{
            .name_off = off,
            .name_len = @intCast(entry.name.len),
            .kind = kind,
            .is_symlink = is_symlink,
        });
    }
    const raw_names = names.items;
    // Sort matching full-path lexicographical order (`dir/` vs `file` puts `a-b` < `a/b` < `a_b`).
    std.mem.sort(WalkChildEntry, list.items, raw_names, struct {
        fn lt(nb: []const u8, a: WalkChildEntry, b: WalkChildEntry) bool {
            const an = a.slice(nb);
            const bn = b.slice(nb);
            const min_len = @min(an.len, bn.len);
            const cmp = std.mem.order(u8, an[0..min_len], bn[0..min_len]);
            if (cmp != .eq) return cmp == .lt;
            if (an.len == bn.len) return false;
            const a_ext: u8 = if (an.len == min_len) (if (a.kind == .directory) '/' else 0) else an[min_len];
            const b_ext: u8 = if (bn.len == min_len) (if (b.kind == .directory) '/' else 0) else bn[min_len];
            return a_ext < b_ext;
        }
    }.lt);
    const entries_owned = try list.toOwnedSlice(backing);
    errdefer if (entries_owned.len > 0) backing.free(entries_owned);
    const names_owned = try names.toOwnedSlice(backing);
    return .{ .entries = entries_owned, .names_buf = names_owned };
}

fn verifyPinnedWorkspaceNode(io: std.Io, ws_root: []const u8, expected_ws_id: ?WorkspaceNodeId) !void {
    if (comptime builtin.os.tag == .windows) return;
    const ew = expected_ws_id orelse return;
    var ws_dir = std.Io.Dir.cwd().openDir(io, ws_root, .{ .follow_symlinks = false }) catch return error.WorkspaceContainmentViolation;
    defer ws_dir.close(io);
    const cur_id = statFdIdentity(ws_dir.handle) catch return error.WorkspaceContainmentViolation;
    if (!cur_id.isDir() or cur_id.dev != ew.dev or cur_id.ino != ew.inode) {
        return error.WorkspaceContainmentViolation;
    }
}

fn walkStreamingFiles(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir_backing: std.mem.Allocator,
    ws_root_opt: ?[]const u8,
    expected_ws_id: ?WorkspaceNodeId,
    root_open_path: []const u8,
    ignore_truncated: ?*bool,
    cancel_sched: ?*Scheduler,
    cancel_slot: ToolSlot,
    ctx: anytype,
    comptime onFile: fn (ctx: @TypeOf(ctx), parent_dir: std.Io.Dir, entry_name: []const u8, rel_path: []const u8, is_symlink: bool) anyerror!bool,
) !void {
    if (cancel_sched) |cs| {
        if (isSlotCancelled(cs, cancel_slot)) return error.ToolCancelled;
    }
    if (ws_root_opt) |ws| {
        try verifyPinnedWorkspaceNode(io, ws, expected_ws_id);
    }
    var root_dir = try std.Io.Dir.cwd().openDir(io, root_open_path, .{ .iterate = true });
    defer root_dir.close(io);

    var visited_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var vit = visited_dirs.keyIterator();
        while (vit.next()) |kp| dir_backing.free(kp.*);
        visited_dirs.deinit(dir_backing);
    }

    var rules: std.ArrayList(IgnoreRule) = .empty;
    defer {
        for (rules.items) |r| freeIgnoreRule(dir_backing, r);
        rules.deinit(dir_backing);
    }

    var root_real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_real_len = try root_dir.realPath(io, &root_real_buf);
    const root_real_z = try alloc.dupe(u8, root_real_buf[0..root_real_len]);
    const boundary_root: []const u8 = if (ws_root_opt) |ws| blk: {
        const ws_real_z = std.Io.Dir.cwd().realPathFileAlloc(io, ws, alloc) catch {
            return error.WorkspaceContainmentViolation;
        };
        if (!pathHasWorkspacePrefix(root_real_z, ws_real_z)) {
            return error.WorkspaceContainmentViolation;
        }
        break :blk ws_real_z;
    } else root_real_z;

    try visited_dirs.ensureUnusedCapacity(dir_backing, 1);
    const root_vkey = try dir_backing.dupe(u8, root_real_z);
    visited_dirs.putAssumeCapacityNoClobber(root_vkey, {});
    loadAncestorIgnoreRules(io, alloc, dir_backing, root_dir, root_real_z, &rules, ignore_truncated);

    var stack: std.ArrayList(WalkDirFrame) = .empty;
    defer {
        var i = stack.items.len;
        while (i > 0) {
            i -= 1;
            stack.items[i].deinit(io, dir_backing, &rules);
        }
        stack.deinit(dir_backing);
    }

    {
        const root_rule_base = rules.items.len;
        parseIgnoreFileInto(io, dir_backing, root_dir, ".gitignore", "", "", &rules, ignore_truncated);
        parseIgnoreFileInto(io, dir_backing, root_dir, ".ignore", "", "", &rules, ignore_truncated);
        const root_children = try buildWalkFrameChildren(io, dir_backing, alloc, root_dir, boundary_root, cancel_sched, cancel_slot);
        errdefer root_children.deinit(dir_backing);
        try stack.append(dir_backing, .{
            .dir = root_dir,
            .is_root = true,
            .rel_prefix = "",
            .canon_key = root_vkey,
            .rule_base_len = root_rule_base,
            .children = root_children,
        });
    }

    var match_arena: std.heap.ArenaAllocator = .init(dir_backing);
    defer match_arena.deinit();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;

    while (stack.items.len > 0) {
        if (cancel_sched) |cs| {
            if (isSlotCancelled(cs, cancel_slot)) return error.ToolCancelled;
        }
        const top_idx = stack.items.len - 1;
        const frame = &stack.items[top_idx];
        if (frame.next_idx >= frame.children.entries.len) {
            var done_frame = stack.pop().?;
            if (done_frame.canon_key.len > 0) {
                if (visited_dirs.fetchRemove(done_frame.canon_key)) |kv| {
                    dir_backing.free(kv.key);
                }
            }
            done_frame.deinit(io, dir_backing, &rules);
            continue;
        }

        const entry = frame.children.entries[frame.next_idx];
        const entry_name = entry.slice(frame.children.names_buf);
        frame.next_idx += 1;

        _ = match_arena.reset(.retain_capacity);
        const m_alloc = match_arena.allocator();

        const rel_path: []const u8 = if (frame.rel_prefix.len == 0)
            entry_name
        else if (frame.rel_prefix.len + 1 + entry_name.len <= rel_buf.len) blk: {
            @memcpy(rel_buf[0..frame.rel_prefix.len], frame.rel_prefix);
            rel_buf[frame.rel_prefix.len] = '/';
            @memcpy(rel_buf[frame.rel_prefix.len + 1 ..][0..entry_name.len], entry_name);
            break :blk rel_buf[0 .. frame.rel_prefix.len + 1 + entry_name.len];
        } else try m_alloc.print("{s}/{s}", .{ frame.rel_prefix, entry_name });

        if (entry.kind == .directory) {
            if (shouldSkipVcsOrCacheDir(entry_name)) continue;
            if (isDefaultBuildOutputDir(entry_name) and !hasNegationRuleForDir(m_alloc, rules.items, entry_name, rel_path)) continue;
            if (isIgnoredByRules(m_alloc, rules.items, rel_path, entry_name, true)) continue;

            var sub_dir = frame.dir.openDir(io, entry_name, .{ .iterate = true }) catch continue;
            var sub_owned = true;
            defer if (sub_owned) sub_dir.close(io);

            var sub_real_buf: [std.fs.max_path_bytes]u8 = undefined;
            const sub_real_len = sub_dir.realPath(io, &sub_real_buf) catch continue;
            const sub_real = sub_real_buf[0..sub_real_len];
            if (!pathHasWorkspacePrefix(sub_real, boundary_root)) continue;

            if (visited_dirs.contains(sub_real)) continue;
            try visited_dirs.ensureUnusedCapacity(dir_backing, 1);
            const staged_vkey: ?[]u8 = try dir_backing.dupe(u8, sub_real);
            var staged_vkey_var = staged_vkey;
            errdefer if (staged_vkey_var) |vk| dir_backing.free(vk);

            const child_prefix = try dir_backing.dupe(u8, rel_path);
            errdefer dir_backing.free(child_prefix);

            const child_rule_base = rules.items.len;
            parseIgnoreFileInto(io, dir_backing, sub_dir, ".gitignore", "", child_prefix, &rules, ignore_truncated);
            parseIgnoreFileInto(io, dir_backing, sub_dir, ".ignore", "", child_prefix, &rules, ignore_truncated);
            const child_children = buildWalkFrameChildren(io, dir_backing, m_alloc, sub_dir, boundary_root, cancel_sched, cancel_slot) catch |err| switch (err) {
                error.ToolCancelled, error.OutOfMemory => return err,
                else => return err,
            };
            errdefer child_children.deinit(dir_backing);
            try stack.ensureUnusedCapacity(dir_backing, 1);
            var active_canon: []const u8 = "";
            if (staged_vkey_var) |vk| {
                visited_dirs.putAssumeCapacityNoClobber(vk, {});
                active_canon = vk;
                staged_vkey_var = null;
            }
            stack.appendAssumeCapacity(.{
                .dir = sub_dir,
                .is_root = false,
                .rel_prefix = child_prefix,
                .canon_key = active_canon,
                .rule_base_len = child_rule_base,
                .children = child_children,
            });
            sub_owned = false;
        } else if (entry.kind == .file) {
            if (isIgnoredByRules(m_alloc, rules.items, rel_path, entry_name, false)) continue;
            if (entry.is_symlink) {
                const target_real = frame.dir.realPathFileAlloc(io, entry_name, m_alloc) catch continue;
                if (!pathHasWorkspacePrefix(target_real, boundary_root)) continue;
            }
            const keep_going = try onFile(ctx, frame.dir, entry_name, rel_path, entry.is_symlink);
            if (!keep_going) return;
        }
    }
}

fn executeFind(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var parsed = switch (parseArgsObj(scratch, self.l2, slot, call)) {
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
    const root_open = try resolveToolPathAlloc(scratch, ws_root, root);
    const root_st = std.Io.Dir.cwd().statFile(self.io, root_open, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Path not found: {s}", .{ root, @errorName(err) });
    };
    if (root_st.kind != .directory) {
        return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Not a directory.", .{root});
    }

    const compiled = CompiledGlob.compile(scratch, pattern) catch |err| switch (err) {
        error.GlobPatternTooComplex => return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Glob pattern brace nesting exceeds depth limit (8).", .{root}),
        else => return err,
    };

    const FindCtx = struct {
        alloc: std.mem.Allocator,
        compiled: CompiledGlob,
        matches: std.ArrayList([]const u8) = .empty,
        max_keep: usize,
        has_more: bool = false,

        fn onFile(c: *@This(), _: std.Io.Dir, _: []const u8, rel_path: []const u8, _: bool) !bool {
            if (c.compiled.matches(c.alloc, rel_path)) {
                if (c.matches.items.len >= c.max_keep) {
                    c.has_more = true;
                    return false;
                }
                try c.matches.append(c.alloc, try c.alloc.dupe(u8, rel_path));
            }
            return true;
        }
    };

    const pinned_ws_id = if (ws_root) |wr| self.jobs.getWorkspaceIdentityFor(wr) else null;
    var ignore_truncated = false;
    var fctx: FindCtx = .{ .alloc = scratch, .compiled = compiled, .max_keep = max_res };
    walkStreamingFiles(self.io, scratch, self.jobs.l0, ws_root, pinned_ws_id, root_open, &ignore_truncated, self, slot, &fctx, FindCtx.onFile) catch |err| switch (err) {
        error.ToolCancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled during find.", .{}),
        error.WorkspaceContainmentViolation => return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] Path escapes workspace root.", .{root}),
        else => return makeError(self.l2, slot, call, "[FIND_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) }),
    };

    if (fctx.matches.items.len == 0) {
        if (ignore_truncated or compiled.exhausted) {
            var res = try makeOk(self.l2, slot, call, "(no matches)\n[Warning: glob brace expansion or .gitignore/.ignore rules exceeded limit and were truncated]\n");
            res.output_truncated = true;
            return res;
        }
        return makeOk(self.l2, slot, call, "(no matches)\n");
    }

    var out: std.Io.Writer.Allocating = .init(scratch);
    var count: usize = 0;
    var limit_reached = fctx.has_more;
    var bytes_truncated = false;
    const max_bytes: usize = 50 * 1024;

    for (fctx.matches.items) |mpath| {
        if (count >= max_res) {
            limit_reached = true;
            break;
        }
        const clean_mpath = try sanitizeUtf8Alloc(scratch, mpath);
        const needed = clean_mpath.len + 1;
        if (out.written().len == 0 and needed > max_bytes) {
            const clipped = utf8TruncatePrefix(clean_mpath, max_bytes -| 1);
            try out.writer.writeAll(clipped);
            try out.writer.writeByte('\n');
            count += 1;
            bytes_truncated = true;
            break;
        }
        if (out.written().len > 0 and out.written().len + needed > max_bytes) {
            bytes_truncated = true;
            break;
        }
        try out.writer.writeAll(clean_mpath);
        try out.writer.writeByte('\n');
        count += 1;
    }

    if (limit_reached or bytes_truncated or ignore_truncated or compiled.exhausted) {
        var fbuf: [320]u8 = undefined;
        while (true) {
            var fw = std.Io.Writer.fixed(&fbuf);
            if (limit_reached) {
                try fw.print("[Truncated at {d} results; narrow 'path' or 'pattern']\n", .{max_res});
            } else if (bytes_truncated) {
                try fw.print("[Truncated at 50KB limit ({d} of {d} matches shown); narrow 'path' or 'pattern']\n", .{ count, fctx.matches.items.len });
            }
            if (ignore_truncated or compiled.exhausted) {
                try fw.writeAll("[Warning: glob brace expansion or .gitignore/.ignore rules exceeded limit and were truncated]\n");
            }
            const footer = fw.buffered();
            if (out.written().len + footer.len <= max_bytes) {
                try out.writer.writeAll(footer);
                break;
            }
            if (count > 1) {
                const cur = out.written();
                const search_end = if (cur.len > 0 and cur[cur.len - 1] == '\n') cur.len - 1 else cur.len;
                const prev_nl = std.mem.lastIndexOfScalar(u8, cur[0..search_end], '\n');
                out.writer.end = if (prev_nl) |nl| nl + 1 else 0;
                count -= 1;
                limit_reached = false;
                bytes_truncated = true;
            } else {
                const clip_cap = max_bytes -| (footer.len + 1);
                const clipped = utf8TruncatePrefix(out.written(), clip_cap);
                out.writer.end = clipped.len;
                try out.writer.writeByte('\n');
                try out.writer.writeAll(footer);
                limit_reached = false;
                bytes_truncated = true;
                break;
            }
        }
    }
    var res = try makeOk(self.l2, slot, call, try self.l2.dupe(u8, out.written()));
    res.output_truncated = limit_reached or bytes_truncated or ignore_truncated or compiled.exhausted;
    return res;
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
    const CpRange = struct { lo: u21, hi: u21 };
    const State = union(enum) {
        match,
        split: struct { a: u16, b: u16 },
        cp: struct { val: u21, next: u16 },
        any: u16,
        class: struct { ascii_bits: [2]u64, ranges: []const CpRange, negated: bool, next: u16 },
        anchor_start: u16,
        anchor_end: u16,
        word_boundary: struct { negated: bool, next: u16 },
    };

    states: []State,
    start: u16,
    ignore_case: bool,
    anchored_start: bool,
    prefilter: []const u8 = "",

    const Frag = struct {
        start: u16,
        outs: std.ArrayList(u16),
        req_lit: []const u8 = "",
        is_exact_lit: bool = false,
    };

    fn asciiLowerCp(c: u21) u21 {
        return if (c >= 'A' and c <= 'Z') c + 32 else c;
    }

    fn decodeUtf8Step(slice: []const u8) struct { cp: u21, len: usize } {
        const b0 = slice[0];
        if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
        const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xFFFD, .len = 1 };
        if (seq_len > slice.len) return .{ .cp = 0xFFFD, .len = 1 };
        const cp = std.unicode.utf8Decode(slice[0..seq_len]) catch return .{ .cp = 0xFFFD, .len = 1 };
        return .{ .cp = cp, .len = seq_len };
    }

    fn matchesClass(cl: anytype, cp: u21) bool {
        if (cl.negated and cp == '\n') return false;
        const in_set = if (cp < 128) blk: {
            const b: u8 = @intCast(cp);
            break :blk (cl.ascii_bits[b >> 6] & (@as(u64, 1) << @as(u6, @intCast(b & 63)))) != 0;
        } else blk: {
            var hit = false;
            for (cl.ranges) |r| {
                if (cp >= r.lo and cp <= r.hi) {
                    hit = true;
                    break;
                }
            }
            break :blk hit;
        };
        return if (cl.negated) !in_set else in_set;
    }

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
                .cp => |*ch| ch.next = target,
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

        fn setAsciiBit(bits: *[2]u64, b: u8) void {
            bits[b >> 6] |= (@as(u64, 1) << @as(u6, @intCast(b & 63)));
        }

        fn setClassCp(
            alloc: std.mem.Allocator,
            bits: *[2]u64,
            ranges: *std.ArrayList(CpRange),
            cp: u21,
            ignore_case: bool,
        ) !void {
            if (cp < 128) {
                const b: u8 = @intCast(cp);
                setAsciiBit(bits, b);
                if (ignore_case) {
                    if (b >= 'a' and b <= 'z') setAsciiBit(bits, b - 32);
                    if (b >= 'A' and b <= 'Z') setAsciiBit(bits, b + 32);
                }
            } else {
                try ranges.append(alloc, .{ .lo = cp, .hi = cp });
            }
        }

        fn addShorthand(
            alloc: std.mem.Allocator,
            bits: *[2]u64,
            ranges: *std.ArrayList(CpRange),
            esc: u8,
        ) !bool {
            var tmp: [2]u64 = @splat(0);
            var neg = false;
            switch (esc) {
                'd', 'D' => {
                    for ('0'..'9' + 1) |c| setAsciiBit(&tmp, @intCast(c));
                    neg = (esc == 'D');
                },
                'w', 'W' => {
                    for ('0'..'9' + 1) |c| setAsciiBit(&tmp, @intCast(c));
                    for ('a'..'z' + 1) |c| setAsciiBit(&tmp, @intCast(c));
                    for ('A'..'Z' + 1) |c| setAsciiBit(&tmp, @intCast(c));
                    setAsciiBit(&tmp, '_');
                    neg = (esc == 'W');
                },
                's', 'S' => {
                    for ([_]u8{ ' ', '\t', '\r', '\n', 0x0b, 0x0c }) |c| setAsciiBit(&tmp, c);
                    neg = (esc == 'S');
                },
                else => return false,
            }
            if (neg) {
                bits[0] |= ~tmp[0];
                bits[1] |= ~tmp[1];
                try ranges.append(alloc, .{ .lo = 0x80, .hi = 0x10FFFF });
            } else {
                bits[0] |= tmp[0];
                bits[1] |= tmp[1];
            }
            return true;
        }

        fn parseHexByte(self: *Compiler) !u8 {
            if (self.pos + 2 > self.pat.len) return error.InvalidRegex;
            const b = std.fmt.parseInt(u8, self.pat[self.pos .. self.pos + 2], 16) catch return error.InvalidRegex;
            self.pos += 2;
            return b;
        }

        fn parseClassCp(self: *Compiler) !u21 {
            if (self.pos >= self.pat.len) return error.InvalidRegex;
            if (self.pat[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos >= self.pat.len) return error.InvalidRegex;
                const esc = self.pat[self.pos];
                self.pos += 1;
                if (esc >= '1' and esc <= '9') return error.UnsupportedRegexFeature;
                if (esc == '0') return error.InvalidRegex;
                return switch (esc) {
                    't' => '\t',
                    'n' => '\n',
                    'r' => '\r',
                    'x' => @intCast(try self.parseHexByte()),
                    else => blk: {
                        if ((esc >= 'a' and esc <= 'z') or (esc >= 'A' and esc <= 'Z')) return error.InvalidRegex;
                        self.pos -= 1;
                        const step = decodeUtf8Step(self.pat[self.pos..]);
                        self.pos += step.len;
                        break :blk step.cp;
                    },
                };
            }
            const step = decodeUtf8Step(self.pat[self.pos..]);
            self.pos += step.len;
            return step.cp;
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
                lhs.req_lit = "";
                lhs.is_exact_lit = false;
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
                    if (prev.is_exact_lit and next.is_exact_lit) {
                        prev.req_lit = try std.mem.concat(self.alloc, u8, &.{ prev.req_lit, next.req_lit });
                    } else {
                        prev.is_exact_lit = false;
                        if (next.req_lit.len > prev.req_lit.len) {
                            prev.req_lit = next.req_lit;
                        }
                    }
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
            var max_val: ?usize = null;
            var has_comma = false;
            var max_start = p;
            if (p < self.pat.len and self.pat[p] == ',') {
                has_comma = true;
                p += 1;
                max_start = p;
                while (p < self.pat.len and self.pat[p] >= '0' and self.pat[p] <= '9') : (p += 1) {}
            }
            if (p >= self.pat.len or self.pat[p] != '}') {
                self.pos = save;
                return null;
            }
            const min_val = std.fmt.parseInt(usize, self.pat[min_start..if (has_comma) max_start - 1 else p], 10) catch return error.InvalidRegex;
            if (has_comma) {
                if (p == max_start) {
                    max_val = null;
                } else {
                    max_val = std.fmt.parseInt(usize, self.pat[max_start..p], 10) catch return error.InvalidRegex;
                    if (max_val.? < min_val) return error.InvalidRegex;
                }
            } else {
                max_val = min_val;
            }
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
                            frag.req_lit = "";
                            frag.is_exact_lit = false;
                            return frag;
                        },
                        '*' => {
                            const sid = try self.addState(.{ .split = .{ .a = frag.start, .b = std.math.maxInt(u16) } });
                            self.patchList(&frag.outs, sid);
                            frag.outs.clearRetainingCapacity();
                            try frag.outs.append(self.alloc, sid);
                            frag.start = sid;
                            frag.req_lit = "";
                            frag.is_exact_lit = false;
                            return frag;
                        },
                        '+' => {
                            const sid = try self.addState(.{ .split = .{ .a = frag.start, .b = std.math.maxInt(u16) } });
                            self.patchList(&frag.outs, sid);
                            frag.outs.clearRetainingCapacity();
                            try frag.outs.append(self.alloc, sid);
                            frag.is_exact_lit = false;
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
                    const min_req_lit = if (bounds.min > 0) frag.req_lit else "";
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
                    var out_frag = acc orelse try self.emptyFrag();
                    out_frag.req_lit = min_req_lit;
                    out_frag.is_exact_lit = false;
                    return out_frag;
                }
            }
            return frag;
        }

        fn parseCharClass(self: *Compiler) !Frag {
            self.pos += 1; // skip '['
            var ascii_bits: [2]u64 = @splat(0);
            var ranges: std.ArrayList(CpRange) = .empty;
            var negated = false;
            if (self.pos < self.pat.len and self.pat[self.pos] == '^') {
                negated = true;
                self.pos += 1;
            }
            var first = true;
            while (self.pos < self.pat.len) {
                if (self.pat[self.pos] == ']' and !first) {
                    self.pos += 1;
                    const sid = try self.addState(.{ .class = .{
                        .ascii_bits = ascii_bits,
                        .ranges = try ranges.toOwnedSlice(self.alloc),
                        .negated = negated,
                        .next = std.math.maxInt(u16),
                    } });
                    var outs: std.ArrayList(u16) = .empty;
                    try outs.append(self.alloc, sid);
                    return .{ .start = sid, .outs = outs };
                }
                first = false;
                if (self.pat[self.pos] == '\\' and self.pos + 1 < self.pat.len) {
                    const next_esc = self.pat[self.pos + 1];
                    if (next_esc == 'd' or next_esc == 'D' or next_esc == 'w' or next_esc == 'W' or next_esc == 's' or next_esc == 'S') {
                        self.pos += 2;
                        _ = try addShorthand(self.alloc, &ascii_bits, &ranges, next_esc);
                        continue;
                    }
                }
                const cp1 = try self.parseClassCp();
                if (self.pos + 1 < self.pat.len and self.pat[self.pos] == '-' and self.pat[self.pos + 1] != ']') {
                    self.pos += 1; // skip '-'
                    const cp2 = try self.parseClassCp();
                    if (cp1 > cp2) return error.InvalidRegex;
                    if (cp2 < 128) {
                        var ch: u21 = cp1;
                        while (ch <= cp2) : (ch += 1) {
                            try setClassCp(self.alloc, &ascii_bits, &ranges, ch, self.ignore_case);
                        }
                    } else if (cp1 < 128) {
                        var ch: u21 = cp1;
                        while (ch < 128) : (ch += 1) {
                            try setClassCp(self.alloc, &ascii_bits, &ranges, ch, self.ignore_case);
                        }
                        try ranges.append(self.alloc, .{ .lo = 128, .hi = cp2 });
                    } else {
                        try ranges.append(self.alloc, .{ .lo = cp1, .hi = cp2 });
                    }
                } else {
                    try setClassCp(self.alloc, &ascii_bits, &ranges, cp1, self.ignore_case);
                }
            }
            return error.InvalidRegex;
        }

        fn makeCpFrag(self: *Compiler, cp_val: u21, lit_bytes: []const u8) !Frag {
            const norm_cp = if (self.ignore_case) asciiLowerCp(cp_val) else cp_val;
            const sid = try self.addState(.{ .cp = .{ .val = norm_cp, .next = std.math.maxInt(u16) } });
            var outs: std.ArrayList(u16) = .empty;
            try outs.append(self.alloc, sid);
            const can_prefilter = (!self.ignore_case or cp_val < 128) and lit_bytes.len > 0;
            return .{
                .start = sid,
                .outs = outs,
                .req_lit = if (can_prefilter) lit_bytes else "",
                .is_exact_lit = can_prefilter,
            };
        }

        fn parseAtom(self: *Compiler) anyerror!Frag {
            if (self.pos >= self.pat.len) return error.InvalidRegex;
            const c = self.pat[self.pos];
            switch (c) {
                '*', '+', '?' => return error.InvalidRegex,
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
                    if (esc >= '1' and esc <= '9') return error.UnsupportedRegexFeature;
                    if (esc == '0') return error.InvalidRegex;
                    if (esc == 'b' or esc == 'B') {
                        self.pos += 1;
                        const sid = try self.addState(.{ .word_boundary = .{ .negated = esc == 'B', .next = std.math.maxInt(u16) } });
                        var outs: std.ArrayList(u16) = .empty;
                        try outs.append(self.alloc, sid);
                        return .{ .start = sid, .outs = outs };
                    }
                    if (esc == 'd' or esc == 'D' or esc == 'w' or esc == 'W' or esc == 's' or esc == 'S') {
                        self.pos += 1;
                        var ascii_bits: [2]u64 = @splat(0);
                        var ranges: std.ArrayList(CpRange) = .empty;
                        _ = try addShorthand(self.alloc, &ascii_bits, &ranges, esc);
                        const sid = try self.addState(.{ .class = .{
                            .ascii_bits = ascii_bits,
                            .ranges = try ranges.toOwnedSlice(self.alloc),
                            .negated = false,
                            .next = std.math.maxInt(u16),
                        } });
                        var outs: std.ArrayList(u16) = .empty;
                        try outs.append(self.alloc, sid);
                        return .{ .start = sid, .outs = outs };
                    }
                    if (esc == 't' or esc == 'n' or esc == 'r') {
                        self.pos += 1;
                        const lit: u8 = switch (esc) {
                            't' => '\t',
                            'n' => '\n',
                            'r' => '\r',
                            else => unreachable,
                        };
                        const lit_s = try self.alloc.dupe(u8, &.{lit});
                        return self.makeCpFrag(lit, lit_s);
                    }
                    if (esc == 'x') {
                        self.pos += 1;
                        const hx = try self.parseHexByte();
                        const lit_s: []const u8 = if (hx < 0x80) try self.alloc.dupe(u8, &.{hx}) else "";
                        return self.makeCpFrag(hx, lit_s);
                    }
                    if ((esc >= 'a' and esc <= 'z') or (esc >= 'A' and esc <= 'Z')) return error.InvalidRegex;
                    const lit_start = self.pos;
                    const step = decodeUtf8Step(self.pat[self.pos..]);
                    self.pos += step.len;
                    return self.makeCpFrag(step.cp, self.pat[lit_start..self.pos]);
                },
                else => {
                    const lit_start = self.pos;
                    const step = decodeUtf8Step(self.pat[self.pos..]);
                    self.pos += step.len;
                    return self.makeCpFrag(step.cp, self.pat[lit_start..self.pos]);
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
            .prefilter = frag.req_lit,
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
        allow_end_anchor: bool,
        next_byte_after_end: ?u8,
        list: *std.ArrayList(u16),
        scratch: *Scratch,
        matched: *bool,
    ) !void {
        if (scratch.visited[sid] == scratch.gen) return;
        scratch.visited[sid] = scratch.gen;
        switch (self.states[sid]) {
            .match => matched.* = true,
            .split => |sp| {
                try self.addStateEps(alloc, sp.a, pos, line, allow_end_anchor, next_byte_after_end, list, scratch, matched);
                try self.addStateEps(alloc, sp.b, pos, line, allow_end_anchor, next_byte_after_end, list, scratch, matched);
            },
            .anchor_start => |nx| {
                if (pos == 0) try self.addStateEps(alloc, nx, pos, line, allow_end_anchor, next_byte_after_end, list, scratch, matched);
            },
            .anchor_end => |nx| {
                if (pos == line.len and allow_end_anchor) try self.addStateEps(alloc, nx, pos, line, allow_end_anchor, next_byte_after_end, list, scratch, matched);
            },
            .word_boundary => |wb| {
                const prev_w = if (pos > 0) isWordByte(line[pos - 1]) else false;
                const curr_w = if (pos < line.len)
                    isWordByte(line[pos])
                else if (!allow_end_anchor and next_byte_after_end != null)
                    isWordByte(next_byte_after_end.?)
                else
                    false;
                const at_boundary = (prev_w != curr_w);
                if (at_boundary != wb.negated) {
                    try self.addStateEps(alloc, wb.next, pos, line, allow_end_anchor, next_byte_after_end, list, scratch, matched);
                }
            },
            .cp, .any, .class => try list.append(alloc, sid),
        }
    }

    const CancelCheck = struct {
        sched: *Scheduler,
        slot: ToolSlot,
    };

    fn matches(self: *const RegexNfa, alloc: std.mem.Allocator, line: []const u8, scratch: *Scratch, allow_end_anchor: bool, next_byte_after_end: ?u8, cancel: ?CancelCheck) !bool {
        if (self.prefilter.len > 0 and !containsLiteralFast(line, self.prefilter, self.ignore_case)) {
            return false;
        }
        scratch.curr.clearRetainingCapacity();
        scratch.gen +%= 1;
        if (scratch.gen == 0) {
            @memset(scratch.visited, 0);
            scratch.gen = 1;
        }
        var matched = false;
        try self.addStateEps(alloc, self.start, 0, line, allow_end_anchor, next_byte_after_end, &scratch.curr, scratch, &matched);
        if (matched) return true;

        var pos: usize = 0;
        var iters: usize = 0;
        while (pos < line.len) {
            iters += 1;
            if ((iters & 4095) == 0) {
                if (cancel) |c| {
                    if (isSlotCancelled(c.sched, c.slot)) return error.ToolCancelled;
                }
            }
            const step = decodeUtf8Step(line[pos..]);
            const next_pos = pos + step.len;
            const cmp_cp = if (self.ignore_case) asciiLowerCp(step.cp) else step.cp;

            scratch.next.clearRetainingCapacity();
            scratch.gen +%= 1;
            if (scratch.gen == 0) {
                @memset(scratch.visited, 0);
                scratch.gen = 1;
            }
            for (scratch.curr.items) |sid| {
                switch (self.states[sid]) {
                    .cp => |ch| {
                        if (cmp_cp == ch.val) {
                            try self.addStateEps(alloc, ch.next, next_pos, line, allow_end_anchor, next_byte_after_end, &scratch.next, scratch, &matched);
                        }
                    },
                    .any => |nx| {
                        if (step.cp != '\n') {
                            try self.addStateEps(alloc, nx, next_pos, line, allow_end_anchor, next_byte_after_end, &scratch.next, scratch, &matched);
                        }
                    },
                    .class => |cl| {
                        if (matchesClass(cl, step.cp)) {
                            try self.addStateEps(alloc, cl.next, next_pos, line, allow_end_anchor, next_byte_after_end, &scratch.next, scratch, &matched);
                        }
                    },
                    else => {},
                }
            }
            if (!self.anchored_start) {
                try self.addStateEps(alloc, self.start, next_pos, line, allow_end_anchor, next_byte_after_end, &scratch.next, scratch, &matched);
            }
            if (matched) return true;
            std.mem.swap(std.ArrayList(u16), &scratch.curr, &scratch.next);
            if (self.anchored_start and scratch.curr.items.len == 0) break;
            pos = next_pos;
        }
        return false;
    }
};

const GrepMatcher = union(enum) {
    literal: struct { pat: []const u8, ignore_case: bool },
    regex: struct { nfa: RegexNfa, scratch: RegexNfa.Scratch },

    fn matches(self: *GrepMatcher, alloc: std.mem.Allocator, line: []const u8, allow_end_anchor: bool, next_byte_after_end: ?u8, cancel: ?RegexNfa.CancelCheck) !bool {
        return switch (self.*) {
            .literal => |l| containsLiteralFast(line, l.pat, l.ignore_case),
            .regex => |*r| r.nfa.matches(alloc, line, &r.scratch, allow_end_anchor, next_byte_after_end, cancel),
        };
    }
};

fn writeGrepDisplayLine(writer: *std.Io.Writer, line: []const u8, any_truncated: *bool) !void {
    const max_line_bytes: usize = 500;
    if (line.len <= max_line_bytes) {
        try writeSanitizedUtf8(writer, line);
        return;
    }
    any_truncated.* = true;
    const prefix = utf8TruncatePrefix(line, max_line_bytes);
    try writeSanitizedUtf8(writer, prefix);
    try writer.writeAll("... [truncated]");
}

fn formatGrepDisplayLine(alloc: std.mem.Allocator, line: []const u8, any_truncated: *bool) ![]const u8 {
    const max_line_bytes: usize = 500;
    if (line.len <= max_line_bytes) return sanitizeUtf8Alloc(alloc, line);
    any_truncated.* = true;
    const prefix = utf8TruncatePrefix(line, max_line_bytes);
    const clean = try sanitizeUtf8Alloc(alloc, prefix);
    defer alloc.free(clean);
    return alloc.print("{s}... [truncated]", .{clean});
}

fn verifyOpenedFileInsideBoundary(
    io: std.Io,
    alloc: std.mem.Allocator,
    parent_dir: std.Io.Dir,
    entry_name: []const u8,
    file: std.Io.File,
    boundary_root: []const u8,
) bool {
    if (comptime builtin.os.tag == .windows) return true;
    if (boundary_root.len == 0) return true;
    if (comptime builtin.os.tag == .linux) {
        var fd_path_buf: [64]u8 = undefined;
        const fd_path = std.fmt.bufPrint(&fd_path_buf, "/proc/self/fd/{d}", .{file.handle}) catch return false;
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().readLink(io, fd_path, &link_buf)) |n| {
            return pathHasWorkspacePrefix(link_buf[0..n], boundary_root);
        } else |_| {}
    }
    const real_path = parent_dir.realPathFileAlloc(io, entry_name, alloc) catch return false;
    defer alloc.free(real_path);
    if (!pathHasWorkspacePrefix(real_path, boundary_root)) return false;
    const fid = statFdIdentity(file.handle) catch return false;
    const real_z = alloc.dupeSentinel(u8, real_path, 0) catch return false;
    defer alloc.free(real_z);
    const cwd_fd: std.posix.fd_t = if (comptime builtin.os.tag == .linux) std.os.linux.AT.FDCWD else std.posix.AT.FDCWD;
    const rid = statAtIdentity(cwd_fd, real_z.ptr) catch return false;
    return fid.sameNode(rid);
}

fn executeGrep(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var scratch_arena: std.heap.ArenaAllocator = .init(self.jobs.l0);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var parsed = switch (parseArgsObj(scratch, self.l2, slot, call)) {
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
        const nfa = RegexNfa.compile(scratch, pattern, ignore_case) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR pattern=\"{s}\"] Invalid regex ({s}).", .{ pattern, @errorName(err) });
        };
        const nfa_scratch = try RegexNfa.Scratch.init(scratch, nfa.states.len);
        break :blk .{ .regex = .{ .nfa = nfa, .scratch = nfa_scratch } };
    };

    const ws_root = workspaceRootForCallAlloc(self, call) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
    };
    const root_open = try resolveToolPathAlloc(scratch, ws_root, root);
    const root_st = std.Io.Dir.cwd().statFile(self.io, root_open, .{}) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path not found: {s}", .{ root, @errorName(err) });
    };

    const BeforeRing = struct {
        const max_ctx = 20;
        const Slot = struct { no: usize = 0, was_truncated: bool = false, buf: std.ArrayList(u8) = .empty };
        slots: [max_ctx]Slot = @splat(.{}),
        head: usize = 0,
        len: usize = 0,

        fn deinit(r: *@This(), alloc: std.mem.Allocator) void {
            for (&r.slots) |*sl| sl.buf.deinit(alloc);
        }
        fn clear(r: *@This()) void {
            r.head = 0;
            r.len = 0;
        }
        fn push(r: *@This(), alloc: std.mem.Allocator, cap: usize, no: usize, was_truncated: bool, text: []const u8) !void {
            if (cap == 0) return;
            const capped = @min(cap, max_ctx);
            const idx = (r.head + r.len) % capped;
            if (r.len == capped) {
                r.head = (r.head + 1) % capped;
            } else {
                r.len += 1;
            }
            r.slots[idx].no = no;
            r.slots[idx].was_truncated = was_truncated;
            r.slots[idx].buf.clearRetainingCapacity();
            try r.slots[idx].buf.appendSlice(alloc, text);
        }
        fn get(r: *const @This(), cap: usize, i: usize) struct { no: usize, was_truncated: bool, text: []const u8 } {
            const capped = @min(cap, max_ctx);
            const idx = (r.head + i) % capped;
            return .{ .no = r.slots[idx].no, .was_truncated = r.slots[idx].was_truncated, .text = r.slots[idx].buf.items };
        }
    };

    const GrepState = struct {
        io: std.Io,
        sched: *Scheduler,
        slot: ToolSlot,
        alloc: std.mem.Allocator,
        buf_alloc: std.mem.Allocator,
        matcher: *GrepMatcher,
        compiled_glob: ?CompiledGlob,
        boundary_root: []const u8,
        output_mode: GrepOutputMode,
        context_lines: usize,
        max_res: usize,
        out: std.Io.Writer.Allocating,
        line_buf: std.ArrayList(u8) = .empty,
        sanitized_path_buf: std.ArrayList(u8) = .empty,
        ring: BeforeRing = .{},
        matches: usize = 0,
        limit_reached: bool = false,
        bytes_truncated: bool = false,
        lines_truncated: bool = false,
        partial_long_lines: usize = 0,
        files_matched: usize = 0,

        const max_output_bytes: usize = 50 * 1024;
        const max_line_buf: usize = 16 * 1024 * 1024;

        fn deinit(s: *@This()) void {
            s.line_buf.deinit(s.buf_alloc);
            s.sanitized_path_buf.deinit(s.buf_alloc);
            s.ring.deinit(s.buf_alloc);
        }

        fn pushOutputLine(s: *@This(), text: []const u8) !bool {
            if (s.out.written().len > 0 and s.out.written().len + text.len > max_output_bytes) {
                s.bytes_truncated = true;
                return false;
            }
            try s.out.writer.writeAll(text);
            return true;
        }

        fn scanFile(s: *@This(), file: std.Io.File, display_path: []const u8) !bool {
            s.ring.clear();
            s.line_buf.clearRetainingCapacity();
            var chunk: [64 * 1024]u8 = undefined;

            var line_no: usize = 1;
            var total_read: usize = 0;
            var checked_bin = false;
            var after_rem: usize = 0;
            var last_printed_line: usize = 0;
            var file_matches: usize = 0;
            var stop_file = false;
            var hit_file_limit = false;
            var cur_line_overflowed = false;
            var overflow_only_cr = false;
            var overflow_next_byte: ?u8 = null;
            var literal_overflow_matched = false;
            var overflow_tail: std.ArrayList(u8) = .empty;
            defer overflow_tail.deinit(s.buf_alloc);

            const processLine = struct {
                fn run(
                    gs: anytype,
                    disp_path: []const u8,
                    lno: usize,
                    raw_line: []const u8,
                    overflowed: bool,
                    next_byte_after_cutoff: ?u8,
                    lit_ov_match: bool,
                    after_r: *usize,
                    last_p: *usize,
                    f_matches: *usize,
                    hit_lim: *bool,
                ) !bool {
                    const line = std.mem.trimEnd(u8, raw_line, "\r");
                    const nb_eff: ?u8 = if (overflowed and next_byte_after_cutoff == '\r') null else next_byte_after_cutoff;
                    const is_match = if (lit_ov_match)
                        true
                    else
                        try gs.matcher.matches(gs.alloc, line, !overflowed, nb_eff, .{ .sched = gs.sched, .slot = gs.slot });

                    if (overflowed and gs.matcher.* == .regex) {
                        gs.partial_long_lines += 1;
                        gs.lines_truncated = true;
                    }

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
                                const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                const match_row = try gs.alloc.print("{s}:{d}:{s}\n", .{ disp_path, lno, disp });
                                var first_sep: ?[]const u8 = null;
                                if (last_p.* > 0 and gs.ring.len > 0 and gs.ring.get(gs.context_lines, 0).no > last_p.* + 1) {
                                    first_sep = "--\n";
                                } else if (last_p.* > 0 and gs.ring.len == 0 and lno > last_p.* + 1) {
                                    first_sep = "--\n";
                                }
                                if (gs.matches == 0) {
                                    // Reserve budget for the first match row so long path prefixes in preceding context never hide it.
                                    const reserve_ctx_cap = @TypeOf(gs.*).max_output_bytes -| (gs.out.written().len + match_row.len);
                                    var ctx_rows = try gs.alloc.alloc(?[]const u8, gs.ring.len);
                                    var ctx_nos = try gs.alloc.alloc(usize, gs.ring.len);
                                    var used_ctx: usize = 0;
                                    var rev_i: usize = gs.ring.len;
                                    while (rev_i > 0) {
                                        rev_i -= 1;
                                        const pl = gs.ring.get(gs.context_lines, rev_i);
                                        if (pl.no > last_p.*) {
                                            const r = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, pl.no, pl.text });
                                            if (used_ctx + r.len <= reserve_ctx_cap) {
                                                ctx_rows[rev_i] = r;
                                                ctx_nos[rev_i] = pl.no;
                                                used_ctx += r.len;
                                                if (pl.was_truncated) gs.lines_truncated = true;
                                            } else {
                                                ctx_rows[rev_i] = null;
                                                gs.bytes_truncated = true;
                                            }
                                        } else {
                                            ctx_rows[rev_i] = null;
                                        }
                                    }
                                    for (ctx_rows, ctx_nos) |opt_r, pno| {
                                        if (opt_r) |r| {
                                            _ = try gs.pushOutputLine(r);
                                            last_p.* = pno;
                                        }
                                    }
                                    gs.ring.clear();
                                    if (!(try gs.pushOutputLine(match_row))) return false;
                                } else {
                                    if (first_sep) |sep| {
                                        if (!(try gs.pushOutputLine(sep))) return false;
                                    }
                                    var ri: usize = 0;
                                    while (ri < gs.ring.len) : (ri += 1) {
                                        const pl = gs.ring.get(gs.context_lines, ri);
                                        if (pl.no > last_p.*) {
                                            const row = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, pl.no, pl.text });
                                            if (!(try gs.pushOutputLine(row))) return false;
                                            if (pl.was_truncated) gs.lines_truncated = true;
                                            last_p.* = pl.no;
                                        }
                                    }
                                    gs.ring.clear();
                                    if (!(try gs.pushOutputLine(match_row))) return false;
                                }
                                gs.matches += 1;
                                if (f_matches.* == 0) gs.files_matched += 1;
                                f_matches.* += 1;
                                last_p.* = lno;
                                after_r.* = gs.context_lines;
                                if (gs.matches >= gs.max_res and gs.context_lines == 0) {
                                    // Continue only to probe if another match triggers limit_reached.
                                    return true;
                                }
                            } else if (after_r.* > 0) {
                                const disp = try formatGrepDisplayLine(gs.alloc, line, &gs.lines_truncated);
                                const row = try gs.alloc.print("{s}-{d}-{s}\n", .{ disp_path, lno, disp });
                                if (!(try gs.pushOutputLine(row))) return false;
                                last_p.* = lno;
                                after_r.* -= 1;
                                if (gs.matches >= gs.max_res and after_r.* == 0 and hit_lim.*) {
                                    return false;
                                }
                            } else if (gs.context_lines > 0) {
                                var fmt_buf: [2048]u8 = undefined;
                                var fw = std.Io.Writer.fixed(&fmt_buf);
                                var ctx_trunc = false;
                                try writeGrepDisplayLine(&fw, line, &ctx_trunc);
                                try gs.ring.push(gs.buf_alloc, gs.context_lines, lno, ctx_trunc, fw.buffered());
                            }
                            return true;
                        },
                    }
                }
            }.run;

            while (!stop_file) {
                if (isSlotCancelled(s.sched, s.slot)) return error.ToolCancelled;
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
                    if (s.context_lines == 0 and s.line_buf.items.len == 0 and !cur_line_overflowed and after_rem == 0) {
                        if (s.matcher.* == .literal and !s.matcher.literal.ignore_case) {
                            const lit_pat = s.matcher.literal.pat;
                            if (std.mem.indexOfPos(u8, slice, pos, lit_pat)) |hp| {
                                const ls = if (std.mem.lastIndexOfScalar(u8, slice[pos..hp], '\n')) |rel_nl| pos + rel_nl + 1 else pos;
                                if (ls > pos) {
                                    line_no += std.mem.count(u8, slice[pos..ls], "\n");
                                    pos = ls;
                                }
                            } else if (std.mem.lastIndexOfScalar(u8, slice[pos..], '\n')) |rel_last_nl| {
                                const after_nl = pos + rel_last_nl + 1;
                                line_no += std.mem.count(u8, slice[pos..after_nl], "\n");
                                pos = after_nl;
                                if (pos >= slice.len) break;
                            }
                        }
                    }
                    const nl_opt = std.mem.indexOfScalarPos(u8, slice, pos, '\n');
                    const end = nl_opt orelse slice.len;
                    const seg = slice[pos..end];
                    var unconsumed_seg: []const u8 = seg;
                    if (s.line_buf.items.len < max_line_buf) {
                        const rem_cap = max_line_buf - s.line_buf.items.len;
                        const take = @min(seg.len, rem_cap);
                        if (nl_opt != null and s.line_buf.items.len == 0 and seg.len <= max_line_buf) {
                            // Fast path: full short line in `seg`, 0 copy into `line_buf`.
                        } else {
                            try s.line_buf.appendSlice(s.buf_alloc, seg[0..take]);
                        }
                        if (seg.len > take) {
                            const extra = seg[take..];
                            if (!cur_line_overflowed) {
                                cur_line_overflowed = true;
                                overflow_only_cr = (extra.len == 1 and extra[0] == '\r' and nl_opt != null);
                                if (overflow_next_byte == null) overflow_next_byte = extra[0];
                            } else {
                                overflow_only_cr = false;
                            }
                            unconsumed_seg = extra;
                        } else {
                            unconsumed_seg = "";
                        }
                    } else if (seg.len > 0) {
                        if (!cur_line_overflowed) {
                            cur_line_overflowed = true;
                            overflow_only_cr = (seg.len == 1 and seg[0] == '\r' and nl_opt != null);
                            if (overflow_next_byte == null) overflow_next_byte = seg[0];
                        } else {
                            overflow_only_cr = false;
                        }
                    }

                    // Stream literal matches across overflow segments >16 MiB without duplicating `seg[0..take]`.
                    if (cur_line_overflowed and !literal_overflow_matched and unconsumed_seg.len > 0 and s.matcher.* == .literal) {
                        const lit = s.matcher.literal;
                        const pat_len = lit.pat.len;
                        const overlap = if (pat_len > 1) pat_len - 1 else 0;
                        if (overflow_tail.items.len == 0 and s.line_buf.items.len > 0 and overlap > 0) {
                            const tail_start = s.line_buf.items.len -| overlap;
                            try overflow_tail.appendSlice(s.buf_alloc, s.line_buf.items[tail_start..]);
                        }
                        const tail_len = overflow_tail.items.len;
                        try overflow_tail.appendSlice(s.buf_alloc, unconsumed_seg);
                        if (containsLiteralFast(overflow_tail.items, lit.pat, lit.ignore_case)) {
                            literal_overflow_matched = true;
                        } else if (overlap > 0 and overflow_tail.items.len > overlap) {
                            const keep_from = overflow_tail.items.len - overlap;
                            std.mem.copyForwards(u8, overflow_tail.items[0..overlap], overflow_tail.items[keep_from..]);
                            overflow_tail.items.len = overlap;
                        } else if (tail_len == 0) {
                            overflow_tail.clearRetainingCapacity();
                        }
                    }

                    if (nl_opt) |nl| {
                        const full_line = if (s.line_buf.items.len == 0) seg else s.line_buf.items;
                        const eff_overflow = cur_line_overflowed and !overflow_only_cr;
                        const keep = try processLine(
                            s,
                            display_path,
                            line_no,
                            full_line,
                            eff_overflow,
                            if (eff_overflow) overflow_next_byte else null,
                            literal_overflow_matched,
                            &after_rem,
                            &last_printed_line,
                            &file_matches,
                            &hit_file_limit,
                        );
                        s.line_buf.clearRetainingCapacity();
                        overflow_tail.clearRetainingCapacity();
                        cur_line_overflowed = false;
                        overflow_only_cr = false;
                        overflow_next_byte = null;
                        literal_overflow_matched = false;
                        line_no += 1;
                        pos = nl + 1;
                        if (!keep) {
                            stop_file = true;
                            break;
                        }
                    } else {
                        break;
                    }
                }
            }

            if (!stop_file and s.line_buf.items.len > 0) {
                _ = try processLine(
                    s,
                    display_path,
                    line_no,
                    s.line_buf.items,
                    cur_line_overflowed,
                    overflow_next_byte,
                    literal_overflow_matched,
                    &after_rem,
                    &last_printed_line,
                    &file_matches,
                    &hit_file_limit,
                );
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

            if (s.bytes_truncated or hit_file_limit or s.limit_reached) return false;
            return true;
        }

        fn onWalkFile(st: *@This(), parent_dir: std.Io.Dir, entry_name: []const u8, rel_path: []const u8, is_symlink: bool) !bool {
            if (isSlotCancelled(st.sched, st.slot)) return error.ToolCancelled;
            if (st.limit_reached or st.bytes_truncated) return false;
            if (st.compiled_glob) |cg| {
                if (!cg.matches(st.alloc, rel_path)) return true;
            }
            const file = openRegularFileNonBlocking(st.io, parent_dir, entry_name, is_symlink) catch return true;
            defer file.close(st.io);
            if (is_symlink) {
                if (st.boundary_root.len > 0) {
                    if (!verifyOpenedFileInsideBoundary(st.io, st.alloc, parent_dir, entry_name, file, st.boundary_root)) return true;
                }
            }
            const clean_rel: []const u8 = if (std.unicode.utf8ValidateSlice(rel_path))
                rel_path
            else blk: {
                st.sanitized_path_buf.clearRetainingCapacity();
                var w: std.Io.Writer.Allocating = .init(st.buf_alloc);
                defer w.deinit();
                try writeSanitizedUtf8(&w.writer, rel_path);
                try st.sanitized_path_buf.appendSlice(st.buf_alloc, w.written());
                break :blk st.sanitized_path_buf.items;
            };
            return st.scanFile(file, clean_rel);
        }
    };

    const compiled_glob: ?CompiledGlob = if (glob_pat) |gp| CompiledGlob.compile(scratch, gp) catch |err| switch (err) {
        error.GlobPatternTooComplex => return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Glob pattern brace nesting exceeds depth limit (8).", .{root}),
        else => return err,
    } else null;

    var ignore_truncated = false;
    const root_real_z = std.Io.Dir.cwd().realPathFileAlloc(self.io, root_open, scratch) catch |err| {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path not found: {s}", .{ root, @errorName(err) });
    };
    const boundary_root: []const u8 = if (ws_root) |ws| blk: {
        const ws_real_z = std.Io.Dir.cwd().realPathFileAlloc(self.io, ws, scratch) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
        if (!pathHasWorkspacePrefix(root_real_z, ws_real_z)) {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path escapes workspace root.", .{root});
        }
        break :blk ws_real_z;
    } else root_real_z;

    var state: GrepState = .{
        .io = self.io,
        .sched = self,
        .slot = slot,
        .alloc = scratch,
        .buf_alloc = self.jobs.l0,
        .matcher = &matcher,
        .compiled_glob = compiled_glob,
        .boundary_root = boundary_root,
        .output_mode = output_mode,
        .context_lines = context_lines,
        .max_res = max_res,
        .out = .init(scratch),
    };
    defer state.deinit();

    if (root_st.kind == .file) {
        if (ws_root) |ws| {
            verifyPinnedWorkspaceNode(self.io, ws, self.jobs.getWorkspaceIdentityFor(ws)) catch {
                return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path escapes workspace root.", .{root});
            };
        }
        const file = openRegularFileNonBlocking(self.io, std.Io.Dir.cwd(), root_real_z, false) catch |err| {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) });
        };
        defer file.close(self.io);
        if (ws_root != null and !verifyOpenedFileInsideBoundary(self.io, scratch, std.Io.Dir.cwd(), root_real_z, file, boundary_root)) {
            return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path escapes workspace root.", .{root});
        }
        const disp = std.fs.path.basename(root);
        const clean_disp = try sanitizeUtf8Alloc(scratch, if (disp.len > 0) disp else root);
        const glob_rel: []const u8 = if (ws_root != null and pathHasWorkspacePrefix(root_real_z, boundary_root)) blk: {
            const rel = std.mem.trimStart(u8, root_real_z[boundary_root.len..], "/");
            break :blk if (rel.len > 0) rel else clean_disp;
        } else clean_disp;
        if (compiled_glob == null or compiled_glob.?.matches(scratch, glob_rel)) {
            _ = state.scanFile(file, clean_disp) catch |err| switch (err) {
                error.ToolCancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled during grep.", .{}),
                else => return err,
            };
        }
    } else if (root_st.kind == .directory) {
        const pinned_ws_id = if (ws_root) |wr| self.jobs.getWorkspaceIdentityFor(wr) else null;
        walkStreamingFiles(self.io, scratch, self.jobs.l0, ws_root, pinned_ws_id, root_open, &ignore_truncated, self, slot, &state, GrepState.onWalkFile) catch |err| switch (err) {
            error.ToolCancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled during grep.", .{}),
            error.WorkspaceContainmentViolation => return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Path escapes workspace root.", .{root}),
            else => return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] {s}", .{ root, @errorName(err) }),
        };
    } else {
        return makeError(self.l2, slot, call, "[GREP_ERROR path=\"{s}\"] Unsupported path kind.", .{root});
    }

    const glob_exhausted = if (compiled_glob) |cg| cg.exhausted else false;
    if (state.matches == 0) {
        if (state.partial_long_lines > 0 or ignore_truncated or glob_exhausted) {
            var warn_out: std.Io.Writer.Allocating = .init(scratch);
            try warn_out.writer.writeAll("(no matches)\n");
            if (state.partial_long_lines > 0) {
                try warn_out.writer.print("[Warning: {d} line(s) >16 MiB were partially scanned]\n", .{state.partial_long_lines});
            }
            if (ignore_truncated or glob_exhausted) {
                try warn_out.writer.writeAll("[Warning: glob brace expansion or .gitignore/.ignore rules exceeded limit and were partially applied]\n");
            }
            var res = try makeOk(self.l2, slot, call, try self.l2.dupe(u8, warn_out.written()));
            res.output_truncated = true;
            return res;
        }
        return makeOk(self.l2, slot, call, "(no matches)\n");
    }

    if (state.limit_reached or state.bytes_truncated or state.lines_truncated or state.partial_long_lines > 0 or ignore_truncated or glob_exhausted) {
        var fbuf: [512]u8 = undefined;
        while (true) {
            var fw = std.Io.Writer.fixed(&fbuf);
            if (state.limit_reached) {
                try fw.print("[Truncated at {d} matches; narrow 'path' or 'glob']\n", .{max_res});
            } else if (state.bytes_truncated) {
                try fw.writeAll("[Truncated at 50KB output limit; narrow 'path' or 'glob']\n");
            }
            if (state.lines_truncated) {
                try fw.writeAll("[Some lines truncated to 500 bytes; use read tool for full lines]\n");
            }
            if (state.partial_long_lines > 0) {
                try fw.print("[Warning: {d} line(s) >16 MiB were partially scanned]\n", .{state.partial_long_lines});
            }
            if (ignore_truncated) {
                try fw.writeAll("[Warning: one or more .gitignore/.ignore files exceeded 512 KiB and were partially applied]\n");
            }
            if (glob_exhausted) {
                try fw.writeAll("[Warning: glob brace expansion exceeded limit and was partially applied]\n");
            }
            const footer = fw.buffered();
            if (state.out.written().len + footer.len <= ReadMaxBytes) {
                try state.out.writer.writeAll(footer);
                break;
            }
            const cur = state.out.written();
            const search_end = if (cur.len > 0 and cur[cur.len - 1] == '\n') cur.len - 1 else cur.len;
            const prev_nl = std.mem.lastIndexOfScalar(u8, cur[0..search_end], '\n');
            if (prev_nl) |nl| {
                state.out.writer.end = nl + 1;
                state.limit_reached = false;
                state.bytes_truncated = true;
            } else {
                const clip_cap = ReadMaxBytes -| (footer.len + 1);
                const clipped = utf8TruncatePrefix(cur, clip_cap);
                state.out.writer.end = clipped.len;
                try state.out.writer.writeByte('\n');
                try state.out.writer.writeAll(footer);
                state.limit_reached = false;
                state.bytes_truncated = true;
                break;
            }
        }
    }
    var res = try makeOk(self.l2, slot, call, try self.l2.dupe(u8, state.out.written()));
    if (state.limit_reached or state.bytes_truncated or state.lines_truncated or state.partial_long_lines > 0 or ignore_truncated or glob_exhausted) {
        res.output_truncated = true;
    }
    return res;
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

const TrackedProcPid = struct {
    pid: std.posix.pid_t,
    start_ticks: u64,
};

const TrackedProcPgid = struct {
    pgid: std.posix.pid_t,
    rep_pid: std.posix.pid_t,
    rep_start_ticks: u64,
};

const ProcStatEntry = struct {
    pid: std.posix.pid_t,
    state: u8 = 0,
    ppid: std.posix.pid_t,
    pgrp: std.posix.pid_t,
    sid: std.posix.pid_t = 0,
    ticks: u64,
    start_ticks: u64,
};

const ProcStatReadResult = union(enum) {
    ok: ProcStatEntry,
    not_found,
    io_or_parse_err,
};

fn readProcStatDetailedLinux(io: std.Io, pid: std.posix.pid_t) ProcStatReadResult {
    if (comptime builtin.os.tag != .linux) return .not_found;
    if (pid <= 0) return .not_found;
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/proc/{d}/stat", .{pid}) catch return .io_or_parse_err;
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .io_or_parse_err,
    };
    defer f.close(io);
    var raw: [512]u8 = undefined;
    const n: usize = blk: {
        while (true) {
            const rc = std.os.linux.read(f.handle, &raw, raw.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => break :blk @intCast(rc),
                .INTR => continue,
                .NOENT, .SRCH => return .not_found,
                else => return .io_or_parse_err,
            }
        }
    };
    const slice = raw[0..n];
    const rparen = std.mem.lastIndexOfScalar(u8, slice, ')') orelse return .io_or_parse_err;
    var tok = std.mem.tokenizeScalar(u8, slice[rparen + 1 ..], ' ');
    var field: usize = 3;
    var state: u8 = 0;
    var ppid: std.posix.pid_t = 0;
    var pgrp: std.posix.pid_t = 0;
    var sid: std.posix.pid_t = 0;
    var total_ticks: u64 = 0;
    var start_ticks: u64 = 0;
    while (tok.next()) |part| : (field += 1) {
        switch (field) {
            3 => state = if (part.len > 0) part[0] else 0,
            4 => ppid = std.fmt.parseInt(std.posix.pid_t, part, 10) catch return .io_or_parse_err,
            5 => pgrp = std.fmt.parseInt(std.posix.pid_t, part, 10) catch return .io_or_parse_err,
            6 => sid = std.fmt.parseInt(std.posix.pid_t, part, 10) catch return .io_or_parse_err,
            14, 15 => total_ticks += std.fmt.parseInt(u64, part, 10) catch return .io_or_parse_err,
            22 => start_ticks = std.fmt.parseInt(u64, part, 10) catch return .io_or_parse_err,
            else => {},
        }
        if (field > 22) break;
    }
    if (field <= 22) return .io_or_parse_err;
    return .{ .ok = .{
        .pid = pid,
        .state = state,
        .ppid = ppid,
        .pgrp = pgrp,
        .sid = sid,
        .ticks = total_ticks,
        .start_ticks = start_ticks,
    } };
}

fn readProcStatEntryLinux(io: std.Io, pid: std.posix.pid_t) ?ProcStatEntry {
    return switch (readProcStatDetailedLinux(io, pid)) {
        .ok => |st| st,
        .not_found, .io_or_parse_err => null,
    };
}

fn readProcStartTicksLinux(io: std.Io, pid: std.posix.pid_t) ?u64 {
    const st = readProcStatEntryLinux(io, pid) orelse return null;
    return if (st.start_ticks > 0) st.start_ticks else null;
}

fn readSmallProcFileLinux(io: std.Io, path: []const u8, buf: []u8) ?usize {
    if (comptime builtin.os.tag != .linux) return null;
    const f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    var total: usize = 0;
    while (total < buf.len) {
        const rc = std.os.linux.read(f.handle, buf[total..].ptr, buf.len - total);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                total += n;
            },
            .INTR => continue,
            else => return null,
        }
    }
    return total;
}

fn scanChildrenBfsLinux(io: std.Io, root_pid: std.posix.pid_t, pgid: std.posix.pid_t) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    if (root_pid <= 0) return null;
    const root_st = readProcStatEntryLinux(io, root_pid) orelse return null;

    var stack_buf: [8192]u8 = undefined;
    var fallback = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.page_allocator);
    const alloc = fallback.allocator();

    var seen: std.AutoHashMapUnmanaged(std.posix.pid_t, void) = .empty;
    defer seen.deinit(alloc);
    var queue: std.ArrayList(std.posix.pid_t) = .empty;
    defer queue.deinit(alloc);
    seen.put(alloc, root_pid, {}) catch return null;
    queue.append(alloc, root_pid) catch return null;

    var total_ticks: u64 = 0;
    var q_idx: usize = 0;
    while (q_idx < queue.items.len) : (q_idx += 1) {
        const cur_pid = queue.items[q_idx];
        const st = if (cur_pid == root_pid) root_st else (readProcStatEntryLinux(io, cur_pid) orelse continue);
        total_ticks +|= st.ticks;

        var task_path_buf: [64]u8 = undefined;
        const task_path = std.fmt.bufPrint(&task_path_buf, "/proc/{d}/task", .{cur_pid}) catch continue;
        var task_dir = std.Io.Dir.openDirAbsolute(io, task_path, .{ .iterate = true }) catch continue;
        defer task_dir.close(io);
        var tit = task_dir.iterate();
        while (tit.next(io) catch null) |tentry| {
            if (tentry.name.len == 0 or tentry.name[0] < '0' or tentry.name[0] > '9') continue;
            var ch_path_buf: [96]u8 = undefined;
            const ch_path = std.fmt.bufPrint(&ch_path_buf, "/proc/{d}/task/{s}/children", .{ cur_pid, tentry.name }) catch continue;
            var raw_children: [4096]u8 = undefined;
            const n = readSmallProcFileLinux(io, ch_path, &raw_children) orelse continue;
            if (n >= raw_children.len) {
                // Children file exceeded 4 KiB; fall back to full /proc scan.
                return null;
            }
            var tok = std.mem.tokenizeAny(u8, raw_children[0..n], " \t\r\n");
            while (tok.next()) |part| {
                const child_pid = std.fmt.parseInt(std.posix.pid_t, part, 10) catch continue;
                if (child_pid > 0 and (pgid <= 0 or child_pid != pgid)) {
                    const gop = seen.getOrPut(alloc, child_pid) catch continue;
                    if (!gop.found_existing) {
                        queue.append(alloc, child_pid) catch {};
                    }
                }
            }
        }
    }
    return total_ticks;
}

fn scanProcTreeLinux(
    io: std.Io,
    root_pid: std.posix.pid_t,
    pgid: std.posix.pid_t,
    min_start_ticks: u64,
    root_reaped: bool,
    out_alloc: ?std.mem.Allocator,
    out_pids: ?*std.ArrayList(TrackedProcPid),
    out_pgids: ?*std.ArrayList(TrackedProcPgid),
    out_found_same_pgid: ?*bool,
    out_incomplete: ?*bool,
) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    if (root_pid <= 0 and pgid <= 0) return null;
    if (out_incomplete) |inc| inc.* = false;
    if (out_found_same_pgid) |sp| sp.* = false;

    // Fast O(tree) walk when only sampling CPU ticks on an un-reaped process tree.
    if (out_pids == null and out_pgids == null and out_found_same_pgid == null and out_incomplete == null and !root_reaped and root_pid > 0) {
        if (scanChildrenBfsLinux(io, root_pid, pgid)) |ticks| return ticks;
    }

    var proc_dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch {
        if (out_incomplete) |inc| inc.* = true;
        if (root_reaped) return null;
        const single = readProcStatEntryLinux(io, root_pid) orelse return null;
        if (single.state == 'Z') return null;
        return single.ticks;
    };
    defer proc_dir.close(io);

    var stack_buf: [16 * 1024]u8 = undefined;
    var fallback = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.page_allocator);
    const alloc = fallback.allocator();

    const ProcTreeEntry = struct {
        stat: ProcStatEntry,
        in_tree: bool,
    };
    var entries: std.ArrayList(ProcTreeEntry) = .empty;
    defer entries.deinit(alloc);
    var worklist: std.ArrayList(std.posix.pid_t) = .empty;
    defer worklist.deinit(alloc);

    var pgid_reused = false;
    var scan_oom = false;
    var it = proc_dir.iterate();
    while (true) {
        const entry_opt = it.next(io) catch {
            if (out_incomplete) |inc| inc.* = true;
            break;
        };
        const entry = entry_opt orelse break;
        if (entry.name.len == 0 or entry.name[0] < '0' or entry.name[0] > '9') continue;
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        const st = switch (readProcStatDetailedLinux(io, pid)) {
            .ok => |s| s,
            .not_found => continue,
            .io_or_parse_err => {
                if (out_incomplete) |inc| inc.* = true;
                continue;
            },
        };
        if (st.state == 'Z' and (root_reaped or st.pid != root_pid)) continue;
        if (root_reaped and pgid > 0 and st.pid == pgid and min_start_ticks > 0 and st.start_ticks != min_start_ticks) {
            // Leader PID was recycled by the OS after reap; do not blindly match recycled pgid.
            pgid_reused = true;
        }
        const match_root = (!root_reaped and st.pid == root_pid and st.state != 'Z');
        const match_pgid = (pgid > 0 and !pgid_reused and st.pgrp == pgid and (!root_reaped or (min_start_ticks > 0 and st.start_ticks >= min_start_ticks)));
        const matched = match_root or match_pgid;
        entries.append(alloc, .{ .stat = st, .in_tree = matched }) catch {
            scan_oom = true;
            break;
        };
        if (matched) {
            worklist.append(alloc, st.pid) catch {
                scan_oom = true;
                break;
            };
        }
    }
    if (pgid_reused) {
        // Clear any spurious pgid-only hits if leader PID reuse was detected mid-scan.
        worklist.clearRetainingCapacity();
        for (entries.items) |*item| {
            const keep = !root_reaped and item.stat.pid == root_pid and item.stat.state != 'Z';
            item.in_tree = keep;
            if (keep) {
                worklist.append(alloc, item.stat.pid) catch {
                    scan_oom = true;
                    break;
                };
            }
        }
    }
    if (entries.items.len == 0) {
        if (scan_oom) {
            if (out_incomplete) |inc| inc.* = true;
        }
        return null;
    }

    // BFS transitive parent->child expansion without any arbitrary entry cap.
    var wl_idx: usize = 0;
    while (!scan_oom and wl_idx < worklist.items.len) : (wl_idx += 1) {
        const parent_pid = worklist.items[wl_idx];
        for (entries.items) |*item| {
            if (item.in_tree or item.stat.ppid <= 1 or item.stat.state == 'Z') continue;
            if (min_start_ticks > 0 and item.stat.start_ticks > 0 and item.stat.start_ticks < min_start_ticks) continue;
            if (item.stat.ppid == parent_pid) {
                item.in_tree = true;
                worklist.append(alloc, item.stat.pid) catch {
                    scan_oom = true;
                    break;
                };
            }
        }
    }
    if (scan_oom) {
        if (out_incomplete) |inc| inc.* = true;
    }

    var total_ticks: u64 = 0;
    var found_any = false;
    for (entries.items) |item| {
        if (!item.in_tree or item.stat.state == 'Z') continue;
        const e = item.stat;
        found_any = true;
        total_ticks +|= e.ticks;
        if (out_found_same_pgid) |sp| {
            if (pgid > 0 and !pgid_reused and e.pgrp == pgid) {
                sp.* = true;
            }
        }
        if (out_pids) |pids| {
            if (out_alloc) |pa| {
                if (e.pid != root_pid) {
                    pids.append(pa, .{ .pid = e.pid, .start_ticks = e.start_ticks }) catch {
                        if (out_incomplete) |inc| inc.* = true;
                    };
                }
            }
        }
        if (out_pgids) |pgids| {
            if (out_alloc) |pa| {
                const start_verified = (e.start_ticks > 0 and (min_start_ticks == 0 or e.start_ticks >= min_start_ticks));
                if (!pgid_reused and e.pgrp > 0 and e.pgrp != pgid and start_verified) {
                    var dup = false;
                    for (pgids.items) |existing| {
                        if (existing.pgid == e.pgrp) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        pgids.append(pa, .{ .pgid = e.pgrp, .rep_pid = e.pid, .rep_start_ticks = e.start_ticks }) catch {
                            if (out_incomplete) |inc| inc.* = true;
                        };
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

fn revalidateTrackedPidForKill(io: std.Io, tracked: TrackedProcPid, min_start_ticks: u64) bool {
    if (comptime builtin.os.tag != .linux) return true;
    const st = readProcStatEntryLinux(io, tracked.pid) orelse return false;
    if (st.state == 'Z') return false;
    if (tracked.start_ticks > 0) return st.start_ticks == tracked.start_ticks;
    return min_start_ticks == 0 or st.start_ticks >= min_start_ticks;
}

fn revalidateTrackedPgidForKill(io: std.Io, tpg: TrackedProcPgid, min_start_ticks: u64) bool {
    if (comptime builtin.os.tag != .linux) return true;
    if (tpg.rep_start_ticks == 0) return false;
    const st = readProcStatEntryLinux(io, tpg.rep_pid) orelse return false;
    if (st.state == 'Z' or st.pgrp != tpg.pgid) return false;
    if (st.start_ticks != tpg.rep_start_ticks) return false;
    return min_start_ticks == 0 or st.start_ticks >= min_start_ticks;
}

const DescendantCheck = enum { alive, none, unknown };

fn checkSurvivingDescendants(io: std.Io, pgid: std.posix.pid_t, start_ticks: u64) DescendantCheck {
    if (pgid <= 0) return .none;
    if (comptime builtin.os.tag == .windows) return .none;
    var pgid_probe_alive = true;
    var pgid_probe_perm = false;
    std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return .none,
        error.PermissionDenied => {
            pgid_probe_alive = false;
            pgid_probe_perm = true;
        },
        else => pgid_probe_alive = false,
    };
    if (comptime builtin.os.tag == .linux) {
        if (start_ticks == 0) return .unknown;
        var incomplete = false;
        const found = scanProcTreeLinux(io, pgid, pgid, start_ticks, true, null, null, null, null, &incomplete);
        if (found != null) return .alive;
        if (incomplete) return .unknown;
        return .none;
    }
    if (pgid_probe_alive) return .alive;
    if (pgid_probe_perm) return .unknown;
    return .unknown;
}

fn killSurvivingForegroundDescendants(io: std.Io, job: *ManagedJob) void {
    var stack_buf: [4096]u8 = undefined;
    var fb = std.heap.BufferFirstAllocator.init(&stack_buf, std.heap.page_allocator);
    const kill_alloc = fb.allocator();
    var extra_pids: std.ArrayList(TrackedProcPid) = .empty;
    defer extra_pids.deinit(kill_alloc);
    var extra_pgids: std.ArrayList(TrackedProcPgid) = .empty;
    defer extra_pgids.deinit(kill_alloc);

    job.mutex.lockUncancelable(io);
    if (job.pgid <= 0 or job.pgid_killed) {
        job.mutex.unlock(io);
        return;
    }
    job.pgid_killed = true;
    const pgid = job.pgid;
    const start_ticks = job.start_ticks;
    job.state_cond.broadcast(io);
    job.mutex.unlock(io);

    var can_signal_pgid = false;
    if (comptime builtin.os.tag == .linux) {
        var found_same_pgid = false;
        var incomplete = false;
        _ = scanProcTreeLinux(io, pgid, pgid, start_ticks, true, kill_alloc, &extra_pids, &extra_pgids, &found_same_pgid, &incomplete);
        if (found_same_pgid) can_signal_pgid = true;
    } else if (comptime builtin.os.tag != .windows) {
        std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound, error.PermissionDenied => {},
            else => {
                can_signal_pgid = true;
            },
        };
        if (std.posix.kill(-pgid, @fromBackingInt(@intCast(0)))) |_| {
            can_signal_pgid = true;
        } else |_| {}
    }

    if (can_signal_pgid) std.posix.kill(-pgid, .TERM) catch {};
    for (extra_pgids.items) |epg| {
        if (revalidateTrackedPgidForKill(io, epg, start_ticks)) std.posix.kill(-epg.pgid, .TERM) catch {};
    }
    for (extra_pids.items) |epid| {
        if (revalidateTrackedPidForKill(io, epid, start_ticks)) std.posix.kill(epid.pid, .TERM) catch {};
    }
    if (can_signal_pgid or extra_pgids.items.len > 0 or extra_pids.items.len > 0) {
        io.sleep(.fromMilliseconds(40), .awake) catch {};
        if (can_signal_pgid and checkSurvivingDescendants(io, pgid, start_ticks) != .none) {
            std.posix.kill(-pgid, .KILL) catch {};
        }
        for (extra_pgids.items) |epg| {
            if (revalidateTrackedPgidForKill(io, epg, start_ticks)) std.posix.kill(-epg.pgid, .KILL) catch {};
        }
        for (extra_pids.items) |epid| {
            if (revalidateTrackedPidForKill(io, epid, start_ticks)) std.posix.kill(epid.pid, .KILL) catch {};
        }
    }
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
    var killed_any = false;
    if (std.posix.kill(-job.pgid, .TERM)) |_| {
        killed_any = true;
    } else |_| {}
    children.signal(.TERM);
    io.sleep(.fromMilliseconds(40), .awake) catch {};
    if (std.posix.kill(-job.pgid, .KILL)) |_| {
        killed_any = true;
    } else |_| {}
    children.signal(.KILL);
    if (killed_any) {
        job.mutex.lockUncancelable(io);
        job.pgid_killed = true;
        job.state_cond.broadcast(io);
        job.mutex.unlock(io);
    }
    return killed_any;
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
    if (!complete) job.cancel_pending = true;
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

fn openJobSpillFileLocked(job: *ManagedJob) bool {
    if (job.spill_fd != null) return true;
    if (job.spill_failed or job.spill_dir.len == 0) return false;

    const clean_dir = std.mem.trimEnd(u8, job.spill_dir, "/");
    const base_dir = if (clean_dir.len > 0) clean_dir else return false;
    const dir_handle = job.spill_dir_handle orelse return false;

    var tries: usize = 0;
    while (tries < 8) : (tries += 1) {
        var rbytes: [8]u8 = undefined;
        job.io.random(&rbytes);
        const hex = std.fmt.bytesToHex(rbytes, .lower);
        const fname = job.l0.print("zbit-bash-{s}-{s}.log", .{ job.label, &hex }) catch {
            job.spill_failed = true;
            return false;
        };
        defer job.l0.free(fname);
        const full_path = job.l0.print("{s}/{s}", .{ base_dir, fname }) catch {
            job.spill_failed = true;
            return false;
        };

        if (comptime builtin.os.tag == .linux) {
            const file_z = job.l0.dupeSentinel(u8, fname, 0) catch {
                job.l0.free(full_path);
                job.spill_failed = true;
                return false;
            };
            defer job.l0.free(file_z);

            const file_rc = std.os.linux.openat(
                dir_handle.handle,
                file_z.ptr,
                .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
                0o600,
            );
            switch (std.os.linux.errno(file_rc)) {
                .SUCCESS => {
                    job.spill_fd = .{ .handle = @intCast(file_rc), .flags = .{ .nonblocking = false } };
                    job.spill_path = full_path;
                    const tracked = job.manager.l0.dupe(u8, fname) catch null;
                    if (tracked) |tf| {
                        job.manager.spill_mutex.lockUncancelable(job.io);
                        job.manager.host_spill_files.append(job.manager.l0, tf) catch job.manager.l0.free(tf);
                        job.manager.spill_mutex.unlock(job.io);
                    }
                    return true;
                },
                .EXIST => {
                    job.l0.free(full_path);
                    continue;
                },
                else => {
                    job.l0.free(full_path);
                    job.spill_failed = true;
                    return false;
                },
            }
        } else {
            const f = dir_handle.createFile(job.io, fname, .{
                .exclusive = true,
                .permissions = if (comptime builtin.os.tag != .windows) .fromMode(0o600) else .default_file,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    job.l0.free(full_path);
                    continue;
                },
                else => {
                    job.l0.free(full_path);
                    job.spill_failed = true;
                    return false;
                },
            };
            job.spill_fd = f;
            job.spill_path = full_path;
            const tracked = job.manager.l0.dupe(u8, fname) catch null;
            if (tracked) |tf| {
                job.manager.spill_mutex.lockUncancelable(job.io);
                job.manager.host_spill_files.append(job.manager.l0, tf) catch job.manager.l0.free(tf);
                job.manager.spill_mutex.unlock(job.io);
            }
            return true;
        }
    }
    job.spill_failed = true;
    return false;
}

fn writeJobSpillLocked(job: *ManagedJob, data: []const u8) bool {
    if (data.len == 0) return true;
    const f = job.spill_fd orelse return false;
    f.writeStreamingAll(job.io, data) catch {
        f.close(job.io);
        job.spill_fd = null;
        if (job.spill_path) |p| {
            if (job.spill_dir_handle) |sd| {
                var dir_ok = true;
                if (comptime builtin.os.tag != .windows) {
                    const exp_dev = job.spill_dir_dev orelse null;
                    const exp_ino = job.spill_dir_inode orelse null;
                    if (exp_dev == null or exp_ino == null) {
                        dir_ok = false;
                    } else if (statFdIdentity(sd.handle) catch null) |sid| {
                        if (!sid.isDir() or sid.dev != exp_dev.? or sid.ino != exp_ino.?) dir_ok = false;
                    } else {
                        dir_ok = false;
                    }
                }
                if (dir_ok) {
                    const bname = std.fs.path.basename(p);
                    sd.deleteFile(job.io, bname) catch {};
                    job.manager.unregisterHostSpillFile(bname);
                }
            }
            job.l0.free(p);
            job.spill_path = null;
        }
        job.spill_failed = true;
        return false;
    };
    job.spill_bytes += data.len;
    return true;
}

fn appendJobOutputChunk(job: *ManagedJob, chunk: []const u8) void {
    job.mutex.lockUncancelable(job.io);
    defer job.mutex.unlock(job.io);

    const will_truncate = job.output.truncated or (job.output.total_bytes + chunk.len > mem_mod.BoundedOutput.preview_cap);
    if (will_truncate and !job.spill_failed and job.spill_bytes < job_spill_max_bytes) {
        const had_fd = job.spill_fd != null;
        if (openJobSpillFileLocked(job)) {
            var ok = true;
            if (!had_fd and job.output.headSlice().len > 0) {
                const head = job.output.headSlice();
                const take_head = @min(head.len, job_spill_max_bytes -| job.spill_bytes);
                ok = writeJobSpillLocked(job, head[0..take_head]);
            }
            if (ok) {
                const rem = job_spill_max_bytes -| job.spill_bytes;
                if (rem > 0) {
                    const take = @min(chunk.len, rem);
                    _ = writeJobSpillLocked(job, chunk[0..take]);
                }
            }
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
        var killed_deadline_ms: ?i64 = null;
        var quiet_since_exit_ms: ?i64 = null;
        while (true) {
            var pfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready: usize = blk: {
                while (true) {
                    if (comptime builtin.os.tag == .linux) {
                        const rc = std.os.linux.poll(&pfds, 1, 50);
                        switch (std.os.linux.errno(rc)) {
                            .SUCCESS => break :blk @intCast(rc),
                            .INTR => continue,
                            else => return,
                        }
                    } else {
                        break :blk std.posix.poll(&pfds, 50) catch return;
                    }
                }
            };
            const now_ms = nowMonotonicMs(job.io);
            if (ready > 0 and (pfds[0].revents & std.posix.POLL.IN) != 0) {
                var iov = [_][]u8{&buf};
                const n = file.readStreaming(job.io, &iov) catch break;
                if (n == 0) break;
                appendJobOutputChunk(job, buf[0..n]);
                const after_read_ms = nowMonotonicMs(job.io);
                job.last_activity_ms.store(after_read_ms, .release);
                quiet_since_exit_ms = null;

                job.mutex.lockUncancelable(job.io);
                const killed_now = job.pgid_killed;
                job.mutex.unlock(job.io);
                if (killed_now) {
                    if (killed_deadline_ms == null) killed_deadline_ms = after_read_ms + 250;
                    if (after_read_ms >= killed_deadline_ms.?) break;
                }
                continue;
            }
            if ((pfds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                break;
            }
            // Poll timed out with no readable bytes.
            job.mutex.lockUncancelable(job.io);
            const root_done = job.root_exited or job.reaped;
            const killed = job.pgid_killed;
            job.mutex.unlock(job.io);
            if (killed) {
                if (killed_deadline_ms == null) killed_deadline_ms = now_ms + 250;
                if (now_ms >= killed_deadline_ms.?) break;
            }
            if (root_done) {
                job.mutex.lockUncancelable(job.io);
                const allow_bg = job.allow_background_descendants;
                job.mutex.unlock(job.io);
                const keep_waiting_descendants = allow_bg;
                if (keep_waiting_descendants) {
                    quiet_since_exit_ms = null;
                } else {
                    if (quiet_since_exit_ms == null) {
                        quiet_since_exit_ms = now_ms;
                    } else if (now_ms - quiet_since_exit_ms.? >= 100) {
                        break;
                    }
                }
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
    observeRootExit(job.pgid);
    job.signal_mutex.lockUncancelable(job.io);
    job.reaping = true;
    job.signal_mutex.unlock(job.io);
    const term = job.child.wait(job.io) catch null;
    job.mutex.lockUncancelable(job.io);
    if (term) |t| switch (t) {
        .exited => |c| {
            job.exit_code = @intCast(c);
            if (job.pgid_killed and (c == 128 + @backingInt(std.posix.SIG.TERM) or c == 128 + @backingInt(std.posix.SIG.KILL))) {
                job.term_signal = true;
            }
        },
        .signal => |sig| job.term_signal = sig == .TERM or sig == .KILL,
        else => {},
    };
    job.root_exited = true;
    job.reaped = true;
    const allow_bg = job.allow_background_descendants;
    const check_survivors = !job.pgid_killed and !allow_bg and (comptime builtin.os.tag != .windows);
    const pgid = job.pgid;
    const start_ticks = job.start_ticks;
    const surv_check = if (check_survivors) checkSurvivingDescendants(job.io, pgid, start_ticks) else DescendantCheck.none;
    if (surv_check != .none) {
        job.descendant_alive = true;
        while (!(job.stdout_done and job.stderr_done) and !job.pgid_killed) {
            job.state_cond.waitUncancelable(job.io, &job.mutex);
        }
        const already_killed = job.pgid_killed;
        job.mutex.unlock(job.io);

        if (!already_killed and !allow_bg) {
            killSurvivingForegroundDescendants(job.io, job);
        }
        var unknown_polls: usize = 0;
        var resolved_none = false;
        while (true) {
            const st = checkSurvivingDescendants(job.io, pgid, start_ticks);
            if (st == .none) {
                resolved_none = true;
                break;
            }
            if (st == .unknown) {
                unknown_polls += 1;
                if (unknown_polls >= 10) break;
            } else {
                unknown_polls = 0;
            }
            job.mutex.lockUncancelable(job.io);
            _ = job.state_cond.waitTimeout(job.io, &job.mutex, .{
                .duration = .{
                    .raw = .fromMilliseconds(50),
                    .clock = .awake,
                },
            }) catch {};
            job.mutex.unlock(job.io);
        }
        job.mutex.lockUncancelable(job.io);
        job.descendant_alive = false;
        job.descendant_unresolved = !resolved_none;
    }
    job.notifyProgressAndUnlock();
}

fn superviseHardTimeoutTask(job: *ManagedJob) void {
    const deadline = job.hard_deadline_ms;
    if (deadline <= 0) return;
    while (true) {
        job.mutex.lockUncancelable(job.io);
        if (job.isCompleteUnlocked() or job.pgid_killed) {
            job.mutex.unlock(job.io);
            return;
        }
        const now_ms = nowMonotonicMs(job.io);
        if (now_ms >= deadline) {
            job.timed_out = true;
            job.mutex.unlock(job.io);
            killJobGroupOnce(job.io, job);
            return;
        }
        const rem_ms: u64 = @intCast(@max(@as(i64, 1), deadline - now_ms));
        _ = job.state_cond.waitTimeout(job.io, &job.mutex, .{
            .duration = .{
                .raw = .fromMilliseconds(@intCast(rem_ms)),
                .clock = .awake,
            },
        }) catch {};
        const done = job.isCompleteUnlocked() or job.pgid_killed;
        job.mutex.unlock(job.io);
        if (done) return;
    }
}

fn sampleProcCpuTicks(io: std.Io, pgid: std.posix.pid_t) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    return scanProcTreeLinux(io, pgid, pgid, 0, false, null, null, null, null, null);
}

fn executeBash(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, self.l2, slot, call)) {
        .ok => |p| p,
        .err => |e| return e,
    };
    defer parsed.deinit();
    const obj = parsed.value.object;

    const command = getOptStr(obj, "command") orelse
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Missing 'command'.", .{});
    if (std.mem.trim(u8, command, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) {
        return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'command'.", .{});
    }
    if (obj.get("background")) |bv| {
        if (bv != .null and getOptBool(obj, "background") == null) {
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'background'.", .{});
        }
    }
    const background = getOptBool(obj, "background") orelse false;

    const hard_ms: u64 = if (obj.get("timeout_ms")) |tv| blk: {
        if (tv != .null) {
            const v = getOptInt(obj, "timeout_ms") orelse
                return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'timeout_ms'.", .{});
            break :blk @intCast(@max(50, @min(@as(i64, 3_600_000), v)));
        }
        break :blk if (obj.get("timeout")) |tsec| tsec_blk: {
            if (tsec == .null) break :tsec_blk self.jobs.default_hard_timeout_ms;
            const secs = getOptFloat(obj, "timeout") orelse
                return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'timeout'.", .{});
            if (secs <= 0) {
                return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] 'timeout' must be > 0.", .{});
            }
            break :tsec_blk @intFromFloat(@max(50.0, @min(@as(f64, 3_600_000.0), secs * 1000.0)));
        } else self.jobs.default_hard_timeout_ms;
    } else if (obj.get("timeout")) |tsec| blk: {
        if (tsec == .null) break :blk self.jobs.default_hard_timeout_ms;
        const secs = getOptFloat(obj, "timeout") orelse
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'timeout'.", .{});
        if (secs <= 0) {
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] 'timeout' must be > 0.", .{});
        }
        break :blk @intFromFloat(@max(50.0, @min(@as(f64, 3_600_000.0), secs * 1000.0)));
    } else self.jobs.default_hard_timeout_ms;

    const idle_ms: ?u64 = if (obj.get("idle_timeout_ms")) |iv| blk: {
        if (iv == .null) break :blk null;
        const v = getOptInt(obj, "idle_timeout_ms") orelse
            return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"bash\"] Invalid 'idle_timeout_ms'.", .{});
        break :blk @intCast(@max(50, @min(@as(i64, 3_600_000), v)));
    } else null;

    if (!self.reg.contains("job") and (background or idle_ms != null)) {
        return makeError(
            self.l2,
            slot,
            call,
            "[TOOL_DENIED tool=\"bash\" code=CORE_FOREGROUND_ONLY] Background execution and idle_timeout_ms require the 'job' tool (unavailable in core profile).",
            .{},
        );
    }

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

    if (effective_policy.enforcement != .off and effective_policy.scope != .unrestricted) {
        effective_policy.workspace_root = canonicalizeExistingPath(self.io, self.l2, effective_policy.workspace_root) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to canonicalize sandbox workspace root.", .{});
        };
        if (effective_policy.extra_write_roots.len > 0) {
            const canon_extra = try self.l2.alloc([]const u8, effective_policy.extra_write_roots.len);
            for (effective_policy.extra_write_roots, 0..) |er, i| {
                canon_extra[i] = canonicalizeExistingPath(self.io, self.l2, er) catch {
                    return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to canonicalize sandbox writable root '{s}'.", .{er});
                };
            }
            effective_policy.extra_write_roots = canon_extra;
        }
    }

    if (effective_policy.enforcement == .off or effective_policy.scope == .unrestricted) {
        if (!isValidSandboxPath(effective_policy.workspace_root)) {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid sandbox policy; refusing execution.", .{});
        }
        ensureExistingDir(self.io, effective_policy.workspace_root) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to resolve workspace root '{s}'.", .{effective_policy.workspace_root});
        };
    }

    const cwd_path: ?[]const u8 = if (obj.get("cwd")) |cv| blk: {
        if (cv == .null) break :blk effective_policy.workspace_root;
        if (cv != .string) {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Invalid 'cwd'; refusing execution.", .{});
        }
        const req_cwd = cv.string;
        if (!isValidBashCwdString(req_cwd)) {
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

    var cwd_dir_opt: ?std.Io.Dir = null;
    defer if (cwd_dir_opt) |*cd| cd.close(self.io);

    if (cwd_path) |cp| {
        const cwd_dir = std.Io.Dir.openDirAbsolute(self.io, cp, .{ .follow_symlinks = false }) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to open canonical cwd '{s}'.", .{cp});
        };
        cwd_dir_opt = cwd_dir;
        var cbuf: [std.fs.max_path_bytes]u8 = undefined;
        const cn = cwd_dir.realPath(self.io, &cbuf) catch {
            return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to verify canonical cwd.", .{});
        };
        if (comptime builtin.os.tag != .windows) {
            const cwd_id = statFdIdentity(cwd_dir.handle) catch {
                return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to stat cwd.", .{});
            };
            if (!cwd_id.isDir()) {
                return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] cwd is not a directory.", .{});
            }
            if (call.approved_cwd_canon) |exp_cwd| {
                if (!std.mem.eql(u8, cbuf[0..cn], exp_cwd)) {
                    return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Effective cwd changed between approval and execution.", .{});
                }
                if (call.approved_cwd_dev) |exp_dev| {
                    if (cwd_id.dev != exp_dev) {
                        return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Effective cwd device changed between approval and execution.", .{});
                    }
                }
                if (call.approved_cwd_inode) |exp_ino| {
                    if (cwd_id.ino != exp_ino) {
                        return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Effective cwd directory identity changed between approval and execution.", .{});
                    }
                }
            }
        } else {
            const cwd_st = cwd_dir.stat(self.io) catch {
                return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Unable to stat cwd.", .{});
            };
            if (call.approved_cwd_canon) |exp_cwd| {
                if (!std.mem.eql(u8, cbuf[0..cn], exp_cwd)) {
                    return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Effective cwd changed between approval and execution.", .{});
                }
                if (call.approved_cwd_inode) |exp_ino| {
                    if (cwd_st.inode != exp_ino) {
                        return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Effective cwd directory identity changed between approval and execution.", .{});
                    }
                }
            }
        }
    } else if (call.approved_cwd_canon != null) {
        return makeError(self.l2, slot, call, "[TOOL_DENIED code=CWD_MISMATCH] Missing cwd after approval.", .{});
    }

    var spawn_opts = self.jobs.sandbox_spawn_opts;
    spawn_opts.stdin = .ignore;
    spawn_opts.stdout = .pipe;
    spawn_opts.stderr = .pipe;
    spawn_opts.cwd_dir = cwd_dir_opt;

    // Check cancellation right before spawning child process.
    if (isSlotCancelled(self, slot)) {
        return makeError(self.l2, slot, call, "[TOOL_CANCELLED] Cancelled before bash spawn.", .{});
    }

    // Reserve list capacity and enforce concurrent active job limit before spawning.
    {
        self.jobs.state_mutex.lockUncancelable(self.io);
        defer self.jobs.state_mutex.unlock(self.io);
        if (self.jobs.activeCountLocked() >= JobManager.max_active_jobs) {
            return makeError(
                self.l2,
                slot,
                call,
                "[TOOL_DENIED tool=\"bash\" code=TOO_MANY_JOBS] Active job limit ({d}) reached; wait for or kill an existing job.",
                .{JobManager.max_active_jobs},
            );
        }
        try self.jobs.jobs.ensureUnusedCapacity(self.jobs.l0, 1);
    }

    const spill_info = self.jobs.ensureHostSpillDirInfo(effective_policy.extra_write_roots) catch |err| switch (err) {
        error.SpillDirNotIsolated => return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Host spill directory overlaps writable root; refusing execution.", .{}),
        else => return err,
    };
    if (!JobManager.isPathDisjointFromRoots(self.io, self.l2, spill_info.path, effective_policy.workspace_root, sb_dirs, effective_policy.extra_write_roots)) {
        return makeError(self.l2, slot, call, "[SANDBOX_ERROR code=INVALID_POLICY] Host spill directory overlaps bash writable root; refusing execution.", .{});
    }

    // Pre-allocate job ledger BEFORE spawning so post-spawn OOM cannot leak child processes or pipes.
    self.jobs.state_mutex.lockUncancelable(self.io);
    const jnum = self.jobs.next_job_id;
    self.jobs.next_job_id += 1;
    self.jobs.state_mutex.unlock(self.io);

    var job_owned_by_list = false;
    var job_initialized = false;
    var out_file: ?std.Io.File = null;
    var err_file: ?std.Io.File = null;
    var out_started = false;
    var err_started = false;
    var reap_started = false;
    var sup_started = false;

    const label = try self.jobs.l0.print("job_{d}", .{jnum});
    defer if (!job_owned_by_list and !job_initialized) self.jobs.l0.free(label);
    const cmd_copy = try self.jobs.l0.dupe(u8, command);
    defer if (!job_owned_by_list and !job_initialized) self.jobs.l0.free(cmd_copy);
    const job = try self.jobs.l0.create(ManagedJob);
    defer if (!job_owned_by_list and !job_initialized) self.jobs.l0.destroy(job);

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
    if (cwd_dir_opt) |*cd| {
        cd.close(self.io);
        cwd_dir_opt = null;
    }
    const pgid: std.posix.pid_t = owned_child.id orelse {
        if (owned_child.stdout) |f| f.close(self.io);
        if (owned_child.stderr) |f| f.close(self.io);
        _ = owned_child.wait(self.io) catch {};
        return makeError(self.l2, slot, call, "[BASH_ERROR] Missing child pgid.", .{});
    };

    const now_ms = nowMonotonicMs(self.io);
    const start_ticks = readProcStartTicksLinux(self.io, pgid) orelse 0;
    const hard_deadline_ms = std.math.add(i64, now_ms, @as(i64, @intCast(hard_ms))) catch std.math.maxInt(i64);
    var pidfd_opt: ?std.posix.fd_t = null;
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.pidfd_open(pgid, 0);
        if (std.os.linux.errno(rc) == .SUCCESS) {
            pidfd_opt = @intCast(rc);
        }
    }
    errdefer if (!job_initialized) {
        if (pidfd_opt) |pfd| {
            if (comptime builtin.os.tag == .linux) _ = std.os.linux.close(pfd);
        }
    };

    // Transfer pipe fd ownership BEFORE launching reapChildTask so Zig's childCleanupPosix never closes active reader fds
    out_file = owned_child.stdout;
    owned_child.stdout = null;
    err_file = owned_child.stderr;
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
        .spill_dir = spill_info.path,
        .spill_dir_handle = spill_info.dir,
        .spill_dir_dev = spill_info.dev,
        .spill_dir_inode = spill_info.inode,
        .start_ticks = start_ticks,
        .hard_deadline_ms = hard_deadline_ms,
        .allow_background_descendants = background or (idle_ms != null),
        .pidfd = pidfd_opt,
    };
    job_initialized = true;

    errdefer if (!job_owned_by_list) {
        if (!out_started) if (out_file) |f| f.close(self.io);
        if (!err_started) if (err_file) |f| f.close(self.io);
        killJobGroupOnce(self.io, job);
        if (!reap_started) _ = job.child.wait(self.io) catch {};
        if (out_started or err_started or reap_started or sup_started) job.drain_group.await(self.io) catch {};
        job.cleanupOwnedResources();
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
    try job.drain_group.concurrent(self.io, superviseHardTimeoutTask, .{job});
    sup_started = true;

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
    kill_on_hard_timeout: bool,
) !JobWaitOutcome {
    var last_cpu = if (idle_ms != null) (sampleProcCpuTicks(self.io, job.pgid) orelse 0) else 0;
    const wait_start_ms = nowMonotonicMs(self.io);
    var last_cpu_sample_ms: i64 = wait_start_ms;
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
        if (still_alive and idle_ms != null and (cur_ms - last_cpu_sample_ms >= 250)) {
            last_cpu_sample_ms = cur_ms;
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
                    job.mutex.lockUncancelable(self.io);
                    if (job.isCompleteUnlocked()) {
                        job.mutex.unlock(self.io);
                        return .completed;
                    }
                    job.timed_out = true;
                    job.mutex.unlock(self.io);
                    return if (stopJob(self.io, job) == .pending) .hard_timeout_pending else .hard_timeout;
                }
                job.mutex.lockUncancelable(self.io);
                const pending_cancel = job.cancel_pending;
                job.mutex.unlock(self.io);
                return if (pending_cancel) .hard_timeout_pending else .hard_timeout;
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

fn formatJobOutputWithSpill(io: std.Io, alloc: std.mem.Allocator, job: *ManagedJob) ![]u8 {
    if (job.spill_fd) |f| {
        f.close(io);
        job.spill_fd = null;
    }
    if (!job.output.truncated) {
        return sanitizeUtf8Alloc(alloc, job.output.headSlice());
    }
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    const clean_head = utf8TruncatePrefix(job.output.headSlice(), job.output.headSlice().len);
    try writeSanitizedUtf8(&w.writer, clean_head);
    var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
    const tn = job.output.copyTail(&tail_buf);
    if (tn > 0) {
        const clean_tail = utf8TrimLeadingContinuation(tail_buf[0..tn]);
        if (clean_tail.len > 0) {
            try w.writer.writeAll("\n... [truncated middle] ...\n");
            try writeSanitizedUtf8(&w.writer, clean_tail);
        }
    }
    if (job.spill_path) |log_path| {
        if (!job.spill_failed and job.spill_bytes > 0) {
            const cap_note = if (job.output.total_bytes > job_spill_max_bytes) " (first 4MB saved)" else "";
            try w.writer.print("\n[Output truncated: full log ({d} bytes{s}) at {s}]", .{ job.output.total_bytes, cap_note, log_path });
        } else {
            try w.writer.print("\n[Output truncated: total {d} bytes]", .{job.output.total_bytes});
        }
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
) !ToolResult {
    switch (try awaitJobWithCancelAndTimeouts(self, slot, job, idle_ms, hard_ms, true)) {
        .completed => {},
        .hard_timeout => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Job exceeded the {d}ms deadline.", .{ job.label, job.pgid, hard_ms }),
        .hard_timeout_pending => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Cancellation unconfirmed. Job remains tracked.", .{ job.label, job.pgid }),
        .idle_timeout => return makeOk(self.l2, slot, call, try self.l2.print(
            "[SUSPECTED_HANG job_id=\"{s}\" pgid={d}] No output or CPU progress for {d}ms. Process remains tracked; call job(action=\"wait\"|\"tail\"|\"kill\", job_id=\"{s}\").",
            .{ job.label, job.pgid, idle_ms orelse 0, job.label },
        )),
        .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled by interrupt.", .{ job.label, job.pgid }),
    }

    joinJobOnce(self.io, job);

    try job.mutex.lock(self.io);
    defer job.mutex.unlock(self.io);

    if (job.timed_out) {
        const text = try formatJobOutputWithSpill(self.io, self.l2, job);
        const msg = if (text.len > 0)
            try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.\n{s}", .{ job.label, job.pgid, hard_ms, text })
        else
            try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.", .{ job.label, job.pgid, hard_ms });
        return .{
            .slot = slot,
            .call_id = try self.l2.dupe(u8, call.call_id),
            .name = try self.l2.dupe(u8, call.name),
            .content = msg,
            .is_error = true,
            .exit_code = 1,
            .output_truncated = job.output.truncated,
        };
    }

    const text = try formatJobOutputWithSpill(self.io, self.l2, job);
    const code = job.exit_code orelse 1;
    const was_truncated = job.output.truncated;
    const unresolved = job.descendant_unresolved;
    const is_err = (code != 0) or unresolved;
    const hint = if (code != 0) try formatSandboxDenialHint(self.l2, sandbox_restricted, text) else "";
    const unres_note = if (unresolved) "\n[Warning: surviving descendant processes could not be resolved; process cleanup unverified]" else "";

    const content = if (guard_note.len > 0)
        try self.l2.print("[guard_observe: {s}]\nexit={d}\n{s}{s}{s}", .{ guard_note, code, text, hint, unres_note })
    else if (code != 0)
        try self.l2.print("exit={d}\n{s}{s}{s}", .{ code, text, hint, unres_note })
    else if (unresolved)
        try self.l2.print("{s}{s}", .{ text, unres_note })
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
    var parsed = switch (parseArgsObj(self.l2, self.l2, slot, call)) {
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
            j.mutex.lockUncancelable(self.io);
            const timed_out = j.timed_out;
            j.mutex.unlock(self.io);
            const st = if (j.running.load(.acquire)) "running" else if (timed_out) "timed_out" else "exited";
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
        const wait_window_ms: u64 = if (getOptInt(obj, "timeout_ms")) |v| @intCast(@max(50, v)) else 30_000;
        switch (try awaitJobWithCancelAndTimeouts(self, slot, job, null, wait_window_ms, false)) {
            .completed => {},
            .hard_timeout => {
                const now_ms = nowMonotonicMs(self.io);
                try job.mutex.lock(self.io);
                if (job.timed_out) {
                    job.mutex.unlock(self.io);
                    joinJobOnce(self.io, job);
                    try job.mutex.lock(self.io);
                    defer job.mutex.unlock(self.io);
                    const hard_window_ms: u64 = @intCast(@max(@as(i64, 0), job.hard_deadline_ms - job.start_ms));
                    const text = try formatJobOutputWithSpill(self.io, self.l2, job);
                    const msg = if (text.len > 0)
                        try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.\n{s}", .{ job.label, job.pgid, hard_window_ms, text })
                    else
                        try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.", .{ job.label, job.pgid, hard_window_ms });
                    return .{
                        .slot = slot,
                        .call_id = try self.l2.dupe(u8, call.call_id),
                        .name = try self.l2.dupe(u8, call.name),
                        .content = msg,
                        .is_error = true,
                        .exit_code = 1,
                        .output_truncated = job.output.truncated,
                    };
                }
                defer job.mutex.unlock(self.io);
                const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), now_ms - job.start_ms));
                var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
                const recent_raw: []const u8 = if (!job.output.truncated)
                    utf8TruncatePrefix(job.output.headSlice(), job.output.headSlice().len)
                else blk: {
                    const tn = job.output.copyTail(&tail_buf);
                    break :blk utf8TrimLeadingContinuation(tail_buf[0..tn]);
                };
                const recent = try sanitizeUtf8Alloc(self.l2, recent_raw);
                return makeOk(self.l2, slot, call, try self.l2.print(
                    "[JOB_RUNNING job_id=\"{s}\" pgid={d} elapsed_ms={d}] Still running after {d}ms wait window. Recent output:\n{s}",
                    .{ job.label, job.pgid, elapsed_ms, wait_window_ms, recent },
                ));
            },
            .hard_timeout_pending => return makeError(self.l2, slot, call, "[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Cancellation unconfirmed. Job remains tracked.", .{ job.label, job.pgid }),
            .cancelled => return makeError(self.l2, slot, call, "[TOOL_CANCELLED job_id=\"{s}\" pgid={d}] Cancelled while waiting for job.", .{ job.label, job.pgid }),
            .idle_timeout => unreachable,
        }
        joinJobOnce(self.io, job);
        try job.mutex.lock(self.io);
        defer job.mutex.unlock(self.io);
        if (job.timed_out) {
            const hard_window_ms: u64 = @intCast(@max(@as(i64, 0), job.hard_deadline_ms - job.start_ms));
            const text = try formatJobOutputWithSpill(self.io, self.l2, job);
            const msg = if (text.len > 0)
                try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.\n{s}", .{ job.label, job.pgid, hard_window_ms, text })
            else
                try self.l2.print("[HARD_TIMEOUT job_id=\"{s}\" pgid={d}] Killed process group after {d}ms.", .{ job.label, job.pgid, hard_window_ms });
            return .{
                .slot = slot,
                .call_id = try self.l2.dupe(u8, call.call_id),
                .name = try self.l2.dupe(u8, call.name),
                .content = msg,
                .is_error = true,
                .exit_code = 1,
                .output_truncated = job.output.truncated,
            };
        }
        const text = try formatJobOutputWithSpill(self.io, self.l2, job);
        const code = job.exit_code orelse 1;
        const unresolved = job.descendant_unresolved;
        const unres_note = if (unresolved) "\n[Warning: surviving descendant processes could not be resolved; process cleanup unverified]" else "";
        return .{
            .slot = slot,
            .call_id = try self.l2.dupe(u8, call.call_id),
            .name = try self.l2.dupe(u8, call.name),
            .content = try self.l2.print("exit={d}\n{s}{s}", .{ code, text, unres_note }),
            .is_error = (code != 0) or unresolved,
            .exit_code = code,
            .output_truncated = job.output.truncated,
        };
    }

    if (std.mem.eql(u8, action, "tail")) {
        try job.mutex.lock(self.io);
        defer job.mutex.unlock(self.io);
        if (!job.output.truncated) {
            return makeOk(self.l2, slot, call, try sanitizeUtf8Alloc(self.l2, utf8TruncatePrefix(job.output.headSlice(), job.output.headSlice().len)));
        }
        var tail_buf: [mem_mod.BoundedOutput.preview_cap]u8 = undefined;
        const tn = job.output.copyTail(&tail_buf);
        return makeOk(self.l2, slot, call, try sanitizeUtf8Alloc(self.l2, utf8TrimLeadingContinuation(tail_buf[0..tn])));
    }

    return makeError(self.l2, slot, call, "[MALFORMED_TOOL_CALL tool=\"job\"] Invalid action '{s}'.", .{action});
}

fn executeTodo(self: *Scheduler, slot: ToolSlot, call: ToolCall) !ToolResult {
    var parsed = switch (parseArgsObj(self.l2, self.l2, slot, call)) {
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
        try std.testing.expectEqual(@as(usize, 2), jobs.edit_snapshots.items.len);
        try std.testing.expect(jobs.edit_snapshots.items[1].created_new);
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
    const changed_nl = (try buildDiffDisplayJson(gpa, "t.txt", "a\nb", "a\nb\n")).?;
    defer gpa.free(changed_nl);
    try std.testing.expect(std.mem.indexOf(u8, changed_nl, "\"removed\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, changed_nl, "No newline at end of file") != null);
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

    const resolved = (try buildApprovalPreviewForPlan(io, gpa, null, "bash",
        \\{"cwd":".","command":"printf demo","resolved_cwd":"/ignored"}
    , "/work/demo] folder")).?;
    defer gpa.free(resolved);
    try std.testing.expect(std.mem.indexOf(u8, resolved, "\"resolved_cwd\":\"/work/demo] folder\"") != null);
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
    const mode_0700: std.Io.Dir.Permissions = if (comptime builtin.os.tag != .windows) .fromMode(0o700) else .default_dir;
    _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, base_parent, mode_0700);
    var base_dir = std.Io.Dir.openDirAbsolute(io, base_parent, .{ .follow_symlinks = false }) catch return error.InvalidSandboxPolicy;
    defer base_dir.close(io);

    // Exclusive creation of root_dir prevents adopting pre-existing directories that deinit later deletes recursively (C1).
    base_dir.createDir(io, label, mode_0700) catch return error.InvalidSandboxPolicy;
    const root_raw = try std.fs.path.join(alloc, &.{ base_parent, label });
    defer alloc.free(root_raw);
    errdefer base_dir.deleteDir(io, label) catch {};

    var root_dir_fd = std.Io.Dir.openDirAbsolute(io, root_raw, .{ .iterate = true, .follow_symlinks = false }) catch return error.InvalidSandboxPolicy;
    var root_fd_open = true;
    defer if (root_fd_open) root_dir_fd.close(io);
    if (comptime builtin.os.tag != .windows) {
        try root_dir_fd.setPermissions(io, mode_0700);
        const uid: u32 = if (comptime builtin.os.tag == .linux) @intCast(std.os.linux.getuid()) else @intCast(std.c.getuid());
        if (JobManager.verifyPrivateOwnedDir(root_dir_fd, uid) == null) return error.InvalidSandboxPolicy;
    }
    root_dir_fd.close(io);
    root_fd_open = false;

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
        if (std.mem.eql(u8, k, "BASH_ENV") or std.mem.eql(u8, k, "ENV") or
            std.mem.eql(u8, k, "CDPATH") or std.mem.eql(u8, k, "GLOBIGNORE") or
            std.mem.eql(u8, k, "BASHOPTS") or std.mem.eql(u8, k, "SHELLOPTS")) continue;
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
    const spawn_cwd: std.process.Child.Cwd = if (opts.cwd_dir) |d|
        .{ .dir = d }
    else if (cwd_path) |p|
        .{ .path = p }
    else
        .inherit;
    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = shell } },
        .argv = &.{ shell, "-c", command },
        .cwd = spawn_cwd,
        .environ_map = env_map,
        .pgid = 0,
        .stdin = opts.stdin,
        .stdout = opts.stdout,
        .stderr = opts.stderr,
    });
}

fn normalizeGlibcLocaleName(buf: *[128]u8, raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > buf.len) return null;
    const at_pos = std.mem.indexOfScalar(u8, raw, '@') orelse raw.len;
    const dot_pos = std.mem.indexOfScalar(u8, raw[0..at_pos], '.') orelse {
        @memcpy(buf[0..raw.len], raw);
        return buf[0..raw.len];
    };
    var out_len: usize = dot_pos + 1;
    @memcpy(buf[0..out_len], raw[0..out_len]);
    const codeset = raw[dot_pos + 1 .. at_pos];
    var only_digits = codeset.len > 0;
    for (codeset) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (!std.ascii.isDigit(c)) only_digits = false;
        }
    }
    if (only_digits) {
        if (out_len + 3 > buf.len) return null;
        @memcpy(buf[out_len .. out_len + 3], "iso");
        out_len += 3;
    }
    for (codeset) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (out_len >= buf.len) return null;
            buf[out_len] = std.ascii.toLower(c);
            out_len += 1;
        }
    }
    const suffix = raw[at_pos..];
    if (out_len + suffix.len > buf.len) return null;
    @memcpy(buf[out_len .. out_len + suffix.len], suffix);
    out_len += suffix.len;
    return buf[0..out_len];
}

const LocaleProbeState = enum { installed, missing, unknown };

const LinuxLocaleCacheEntry = struct {
    len: u8 = 0,
    name: [96]u8 = undefined,
    installed: bool = false,
};
var linux_locale_cache_mutex: std.Io.Mutex = .init;
var linux_locale_cache: [8]LinuxLocaleCacheEntry = @splat(.{});
var linux_locale_cache_len: usize = 0;

fn isLinuxLocaleInstalledUncached(io: std.Io, raw: []const u8) LocaleProbeState {
    var norm_buf: [128]u8 = undefined;
    const norm_opt = normalizeGlibcLocaleName(&norm_buf, raw);

    var saw_stat_err = false;
    var saw_archive_partial = false;
    var path_buf: [160]u8 = undefined;
    if (std.fmt.bufPrint(&path_buf, "/usr/lib/locale/{s}", .{raw})) |p| {
        if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| return .installed else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => saw_stat_err = true,
        }
    } else |_| {
        saw_stat_err = true;
    }
    if (norm_opt) |norm| {
        if (!std.mem.eql(u8, norm, raw)) {
            if (std.fmt.bufPrint(&path_buf, "/usr/lib/locale/{s}", .{norm})) |p| {
                if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| return .installed else |err| switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    else => saw_stat_err = true,
                }
            } else |_| {
                saw_stat_err = true;
            }
        }
    }

    const f = std.Io.Dir.cwd().openFile(io, "/usr/lib/locale/locale-archive", .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return if (saw_stat_err) .unknown else .missing,
        else => return .unknown,
    };
    defer f.close(io);
    var hdr: [20]u8 = undefined;
    if ((f.readPositionalAll(io, &hdr, 0) catch return .unknown) != hdr.len) return .unknown;
    if (std.mem.readInt(u32, hdr[0..4], .little) != 0xde020109) return .unknown;
    const nh_off: u64 = std.mem.readInt(u32, hdr[8..12], .little);
    const nh_size: usize = std.mem.readInt(u32, hdr[16..20], .little);
    if (nh_size == 0 or nh_size > 65536) return .unknown;

    var slot_idx: usize = 0;
    var table_chunk: [12 * 128]u8 = undefined;
    while (slot_idx < nh_size) {
        const batch: usize = @min(@as(usize, 128), nh_size - slot_idx);
        const want_bytes: usize = batch * 12;
        if ((f.readPositionalAll(io, table_chunk[0..want_bytes], nh_off + @as(u64, slot_idx * 12)) catch return .unknown) != want_bytes) return .unknown;
        for (0..batch) |bi| {
            const base = bi * 12;
            const name_off = std.mem.readInt(u32, table_chunk[base + 4 ..][0..4], .little);
            const locrec_off = std.mem.readInt(u32, table_chunk[base + 8 ..][0..4], .little);
            if (name_off == 0 or locrec_off == 0) continue;
            var name_buf: [128]u8 = undefined;
            const n = f.readPositionalAll(io, &name_buf, name_off) catch return .unknown;
            if (n == 0) {
                saw_archive_partial = true;
                continue;
            }
            const nul_pos = std.mem.indexOfScalar(u8, name_buf[0..n], 0) orelse {
                saw_archive_partial = true;
                continue;
            };
            const entry_name = name_buf[0..nul_pos];
            if (std.mem.eql(u8, entry_name, raw)) return .installed;
            if (norm_opt) |norm| {
                if (std.mem.eql(u8, entry_name, norm)) return .installed;
            }
        }
        slot_idx += batch;
    }
    return if (saw_stat_err or saw_archive_partial) .unknown else .missing;
}

fn checkLinuxLocaleInstalled(io: std.Io, raw_in: []const u8) LocaleProbeState {
    const raw = std.mem.trim(u8, raw_in, " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, "C") or std.mem.eql(u8, raw, "POSIX")) return .installed;
    if (raw.len > 96 or std.mem.indexOfScalar(u8, raw, '/') != null or std.mem.indexOfScalar(u8, raw, 0) != null) return .missing;

    linux_locale_cache_mutex.lockUncancelable(io);
    for (linux_locale_cache[0..linux_locale_cache_len]) |*entry| {
        if (std.mem.eql(u8, entry.name[0..entry.len], raw)) {
            const res: LocaleProbeState = if (entry.installed) .installed else .missing;
            linux_locale_cache_mutex.unlock(io);
            return res;
        }
    }
    linux_locale_cache_mutex.unlock(io);

    const probed = isLinuxLocaleInstalledUncached(io, raw);
    // Only cache positive hits so newly installed locales or locale-archive updates are picked up immediately (R6).
    if (probed != .installed) return probed;

    linux_locale_cache_mutex.lockUncancelable(io);
    var already = false;
    for (linux_locale_cache[0..linux_locale_cache_len]) |*entry| {
        if (std.mem.eql(u8, entry.name[0..entry.len], raw)) {
            already = true;
            break;
        }
    }
    if (!already and linux_locale_cache_len < linux_locale_cache.len) {
        var slot = &linux_locale_cache[linux_locale_cache_len];
        slot.len = @intCast(raw.len);
        @memcpy(slot.name[0..raw.len], raw);
        slot.installed = (probed == .installed);
        linux_locale_cache_len += 1;
    }
    linux_locale_cache_mutex.unlock(io);
    return probed;
}

fn isLinuxLocaleInstalled(io: std.Io, raw_in: []const u8) bool {
    return checkLinuxLocaleInstalled(io, raw_in) == .installed;
}

fn sanitizeUnavailableLinuxLocaleEnv(io: std.Io, env: *std.process.Environ.Map) !void {
    if (comptime builtin.os.tag != .linux) return;
    if (env.get("LOCPATH") != null) return;

    var fallback_opt: ?[]const u8 = null;
    for ([_][]const u8{
        "LC_ALL",
        "LANG",
        "LC_CTYPE",
        "LC_MESSAGES",
        "LC_COLLATE",
        "LC_NUMERIC",
        "LC_TIME",
        "LC_MONETARY",
    }) |key| {
        const val = env.get(key) orelse continue;
        if (checkLinuxLocaleInstalled(io, val) != .missing) continue;
        const fb = fallback_opt orelse blk: {
            const chosen: []const u8 = if (checkLinuxLocaleInstalled(io, "C.UTF-8") == .installed) "C.UTF-8" else "C";
            fallback_opt = chosen;
            break :blk chosen;
        };
        try env.put(key, fb);
    }
}

fn prepareSanitizedEnvOrMinimal(
    io: std.Io,
    alloc: std.mem.Allocator,
    base_env: ?*const std.process.Environ.Map,
    policy: SandboxPolicy,
) !std.process.Environ.Map {
    var out = if (base_env) |em|
        try buildSanitizedChildEnvImpl(alloc, em, policy)
    else blk: {
        var minimal: std.process.Environ.Map = .init(alloc);
        defer minimal.deinit();
        try minimal.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        break :blk try buildSanitizedChildEnvImpl(alloc, &minimal, policy);
    };
    errdefer out.deinit();
    try sanitizeUnavailableLinuxLocaleEnv(io, &out);
    return out;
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
        var sanitized = try prepareSanitizedEnvOrMinimal(io, alloc, env_map, policy);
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

    var sanitized = try prepareSanitizedEnvOrMinimal(io, alloc, env_map, canon_policy);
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

    const spawn_cwd: std.process.Child.Cwd = if (opts.cwd_dir) |d|
        .{ .dir = d }
    else if (cwd_path) |p|
        .{ .path = p }
    else
        .inherit;
    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = "/usr/bin/sandbox-exec" } },
        .argv = argv.items,
        .cwd = spawn_cwd,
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

    const spawn_cwd: std.process.Child.Cwd = if (opts.cwd_dir) |d|
        .{ .dir = d }
    else if (cwd_path) |p|
        .{ .path = p }
    else
        .inherit;
    var child = try std.process.spawn(io, .{
        .exe = exe_spec,
        .argv = &argv,
        .cwd = spawn_cwd,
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

    // write requires prior read on existing file (UNREAD_FILE), then captures BlobStore snapshot after read
    {
        var sched0 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched0.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{
            .call_id = "w_unread_deny",
            .name = "write",
            .args_json = "{\"path\":\"unread_write.txt\",\"content\":\"new content\\n\"}",
        });
        const r0 = try sched0.joinAll();
        try std.testing.expect(r0[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r0[0].content, "UNREAD_FILE") != null);

        var sched_r = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_r.submitAtSlot(.{ .step_idx = 6, .tool_index = 0 }, .{
            .call_id = "r_unread_ok",
            .name = "read",
            .args_json = "{\"path\":\"unread_write.txt\"}",
        });
        const rr = try sched_r.joinAll();
        try std.testing.expect(!rr[0].is_error);

        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 7, .tool_index = 0 }, .{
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
        const nested_timeout_args = if (comptime builtin.os.tag == .linux)
            "{\"command\":\"timeout 7 sleep 4\",\"timeout\":0.12}"
        else
            "{\"command\":\"sh -c 'sleep 4'\",\"timeout\":0.12}";
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "b_nested_timeout",
            .name = "bash",
            .args_json = nested_timeout_args,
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

test "hardening: C1 host spill dir isolation & permissions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    var created_spill_dir: []const u8 = "";
    defer if (created_spill_dir.len > 0) gpa.free(created_spill_dir);
    defer if (created_spill_dir.len > 0) {
        std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, created_spill_dir, .{})) catch unreachable;
    };

    var l0_arena = std.heap.ArenaAllocator.init(gpa);
    defer l0_arena.deinit();
    var jobs = JobManager.init(l0_arena.allocator(), io);
    defer jobs.deinit();
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    var sched = Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);
    try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
        .call_id = "c1_spill",
        .name = "bash",
        .args_json = "{\"command\":\"seq 1 12000\"}",
        .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
    });
    const r = try sched.joinAll();
    try std.testing.expect(!r[0].is_error);
    try std.testing.expect(r[0].output_truncated);
    try std.testing.expect(std.mem.indexOf(u8, r[0].content, "zbit-host-spill-") != null);
    const marker = "zbit-bash-";
    const mpos = std.mem.indexOf(u8, r[0].content, marker).?;
    const p_start = std.mem.lastIndexOfScalar(u8, r[0].content[0..mpos], ' ').? + 1;
    const p_end = std.mem.indexOfScalarPos(u8, r[0].content, mpos, ']').?;
    const spill_path = r[0].content[p_start..p_end];
    const st = try std.Io.Dir.cwd().statFile(io, spill_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, st.kind);
    if (comptime builtin.os.tag == .linux) {
        try std.testing.expectEqual(@as(u32, 0o600), @backingInt(st.permissions) & 0o777);
    }
    const dir_path = std.fs.path.dirname(spill_path).?;
    created_spill_dir = try gpa.dupe(u8, dir_path);
    try std.testing.expect(!pathHasWorkspacePrefix(dir_path, ws_abs));
    const dst = try std.Io.Dir.cwd().statFile(io, dir_path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.directory, dst.kind);
    if (comptime builtin.os.tag == .linux) {
        try std.testing.expectEqual(@as(u32, 0o700), @backingInt(dst.permissions) & 0o777);
    }
}

test "hardening: C2/H3/H1 workspace symlink containment, missing/.., symlink edit reject & write STALE_FILE" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/sub");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/real.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/  leading.txt", .data = "spaced\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/unread.txt", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "secret\n" });

    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);
    const out_abs = try tmp.dir.realPathFileAlloc(io, "outside", gpa);
    defer gpa.free(out_abs);
    const real_abs = try tmp.dir.realPathFileAlloc(io, "ws/real.txt", gpa);
    defer gpa.free(real_abs);

    // Symlink pointing outside workspace and symlink pointing to inside file
    const link_out = try std.fs.path.join(gpa, &.{ ws_abs, "link_out" });
    defer gpa.free(link_out);
    try std.Io.Dir.cwd().symLink(io, out_abs, link_out, .{ .is_directory = true });
    const link_in = try std.fs.path.join(gpa, &.{ ws_abs, "link_in.txt" });
    defer gpa.free(link_in);
    try std.Io.Dir.cwd().symLink(io, real_abs, link_in, .{});

    // C2: symlink + .. escapes must fail closed; missing/../ must fail closed; valid new nested target succeeds
    try std.testing.expect(!isPathInsideWorkspace(io, gpa, ws_abs, "link_out/secret.txt"));
    try std.testing.expect(!isPathInsideWorkspace(io, gpa, ws_abs, "link_out/../real.txt"));
    try std.testing.expect(!isPathInsideWorkspace(io, gpa, ws_abs, "missing/../real.txt"));
    try std.testing.expect(!isPathInsideWorkspace(io, gpa, ws_abs, "real.txt\x00"));
    try std.testing.expect(isPathInsideWorkspace(io, gpa, ws_abs, "sub/new_nested/file.txt"));

    var l0_arena = std.heap.ArenaAllocator.init(gpa);
    defer l0_arena.deinit();
    var jobs = JobManager.init(l0_arena.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var blobs = store.BlobStore.init(ws_abs);
    jobs.attachBlobStore(&blobs);

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // Preserving leading whitespace in filename (no trim!)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "r_space",
            .name = "read",
            .args_json = "{\"path\":\"  leading.txt\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "spaced") != null);
    }

    // Read offset past EOF fails and must NOT record FileReadState
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "r_eof",
            .name = "read",
            .args_json = "{\"path\":\"real.txt\",\"offset\":99}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "e_after_eof",
            .name = "edit",
            .args_json = "{\"path\":\"real.txt\",\"old_text\":\"hello\",\"new_text\":\"world\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "UNREAD_FILE") != null);
    }

    // Reading symlink records real target too, while editing/writing the symlink itself is rejected
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "r_link",
            .name = "read",
            .args_json = "{\"path\":\"link_in.txt\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "e_link",
            .name = "edit",
            .args_json = "{\"path\":\"link_in.txt\",\"old_text\":\"hello\",\"new_text\":\"bye\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 1 }, .{
            .call_id = "w_link",
            .name = "write",
            .args_json = "{\"path\":\"link_in.txt\",\"content\":\"hijack\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(r[1].is_error);
    }
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{
            .call_id = "e_real",
            .name = "edit",
            .args_json = "{\"path\":\"real.txt\",\"old_text\":\"hello\",\"new_text\":\"updated\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
    }

    // H1: write to previously-read file after external modification fails with STALE_FILE; unread overwrite fails with UNREAD_FILE; new file creation succeeds
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/real.txt", .data = "external_change\n" });
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 6, .tool_index = 0 }, .{
            .call_id = "w_stale",
            .name = "write",
            .args_json = "{\"path\":\"real.txt\",\"content\":\"clobber\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 6, .tool_index = 1 }, .{
            .call_id = "w_unread",
            .name = "write",
            .args_json = "{\"path\":\"unread.txt\",\"content\":\"new_unread\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 6, .tool_index = 2 }, .{
            .call_id = "w_brand_new",
            .name = "write",
            .args_json = "{\"path\":\"brand_new.txt\",\"content\":\"fresh\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "STALE_FILE") != null);
        try std.testing.expect(r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "UNREAD_FILE") != null);
        try std.testing.expect(!r[2].is_error);
    }
}

test "hardening: H10/H12/M6 fuzzy untouched smart-quotes, diff bailout, EditMaxBytes & single-line UTF-8 read" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    // Line with smart quotes & trailing spaces that MUST remain untouched when fuzzy-matching another line
    const orig = "const banner = \xE2\x80\x9Ckeep_me\xE2\x80\x9D;   \nconst val = \xE2\x80\x9Ctarget\xE2\x80\x9D;   \n";
    try tmp.dir.writeFile(io, .{ .sub_path = "fuzzy.txt", .data = orig });

    // >50 KiB single line ending in multi-byte UTF-8 boundary
    var long_line = try gpa.alloc(u8, 60 * 1024);
    defer gpa.free(long_line);
    @memset(long_line[0..], 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "single_long.txt", .data = long_line });

    var l0_arena = std.heap.ArenaAllocator.init(gpa);
    defer l0_arena.deinit();
    var jobs = JobManager.init(l0_arena.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // Read then fuzzy edit
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "r_fuzzy",
            .name = "read",
            .args_json = "{\"path\":\"fuzzy.txt\"}",
        });
        const r1 = try sched.joinAll();
        try std.testing.expect(!r1[0].is_error);

        var sched2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched2.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "e_fuzzy",
            .name = "edit",
            .args_json = "{\"path\":\"fuzzy.txt\",\"old_text\":\"const val = \\\"target\\\";\",\"new_text\":\"const val = \\\"done\\\";\"}",
        });
        const r2 = try sched2.joinAll();
        try std.testing.expect(!r2[0].is_error);
        const after = try tmp.dir.readFileAlloc(io, "fuzzy.txt", gpa, .limited(4096));
        defer gpa.free(after);
        try std.testing.expectEqualStrings("const banner = \xE2\x80\x9Ckeep_me\xE2\x80\x9D;   \nconst val = \"done\";   \n", after);
    }

    // Single-line >50 KiB gives helpful truncation note without suggesting offset=2
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "r_long",
            .name = "read",
            .args_json = "{\"path\":\"single_long.txt\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "single line exceeds 50 KiB") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "offset=2") == null);
    }

    // H12: buildDiffDisplayJson bails cleanly when lines exceed 100k
    {
        var huge = try gpa.alloc(u8, 220_000);
        defer gpa.free(huge);
        var i: usize = 0;
        while (i < huge.len) : (i += 2) {
            huge[i] = 'x';
            huge[i + 1] = '\n';
        }
        const dj = (try buildDiffDisplayJson(gpa, "huge.txt", huge, "x\n")).?;
        defer gpa.free(dj);
        try std.testing.expect(std.mem.indexOf(u8, dj, "\"truncated\":true") != null);
    }
}

test "hardening: H4/M8/M9/M10/M11 gitignore ancestor+BOM+negation, symlink skip, UTF-8 regex, literal braces" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/sub/foo/deep");
    try tmp.dir.createDirPath(io, "repo/build");
    try tmp.dir.createDirPath(io, "outside");
    // UTF-8 BOM + anchored /sub/secret.txt + /*.log + build/* + !build/keep.txt + **/foo/**
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "\xEF\xBB\xBF/sub/secret.txt\n/*.log\nbuild/*\n!build/keep.txt\n**/foo/**\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/top.log", .data = "match_me\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/nested.log", .data = "match_me nested\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/secret.txt", .data = "match_me secret\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/foo/deep/a.zig", .data = "struct { 中文: u8 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/build/keep.txt", .data = "match_me keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/code.zig", .data = "fn foo() {\n    const x = \x41;\n    // \xE4\xB8\xAD\xE6\x96\x87\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/escape.txt", .data = "match_me outside\n" });

    const repo_abs = try tmp.dir.realPathFileAlloc(io, "repo", gpa);
    defer gpa.free(repo_abs);
    const out_file_abs = try tmp.dir.realPathFileAlloc(io, "outside/escape.txt", gpa);
    defer gpa.free(out_file_abs);
    const sym_in_repo = try std.fs.path.join(gpa, &.{ repo_abs, "escape_link.txt" });
    defer gpa.free(sym_in_repo);
    try std.Io.Dir.cwd().symLink(io, out_file_abs, sym_in_repo, .{});

    var l0_arena = std.heap.ArenaAllocator.init(gpa);
    defer l0_arena.deinit();
    var jobs = JobManager.init(l0_arena.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(repo_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // find in sub respects ancestor /sub/secret.txt and **/foo/** while still matching nested.log (since /*.log is anchored to repo root) and never following outside symlink
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "f_sub",
            .name = "find",
            .args_json = "{\"path\":\"sub\",\"pattern\":\"*\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{
            .call_id = "f_all",
            .name = "find",
            .args_json = "{\"path\":\".\",\"pattern\":\"*\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "code.zig") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "nested.log") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "secret.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "a.zig") == null);

        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "escape_link.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "top.log") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "keep.txt") != null);
    }

    // grep: literal `{`, \x41, UTF-8 class [一-龥], rejected \1 backreference, outside symlink ignored
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "g_brace",
            .name = "grep",
            .args_json = "{\"pattern\":\"fn foo\\\\(\\\\) \\\\{\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{
            .call_id = "g_raw_brace",
            .name = "grep",
            .args_json = "{\"pattern\":\"foo\\\\(\\\\) {\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 2 }, .{
            .call_id = "g_utf8",
            .name = "grep",
            .args_json = "{\"pattern\":\"[\xE4\xB8\x80-\xE9\xBE\xA5]+\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 3 }, .{
            .call_id = "g_backref",
            .name = "grep",
            .args_json = "{\"pattern\":\"(a)\\\\1\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 4 }, .{
            .call_id = "g_symlink",
            .name = "grep",
            .args_json = "{\"pattern\":\"match_me outside\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "code.zig") != null);
        try std.testing.expect(!r[2].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "code.zig") != null);
        try std.testing.expect(r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "UnsupportedRegexFeature") != null);
        try std.testing.expect(!r[4].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "no matches") != null);
    }
}

test "hardening: H5/H6/L3/M13/M14 quiet pipe, background hard timeout, core rejection, cwd preview, validator parity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    // M13 validator parity
    {
        const mixed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"path\":\"a\",\"old_text\":\"x\",\"new_text\":\"y\",\"edits\":[]}", .{});
        defer mixed.deinit();
        const m1 = (try validateBuiltinToolArgsJson(gpa, "edit", mixed.value.object)).?;
        gpa.free(m1);
        const bad_edit_null = try std.json.parseFromSlice(std.json.Value, gpa, "{\"path\":\"a\",\"edits\":null}", .{});
        defer bad_edit_null.deinit();
        const m2 = (try validateBuiltinToolArgsJson(gpa, "edit", bad_edit_null.value.object)).?;
        gpa.free(m2);
        const bad_find = try std.json.parseFromSlice(std.json.Value, gpa, "{\"pattern\":\"\"}", .{});
        defer bad_find.deinit();
        const m3 = (try validateBuiltinToolArgsJson(gpa, "find", bad_find.value.object)).?;
        gpa.free(m3);
        const bad_bash = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"ls\",\"cwd\":null,\"timeout_ms\":null,\"background\":\"yes\"}", .{});
        defer bad_bash.deinit();
        const m4 = (try validateBuiltinToolArgsJson(gpa, "bash", bad_bash.value.object)).?;
        gpa.free(m4);
        const ok_bash_nulls = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"ls\",\"cwd\":null,\"timeout_ms\":null,\"extra_write_roots\":null,\"sandbox_unrestricted\":\"true\"}", .{});
        defer ok_bash_nulls.deinit();
        try std.testing.expect((try validateBuiltinToolArgsJson(gpa, "bash", ok_bash_nulls.value.object)) == null);
    }

    // M14 cwd preview
    {
        const preview = (try buildApprovalPreviewJsonWithCwd(io, gpa, ws_abs, "bash", "{\"command\":\"pwd\",\"cwd\":\"sub\"}")).?;
        defer gpa.free(preview);
        try std.testing.expect(std.mem.indexOf(u8, preview, "[cwd: sub]") != null);
    }

    // L3 core profile rejects background & idle_timeout_ms
    {
        var l0_arena = std.heap.ArenaAllocator.init(gpa);
        defer l0_arena.deinit();
        var jobs = JobManager.init(l0_arena.allocator(), io);
        defer jobs.deinit();
        var core_reg = try Registry.initProfile(gpa, .core, false);
        defer core_reg.deinit();
        var l2_arena = std.heap.ArenaAllocator.init(gpa);
        defer l2_arena.deinit();
        var sched = Scheduler.init(l2_arena.allocator(), io, &jobs, &core_reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "c_bg",
            .name = "bash",
            .args_json = "{\"command\":\"echo hi\",\"background\":true}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{
            .call_id = "c_idle",
            .name = "bash",
            .args_json = "{\"command\":\"echo hi\",\"idle_timeout_ms\":500}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "CORE_FOREGROUND_ONLY") != null);
        try std.testing.expect(r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "CORE_FOREGROUND_ONLY") != null);
    }

    // H5 quiet orphan pipe WITHOUT >/dev/null + H6 background hard_ms kill
    {
        var l0_arena = std.heap.ArenaAllocator.init(gpa);
        defer l0_arena.deinit();
        var jobs = JobManager.init(l0_arena.allocator(), io);
        defer jobs.deinit();
        var reg = try Registry.init(gpa, false);
        defer reg.deinit();
        var l2_arena = std.heap.ArenaAllocator.init(gpa);
        defer l2_arena.deinit();
        const l2 = l2_arena.allocator();

        var sched1 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const t0 = nowMonotonicMs(io);
        try sched1.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "b_quiet_orphan",
            .name = "bash",
            .args_json = "{\"command\":\"(sleep 5) & echo PIPE_QUIET\",\"timeout\":5}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r1 = try sched1.joinAll();
        const elapsed1 = nowMonotonicMs(io) - t0;
        try std.testing.expect(!r1[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r1[0].content, "PIPE_QUIET") != null);
        try std.testing.expect(elapsed1 < 2_000);

        var sched2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched2.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "b_bg_hard",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 30\",\"background\":true,\"timeout\":0.15}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const bg_r = try sched2.joinAll();
        try std.testing.expect(!bg_r[0].is_error);
        const jnum = jobs.next_job_id - 1;
        const jid = try l2.print("job_{d}", .{jnum});

        var sched3 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const w_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = jid, .timeout_ms = 2000 }, .{});
        try sched3.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "j_wait", .name = "job", .args_json = w_args });
        const wr = try sched3.joinAll();
        try std.testing.expect(wr[0].is_error);

        // Codex PR #58 P1: background shell with detached /dev/null child completes immediately without spinning JobManager.deinit()
        var sched4 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const dt0 = nowMonotonicMs(io);
        try sched4.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "b_bg_detached",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 3 >/dev/null 2>&1 & echo BG_DETACHED\",\"background\":true,\"timeout\":0.4}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const dt_r = try sched4.joinAll();
        try std.testing.expect(!dt_r[0].is_error);
        const dt_jid = try l2.print("job_{d}", .{jobs.next_job_id - 1});
        var sched5 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const dt_wargs = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = dt_jid, .timeout_ms = 2000 }, .{});
        try sched5.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{ .call_id = "j_wait_dt", .name = "job", .args_json = dt_wargs });
        const dt_wr = try sched5.joinAll();
        try std.testing.expect(!dt_wr[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, dt_wr[0].content, "BG_DETACHED") != null);
        try std.testing.expect(nowMonotonicMs(io) - dt0 < 1_500);
    }
}

test "qa read adversarial: 0-byte, no-newline, CRLF, dir paging, UTF-8 boundaries, >100KB single-line, >10MB SHA-256, FIFO reject, CountingAllocator" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, "paged_dir/sub_d");
    for (0..10) |i| {
        var nb: [32]u8 = undefined;
        const p = try std.fmt.bufPrint(&nb, "paged_dir/f_{d:0>2}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "x\n" });
    }
    try tmp.dir.symLink(io, "f_00.txt", "paged_dir/link_00.txt", .{});

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "no_nl.txt", .data = "line1\nline2_no_nl" });
    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "r1\r\nr2\r\n" });

    // Multi-byte CJK (3B) + Emoji (4B) crossing ~4 KiB and 50 KiB boundaries
    {
        var utf8_w: std.Io.Writer.Allocating = .init(gpa);
        defer utf8_w.deinit();
        while (utf8_w.written().len < 70 * 1024) {
            try utf8_w.writer.writeAll("中🚀文测试_line_payload_");
            try utf8_w.writer.writeAll("🚀中🚀中🚀\n");
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "utf8_multi.txt", .data = utf8_w.written() });
    }

    // >100 KiB single-line file with multi-byte UTF-8 across the 50 KiB cut point
    {
        var sl_w: std.Io.Writer.Allocating = .init(gpa);
        defer sl_w.deinit();
        while (sl_w.written().len < 110 * 1024) {
            try sl_w.writer.writeAll("中🚀"); // 7 bytes, crosses 50*1024 mid-codepoint!
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "single_110k_utf8.txt", .data = sl_w.written() });
    }

    // >10 MiB file for full SHA-256 read + paging + tail edit
    {
        var big_w: std.Io.Writer.Allocating = .init(gpa);
        defer big_w.deinit();
        var line_i: usize = 0;
        while (big_w.written().len < 10 * 1024 * 1024 + 512 * 1024) : (line_i += 1) {
            try big_w.writer.print("row_{d:0>6}_0123456789abcdef0123456789abcdef0123456789abcdef\n", .{line_i});
        }
        try big_w.writer.writeAll("TAIL_UNIQUE_TARGET\n");
        try tmp.dir.writeFile(io, .{ .sub_path = "big_10mb.txt", .data = big_w.written() });
    }

    // 1 MiB file for CountingAllocator test
    {
        var mid_w: std.Io.Writer.Allocating = .init(gpa);
        defer mid_w.deinit();
        for (0..16_000) |i| {
            try mid_w.writer.print("mid_line_{d:0>5}_abcdefghijklmnopqrstuvwxyz0123456789\n", .{i});
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "mid_1mb.txt", .data = mid_w.written() });
    }

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    if (comptime builtin.os.tag == .linux) {
        const fifo_path = try gpa.print("{s}/test_fifo", .{ws_abs});
        defer gpa.free(fifo_path);
        const fifo_z = try gpa.dupeSentinel(u8, fifo_path, 0);
        defer gpa.free(fifo_z);
        const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo_z.ptr, std.os.linux.S.IFIFO | 0o600, 0);
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    }

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var l2_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(l2_count.allocator());
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 1. 0-byte, no-newline, CRLF, dir paging
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "r_empty", .name = "read", .args_json = "{\"path\":\"empty.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "r_nonl", .name = "read", .args_json = "{\"path\":\"no_nl.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "r_crlf", .name = "read", .args_json = "{\"path\":\"crlf.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{ .call_id = "r_dir", .name = "read", .args_json = "{\"path\":\"paged_dir\",\"offset\":3,\"limit\":4}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{ .call_id = "r_dir_all", .name = "read", .args_json = "{\"path\":\"paged_dir\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expectEqualStrings("", r[0].content);
        try std.testing.expect(!r[1].is_error);
        try std.testing.expectEqualStrings("line1\nline2_no_nl", r[1].content);
        try std.testing.expect(!r[2].is_error);
        try std.testing.expectEqualStrings("r1\r\nr2\r\n", r[2].content);
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "Showing entries 3-6 of 12") != null);
        try std.testing.expect(!r[4].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "sub_d/") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "link_00.txt@") != null);
    }

    // 2. Multi-byte UTF-8 boundary across 4 KiB / 50 KiB + >100 KiB single-line UTF-8
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "r_u8", .name = "read", .args_json = "{\"path\":\"utf8_multi.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{ .call_id = "r_sl", .name = "read", .args_json = "{\"path\":\"single_110k_utf8.txt\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r[0].content));
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(r[1].output_truncated);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r[1].content));
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "single line exceeds 50 KiB") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "offset=2") == null);
    }

    // 3. >10 MiB full SHA-256 read + offset/limit paging + edit tail + FIFO rejection + OOB offset stale guard
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{ .call_id = "r_10m", .name = "read", .args_json = "{\"path\":\"big_10mb.txt\",\"offset\":1,\"limit\":10}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);

        // Edit line at end of 10.5 MiB file proves full SHA-256 was computed
        var sched2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched2.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "e_10m",
            .name = "edit",
            .args_json = "{\"path\":\"big_10mb.txt\",\"old_text\":\"TAIL_UNIQUE_TARGET\",\"new_text\":\"TAIL_PATCHED\"}",
        });
        const r2 = try sched2.joinAll();
        try std.testing.expect(!r2[0].is_error);

        // Modify externally, then try OOB offset read -> must fail AND keep STALE_FILE protection intact!
        try tmp.dir.writeFile(io, .{ .sub_path = "no_nl.txt", .data = "changed\n" });
        var sched_r_good = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_r_good.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{ .call_id = "r_good", .name = "read", .args_json = "{\"path\":\"no_nl.txt\"}" });
        _ = try sched_r_good.joinAll();
        try tmp.dir.writeFile(io, .{ .sub_path = "no_nl.txt", .data = "externally_changed\n" });
        var sched_oob = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_oob.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{ .call_id = "r_oob", .name = "read", .args_json = "{\"path\":\"no_nl.txt\",\"offset\":999}" });
        const roob = try sched_oob.joinAll();
        try std.testing.expect(roob[0].is_error);
        var sched_e_stale = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_e_stale.submitAtSlot(.{ .step_idx = 6, .tool_index = 0 }, .{
            .call_id = "e_stale",
            .name = "edit",
            .args_json = "{\"path\":\"no_nl.txt\",\"old_text\":\"externally_changed\",\"new_text\":\"nope\"}",
        });
        const restale = try sched_e_stale.joinAll();
        try std.testing.expect(restale[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, restale[0].content, "STALE_FILE") != null);
    }

    if (comptime builtin.os.tag == .linux) {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 7, .tool_index = 0 }, .{ .call_id = "r_fifo", .name = "read", .args_json = "{\"path\":\"test_fifo\"}" });
        try sched.submitAtSlot(.{ .step_idx = 7, .tool_index = 1 }, .{ .call_id = "w_fifo", .name = "write", .args_json = "{\"path\":\"test_fifo\",\"content\":\"x\"}" });
        const rf = try sched.joinAll();
        try std.testing.expect(rf[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rf[0].content, "not a regular file") != null);
        try std.testing.expect(rf[1].is_error);
    }

    // 4. CountingAllocator: read allocates O(output) on L2 and 0 permanent bytes on L0
    {
        var sched_prime = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_prime.submitAtSlot(.{ .step_idx = 8, .tool_index = 0 }, .{ .call_id = "r_p", .name = "read", .args_json = "{\"path\":\"mid_1mb.txt\"}" });
        _ = try sched_prime.joinAll();

        _ = l2_arena.reset(.free_all);
        const l0_live_before = l0_count.live_bytes;
        l0_count.resetPeak();
        l2_count.resetCounts();

        var fresh_l2_arena = std.heap.ArenaAllocator.init(l2_count.allocator());
        defer fresh_l2_arena.deinit();
        var sched_c = Scheduler.init(fresh_l2_arena.allocator(), io, &jobs, &reg, null, null);
        try sched_c.submitAtSlot(.{ .step_idx = 9, .tool_index = 0 }, .{ .call_id = "r_c", .name = "read", .args_json = "{\"path\":\"mid_1mb.txt\"}" });
        const rc = try sched_c.joinAll();
        try std.testing.expect(!rc[0].is_error);
        try std.testing.expectEqual(l0_live_before, l0_count.live_bytes);
        try std.testing.expect(l0_count.peak_live_bytes -| l0_live_before <= 256 * 1024);
        try std.testing.expect(l2_count.peak_live_bytes <= 128 * 1024);
        try std.testing.expect(l2_count.bytes_allocated <= 128 * 1024);
    }
}

test "qa edit & write adversarial: unordered/adjacent edits, replace_all >32MB/500k cap, missing/.., >32MB write reject, nested dir, 0-byte, CountingAllocator" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/sub");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/important.txt", .data = "secret_keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/adj.txt", .data = "line1\nabcd\nline3\nline4\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/dup.txt", .data = "dup\nmiddle\ndup\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/same_line_fuzzy.txt",
        .data = "const a = \xE2\x80\x9Ckeep\xE2\x80\x9D; const b = \xE2\x80\x9Ctarget\xE2\x80\x9D;  \u{00A0}\n",
    });

    // 400 KiB 'a' file for >32 MiB expansion test + 510 KiB 'a' file for >500k span cap
    {
        const buf400 = try gpa.alloc(u8, 400_000);
        defer gpa.free(buf400);
        @memset(buf400, 'a');
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/expand_400k.txt", .data = buf400 });

        const buf510 = try gpa.alloc(u8, 510_000);
        defer gpa.free(buf510);
        @memset(buf510, 'a');
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/spans_510k.txt", .data = buf510 });
    }

    // >32 MiB existing file for write pre-mutation rejection
    {
        var huge_file = try tmp.dir.createFile(io, "ws/huge_33m.bin", .{});
        defer huge_file.close(io);
        const pad = try gpa.alloc(u8, 1024 * 1024);
        defer gpa.free(pad);
        @memset(pad, 'Z');
        for (0..33) |_| {
            try huge_file.writeStreamingAll(io, pad);
        }
    }

    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);
    const out_abs = try tmp.dir.realPathFileAlloc(io, "outside", gpa);
    defer gpa.free(out_abs);
    const link_out = try std.fs.path.join(gpa, &.{ ws_abs, "link_out" });
    defer gpa.free(link_out);
    try std.Io.Dir.cwd().symLink(io, out_abs, link_out, .{ .is_directory = true });
    const imp_abs = try tmp.dir.realPathFileAlloc(io, "ws/important.txt", gpa);
    defer gpa.free(imp_abs);
    const link_file = try std.fs.path.join(gpa, &.{ ws_abs, "link_imp.txt" });
    defer gpa.free(link_file);
    try std.Io.Dir.cwd().symLink(io, imp_abs, link_file, .{});

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // Prime reads
    for ([_][]const u8{ "adj.txt", "dup.txt", "same_line_fuzzy.txt", "expand_400k.txt", "spans_510k.txt" }) |p| {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const args = try std.json.Stringify.valueAlloc(l2, .{ .path = p }, .{});
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = p, .name = "read", .args_json = args });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
    }

    // 1. Unordered + adjacent edits + CountingAllocator check (scratch released immediately!)
    {
        const l0_live_before = l0_count.live_bytes;
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "e_unord",
            .name = "edit",
            .args_json = "{\"path\":\"adj.txt\",\"edits\":[{\"old_text\":\"line4\",\"new_text\":\"L4\"},{\"old_text\":\"cd\",\"new_text\":\"CD\"},{\"old_text\":\"ab\",\"new_text\":\"AB\"}]}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expectEqual(l0_live_before, l0_count.live_bytes);
        const disk = try tmp.dir.readFileAlloc(io, "ws/adj.txt", gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("line1\nABCD\nline3\nL4\n", disk);
    }

    // 2. Duplicate ambiguity + H10 same-line smart-quote & NBSP preservation
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "e_dup",
            .name = "edit",
            .args_json = "{\"path\":\"dup.txt\",\"old_text\":\"dup\",\"new_text\":\"X\"}",
        });
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 1 }, .{
            .call_id = "e_same",
            .name = "edit",
            .args_json = "{\"path\":\"same_line_fuzzy.txt\",\"old_text\":\"const b = \\\"target\\\";\",\"new_text\":\"const b = \\\"done\\\";\"}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "multiple") != null);
        try std.testing.expect(!r[1].is_error);
        const disk = try tmp.dir.readFileAlloc(io, "ws/same_line_fuzzy.txt", gpa, .limited(4096));
        defer gpa.free(disk);
        try std.testing.expectEqualStrings("const a = \xE2\x80\x9Ckeep\xE2\x80\x9D; const b = \"done\";  \u{00A0}\n", disk);
    }

    // 3. replace_all >500k spans & >32 MiB expansion rejected cleanly BEFORE massive allocation
    {
        const peak_before = l0_count.live_bytes;
        var big_rep: [1024]u8 = undefined;
        @memset(&big_rep, 'Z');
        const args_400 = try std.json.Stringify.valueAlloc(l2, .{
            .path = "expand_400k.txt",
            .old_text = "a",
            .new_text = &big_rep,
            .replace_all = true,
        }, .{});

        l0_count.resetCounts();
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "e_400", .name = "edit", .args_json = args_400 });
        const r400 = try sched.joinAll();
        try std.testing.expect(r400[0].is_error);
        try std.testing.expectEqual(peak_before, l0_count.live_bytes);
        // 400k * 1024B = ~400 MiB naive expansion rejected early at ~33k spans (< 6 MiB total allocated)
        try std.testing.expect(l0_count.bytes_allocated < 6 * 1024 * 1024);

        l0_count.resetCounts();
        var sched_510 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched_510.submitAtSlot(.{ .step_idx = 3, .tool_index = 1 }, .{
            .call_id = "e_510",
            .name = "edit",
            .args_json = "{\"path\":\"spans_510k.txt\",\"old_text\":\"a\",\"new_text\":\"bb\",\"replace_all\":true}",
        });
        const r510 = try sched_510.joinAll();
        try std.testing.expect(r510[0].is_error);
        try std.testing.expectEqual(peak_before, l0_count.live_bytes);
        try std.testing.expect(l0_count.bytes_allocated < 64 * 1024 * 1024);
    }

    // 4. Security: missing/../important.txt, final-component symlink & symlink_inside/../outside containment; write nested parent + 0-byte + >32 MiB reject
    {
        try std.testing.expect(!isPathInsideWorkspace(io, gpa, ws_abs, "link_out/../important.txt"));
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{ .call_id = "e_miss", .name = "edit", .args_json = "{\"path\":\"missing/../important.txt\",\"old_text\":\"a\",\"new_text\":\"b\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 1 }, .{ .call_id = "w_miss", .name = "write", .args_json = "{\"path\":\"missing/../important.txt\",\"content\":\"pwn\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 2 }, .{ .call_id = "w_sym", .name = "write", .args_json = "{\"path\":\"link_imp.txt\",\"content\":\"pwn\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 3 }, .{ .call_id = "w_nested", .name = "write", .args_json = "{\"path\":\"nested/deep/zero.txt\",\"content\":\"\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 4 }, .{ .call_id = "w_huge", .name = "write", .args_json = "{\"path\":\"huge_33m.bin\",\"content\":\"small\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 5 }, .{ .call_id = "e_sym", .name = "edit", .args_json = "{\"path\":\"link_imp.txt\",\"old_text\":\"secret\",\"new_text\":\"pwn\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(r[1].is_error);
        try std.testing.expect(r[2].is_error);
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(r[4].is_error);
        try std.testing.expect(r[5].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "32 MiB") != null);

        const imp = try tmp.dir.readFileAlloc(io, "ws/important.txt", gpa, .limited(256));
        defer gpa.free(imp);
        try std.testing.expectEqualStrings("secret_keep\n", imp);
        const zero = try tmp.dir.readFileAlloc(io, "ws/nested/deep/zero.txt", gpa, .limited(256));
        defer gpa.free(zero);
        try std.testing.expectEqualStrings("", zero);
        const hst = try tmp.dir.statFile(io, "ws/huge_33m.bin", .{});
        try std.testing.expectEqual(@as(u64, 33 * 1024 * 1024), hst.size);
    }

    // 5. Write content >32 MiB rejected before mutation
    {
        const over = try gpa.alloc(u8, EditMaxBytes + 64);
        defer gpa.free(over);
        @memset(over, 'x');
        const w_args = try std.json.Stringify.valueAlloc(l2, .{ .path = "over_32m.txt", .content = over }, .{});
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{ .call_id = "w_over", .name = "write", .args_json = w_args });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ws/over_32m.txt", .{}));
    }
}

test "qa find adversarial: globs, >256 brace limit, gitignore edge cases, >5000 files CountingAllocator" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/gen");
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "\xEF\xBB\xBF/build.zig\n/src/gen\n/*.log\nbuild/*\n!build/keep.zig\nfoo\\ \n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/gen/out.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/debug.log", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.log", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/keep.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/drop.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "foo ", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "q1.md", .data = "" });

    // >5,000 files across 52 subdirectories for CountingAllocator bounded memory test
    for (0..52) |d| {
        var db: [32]u8 = undefined;
        const dp = try std.fmt.bufPrint(&db, "bulk/d_{d:0>2}", .{d});
        try tmp.dir.createDirPath(io, dp);
        for (0..100) |f| {
            var fb: [48]u8 = undefined;
            const fp = try std.fmt.bufPrint(&fb, "bulk/d_{d:0>2}/f_{d:0>3}.txt", .{ d, f });
            try tmp.dir.writeFile(io, .{ .sub_path = fp, .data = "x\n" });
        }
    }

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var l2_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(l2_count.allocator());
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 1. Glob features + >256 brace combination budget + gitignore edge cases
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "f1", .name = "find", .args_json = "{\"pattern\":\"*.{zig,py,md}\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "f2", .name = "find", .args_json = "{\"pattern\":\"*\",\"path\":\"src\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "f3", .name = "find", .args_json = "{\"pattern\":\"?[0-9].md\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{ .call_id = "f4", .name = "find", .args_json = "{\"pattern\":\"{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{ .call_id = "f5", .name = "find", .args_json = "{\"pattern\":\"*\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "build/keep.zig") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "build/drop.zig") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "q1.md") != null);
        // Subdirectory path="src" respects root .gitignore /src/gen and allows src/build.zig + src/debug.log
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "build.zig") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "debug.log") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "gen/out.zig") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "q1.md") != null);
        // >256 brace combination finishes safely with no matches & truncated warning
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(r[3].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "(no matches)") != null);
        // Trailing escaped space `foo\ ` ignored; unanchored root.log ignored
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "foo ") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "root.log") == null);
    }

    // 2. >5,000-file walk under CountingAllocator: bounded L2 and 0 L0 growth
    {
        _ = l2_arena.reset(.free_all);
        var fresh_l2 = std.heap.ArenaAllocator.init(l2_count.allocator());
        defer fresh_l2.deinit();
        l2_count.resetCounts();
        const l0_live_before = l0_count.live_bytes;

        var sched = Scheduler.init(fresh_l2.allocator(), io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "f_5k",
            .name = "find",
            .args_json = "{\"pattern\":\"*.txt\",\"path\":\"bulk\",\"limit\":20}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);
        try std.testing.expectEqual(l0_live_before, l0_count.live_bytes);
        try std.testing.expect(l2_count.bytes_allocated <= 16 * 1024);
    }
}

test "qa grep adversarial: code regexes, UTF-8 regex, context=3 >5000-file O(1) CountingAllocator, >16MB line warning" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "code.zig",
        .data =
        \\pub const Foo = struct {
        \\    items: [1]u8,
        \\};
        \\fn main() !void {
        \\    const j = {"key":"val"};
        \\    const x = items[0];
        \\    const s = Scheduler;
        \\    const b = beta;
        \\    const fb = foobar;
        \\    const br = a];
        \\    const dash = -;
        \\    const u = "a中b a🚀b 汉字";
        \\    const h = "A";
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ctx.txt",
        .data = "c1\nc2\nc3\nMATCH1\nc4\nMATCH2\nc5\nc6\nc7\nc8\nc9\nc10\nc10b\nMATCH3\nc11\n",
    });

    // >16 MiB single-line file for incomplete scan warning
    {
        const over16 = try gpa.alloc(u8, 16 * 1024 * 1024 + 4096);
        defer gpa.free(over16);
        @memset(over16, 'x');
        over16[over16.len - 1] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "huge16m.txt", .data = over16 });
    }

    // >5,000-file tree for 0-match context=3 O(1) memory verification
    try tmp.dir.createDirPath(io, "scan5k");
    for (0..50) |d| {
        var db: [32]u8 = undefined;
        const dp = try std.fmt.bufPrint(&db, "scan5k/d_{d:0>2}", .{d});
        try tmp.dir.createDirPath(io, dp);
        for (0..102) |f| {
            var fb: [48]u8 = undefined;
            const fp = try std.fmt.bufPrint(&fb, "scan5k/d_{d:0>2}/f_{d:0>3}.txt", .{ d, f });
            try tmp.dir.writeFile(io, .{ .sub_path = fp, .data = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n" });
        }
    }

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var l2_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 1. Real code regexes WITHOUT literal=true + UTF-8 regexes
    const code_patterns = [_][]const u8{
        "pub const Foo = struct {",
        "fn main\\(\\) !void \\{",
        "\\{\"key\":\"val\"\\}",
        "items\\[0\\]",
        "\\bScheduler\\b",
        "alpha|beta",
        "(foo|bar){2}",
        "[]a]",
        "[a-]",
        "a.b",
        "[^x]+",
        "[一-龥]+",
        "\\x41",
    };
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        for (code_patterns, 0..) |pat, idx| {
            const args = try std.json.Stringify.valueAlloc(l2, .{ .pattern = pat, .path = "code.zig" }, .{});
            const cid = try l2.print("gp_{d}", .{idx});
            try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = @intCast(idx) }, .{ .call_id = cid, .name = "grep", .args_json = args });
        }
        const r = try sched.joinAll();
        for (r) |res| {
            try std.testing.expect(!res.is_error);
            try std.testing.expect(std.mem.indexOf(u8, res.content, "(no matches)") == null);
            try std.testing.expect(std.unicode.utf8ValidateSlice(res.content));
        }
    }

    // 2. Context=3 overlapping vs separated with "--" + >16 MiB line warning
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "g_ctx", .name = "grep", .args_json = "{\"pattern\":\"MATCH\",\"path\":\"ctx.txt\",\"context\":3}" });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{ .call_id = "g_16m", .name = "grep", .args_json = "{\"pattern\":\"^nomatch$\",\"path\":\"huge16m.txt\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "\n--\n") != null);
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(r[1].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, ">16 MiB") != null);
    }

    // 3. >5,000-file scan with context=3 and 0 matches under CountingAllocator: L2 O(1) < 64 KiB, L0 live growth == 0
    {
        var fresh_l2 = std.heap.ArenaAllocator.init(l2_count.allocator());
        defer fresh_l2.deinit();
        l2_count.resetCounts();
        const l0_live_before = l0_count.live_bytes;

        var sched = Scheduler.init(fresh_l2.allocator(), io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "g_5k",
            .name = "grep",
            .args_json = "{\"pattern\":\"NEVER_MATCHES_XYZ\",\"path\":\"scan5k\",\"context\":3}",
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "(no matches)") != null);
        try std.testing.expectEqual(l0_live_before, l0_count.live_bytes);
        try std.testing.expect(l2_count.bytes_allocated < 64 * 1024);
    }
}

test "qa bash & job adversarial: bash syntax, continuous-write pipe H5, idle+hard H6, /proc >1024, 70x >200KB spill CountingAllocator" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_abs);

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 1. Bash syntax ([[ ... ]] + set -o pipefail)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "b_syntax",
            .name = "bash",
            .args_json = "{\"command\":\"set -o pipefail; [[ \\\"a\\\" == \\\"a\\\" ]] && (false | true) || echo PIPEFAIL_OK\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "PIPEFAIL_OK") != null);
    }

    // 2. Continuously-writing descendant + timeout_ms=100 hard timeout kills pgid & finishes < 1.5s
    {
        const t0 = nowMonotonicMs(io);
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "b_spam",
            .name = "bash",
            .args_json = "{\"command\":\"(while true; do echo SPAM; done) & wait\",\"timeout_ms\":100}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r = try sched.joinAll();
        const elapsed = nowMonotonicMs(io) - t0;
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "HARD_TIMEOUT") != null);
        try std.testing.expect(elapsed < 1_500);
    }

    // 3. Explicit idle_timeout_ms detach STILL enforces hard timeout_ms deadline automatically
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "b_idle_hard",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 30\",\"idle_timeout_ms\":60,\"timeout_ms\":180}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r = try sched.joinAll();
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "[SUSPECTED_HANG") != null);
        const jid = try l2.print("job_{d}", .{jobs.next_job_id - 1});
        var sched_w = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const w_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = jid, .timeout_ms = 2000 }, .{});
        try sched_w.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "j_ih", .name = "job", .args_json = w_args });
        const wr = try sched_w.joinAll();
        try std.testing.expect(wr[0].is_error);
    }

    // 4. Linux /proc tree scan smoke check (verifies unbounded dynamic proc scan succeeds)
    if (comptime builtin.os.tag == .linux) {
        const self_pid: std.posix.pid_t = @intCast(std.os.linux.getpid());
        const ticks = scanProcTreeLinux(io, self_pid, self_pid, 0, false, null, null, null, null, null);
        try std.testing.expect(ticks != null);
    }

    // 5. 70 consecutive verbose (>200 KiB each, multi-byte UTF-8) bash runs under CountingAllocator:
    // L0 live bytes stays bounded (< 8 MiB across 64 retained BoundedOutputs, NOT ~256 MiB!) + 0600 host spill + valid UTF-8 preview
    {
        const l0_before = l0_count.live_bytes;
        for (0..70) |i| {
            _ = l2_arena.reset(.retain_capacity);
            var sched = Scheduler.init(l2_arena.allocator(), io, &jobs, &reg, null, null);
            try sched.submitAtSlot(.{ .step_idx = @intCast(10 + i), .tool_index = 0 }, .{
                .call_id = "b_70",
                .name = "bash",
                .args_json = "{\"command\":\"printf '中🚀%.0s' {1..30000}\"}",
                .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
            });
            const r = try sched.joinAll();
            try std.testing.expect(!r[0].is_error);
            try std.testing.expect(r[0].output_truncated);
            try std.testing.expect(std.unicode.utf8ValidateSlice(r[0].content));
            if (i == 69) {
                const marker = "zbit-bash-";
                const mpos = std.mem.indexOf(u8, r[0].content, marker).?;
                const p_start = std.mem.lastIndexOfScalar(u8, r[0].content[0..mpos], ' ').? + 1;
                const p_end = std.mem.indexOfScalarPos(u8, r[0].content, mpos, ']').?;
                const spill_path = r[0].content[p_start..p_end];
                const sst = try std.Io.Dir.cwd().statFile(io, spill_path, .{ .follow_symlinks = false });
                try std.testing.expect(sst.size > 200_000);
            }
        }
        // BoundedOutput inline buffers across completed_limit=64: 64 * ~64KB = ~4.2 MiB, never 70 * 200KB+ / 256 MiB
        try std.testing.expect(l0_count.live_bytes - l0_before < 6 * 1024 * 1024);
    }
}

test "qa Pass-2 remediation: H5/H6 orphan+timeout, H4/N8/M7/M9 search+ignore, N1/M10/M11 regex, H10/H12 sparse edit, L1/L4/M13" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/a_dir");
    try tmp.dir.createDirPath(io, "ws/z_dir");
    try tmp.dir.createDirPath(io, "ws/foo");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/a_dir/1.txt", .data = "aaa\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/z_dir/2.txt", .data = "bbb\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/b_root.txt", .data = "root\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/foo/child.txt", .data = "in_foo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/!keep.txt", .data = "bang_ignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/keep.txt", .data = "plain_kept\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.gitignore", .data = "\\!keep.txt\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/ext.txt", .data = "OUTSIDE_SECRET\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/mixed_fuzzy.txt",
        .data = "const x = \xE2\x80\x9Ckeep\xE2\x80\x9D; const y = \xE2\x80\x9Cval\xE2\x80\x9D;\nconst other = 'keep';\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/aaa.txt", .data = "aaa\n" });

    // 4 MiB file for sparse fuzzy memory test (H12)
    {
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        const chunk = "alpha line 0123456789abcdef0123456789abcdef0123456789abcdef\n";
        while (w.written().len < 4 * 1024 * 1024) try w.writer.writeAll(chunk);
        try w.writer.writeAll("tail = \xE2\x80\x9Ctarget_4m\xE2\x80\x9D;\n");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/fuzzy_4m.txt", .data = w.written() });
    }

    // >16 MiB single-line file for M11 ($) cutoff + warning check
    {
        var hf = try tmp.dir.createFile(io, "ws/long_17m.txt", .{});
        defer hf.close(io);
        const pad = try gpa.alloc(u8, 1024 * 1024);
        defer gpa.free(pad);
        @memset(pad, 'x');
        for (0..17) |_| try hf.writeStreamingAll(io, pad);
        try hf.writeStreamingAll(io, "\n");
    }

    // Signature-only 8-byte PNG (not valid structural PNG), valid 26-byte 1x1 BMP, & BMP-prefixed ASCII text (rejected)
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/stub.png", .data = "\x89PNG\r\n\x1a\n" });
    var bmp_hdr: [26]u8 = @splat(0);
    @memcpy(bmp_hdr[0..2], "BM");
    std.mem.writeInt(u32, bmp_hdr[2..6], 26, .little);
    std.mem.writeInt(u32, bmp_hdr[10..14], 26, .little);
    std.mem.writeInt(u32, bmp_hdr[14..18], 12, .little);
    std.mem.writeInt(u16, bmp_hdr[18..20], 1, .little);
    std.mem.writeInt(u16, bmp_hdr[20..22], 1, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/tiny.bmp", .data = &bmp_hdr });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/bmp_doc.txt", .data = "BMP file format documentation here\n" });
    try std.testing.expectEqual(@as(?[]const u8, null), detectImageMime("\x89PNG\r\n\x1a\n"));
    try std.testing.expectEqualStrings("image/bmp", detectImageMime(&bmp_hdr).?);
    try std.testing.expectEqual(@as(?[]const u8, null), detectImageMime("BMP file format documentation here\n"));

    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);
    const out_abs = try tmp.dir.realPathFileAlloc(io, "outside", gpa);
    defer gpa.free(out_abs);
    const link_out = try std.fs.path.join(gpa, &.{ ws_abs, "link_out" });
    defer gpa.free(link_out);
    try std.Io.Dir.cwd().symLink(io, out_abs, link_out, .{ .is_directory = true });

    // M7: FIFO named .ignore must be created cleanly and never block walkStreamingFiles
    if (comptime builtin.os.tag == .linux) {
        const fifo_path = try std.fs.path.join(gpa, &.{ ws_abs, "a_dir/.ignore" });
        defer gpa.free(fifo_path);
        const fifo_z = try gpa.dupeSentinel(u8, fifo_path, 0);
        defer gpa.free(fifo_z);
        const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo_z.ptr, std.os.linux.S.IFIFO | 0o600, 0);
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
    }

    // 1. N1 & M10 RegexNfa checks: + requires >=1 occurrence, unknown escape \q rejected
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const nfa_plus = try RegexNfa.compile(arena.allocator(), "^[ab]+$", false);
        var sc = try RegexNfa.Scratch.init(arena.allocator(), nfa_plus.states.len);
        try std.testing.expect(!try nfa_plus.matches(arena.allocator(), "", &sc, true, null, null));
        try std.testing.expect(try nfa_plus.matches(arena.allocator(), "ab", &sc, true, null, null));
        try std.testing.expect(!try nfa_plus.matches(arena.allocator(), "ac", &sc, true, null, null));
        try std.testing.expectError(error.InvalidRegex, RegexNfa.compile(arena.allocator(), "foo\\qbar", false));
        try std.testing.expectError(error.InvalidRegex, RegexNfa.compile(arena.allocator(), "[a\\q]", false));
    }

    // 2. M9 trailing /** check: **/foo/** does NOT match a/foo, matches foo/child.txt
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try std.testing.expect(!matchGlobPath(arena.allocator(), "**/foo/**", "a/foo"));
        try std.testing.expect(matchGlobPath(arena.allocator(), "**/foo/**", "a/foo/bar.txt"));
    }

    var l0_count = mem_mod.CountingAllocator.init(gpa);
    var jobs = JobManager.init(l0_count.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg_full = try Registry.init(gpa, false);
    defer reg_full.deinit();
    var reg_core = try Registry.initProfile(gpa, .core, false);
    defer reg_core.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 3. H4/N8/M7/M9/M11: external root rejected, !keep literal works, unified lexicographical find with limit=1, >16MiB cutoff $ & L1/BMP
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{ .call_id = "f_ext", .name = "find", .args_json = "{\"pattern\":\"*\",\"path\":\"link_out\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{ .call_id = "g_ext", .name = "grep", .args_json = "{\"pattern\":\"OUTSIDE\",\"path\":\"link_out\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 2 }, .{ .call_id = "f_uni", .name = "find", .args_json = "{\"pattern\":\"*.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 3 }, .{ .call_id = "f_lim1", .name = "find", .args_json = "{\"pattern\":\"*.txt\",\"limit\":1}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 4 }, .{ .call_id = "g_long", .name = "grep", .args_json = "{\"pattern\":\"^x+$\",\"path\":\"long_17m.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 5 }, .{ .call_id = "r_bmp_ok", .name = "read", .args_json = "{\"path\":\"tiny.bmp\"}" });
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 6 }, .{ .call_id = "r_bmp_doc", .name = "read", .args_json = "{\"path\":\"bmp_doc.txt\"}" });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(r[1].is_error);
        try std.testing.expect(!r[2].is_error);
        // Literal \!keep.txt ignores "!keep.txt" cleanly (NOT negation) and leaves "keep.txt" included; unified order: a_dir/1.txt < b_root.txt < z_dir/2.txt
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "!keep.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "keep.txt") != null);
        const pos_a = std.mem.indexOf(u8, r[2].content, "a_dir/1.txt").?;
        const pos_b = std.mem.indexOf(u8, r[2].content, "b_root.txt").?;
        const pos_z = std.mem.indexOf(u8, r[2].content, "z_dir/2.txt").?;
        try std.testing.expect(pos_a < pos_b and pos_b < pos_z);
        // N8: limit=1 picks earliest lexicographical prefix `a_dir/1.txt` even though root/other files exist
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(r[3].output_truncated);
        try std.testing.expect(std.mem.startsWith(u8, r[3].content, "a_dir/1.txt\n"));
        // >16 MiB line truncated before \n: ^x+$ MUST NOT match cutoff, and partial scan warning must appear
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "(no matches)") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "partially scanned") != null);
        // L1 / BMP: valid tiny.bmp reports dimensions=1x1; BMP-prefixed ASCII doc reads as plain text
        try std.testing.expect(!r[5].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[5].content, "mime=\"image/bmp\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r[5].content, "dimensions=1x1") != null);
        try std.testing.expect(!r[6].is_error);
        try std.testing.expectEqualStrings("BMP file format documentation here\n", r[6].content);
    }

    // 4. H10 mixed exact/fuzzy batch + overlap "aa" ambiguity + H12 sparse fuzzy peak memory (<24 MiB on 4 MiB file!)
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{ .call_id = "r_mf", .name = "read", .args_json = "{\"path\":\"mixed_fuzzy.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{ .call_id = "r_aa", .name = "read", .args_json = "{\"path\":\"aaa.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 2 }, .{ .call_id = "r_4m", .name = "read", .args_json = "{\"path\":\"fuzzy_4m.txt\",\"offset\":1,\"limit\":10}" });
        const rr = try sched.joinAll();
        try std.testing.expect(!rr[0].is_error and !rr[1].is_error and !rr[2].is_error);

        var sched2 = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        // Op 0 matches exact curly quote; Op 1 matches fuzzily. Op 0 must NOT clobber single-quoted 'keep' elsewhere!
        try sched2.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "e_mix",
            .name = "edit",
            .args_json = "{\"path\":\"mixed_fuzzy.txt\",\"edits\":[{\"old_text\":\"const x = \\u201Ckeep\\u201D;\",\"new_text\":\"const x = 'EXACT';\"},{\"old_text\":\"const y = \\\"val\\\";\",\"new_text\":\"const y = \\\"FUZZ\\\";\"}]}",
        });
        try sched2.submitAtSlot(.{ .step_idx = 2, .tool_index = 1 }, .{
            .call_id = "e_ov",
            .name = "edit",
            .args_json = "{\"path\":\"aaa.txt\",\"old_text\":\"aa\",\"new_text\":\"bb\"}",
        });
        const er = try sched2.joinAll();
        try std.testing.expect(!er[0].is_error);
        try std.testing.expect(er[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, er[1].content, "multiple") != null);

        l0_count.resetPeak();
        var sched_4m = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched_4m.submitAtSlot(.{ .step_idx = 2, .tool_index = 2 }, .{
            .call_id = "e_4m",
            .name = "edit",
            .args_json = "{\"path\":\"fuzzy_4m.txt\",\"old_text\":\"tail = \\\"target_4m\\\";\",\"new_text\":\"tail = \\\"done_4m\\\";\"}",
        });
        const er4m = try sched_4m.joinAll();
        try std.testing.expect(!er4m[0].is_error);
        try std.testing.expect(l0_count.peak_live_bytes < 24 * 1024 * 1024);

        const mix_disk = try tmp.dir.readFileAlloc(io, "ws/mixed_fuzzy.txt", gpa, .limited(4096));
        defer gpa.free(mix_disk);
        try std.testing.expectEqualStrings("const x = 'EXACT'; const y = \"FUZZ\";\nconst other = 'keep';\n", mix_disk);

        // H10: identical-content fuzzy-equivalent candidates with replace_all=true replaces BOTH
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/fuzz_rep_all.txt", .data = "val = \xE2\x80\x9Csame\xE2\x80\x9D;\nval = \"same\";\n" });
        var sched_fa = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched_fa.submitAtSlot(.{ .step_idx = 2, .tool_index = 3 }, .{ .call_id = "r_fa", .name = "read", .args_json = "{\"path\":\"fuzz_rep_all.txt\"}" });
        _ = try sched_fa.joinAll();
        var sched_fa2 = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched_fa2.submitAtSlot(.{ .step_idx = 2, .tool_index = 4 }, .{
            .call_id = "e_fa",
            .name = "edit",
            .args_json = "{\"path\":\"fuzz_rep_all.txt\",\"old_text\":\"val = \\\"same\\\";\",\"new_text\":\"val = \\\"updated\\\";\",\"replace_all\":true}",
        });
        const er_fa = try sched_fa2.joinAll();
        try std.testing.expect(!er_fa[0].is_error);
        const fa_disk = try tmp.dir.readFileAlloc(io, "ws/fuzz_rep_all.txt", gpa, .limited(4096));
        defer gpa.free(fa_disk);
        try std.testing.expectEqualStrings("val = \"updated\";\nval = \"updated\";\n", fa_disk);
    }

    // 5. H5 mandatory orphan PID cleanup (including exited-leader multi-descendant subshell) & H6/L4/M13 checks
    {
        var sched_core = Scheduler.init(l2, io, &jobs, &reg_core, null, null);
        const cmd_orphan = try std.json.Stringify.valueAlloc(l2, .{
            .command = "(sleep 30 & echo $! > orphan.pid; sleep 30 & echo $! > orphan2.pid) >/dev/null 2>&1; echo CORE_DONE",
            .timeout = 5,
        }, .{});
        try sched_core.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "b_core_orp",
            .name = "bash",
            .args_json = cmd_orphan,
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const cr = try sched_core.joinAll();
        try std.testing.expect(!cr[0].is_error);
        for ([_][]const u8{ "ws/orphan.pid", "ws/orphan2.pid" }) |pf| {
            const pid_s = try tmp.dir.readFileAlloc(io, pf, gpa, .limited(64));
            defer gpa.free(pid_s);
            const pid_num = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_s, " \t\r\n"), 10);
            try std.testing.expect(pid_num > 0);
            try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid_num, @fromBackingInt(@intCast(0))));
        }

        // H6: trapped SIGTERM exiting 0 at hard_timeout STILL returns HARD_TIMEOUT error on job(wait)
        var sched_bg = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched_bg.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{
            .call_id = "b_trap",
            .name = "bash",
            .args_json = "{\"command\":\"trap 'exit 0' TERM; sleep 5\",\"background\":true,\"timeout_ms\":120}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const br = try sched_bg.joinAll();
        try std.testing.expect(!br[0].is_error);
        const jid = try l2.print("job_{d}", .{jobs.next_job_id - 1});
        var sched_jw = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        const jw_args = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = jid, .timeout_ms = 2000 }, .{});
        try sched_jw.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{ .call_id = "j_trap", .name = "job", .args_json = jw_args });
        const jwr = try sched_jw.joinAll();
        try std.testing.expect(jwr[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, jwr[0].content, "HARD_TIMEOUT") != null);

        // L4 + M13
        var sched_ask = Scheduler.init(l2, io, &jobs, &reg_full, null, null);
        try sched_ask.submitAtSlot(.{ .step_idx = 6, .tool_index = 0 }, .{ .call_id = "ask_hl", .name = "ask_user_question", .args_json = "{\"question\":\"ok?\"}" });
        const ar = try sched_ask.joinAll();
        try std.testing.expect(ar[0].is_error);

        const p1 = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"pwd\",\"cwd\":\"\"}", .{});
        defer p1.deinit();
        const m1 = (try validateBuiltinToolArgsJson(gpa, "bash", p1.value.object)).?;
        defer gpa.free(m1);
        try std.testing.expect(std.mem.indexOf(u8, m1, "cwd") != null);
        const p2 = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"pwd\",\"extra_write_roots\":[\"rel\"]}", .{});
        defer p2.deinit();
        const m2 = (try validateBuiltinToolArgsJson(gpa, "bash", p2.value.object)).?;
        defer gpa.free(m2);
        try std.testing.expect(std.mem.indexOf(u8, m2, "extra_write_roots") != null);
        const p3 = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"echo hi\\u0000there\"}", .{});
        defer p3.deinit();
        const m3 = (try validateBuiltinToolArgsJson(gpa, "bash", p3.value.object)).?;
        defer gpa.free(m3);
        try std.testing.expect(std.mem.indexOf(u8, m3, "NUL") != null);
    }
}

test "qa Pass-4 hardening: C2 anchor mismatch, P1-2 cwd mismatch, P1-3 root ws, P2-2 R4 shrink, P2-3 checkpoints, P2-6 files_with_matches, P2-8 UTF8 cap, H6 timed_out json, M9 braces, M11 exact 16MiB & \\b, H11 cancel" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/sub/sub2");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.gitignore", .data = "{foo,bar}.txt\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/{foo,bar}.txt", .data = "lit_ignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/foo.txt", .data = "lit_kept\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/f1.txt", .data = "HIT_ME\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/f2.txt", .data = "HIT_ME\n" });

    // Single invalid UTF-8 line expanding 3x on sanitization -> must stay <= ReadMaxBytes
    {
        const bad = try gpa.alloc(u8, 30_000);
        defer gpa.free(bad);
        @memset(bad, 0xFF);
        bad[bad.len - 1] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/bad_utf8.txt", .data = bad });
    }

    // Exact 16 MiB line & 16 MiB + 1 continuation word boundary check
    {
        const exact_buf = try gpa.alloc(u8, 16 * 1024 * 1024 + 1);
        defer gpa.free(exact_buf);
        @memset(exact_buf[0 .. 16 * 1024 * 1024], 'x');
        exact_buf[16 * 1024 * 1024] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/exact_16m.txt", .data = exact_buf });

        var wf = try tmp.dir.createFile(io, "ws/boundary_16m.txt", .{});
        defer wf.close(io);
        const pad = try gpa.alloc(u8, 1024 * 1024);
        defer gpa.free(pad);
        @memset(pad, 'x');
        for (0..15) |_| try wf.writeStreamingAll(io, pad);
        const tail_fill = try gpa.alloc(u8, 1024 * 1024 - 3);
        defer gpa.free(tail_fill);
        @memset(tail_fill, 'x');
        try wf.writeStreamingAll(io, tail_fill);
        // Cutoff lands at `foo`, next byte right after 16 MiB is `y` (still word char!)
        try wf.writeStreamingAll(io, "fooy\n");
    }

    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);
    const out_abs = try tmp.dir.realPathFileAlloc(io, "outside", gpa);
    defer gpa.free(out_abs);
    const sub2_abs = try tmp.dir.realPathFileAlloc(io, "ws/sub/sub2", gpa);
    defer gpa.free(sub2_abs);

    // P1-3: workspaceRelativeSuffix("/") works without slice panic
    try std.testing.expectEqualStrings("a/b", workspaceRelativeSuffix("/a/b", "/"));

    // C2: anchor swap between captureApprovedTargetBinding and executeWrite fails closed without touching outside
    const target_rel = "sub/sub2/newdir/leaf.txt";
    const bt = try captureApprovedTargetBinding(io, gpa, ws_abs, target_rel);
    defer bt.deinit(gpa);
    try std.testing.expectEqualStrings("sub/sub2", bt.anchor_rel);
    try std.testing.expectEqualStrings("newdir", bt.missing_rel);
    try std.testing.expect(!bt.leaf_exists);

    try tmp.dir.deleteDir(io, "ws/sub/sub2");
    try std.Io.Dir.cwd().symLink(io, out_abs, sub2_abs, .{ .is_directory = true });

    var l0_arena = std.heap.ArenaAllocator.init(gpa);
    defer l0_arena.deinit();
    var jobs = JobManager.init(l0_arena.allocator(), io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var reg = try Registry.init(gpa, false);
    defer reg.deinit();
    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "c2_swap",
            .name = "write",
            .args_json = "{\"path\":\"sub/sub2/newdir/leaf.txt\",\"content\":\"pwned\"}",
            .require_inside_workspace = true,
            .approved_target = bt,
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "TARGET_MISMATCH") != null or
            std.mem.indexOf(u8, r[0].content, "OUTSIDE_WORKSPACE") != null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/newdir/leaf.txt", .{}));
    }

    // P1-2: cwd identity mismatch fails bash with CWD_MISMATCH
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "b_cwd_mismatch",
            .name = "bash",
            .args_json = "{\"command\":\"echo NO\"}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
            .approved_cwd_canon = ws_abs,
            .approved_cwd_dev = 0xdeadbeef,
            .approved_cwd_inode = 0xdeadbeef,
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[0].content, "CWD_MISMATCH") != null);
    }

    // H6: foreground bash timeout sets timed_out=true in listJobsJson
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{
            .call_id = "b_fg_to",
            .name = "bash",
            .args_json = "{\"command\":\"sleep 5\",\"timeout_ms\":70}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const r = try sched.joinAll();
        try std.testing.expect(r[0].is_error);
        const jobs_json = try jobs.listJobsJson(gpa);
        defer gpa.free(jobs_json);
        try std.testing.expect(std.mem.indexOf(u8, jobs_json, "\"timed_out\":true") != null);
    }

    // P2-2 / R4: large shrink + large grow stays valid when net <= EditMaxBytes
    {
        const shrink_old = try gpa.alloc(u8, 200_000);
        defer gpa.free(shrink_old);
        @memset(shrink_old, 'S');
        const grow_new = try gpa.alloc(u8, 200_000);
        defer gpa.free(grow_new);
        @memset(grow_new, 'G');
        const body = try gpa.print("{s}_MID_{s}", .{ shrink_old, "TAIL" });
        defer gpa.free(body);
        const ops = [_]EditOp{
            .{ .old_text = shrink_old, .new_text = "s" },
            .{ .old_text = "TAIL", .new_text = grow_new },
        };
        const out = switch (try computeEdits(gpa, body, &ops, false)) {
            .ok => |b| b,
            else => return error.TestUnexpectedResult,
        };
        defer gpa.free(out);
        try std.testing.expect(out.len < body.len);
    }

    // P2-3 / M12: sparse 64B checkpoint table overhead <= 4 MiB / 16 MiB even on pure 2-byte NBSP input + exact mapping
    {
        const nbsp_n = 2 * 1024 * 1024;
        var nb_w: std.Io.Writer.Allocating = .init(gpa);
        defer nb_w.deinit();
        for (0..nbsp_n / 2) |_| try nb_w.writer.writeAll("\xC2\xA0");
        try nb_w.writer.writeAll("tail\xE2\x80\x9Cquote\xE2\x80\x9D  \n");
        const fuzzy_res = try fuzzyNormalizeImpl(gpa, nb_w.written(), true);
        defer fuzzy_res.deinit(gpa);
        try std.testing.expect(fuzzy_res.ckpts.len * @sizeOf(FuzzyCheckpoint) <= nb_w.written().len / 8);
        const fidx = std.mem.indexOf(u8, fuzzy_res.text, "tail\"quote\"").?;
        const sp = lookupFuzzyOrigSpan(nb_w.written(), fuzzy_res.ckpts, fidx, "tail\"quote\"".len, null);
        try std.testing.expectEqualStrings("tail\xE2\x80\x9Cquote\xE2\x80\x9D", nb_w.written()[sp.start .. sp.start + sp.len]);
    }

    // P2-6, P2-8, M9, M11, H11
    {
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{ .call_id = "r_bad8", .name = "read", .args_json = "{\"path\":\"bad_utf8.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 1 }, .{ .call_id = "g_fwm", .name = "grep", .args_json = "{\"pattern\":\"HIT_ME\",\"output_mode\":\"files_with_matches\",\"max_results\":1}" });
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 2 }, .{ .call_id = "f_brace", .name = "find", .args_json = "{\"pattern\":\"*.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 3 }, .{ .call_id = "g_ex16", .name = "grep", .args_json = "{\"pattern\":\"^x+$\",\"path\":\"exact_16m.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 3, .tool_index = 4 }, .{ .call_id = "g_wb16", .name = "grep", .args_json = "{\"pattern\":\"foo\\\\b\",\"path\":\"boundary_16m.txt\"}" });
        const r = try sched.joinAll();

        // P2-8: sanitized expansion + footer clipped strictly <= ReadMaxBytes
        try std.testing.expect(!r[0].is_error);
        try std.testing.expect(r[0].output_truncated);
        try std.testing.expect(r[0].content.len <= ReadMaxBytes);

        // P2-6: files_with_matches stops cleanly at max_results=1
        try std.testing.expect(!r[1].is_error);
        try std.testing.expect(r[1].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, r[1].content, "[Truncated at 1 matches") != null);

        // M9: literal brace ignore in .gitignore ignores {foo,bar}.txt and keeps foo.txt
        try std.testing.expect(!r[2].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "{foo,bar}.txt") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[2].content, "foo.txt") != null);

        // M11: exact 16 MiB line matches ^x+$ AND prints hit WITHOUT partial-scan warning; cutoff inside `fooy` rejects `foo\b`
        try std.testing.expect(!r[3].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "partially scanned") == null);
        try std.testing.expect(std.mem.indexOf(u8, r[3].content, "exact_16m.txt:1:") != null);
        try std.testing.expect(!r[4].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r[4].content, "(no matches)") != null);
    }

    // M11 crossing literal >16 MiB, M12 depth>=8 explicit error, M13 core profile pre-validation, L2 ranged CR preservation, & M14 cwd rejection FD non-leak
    {
        const cross_len: usize = 16 * 1024 * 1024 + 64;
        const cross_buf = try gpa.alloc(u8, cross_len);
        defer gpa.free(cross_buf);
        @memset(cross_buf, 'a');
        @memcpy(cross_buf[16 * 1024 * 1024 - 4 ..][0..16], "CROSSING_LITERAL");
        cross_buf[cross_len - 1] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/cross_16m.txt", .data = cross_buf });
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/crlf_noeof.txt", .data = "a\r\nb\r\nc" });

        var reg_core = try Registry.initProfile(gpa, .core, false);
        defer reg_core.deinit();
        const p_bg = try std.json.parseFromSlice(std.json.Value, gpa, "{\"command\":\"pwd\",\"background\":true}", .{});
        defer p_bg.deinit();
        const m_bg = (try validateBuiltinToolArgsForProfile(gpa, &reg_core, "bash", p_bg.value.object)).?;
        defer gpa.free(m_bg);
        try std.testing.expect(std.mem.indexOf(u8, m_bg, "CORE_FOREGROUND_ONLY") != null);

        try std.testing.expectError(error.GlobPatternTooComplex, CompiledGlob.compile(gpa, "{{{{{{{{{a}}}}}}}}}"));

        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 0 }, .{ .call_id = "g_cross", .name = "grep", .args_json = "{\"pattern\":\"CROSSING_LITERAL\",\"path\":\"cross_16m.txt\"}" });
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 1 }, .{ .call_id = "f_nest", .name = "find", .args_json = "{\"pattern\":\"{{{{{{{{{a}}}}}}}}}\"}" });
        try sched.submitAtSlot(.{ .step_idx = 5, .tool_index = 2 }, .{ .call_id = "r_cr", .name = "read", .args_json = "{\"path\":\"crlf_noeof.txt\",\"offset\":1,\"limit\":3}" });
        const rm = try sched.joinAll();
        try std.testing.expect(!rm[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rm[0].content, "cross_16m.txt:1:") != null);
        try std.testing.expect(std.mem.indexOf(u8, rm[0].content, "(no matches)") == null);
        try std.testing.expect(rm[1].is_error);
        try std.testing.expect(!rm[2].is_error);
        try std.testing.expectEqualStrings("a\r\nb\r\nc", rm[2].content);

        if (comptime builtin.os.tag == .linux) {
            const countOpenFds = struct {
                fn run(io_v: std.Io) usize {
                    var fd_dir = std.Io.Dir.openDirAbsolute(io_v, "/proc/self/fd", .{ .iterate = true }) catch return 0;
                    defer fd_dir.close(io_v);
                    var cnt: usize = 0;
                    var it = fd_dir.iterate();
                    while (it.next(io_v) catch null) |_| cnt += 1;
                    return cnt;
                }
            }.run;
            const fd_before = countOpenFds(io);
            for (0..10) |k| {
                var sched_fd = Scheduler.init(l2, io, &jobs, &reg, null, null);
                try sched_fd.submitAtSlot(.{ .step_idx = @intCast(20 + k), .tool_index = 0 }, .{
                    .call_id = "b_fd",
                    .name = "bash",
                    .args_json = "{\"command\":\"echo NO\"}",
                    .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
                    .approved_cwd_canon = ws_abs,
                    .approved_cwd_dev = 0xdeadbeef,
                    .approved_cwd_inode = 0xdeadbeef,
                });
                const rfd = try sched_fd.joinAll();
                try std.testing.expect(rfd[0].is_error);
            }
            const fd_after = countOpenFds(io);
            try std.testing.expect(fd_after <= fd_before + 1);
        }
    }

    // H11: find/grep respect pre-cancelled CancelScope epoch
    {
        var cs: CancelScope = .{};
        const tok = cs.beginEpoch(io, 1);
        cs.cancelThrough(io, 1);
        var sched = Scheduler.init(l2, io, &jobs, &reg, null, null);
        sched.attachCancelToken(tok);
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{ .call_id = "f_can", .name = "find", .args_json = "{\"pattern\":\"*\"}" });
        try sched.submitAtSlot(.{ .step_idx = 4, .tool_index = 1 }, .{ .call_id = "g_can", .name = "grep", .args_json = "{\"pattern\":\"HIT\"}" });
        const rc = try sched.joinAll();
        try std.testing.expect(rc[0].is_error and std.mem.indexOf(u8, rc[0].content, "TOOL_CANCELLED") != null);
        try std.testing.expect(rc[1].is_error and std.mem.indexOf(u8, rc[1].content, "TOOL_CANCELLED") != null);
    }
}

test "qa Pass-5 hardening: P1 FD non-leak, spill lock safety, C2 read bypass, fuzzy whitespace, H10 overlap/250k, M12 64x, M6, L1 WebP, C1 root, R4 32MiB" {
    if (comptime builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);

    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);

    var reg = try Registry.initProfile(gpa, .full, false);
    defer reg.deinit();

    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 1. P1 FD non-leak across 10 captureApprovedTargetBinding calls
    if (comptime builtin.os.tag == .linux) {
        const countFds = struct {
            fn run(io_v: std.Io) usize {
                var fd_dir = std.Io.Dir.openDirAbsolute(io_v, "/proc/self/fd", .{ .iterate = true }) catch return 0;
                defer fd_dir.close(io_v);
                var n: usize = 0;
                var it = fd_dir.iterate();
                while (it.next(io_v) catch null) |_| n += 1;
                return n;
            }
        }.run;
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/bind_fd.txt", .data = "hi\n" });
        const fd_before = countFds(io);
        for (0..10) |_| {
            const bt = try captureApprovedTargetBinding(io, gpa, ws_abs, "bind_fd.txt");
            bt.deinit(gpa);
        }
        const fd_after = countFds(io);
        try std.testing.expect(fd_after <= fd_before);
    }

    // 2. P1 C2 read in same batch cannot override approved nonexistent target after external creation; same-batch mutation CAN
    {
        const bt_nonexist = try captureApprovedTargetBinding(io, l2, ws_abs, "race_new.txt");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/race_new.txt", .data = "EXTERNAL\n" });
        var sc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc.submitAtSlot(.{ .step_idx = 0, .tool_index = 0 }, .{
            .call_id = "c2_read",
            .name = "read",
            .args_json = "{\"path\":\"race_new.txt\"}",
        });
        try sc.submitAtSlot(.{ .step_idx = 0, .tool_index = 1 }, .{
            .call_id = "c2_write",
            .name = "write",
            .args_json = "{\"path\":\"race_new.txt\",\"content\":\"OVERWRITTEN\"}",
            .require_inside_workspace = true,
            .approved_target = bt_nonexist,
        });
        const rr = try sc.joinAll();
        try std.testing.expect(!rr[0].is_error);
        try std.testing.expect(rr[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rr[1].content, "TARGET_MISMATCH") != null);

        const bt_chain = try captureApprovedTargetBinding(io, l2, ws_abs, "chain_new.txt");
        var sc2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc2.submitAtSlot(.{ .step_idx = 1, .tool_index = 0 }, .{
            .call_id = "c2_w1",
            .name = "write",
            .args_json = "{\"path\":\"chain_new.txt\",\"content\":\"hello\"}",
            .require_inside_workspace = true,
            .approved_target = bt_chain,
        });
        try sc2.submitAtSlot(.{ .step_idx = 1, .tool_index = 1 }, .{
            .call_id = "c2_e2",
            .name = "edit",
            .args_json = "{\"path\":\"chain_new.txt\",\"old_text\":\"hello\",\"new_text\":\"world\"}",
            .require_inside_workspace = true,
            .approved_target = bt_chain,
        });
        const cr = try sc2.joinAll();
        try std.testing.expect(!cr[0].is_error and !cr[1].is_error);
    }

    // 3. P1 Fuzzy replace_all boundary whitespace preservation
    {
        const out = switch (try computeEdits(gpa, "foo foobar", &.{.{ .old_text = "foo ", .new_text = "bar " }}, true)) {
            .ok => |b| b,
            else => return error.TestUnexpectedResult,
        };
        defer gpa.free(out);
        try std.testing.expectEqualStrings("bar foobar", out);
    }

    // 4. P1 H10 cross-op overlap rejection + P2 distinct 250,001-span replace_all + R4 near-32MiB net shrink+grow
    {
        const overlap_res = try computeEdits(gpa, "\xE2\x80\x9Cx\xE2\x80\x9D", &.{
            .{ .old_text = "x", .new_text = "y" },
            .{ .old_text = "\"x\"", .new_text = "z" },
        }, false);
        try std.testing.expect(overlap_res == .overlap);

        const big_a = try gpa.alloc(u8, 250_001);
        defer gpa.free(big_a);
        @memset(big_a, 'a');
        const rep_ok = switch (try computeEdits(gpa, big_a, &.{.{ .old_text = "a", .new_text = "b" }}, true)) {
            .ok => |b| b,
            else => return error.TestUnexpectedResult,
        };
        defer gpa.free(rep_ok);
        try std.testing.expectEqual(@as(usize, 250_001), rep_ok.len);
        try std.testing.expectEqual(@as(u8, 'b'), rep_ok[0]);

        const near_len = EditMaxBytes - 1024;
        const body_near = try gpa.alloc(u8, near_len);
        defer gpa.free(body_near);
        @memset(body_near, 'Z');
        const shrink_blk: [1024]u8 = @splat('S');
        @memcpy(body_near[0..1024], &shrink_blk);
        @memcpy(body_near[near_len - 4 .. near_len], "TAIL");
        const grow_big = try gpa.alloc(u8, 2000);
        defer gpa.free(grow_big);
        @memset(grow_big, 'G');
        // Grow by 1996, shrink by 1023 => net +973 <= 1024 (fits inside 32 MiB!)
        const ops_near = [_]EditOp{
            .{ .old_text = &shrink_blk, .new_text = "s" },
            .{ .old_text = "TAIL", .new_text = grow_big },
        };
        const near_out = switch (try computeEdits(gpa, body_near, &ops_near, false)) {
            .ok => |b| b,
            else => return error.TestUnexpectedResult,
        };
        defer gpa.free(near_out);
        try std.testing.expectEqual(near_len + 973, near_out.len);
    }

    // 5. P1 M12 64x flat {a,b} terminates rapidly as exhausted
    {
        var pat64: [5 * 64]u8 = undefined;
        for (0..64) |k| @memcpy(pat64[k * 5 ..][0..5], "{a,b}");
        const cg = try CompiledGlob.compile(gpa, &pat64);
        defer gpa.free(cg.branches);
        try std.testing.expect(cg.exhausted);
    }

    // 6. P2 M6 clipped first line uses line-exceeds-50KB diagnostic, not Use offset=2
    {
        const len_m6 = ReadMaxBytes - 10;
        const tail_m6 = "\ntwo_0123456789012345678901234567890123456789\n";
        const m6_buf = try gpa.alloc(u8, len_m6 + tail_m6.len);
        defer gpa.free(m6_buf);
        @memset(m6_buf[0..len_m6], 'X');
        @memcpy(m6_buf[len_m6..], tail_m6);
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/m6_clip.txt", .data = m6_buf });
        var sc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc.submitAtSlot(.{ .step_idx = 2, .tool_index = 0 }, .{ .call_id = "r_m6", .name = "read", .args_json = "{\"path\":\"m6_clip.txt\"}" });
        const rr = try sc.joinAll();
        try std.testing.expect(!rr[0].is_error);
        try std.testing.expect(rr[0].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, rr[0].content, "exceeds 50KB limit") != null);
        try std.testing.expect(std.mem.indexOf(u8, rr[0].content, "Use offset=2") == null);
    }

    // 7. P3 L1 WebP dimensions (VP8, VP8L, VP8X)
    {
        var vp8: [30]u8 = @splat(0);
        @memcpy(vp8[0..4], "RIFF");
        @memcpy(vp8[8..16], "WEBPVP8 ");
        vp8[20] = 0x10;
        vp8[23] = 0x9D;
        vp8[24] = 0x01;
        vp8[25] = 0x2A;
        std.mem.writeInt(u16, vp8[26..28], 320, .little);
        std.mem.writeInt(u16, vp8[28..30], 240, .little);
        const d_vp8 = detectImageDimensions(&vp8, "image/webp").?;
        try std.testing.expectEqual(@as(u32, 320), d_vp8.width);
        try std.testing.expectEqual(@as(u32, 240), d_vp8.height);

        var vp8l: [25]u8 = @splat(0);
        @memcpy(vp8l[0..4], "RIFF");
        @memcpy(vp8l[8..16], "WEBPVP8L");
        vp8l[20] = 0x2F;
        const packed_wh: u32 = (640 - 1) | ((480 - 1) << 14);
        std.mem.writeInt(u32, vp8l[21..25], packed_wh, .little);
        const d_vp8l = detectImageDimensions(&vp8l, "image/webp").?;
        try std.testing.expectEqual(@as(u32, 640), d_vp8l.width);
        try std.testing.expectEqual(@as(u32, 480), d_vp8l.height);

        var vp8x: [30]u8 = @splat(0);
        @memcpy(vp8x[0..4], "RIFF");
        @memcpy(vp8x[8..16], "WEBPVP8X");
        std.mem.writeInt(u24, vp8x[24..27], 1280 - 1, .little);
        std.mem.writeInt(u24, vp8x[27..30], 720 - 1, .little);
        const d_vp8x = detectImageDimensions(&vp8x, "image/webp").?;
        try std.testing.expectEqual(@as(u32, 1280), d_vp8x.width);
        try std.testing.expectEqual(@as(u32, 720), d_vp8x.height);
    }

    // 8. C1 pre-existing sandbox root_dir cannot be adopted or deleted
    {
        try tmp.dir.createDirPath(io, "sb_pre/preexisting");
        try tmp.dir.writeFile(io, .{ .sub_path = "sb_pre/preexisting/keep.txt", .data = "DO_NOT_DELETE" });
        const sb_pre_abs = try tmp.dir.realPathFileAlloc(io, "sb_pre", gpa);
        defer gpa.free(sb_pre_abs);
        try std.testing.expectError(error.InvalidSandboxPolicy, prepareSandboxDirs(io, gpa, sb_pre_abs, "preexisting"));
        const kept = try tmp.dir.readFileAlloc(io, "sb_pre/preexisting/keep.txt", gpa, .limited(64));
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("DO_NOT_DELETE", kept);
    }

    // 9. P1 Concurrent spill output + listJobsJson (no ABBA lock inversion)
    {
        var sc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc.submitAtSlot(.{ .step_idx = 3, .tool_index = 0 }, .{
            .call_id = "b_spill_race",
            .name = "bash",
            .args_json = "{\"command\":\"seq 1 25000\",\"background\":true}",
            .sandbox_policy = .{ .scope = .unrestricted, .enforcement = .off, .workspace_root = ws_abs },
        });
        const br = try sc.joinAll();
        try std.testing.expect(!br[0].is_error);
        const jid = try l2.print("job_{d}", .{jobs.next_job_id - 1});
        for (0..8) |_| {
            const jlist = try jobs.listJobsJson(gpa);
            gpa.free(jlist);
        }
        var scw = Scheduler.init(l2, io, &jobs, &reg, null, null);
        const wargs = try std.json.Stringify.valueAlloc(l2, .{ .action = "wait", .job_id = jid, .timeout_ms = 5000 }, .{});
        try scw.submitAtSlot(.{ .step_idx = 4, .tool_index = 0 }, .{ .call_id = "j_wait_race", .name = "job", .args_json = wargs });
        const wr = try scw.joinAll();
        try std.testing.expect(!wr[0].is_error);
    }
}

test "qa Pass-6 hardening: whitespace-only fuzzy fragment, batch write-read-edit provenance, diff newline marker, single-file grep glob & brace footer" {
    if (comptime builtin.os.tag == .windows) return;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    const ws_abs = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws_abs);

    // 1. Whitespace-only fuzzy fragment (" \n") must not collapse to "\n" or report spurious .overlap
    {
        const out_ws = try computeEdits(gpa, "a \nb\n", &.{.{ .old_text = " \n", .new_text = "X\n" }}, true);
        switch (out_ws) {
            .ok => |buf| {
                defer gpa.free(buf);
                try std.testing.expectEqualStrings("aX\nb\n", buf);
            },
            else => return error.TestUnexpectedResult,
        }
        // Long trailing space run at EOF completes rapidly (O(N) kept_ws_until)
        var long_eof: std.ArrayList(u8) = .empty;
        defer long_eof.deinit(gpa);
        try long_eof.appendSlice(gpa, "head ");
        try long_eof.appendNTimes(gpa, ' ', 16384);
        const out_eof = try computeEdits(gpa, long_eof.items, &.{.{ .old_text = "head\u{00A0}", .new_text = "TAIL " }}, true);
        switch (out_eof) {
            .ok => |buf| {
                defer gpa.free(buf);
                try std.testing.expect(std.mem.startsWith(u8, buf, "TAIL "));
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // 2. Diff no-newline marker does not collide with literal "\\ No newline at end of file" text
    {
        const dj = (try buildDiffDisplayJson(gpa, "nl.txt", "hello", "hello\n\\ No newline at end of file\n")).?;
        defer gpa.free(dj);
        try std.testing.expect(std.mem.indexOf(u8, dj, "\"added\":1") != null);
    }

    var reg = try Registry.initProfile(gpa, .core, false);
    defer reg.deinit();
    var jobs = JobManager.init(gpa, io);
    defer jobs.deinit();
    try jobs.setWorkspaceRoot(ws_abs);
    var l2_arena = std.heap.ArenaAllocator.init(gpa);
    defer l2_arena.deinit();
    const l2 = l2_arena.allocator();

    // 3. Same-batch [write(new), read, edit] preserves mutation provenance; external creation before read still fails
    {
        const bt_new = try captureApprovedTargetBinding(io, l2, ws_abs, "batch_wre.txt");
        var sc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc.submitAtSlot(.{ .step_idx = 10, .tool_index = 0 }, .{
            .call_id = "w1",
            .name = "write",
            .args_json = "{\"path\":\"batch_wre.txt\",\"content\":\"one\\n\"}",
            .cwd = ws_abs,
            .batch_id = 42,
            .require_inside_workspace = true,
            .approved_target = bt_new,
        });
        try sc.submitAtSlot(.{ .step_idx = 10, .tool_index = 1 }, .{
            .call_id = "r1",
            .name = "read",
            .args_json = "{\"path\":\"batch_wre.txt\"}",
            .cwd = ws_abs,
            .batch_id = 42,
        });
        try sc.submitAtSlot(.{ .step_idx = 10, .tool_index = 2 }, .{
            .call_id = "e1",
            .name = "edit",
            .args_json = "{\"path\":\"batch_wre.txt\",\"old_text\":\"one\",\"new_text\":\"two\"}",
            .cwd = ws_abs,
            .batch_id = 42,
            .require_inside_workspace = true,
            .approved_target = bt_new,
        });
        const rr = try sc.joinAll();
        try std.testing.expect(!rr[0].is_error and !rr[1].is_error and !rr[2].is_error);
        const after_wre = try tmp.dir.readFileAlloc(io, "ws/batch_wre.txt", gpa, .limited(64));
        defer gpa.free(after_wre);
        try std.testing.expectEqualStrings("two\n", after_wre);
    }

    // 4. Single-file grep honors glob filter; exhausted brace expansion emits warning on positive match
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/one.txt", .data = "needle here\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/a.zig", .data = "needle here\n" });
        var sc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc.submitAtSlot(.{ .step_idx = 11, .tool_index = 0 }, .{
            .call_id = "g_file_glob",
            .name = "grep",
            .args_json = "{\"pattern\":\"needle\",\"path\":\"one.txt\",\"glob\":\"*.zig\"}",
            .cwd = ws_abs,
        });
        // 9 `{,x}` groups = 512 branches (> 256 limit) while depth=9 (< 64), matching `a.zig` first and triggering exhaustion footer
        var sc2 = Scheduler.init(l2, io, &jobs, &reg, null, null);
        var pbuf: [9 * 4 + 5]u8 = undefined;
        @memcpy(pbuf[0..5], "a.zig");
        var ppos: usize = 5;
        for (0..9) |_| {
            @memcpy(pbuf[ppos..][0..4], "{,x}");
            ppos += 4;
        }
        const g64_match_args = try std.json.Stringify.valueAlloc(l2, .{ .pattern = "needle", .path = ".", .glob = pbuf[0..ppos] }, .{});
        try sc2.submitAtSlot(.{ .step_idx = 12, .tool_index = 0 }, .{
            .call_id = "g_glob_exh",
            .name = "grep",
            .args_json = g64_match_args,
            .cwd = ws_abs,
        });
        const r1 = try sc.joinAll();
        try std.testing.expect(!r1[0].is_error);
        try std.testing.expectEqualStrings("(no matches)\n", r1[0].content);
        const r2 = try sc2.joinAll();
        try std.testing.expect(!r2[0].is_error);
        try std.testing.expect(r2[0].output_truncated);
        try std.testing.expect(std.mem.indexOf(u8, r2[0].content, "glob brace expansion exceeded limit") != null);
    }

    // 5. Pass-7 P1/P2/P3: BASH_ENV stripped from sanitized env; sibling symlinks a/b -> shared visited by pattern; 16 MiB + CRLF '$'
    {
        var base_env = std.process.Environ.Map.init(gpa);
        defer base_env.deinit();
        try base_env.put("BASH_ENV", "/tmp/evil_bash_env");
        try base_env.put("PATH", "/usr/bin:/bin");
        var clean_env = try buildSanitizedChildEnv(gpa, &base_env, .{ .scope = .workspace_write, .enforcement = .off, .workspace_root = ws_abs });
        defer clean_env.deinit();
        try std.testing.expect(clean_env.get("BASH_ENV") == null);
        try std.testing.expectEqualStrings("/usr/bin:/bin", clean_env.get("PATH").?);

        try tmp.dir.createDirPath(io, "ws/shared");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/shared/hit.zig", .data = "const ok = 1;\n" });
        try tmp.dir.symLink(io, "shared", "ws/a_link", .{ .is_directory = true });
        try tmp.dir.symLink(io, "shared", "ws/b_link", .{ .is_directory = true });
        var sc_sym = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_sym.submitAtSlot(.{ .step_idx = 13, .tool_index = 0 }, .{
            .call_id = "f_sym_dag",
            .name = "find",
            .args_json = "{\"pattern\":\"b_link/*.zig\",\"path\":\".\"}",
            .cwd = ws_abs,
        });
        const rsym = try sc_sym.joinAll();
        try std.testing.expect(!rsym[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rsym[0].content, "b_link/hit.zig") != null);

        // 16 MiB exact line + CRLF matches regex `$` without false partial-scan overflow
        const crlf_buf = try gpa.alloc(u8, 16 * 1024 * 1024 + 2);
        defer gpa.free(crlf_buf);
        @memset(crlf_buf[0 .. 16 * 1024 * 1024], 'a');
        crlf_buf[16 * 1024 * 1024 - 1] = 'Z';
        crlf_buf[16 * 1024 * 1024] = '\r';
        crlf_buf[16 * 1024 * 1024 + 1] = '\n';
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/exact16m.txt", .data = crlf_buf });
        var sc_cr = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_cr.submitAtSlot(.{ .step_idx = 14, .tool_index = 0 }, .{
            .call_id = "g_crlf16",
            .name = "grep",
            .args_json = "{\"pattern\":\"Z$\",\"path\":\"exact16m.txt\"}",
            .cwd = ws_abs,
        });
        const rcr = try sc_cr.joinAll();
        try std.testing.expect(!rcr[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rcr[0].content, "exact16m.txt:1:") != null);
        try std.testing.expect(std.mem.indexOf(u8, rcr[0].content, "partially scanned") == null);

        // Pass-8 P2: ordinary ancestor cycle (`a/b/up -> ..`) does not duplicate `a/f.zig`; PNG image read cannot authorize text edit
        try tmp.dir.createDirPath(io, "ws/cyc/b");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/cyc/f.zig", .data = "const cyc = 1;\n" });
        try tmp.dir.symLink(io, "..", "ws/cyc/b/up", .{ .is_directory = true });
        var sc_cyc = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_cyc.submitAtSlot(.{ .step_idx = 15, .tool_index = 0 }, .{
            .call_id = "f_cyc",
            .name = "find",
            .args_json = "{\"pattern\":\"*.zig\",\"path\":\"cyc\"}",
            .cwd = ws_abs,
        });
        const rcyc = try sc_cyc.joinAll();
        try std.testing.expect(!rcyc[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rcyc[0].content, "b/up/") == null);

        // Pass-9 P2/P3: recognized NUL-free JPEG metadata read cannot authorize edit or write; UTF-8 glob classes & star alignment
        const jpg_bytes = "\xFF\xD8\xFF\xE0\x11\x11JFIF\x01\x01\x01\x01";
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/img.jpg", .data = jpg_bytes });
        var sc_img = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_img.submitAtSlot(.{ .step_idx = 16, .tool_index = 0 }, .{ .call_id = "r_img", .name = "read", .args_json = "{\"path\":\"img.jpg\"}", .cwd = ws_abs });
        const r_img = try sc_img.joinAll();
        try std.testing.expect(!r_img[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, r_img[0].content, "image/jpeg") != null);

        var sc_imge = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_imge.submitAtSlot(.{ .step_idx = 16, .tool_index = 1 }, .{ .call_id = "e_img", .name = "edit", .args_json = "{\"path\":\"img.jpg\",\"old_text\":\"JFIF\",\"new_text\":\"XXXX\"}", .cwd = ws_abs });
        const rimge = try sc_imge.joinAll();
        try std.testing.expect(rimge[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rimge[0].content, "[BINARY_FILE") != null);

        var sc_imgw = Scheduler.init(l2, io, &jobs, &reg, null, null);
        try sc_imgw.submitAtSlot(.{ .step_idx = 16, .tool_index = 2 }, .{ .call_id = "w_img", .name = "write", .args_json = "{\"path\":\"img.jpg\",\"content\":\"plain text\"}", .cwd = ws_abs });
        const rimgw = try sc_imgw.joinAll();
        try std.testing.expect(rimgw[0].is_error);
        try std.testing.expect(std.mem.indexOf(u8, rimgw[0].content, "[BINARY_FILE") != null);

        try std.testing.expect(matchGlobSegment("[猫].txt", "猫.txt"));
        try std.testing.expect(!matchGlobSegment("*??.txt", "猫.txt"));
        try std.testing.expect(matchGlobSegment("*.txt", "猫.txt"));

        var f_reg = try Registry.initFiltered(gpa, &.{"bash"});
        defer f_reg.deinit();
        try std.testing.expectEqual(@as(usize, 1), f_reg.defs.items.len);
        try std.testing.expect(std.mem.indexOf(u8, f_reg.defs.items[0].parameters_json, "background") == null);
    }
}
