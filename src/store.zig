//! store.zig — 磁盘持久化账本、原子 Blob 存储、WAL 规范 IR 与跨进程独占锁。
//! 边界：封装全部持久化 fsync（blob -> atomic replace -> dir -> wal）与 flock；不含 RAM 分配策略或调度状态机。
//! 内存：返回 owned_transfer 切片由调用方在指定 allocator 上释放；内部缓冲短生命周期分配即用即放。

const std = @import("std");
const mem_mod = @import("mem.zig");
const Crc32 = std.hash.Crc32;

// ════════════════ § 1 公共 API ════════════════

pub const WalHealth = enum {
    healthy,
    torn_tail,
    recovered_torn_tail,
    halted_corrupt,
};

pub const WalAuditOptions = struct {
    repair_torn_tail: bool = false,
};

pub const WalRecordKind = enum(u8) {
    turn_accepted = 1,
    step_assistant = 2,
    tool_dispatched = 3,
    tool_committed = 4,
    ext_state_set = 5,
    turn_end = 6,
    prune_checkpoint = 7,
    compaction_checkpoint = 8,
    branch_fork = 9,
    branch_restore = 10,
};

pub const WalRecord = struct {
    schema_ver: u16 = 1,
    seq: u64,
    branch_generation: u32 = 0,
    kind: WalRecordKind,
    turn_id: u64 = 0,
    step_idx: u32 = 0,
    attempt_id: u64 = 0,
    call_id: []const u8 = "",
    payload_json: []const u8 = "{}",
};

pub const FlockGuard = struct {
    fd: std.posix.fd_t,
    io: std.Io,

    pub fn acquire(io: std.Io, path: []const u8) !FlockGuard {
        var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer dir.close(io);
        if (std.fs.path.dirname(path)) |parent| {
            try dir.createDirPath(io, parent);
        }
        const file = try std.Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .truncate = false,
        });
        errdefer file.close(io);

        const op: i32 = @intCast(std.posix.LOCK.EX | std.posix.LOCK.NB);
        const rc = std.posix.system.flock(file.handle, op);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return .{ .fd = file.handle, .io = io },
            .AGAIN => return error.SessionLocked,
            else => return error.LockFailed,
        }
    }

    pub fn release(self: *FlockGuard) void {
        if (self.fd < 0) return;
        const op: i32 = @intCast(std.posix.LOCK.UN);
        _ = std.posix.system.flock(self.fd, op);
        const f: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        f.close(self.io);
        self.fd = -1;
    }
};

pub const BlobWriteResult = struct {
    id: u64,
    sha256: [32]u8,
};

pub const BlobStore = struct {
    root_dir: []const u8,
    next_id: u64 = 1,
    id_synced: bool = false,
    mutex: std.Io.Mutex = .init,

    pub fn init(root_dir: []const u8) BlobStore {
        return .{ .root_dir = root_dir };
    }

    fn scanMaxBlobId(io: std.Io, dir: std.Io.Dir) !u64 {
        var it = dir.iterate();
        var max_id: u64 = 0;
        while (try it.next(io)) |ent| {
            if (std.mem.startsWith(u8, ent.name, "blob_") and std.mem.endsWith(u8, ent.name, ".dat")) {
                const num_slice = ent.name["blob_".len .. ent.name.len - ".dat".len];
                const parsed = std.fmt.parseInt(u64, num_slice, 10) catch continue;
                if (parsed > max_id) max_id = parsed;
            }
        }
        return max_id;
    }

    fn syncNextIdLocked(self: *BlobStore, io: std.Io, dir: std.Io.Dir, force_rescan: bool) !void {
        if (self.id_synced and !force_rescan) return;
        const max_id = try scanMaxBlobId(io, dir);
        if (max_id >= self.next_id) {
            self.next_id = std.math.add(u64, max_id, 1) catch return error.BlobIdOverflow;
        }
        self.id_synced = true;
    }

    /// 严格持久化序：write(unique tmp) -> fsync(tmp) -> atomic no-replace link(retry on collision) -> unlink(tmp) -> fsync(dir) -> 返回 blob_id + sha256
    pub fn writeAtomicWithSha256(self: *BlobStore, io: std.Io, bytes: []const u8, mime: []const u8) !BlobWriteResult {
        _ = mime;
        var sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &sha, .{});

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        try std.Io.Dir.cwd().createDirPath(io, self.root_dir);
        var dir = try std.Io.Dir.cwd().openDir(io, self.root_dir, .{ .iterate = true });
        defer dir.close(io);
        try self.syncNextIdLocked(io, dir, false);

        var tmp_name_buf: [64]u8 = undefined;
        var tmp_name: []const u8 = &.{};
        var tmp_file: std.Io.File = undefined;
        var tmp_created = false;
        defer if (tmp_created) {
            dir.deleteFile(io, tmp_name) catch {};
        };

        var tmp_attempts: usize = 0;
        while (true) : (tmp_attempts += 1) {
            var rand_id: u64 = undefined;
            io.random(std.mem.asBytes(&rand_id));
            tmp_name = try std.fmt.bufPrint(&tmp_name_buf, ".blob_{x:0>16}.tmp", .{rand_id});
            tmp_file = dir.createFile(io, tmp_name, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    if (tmp_attempts >= 64) return err;
                    continue;
                },
                else => return err,
            };
            tmp_created = true;
            break;
        }

        {
            defer tmp_file.close(io);
            try tmp_file.writeStreamingAll(io, bytes);
            try tmp_file.sync(io);
        }

        const max_publish_attempts: usize = 4096;
        var attempt: usize = 0;
        while (attempt < max_publish_attempts) : (attempt += 1) {
            const id = self.next_id;
            var name_buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "blob_{d}.dat", .{id});

            const published = blk: {
                if (dir.hardLink(tmp_name, dir, name, io, .{ .follow_symlinks = false })) |_| {
                    break :blk true;
                } else |err| switch (err) {
                    error.PathAlreadyExists => break :blk false,
                    error.OperationUnsupported => {
                        if (dir.renamePreserve(tmp_name, dir, name, io)) |_| {
                            tmp_created = false;
                            break :blk true;
                        } else |rerr| switch (rerr) {
                            error.PathAlreadyExists => break :blk false,
                            else => return rerr,
                        }
                    },
                    else => return err,
                }
            };

            if (published) {
                self.next_id = std.math.add(u64, id, 1) catch std.math.maxInt(u64);
                if (tmp_created) {
                    dir.deleteFile(io, tmp_name) catch {};
                    tmp_created = false;
                }
                try syncDir(dir);
                return .{ .id = id, .sha256 = sha };
            }

            self.next_id = std.math.add(u64, id, 1) catch return error.BlobIdOverflow;
            try self.syncNextIdLocked(io, dir, true);
        }

        return error.BlobPublishExhausted;
    }

    /// 严格持久化序：write(unique tmp) -> fsync(tmp) -> atomic no-replace link -> unlink(tmp) -> fsync(dir) -> 返回 blob_id
    pub fn writeAtomic(self: *BlobStore, io: std.Io, bytes: []const u8, mime: []const u8) !u64 {
        const res = try self.writeAtomicWithSha256(io, bytes, mime);
        return res.id;
    }

    /// 返回 owned_transfer 切片，由调用方用 alloc 释放。
    pub fn readImmutable(self: *const BlobStore, io: std.Io, alloc: std.mem.Allocator, blob_id: u64) ![]u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root_dir, .{});
        defer dir.close(io);

        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "blob_{d}.dat", .{blob_id});
        return dir.readFileAlloc(io, name, alloc, .limited(64 * 1024 * 1024));
    }
};

pub const WalWriter = struct {
    file: std.Io.File,
    parent_dir: std.Io.Dir,
    next_seq: u64 = 1,
    offset: u64 = 0,
    poisoned: bool = false,

    pub fn open(io: std.Io, path: []const u8) !WalWriter {
        return openInternal(io, path, false);
    }

    /// 以 O_CREAT|O_EXCL 独占创建全新 WAL；若路径已存在则返回 error.PathAlreadyExists。
    pub fn openExclusive(io: std.Io, path: []const u8) !WalWriter {
        return openInternal(io, path, true);
    }

    fn openInternal(io: std.Io, path: []const u8, exclusive: bool) !WalWriter {
        const cwd = std.Io.Dir.cwd();
        const parent_sub = std.fs.path.dirname(path) orelse ".";
        if (!std.mem.eql(u8, parent_sub, ".")) {
            try cwd.createDirPath(io, parent_sub);
        }
        var parent_dir = try cwd.openDir(io, parent_sub, .{ .iterate = true });
        errdefer parent_dir.close(io);

        const base = std.fs.path.basename(path);
        const file = try parent_dir.createFile(io, base, .{
            .read = true,
            .truncate = false,
            .exclusive = exclusive,
        });
        errdefer file.close(io);
        try syncDir(parent_dir);

        const len = try file.length(io);
        return .{
            .file = file,
            .parent_dir = parent_dir,
            .next_seq = 1,
            .offset = len,
        };
    }

    pub fn deinit(self: *WalWriter, io: std.Io) void {
        self.file.close(io);
        self.parent_dir.close(io);
    }

    /// 序列化单行 JSON + CRC32 并强持久落盘（委托给 Group-Commit 批写接口）。
    pub fn appendFsync(self: *WalWriter, io: std.Io, gpa: std.mem.Allocator, rec: WalRecord) !u64 {
        return self.appendBatchFsync(io, gpa, &.{rec});
    }

    /// Group-Commit 批写接口：在临时缓冲完成全部 CRC32+JSON 编码，单次写+单次 fdatasync 落盘，失败则毒化 writer 且不推进状态。
    pub fn appendBatchFsync(self: *WalWriter, io: std.Io, gpa: std.mem.Allocator, records: []const WalRecord) !u64 {
        if (self.poisoned) return error.WalPoisoned;
        if (records.len == 0) return self.next_seq -| 1;

        var batch_w: std.Io.Writer.Allocating = .init(gpa);
        defer batch_w.deinit();
        var body_w: std.Io.Writer.Allocating = .init(gpa);
        defer body_w.deinit();

        var staged_next_seq = self.next_seq;
        var last_seq: u64 = 0;

        for (records) |rec| {
            const seq = if (rec.seq != 0) rec.seq else staged_next_seq;
            if (seq >= staged_next_seq) staged_next_seq = seq + 1;
            last_seq = seq;

            body_w.clearRetainingCapacity();
            try body_w.writer.print(
                "{{\"schema_ver\":{d},\"seq\":{d},\"branch_generation\":{d},\"kind\":\"{s}\",\"turn_id\":{d},\"step_idx\":{d},\"attempt_id\":{d},\"call_id\":",
                .{ rec.schema_ver, seq, rec.branch_generation, @tagName(rec.kind), rec.turn_id, rec.step_idx, rec.attempt_id },
            );
            try writeJsonString(&body_w.writer, rec.call_id);
            try body_w.writer.print(",\"payload\":{s}}}", .{rec.payload_json});

            const body = body_w.written();
            const crc = Crc32.hash(body);
            try batch_w.writer.print("{x:0>8}|{s}\n", .{ crc, body });
        }

        const staged = batch_w.written();
        self.file.writePositionalAll(io, staged, self.offset) catch |err| {
            self.poisoned = true;
            return err;
        };
        syncFileData(io, self.file) catch |err| {
            self.poisoned = true;
            return err;
        };
        self.offset += staged.len;
        self.next_seq = staged_next_seq;
        return last_seq;
    }
};

pub const WalReplaySummary = struct {
    last_seq: u64 = 0,
    branch_generation: u32 = 0,
    last_turn_id: u64 = 0,
    latest_compaction_seq: ?u64 = null,
    latest_prune_seq: ?u64 = null,
    committed_calls: [][]u8,
    unknown_calls: [][]u8,

    pub fn deinit(self: *WalReplaySummary, alloc: std.mem.Allocator) void {
        for (self.committed_calls) |c| alloc.free(c);
        alloc.free(self.committed_calls);
        for (self.unknown_calls) |c| alloc.free(c);
        alloc.free(self.unknown_calls);
    }
};

pub const WalReader = struct {
    path: []const u8,

    pub fn init(path: []const u8) WalReader {
        return .{ .path = path };
    }

    /// 锁定恢复路径校验：仅当调用方已持有对应 `<wal>.lock` 独占 FlockGuard 时可调用。
    /// 若最后一行不完整或缺换行，则原地截断并 fsync 返回 `.recovered_torn_tail`；中段损坏或 seq 非严格递增返回 `.halted_corrupt`。
    pub fn auditHealth(self: *const WalReader, io: std.Io, gpa: std.mem.Allocator) !WalHealth {
        return self.auditHealthWithOptions(io, gpa, .{ .repair_torn_tail = true });
    }

    /// 只读健康校验（绝不打开写入句柄、绝不截断或修改文件）：适用于 `session inspect`、`doctor` 等无锁读路径。
    /// 尾部半行返回 `.torn_tail`；中段损坏或 seq 非严格递增返回 `.halted_corrupt`。
    pub fn auditHealthReadOnly(self: *const WalReader, io: std.Io, gpa: std.mem.Allocator) !WalHealth {
        return self.auditHealthWithOptions(io, gpa, .{ .repair_torn_tail = false });
    }

    /// 可配置 WAL 健康校验：仅当 `opts.repair_torn_tail == true` 时在尾部半行处截断并 fsync。
    pub fn auditHealthWithOptions(
        self: *const WalReader,
        io: std.Io,
        gpa: std.mem.Allocator,
        opts: WalAuditOptions,
    ) !WalHealth {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.path, gpa, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .healthy,
            else => return err,
        };
        defer gpa.free(bytes);

        if (bytes.len == 0) return .healthy;

        var pos: usize = 0;
        var last_valid_end: usize = 0;
        var prev_seq: u64 = 0;
        var saw_torn_tail = false;

        while (pos < bytes.len) {
            const nl_opt = std.mem.indexOfScalarPos(u8, bytes, pos, '\n');
            if (nl_opt == null) {
                // 尾部半行，只读路径报告 torn_tail，锁定恢复路径可安全截断恢复
                saw_torn_tail = true;
                break;
            }
            const nl = nl_opt.?;
            const line = bytes[pos..nl];
            const parsed = parseAndVerifyLine(gpa, line) catch {
                return .halted_corrupt;
            };
            defer {
                gpa.free(parsed.call_id);
                gpa.free(parsed.payload_json);
            }
            if (parsed.seq <= prev_seq) return .halted_corrupt;
            prev_seq = parsed.seq;
            last_valid_end = nl + 1;
            pos = nl + 1;
        }

        if (saw_torn_tail) {
            if (!opts.repair_torn_tail) return .torn_tail;
            var file = try std.Io.Dir.cwd().openFile(io, self.path, .{ .mode = .read_write });
            defer file.close(io);
            try file.setLength(io, last_valid_end);
            try file.sync(io);
            return .recovered_torn_tail;
        }
        return .healthy;
    }

    /// 读取 from_seq 起最多 limit 条已校验记录（返回 owned_transfer，需调用方 freeReplay）
    pub fn replayRange(self: *const WalReader, io: std.Io, alloc: std.mem.Allocator, from_seq: u64, limit: usize) ![]WalRecord {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.path, alloc, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return try alloc.alloc(WalRecord, 0),
            else => return err,
        };
        defer alloc.free(bytes);

        var out: std.ArrayList(WalRecord) = .empty;
        errdefer {
            for (out.items) |r| {
                alloc.free(r.call_id);
                alloc.free(r.payload_json);
            }
            out.deinit(alloc);
        }

        var pos: usize = 0;
        while (pos < bytes.len and out.items.len < limit) {
            const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse break;
            const rec = try parseAndVerifyLine(alloc, bytes[pos..nl]);
            if (rec.seq >= from_seq) {
                try out.append(alloc, rec);
            } else {
                alloc.free(rec.call_id);
                alloc.free(rec.payload_json);
            }
            pos = nl + 1;
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn freeReplay(alloc: std.mem.Allocator, records: []WalRecord) void {
        for (records) |r| {
            alloc.free(r.call_id);
            alloc.free(r.payload_json);
        }
        alloc.free(records);
    }

    /// 全日志有序扫描并计算 committed_calls vs outcome_unknown（不跨越 checkpoint 丢失未决派发，只读 submit 不抵消副作用派发）。
    pub fn summarizeReplay(self: *const WalReader, io: std.Io, alloc: std.mem.Allocator) !WalReplaySummary {
        const records = try self.replayRange(io, alloc, 1, std.math.maxInt(usize));
        defer freeReplay(alloc, records);

        var latest_compaction_seq: ?u64 = null;
        var latest_prune_seq: ?u64 = null;

        var committed: std.ArrayList([]u8) = .empty;
        errdefer {
            for (committed.items) |c| alloc.free(c);
            committed.deinit(alloc);
        }
        const PendingDispatch = struct {
            branch_generation: u32,
            call_id: []u8,
        };
        var pending: std.ArrayList(PendingDispatch) = .empty;
        defer {
            for (pending.items) |p| alloc.free(p.call_id);
            pending.deinit(alloc);
        }

        var last_seq: u64 = 0;
        var branch_gen: u32 = 0;
        var last_turn_id: u64 = 0;

        for (records) |rec| {
            last_seq = rec.seq;
            branch_gen = rec.branch_generation;
            if (rec.turn_id > last_turn_id) last_turn_id = rec.turn_id;

            if (rec.kind == .compaction_checkpoint) {
                latest_compaction_seq = rec.seq;
            } else if (rec.kind == .prune_checkpoint) {
                latest_prune_seq = rec.seq;
            }

            if (rec.call_id.len > 0) {
                if (rec.kind == .tool_dispatched) {
                    try pending.append(alloc, .{
                        .branch_generation = rec.branch_generation,
                        .call_id = try alloc.dupe(u8, rec.call_id),
                    });
                } else if (rec.kind == .tool_committed) {
                    const is_read_only = std.mem.indexOf(u8, rec.payload_json, "\"read_only\":true") != null;
                    if (!is_read_only) {
                        var match_idx: ?usize = null;
                        for (pending.items, 0..) |p, pi| {
                            if (p.branch_generation == rec.branch_generation and std.mem.eql(u8, p.call_id, rec.call_id)) {
                                match_idx = pi;
                                break;
                            }
                        }
                        if (match_idx) |mi| {
                            const rem = pending.orderedRemove(mi);
                            alloc.free(rem.call_id);
                        }
                    }
                    try committed.append(alloc, try alloc.dupe(u8, rec.call_id));
                }
            }
        }

        var unknown: std.ArrayList([]u8) = .empty;
        errdefer {
            for (unknown.items) |u| alloc.free(u);
            unknown.deinit(alloc);
        }
        for (pending.items) |p| {
            var dup_seen = false;
            for (unknown.items) |u| {
                if (std.mem.eql(u8, u, p.call_id)) {
                    dup_seen = true;
                    break;
                }
            }
            if (!dup_seen) {
                try unknown.append(alloc, try alloc.dupe(u8, p.call_id));
            }
        }

        return .{
            .last_seq = last_seq,
            .branch_generation = branch_gen,
            .last_turn_id = last_turn_id,
            .latest_compaction_seq = latest_compaction_seq,
            .latest_prune_seq = latest_prune_seq,
            .committed_calls = try committed.toOwnedSlice(alloc),
            .unknown_calls = try unknown.toOwnedSlice(alloc),
        };
    }
};

pub const SessionSummary = struct {
    id: []u8,
    path: []u8,
    title: []u8,
    turns: usize,
    updated_sec: i64,
};

pub fn freeSessionSummaries(alloc: std.mem.Allocator, items: []SessionSummary) void {
    for (items) |it| {
        alloc.free(it.id);
        alloc.free(it.path);
        alloc.free(it.title);
    }
    alloc.free(items);
}

/// 生成抗碰撞的新会话 WAL 路径（`s_<sec>_<pid>_<rand8>_<seq>.wal`），返回 owned_transfer 切片。
pub fn formatNewSessionWalPath(
    io: std.Io,
    alloc: std.mem.Allocator,
    sessions_dir: []const u8,
    seq: u64,
) ![]u8 {
    const now_sec: i64 = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    const pid: i32 = std.posix.system.getpid();
    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_val = std.mem.readInt(u32, &rand_bytes, .big);
    return alloc.print("{s}/s_{d}_{d}_{x:0>8}_{d}.wal", .{
        std.mem.trimEnd(u8, sessions_dir, "/"),
        now_sec,
        pid,
        rand_val,
        seq,
    });
}

pub fn computeWorkspaceSessionsDir(
    io: std.Io,
    alloc: std.mem.Allocator,
    global_dir: []const u8,
    cwd: []const u8,
) ![]u8 {
    var rp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = if (cwd.len > 0) cwd else ".";
    const resolved: []const u8 = if (std.Io.Dir.cwd().realPathFile(io, target, &rp_buf)) |n|
        rp_buf[0..n]
    else |_|
        target;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(resolved, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var hex12: [12]u8 = undefined;
    for (0..6) |i| {
        hex12[i * 2] = hex_chars[digest[i] >> 4];
        hex12[i * 2 + 1] = hex_chars[digest[i] & 0x0f];
    }

    const base_raw = std.fs.path.basename(resolved);
    var safe_buf: [32]u8 = undefined;
    var safe_len: usize = 0;
    for (base_raw) |ch| {
        if (safe_len >= safe_buf.len) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
            safe_buf[safe_len] = ch;
            safe_len += 1;
        } else {
            safe_buf[safe_len] = '_';
            safe_len += 1;
        }
    }
    const base_clean = if (safe_len > 0) safe_buf[0..safe_len] else "workspace";
    const root_dir = if (global_dir.len > 0) global_dir else ".zbit";
    return alloc.print("{s}/sessions/{s}-{s}", .{
        std.mem.trimEnd(u8, root_dir, "/"),
        base_clean,
        hex12[0..],
    });
}

fn truncateSingleLineTitle(alloc: std.mem.Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, "(untitled)");
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    var pos: usize = 0;
    var last_was_space = false;
    while (pos < trimmed.len) {
        const sl = std.unicode.utf8ByteSequenceLength(trimmed[pos]) catch 1;
        const next_pos = @min(trimmed.len, pos + sl);
        const is_ws = (trimmed[pos] == ' ' or trimmed[pos] == '\n' or trimmed[pos] == '\r' or trimmed[pos] == '\t');
        if (is_ws) {
            if (!last_was_space) {
                if (w.written().len + 1 > max_bytes) break;
                try w.writer.writeByte(' ');
                last_was_space = true;
            }
        } else {
            const chunk = trimmed[pos..next_pos];
            if (w.written().len + chunk.len > max_bytes) {
                if (w.written().len + 3 <= max_bytes) {
                    try w.writer.writeAll("...");
                }
                break;
            }
            try w.writer.writeAll(chunk);
            last_was_space = false;
        }
        pos = next_pos;
    }
    const out = std.mem.trim(u8, w.written(), " ");
    if (out.len == 0) {
        w.deinit();
        return alloc.dupe(u8, "(untitled)");
    }
    const dup = try alloc.dupe(u8, out);
    w.deinit();
    return dup;
}

fn parseUpdatedSecFromSessionId(id: []const u8) i64 {
    if (!std.mem.startsWith(u8, id, "s_")) return 0;
    const rest = id[2..];
    const end = std.mem.indexOfScalar(u8, rest, '_') orelse rest.len;
    if (end == 0) return 0;
    return std.fmt.parseInt(i64, rest[0..end], 10) catch 0;
}

pub const RestorableBranch = struct {
    restore_seq: u64,
    branch_generation: u32,
    turn_count: usize,
    prompt: []u8, // owned_transfer
};

pub fn freeRestorableBranches(alloc: std.mem.Allocator, items: []RestorableBranch) void {
    for (items) |it| {
        if (it.prompt.len > 0) alloc.free(it.prompt);
    }
    alloc.free(items);
}

pub fn computeActiveWalRecordIndices(alloc: std.mem.Allocator, recs: []const WalRecord, max_seq: u64) ![]usize {
    return computeActiveWalRecordIndicesDepth(alloc, recs, max_seq, 0);
}

pub fn collectRestorableBranches(alloc: std.mem.Allocator, recs: []const WalRecord) ![]RestorableBranch {
    var active_idxs: std.ArrayList(usize) = .empty;
    defer active_idxs.deinit(alloc);

    var candidates: std.ArrayList(RestorableBranch) = .empty;
    errdefer {
        for (candidates.items) |c| {
            if (c.prompt.len > 0) alloc.free(c.prompt);
        }
        candidates.deinit(alloc);
    }

    var cur_gen: u32 = 0;
    for (recs, 0..) |rec, idx| {
        switch (rec.kind) {
            .turn_accepted, .step_assistant, .tool_committed => {
                try active_idxs.append(alloc, idx);
                cur_gen = rec.branch_generation;
            },
            .branch_fork => {
                const from_turn = parseJsonU64Field(alloc, rec.payload_json, "from_turn") orelse rec.turn_id;
                var discarded_any = false;
                for (active_idxs.items) |aidx| {
                    if (recs[aidx].turn_id > from_turn) {
                        discarded_any = true;
                        break;
                    }
                }
                if (discarded_any) {
                    try recordRestorableCandidate(alloc, &candidates, recs, active_idxs.items, cur_gen);
                }
                while (active_idxs.items.len > 0 and recs[active_idxs.items[active_idxs.items.len - 1]].turn_id > from_turn) {
                    _ = active_idxs.pop();
                }
                cur_gen = rec.branch_generation;
            },
            .branch_restore => {
                const target_seq = parseJsonU64Field(alloc, rec.payload_json, "target_seq") orelse 0;
                if (target_seq > 0 and target_seq < rec.seq) {
                    try recordRestorableCandidate(alloc, &candidates, recs, active_idxs.items, cur_gen);
                    const restored = try computeActiveWalRecordIndices(alloc, recs, target_seq);
                    defer alloc.free(restored);
                    active_idxs.clearRetainingCapacity();
                    try active_idxs.appendSlice(alloc, restored);
                }
                cur_gen = rec.branch_generation;
            },
            else => {},
        }
    }

    const final_active = try computeActiveWalRecordIndices(alloc, recs, std.math.maxInt(u64));
    defer alloc.free(final_active);
    const final_tip_seq: u64 = if (final_active.len > 0) recs[final_active[final_active.len - 1]].seq else 0;

    // Keep newest-first (descending restore_seq), deduplicated by restore_seq, skipping current tip, max 8
    var out: std.ArrayList(RestorableBranch) = .empty;
    errdefer {
        for (out.items) |it| {
            if (it.prompt.len > 0) alloc.free(it.prompt);
        }
        out.deinit(alloc);
    }

    var ci: usize = candidates.items.len;
    while (ci > 0) {
        ci -= 1;
        const cand = &candidates.items[ci];
        if (cand.restore_seq == 0 or cand.restore_seq == final_tip_seq) continue;
        var dup = false;
        for (out.items) |existing| {
            if (existing.restore_seq == cand.restore_seq) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (out.items.len >= 8) break;
        const prompt_owned = cand.prompt;
        cand.prompt = &.{};
        try out.append(alloc, .{
            .restore_seq = cand.restore_seq,
            .branch_generation = cand.branch_generation,
            .turn_count = cand.turn_count,
            .prompt = prompt_owned,
        });
    }

    for (candidates.items) |c| {
        if (c.prompt.len > 0) alloc.free(c.prompt);
    }
    candidates.deinit(alloc);

    const SortCtx = struct {
        fn desc(_: void, a: RestorableBranch, b: RestorableBranch) bool {
            return a.restore_seq > b.restore_seq;
        }
    };
    std.mem.sort(RestorableBranch, out.items, {}, SortCtx.desc);
    return try out.toOwnedSlice(alloc);
}

pub fn listSessionsInDir(io: std.Io, alloc: std.mem.Allocator, dir_path: []const u8) ![]SessionSummary {
    var list: std.ArrayList(SessionSummary) = .empty;
    errdefer {
        for (list.items) |it| {
            alloc.free(it.id);
            alloc.free(it.path);
            alloc.free(it.title);
        }
        list.deinit(alloc);
    }

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch {
        return try list.toOwnedSlice(alloc);
    };
    defer dir.close(io);

    const base_dir = std.mem.trimEnd(u8, dir_path, "/");
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wal")) continue;
        const id_slice = entry.name[0 .. entry.name.len - ".wal".len];
        if (id_slice.len == 0) continue;

        const full_path = try alloc.print("{s}/{s}", .{ base_dir, entry.name });
        errdefer alloc.free(full_path);

        const recs = WalReader.init(full_path).replayRange(io, alloc, 1, std.math.maxInt(usize)) catch {
            alloc.free(full_path);
            continue;
        };
        defer WalReader.freeReplay(alloc, recs);

        const active_idxs = computeActiveWalRecordIndices(alloc, recs, std.math.maxInt(u64)) catch {
            alloc.free(full_path);
            continue;
        };
        defer alloc.free(active_idxs);

        var total_turns: usize = 0;
        var fallback_title: ?[]u8 = null;
        defer if (fallback_title) |ft| alloc.free(ft);
        for (recs) |rec| {
            if (rec.kind == .turn_accepted) {
                total_turns += 1;
                if (fallback_title == null) {
                    fallback_title = try parseJsonStringFieldAlloc(alloc, rec.payload_json, "prompt");
                }
            }
        }
        if (total_turns == 0) {
            alloc.free(full_path);
            continue;
        }

        var turns: usize = 0;
        var active_title: ?[]u8 = null;
        defer if (active_title) |at| alloc.free(at);
        for (active_idxs) |ridx| {
            const rec = recs[ridx];
            if (rec.kind == .turn_accepted) {
                turns += 1;
                if (active_title == null) {
                    active_title = try parseJsonStringFieldAlloc(alloc, rec.payload_json, "prompt");
                }
            }
        }
        const raw_title: ?[]const u8 = active_title orelse fallback_title;

        const id_owned = try alloc.dupe(u8, id_slice);
        errdefer alloc.free(id_owned);
        const title_owned = try truncateSingleLineTitle(alloc, raw_title orelse "(untitled)", 72);
        errdefer alloc.free(title_owned);

        const updated_sec: i64 = if (dir.statFile(io, entry.name, .{})) |st| blk: {
            const mtime_s: i64 = @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
            break :blk if (mtime_s > 0) mtime_s else parseUpdatedSecFromSessionId(id_slice);
        } else |_| parseUpdatedSecFromSessionId(id_slice);

        try list.append(alloc, .{
            .id = id_owned,
            .path = full_path,
            .title = title_owned,
            .turns = turns,
            .updated_sec = updated_sec,
        });
    }

    const SortCtx = struct {
        fn lessThan(_: void, a: SessionSummary, b: SessionSummary) bool {
            if (a.updated_sec != b.updated_sec) return a.updated_sec > b.updated_sec;
            return std.mem.order(u8, a.id, b.id) == .gt;
        }
    };
    std.mem.sort(SessionSummary, list.items, {}, SortCtx.lessThan);
    return try list.toOwnedSlice(alloc);
}

// ════════════════ § 2 内部实现与测试 ════════════════

fn parseJsonU64Field(alloc: std.mem.Allocator, payload_json: []const u8, key: []const u8) ?u64 {
    if (payload_json.len <= 2) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, payload_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const val = parsed.value.object.get(key) orelse return null;
    if (val == .integer and val.integer >= 0) return @intCast(val.integer);
    return null;
}

fn parseJsonStringFieldAlloc(alloc: std.mem.Allocator, payload_json: []const u8, key: []const u8) !?[]u8 {
    if (payload_json.len <= 2) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, payload_json, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const val = parsed.value.object.get(key) orelse return null;
    if (val == .string and val.string.len > 0) return try alloc.dupe(u8, val.string);
    return null;
}

fn computeActiveWalRecordIndicesDepth(
    alloc: std.mem.Allocator,
    recs: []const WalRecord,
    max_seq: u64,
    depth: u8,
) anyerror![]usize {
    var active: std.ArrayList(usize) = .empty;
    errdefer active.deinit(alloc);

    for (recs, 0..) |rec, idx| {
        if (rec.seq > max_seq) break;
        switch (rec.kind) {
            .turn_accepted, .step_assistant, .tool_committed, .compaction_checkpoint => {
                try active.append(alloc, idx);
            },
            .branch_fork => {
                const from_turn = parseJsonU64Field(alloc, rec.payload_json, "from_turn") orelse rec.turn_id;
                while (active.items.len > 0 and recs[active.items[active.items.len - 1]].turn_id > from_turn) {
                    _ = active.pop();
                }
            },
            .branch_restore => {
                const target_seq = parseJsonU64Field(alloc, rec.payload_json, "target_seq") orelse 0;
                if (target_seq > 0 and target_seq < rec.seq and depth < 64) {
                    const restored = try computeActiveWalRecordIndicesDepth(alloc, recs, target_seq, depth + 1);
                    defer alloc.free(restored);
                    active.clearRetainingCapacity();
                    try active.appendSlice(alloc, restored);
                }
            },
            else => {},
        }
    }
    return try active.toOwnedSlice(alloc);
}

fn recordRestorableCandidate(
    alloc: std.mem.Allocator,
    candidates: *std.ArrayList(RestorableBranch),
    recs: []const WalRecord,
    active_idxs: []const usize,
    branch_gen: u32,
) !void {
    if (active_idxs.len == 0) return;
    var turn_count: usize = 0;
    var last_prompt_idx: ?usize = null;
    for (active_idxs) |aidx| {
        if (recs[aidx].kind == .turn_accepted) {
            turn_count += 1;
            last_prompt_idx = aidx;
        }
    }
    if (turn_count == 0) return;
    const tip_seq = recs[active_idxs[active_idxs.len - 1]].seq;
    if (tip_seq == 0) return;

    var prompt_owned: []u8 = &.{};
    if (last_prompt_idx) |pidx| {
        prompt_owned = (try parseJsonStringFieldAlloc(alloc, recs[pidx].payload_json, "prompt")) orelse &.{};
    }
    errdefer if (prompt_owned.len > 0) alloc.free(prompt_owned);

    try candidates.append(alloc, .{
        .restore_seq = tip_seq,
        .branch_generation = branch_gen,
        .turn_count = turn_count,
        .prompt = prompt_owned,
    });
}

fn syncDir(dir: std.Io.Dir) !void {
    const os_tag = @import("builtin").os.tag;
    if (os_tag != .linux and !os_tag.isDarwin()) return;
    while (true) {
        const rc = std.posix.system.fsync(dir.handle);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .INVAL, .ROFS => return, // tmpfs / read-only fs without dir fsync
            else => return error.DirSyncFailed,
        }
    }
}

fn syncFileData(io: std.Io, file: std.Io.File) !void {
    if (@import("builtin").os.tag == .linux) {
        while (true) {
            const rc = std.posix.system.fdatasync(file.handle);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return,
                .INTR => continue,
                .INVAL, .BADF => return try file.sync(io),
                else => return error.WalSyncFailed,
            }
        }
    }
    try file.sync(io);
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
    try w.writeByte('"');
}

fn parseAndVerifyLine(alloc: std.mem.Allocator, line: []const u8) !WalRecord {
    const pipe = std.mem.indexOfScalar(u8, line, '|') orelse return error.CorruptWalLine;
    if (pipe != 8) return error.CorruptWalLine;
    const expected_crc = std.fmt.parseInt(u32, line[0..8], 16) catch return error.CorruptWalLine;
    const body = line[9..];
    if (Crc32.hash(body) != expected_crc) return error.CrcMismatch;

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.CorruptWalLine,
    };

    const kind_str = if (obj.get("kind")) |v| switch (v) {
        .string => |s| s,
        else => return error.CorruptWalLine,
    } else return error.CorruptWalLine;

    const kind = std.meta.stringToEnum(WalRecordKind, kind_str) orelse return error.CorruptWalLine;
    const seq: u64 = if (obj.get("seq")) |v| switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else return error.CorruptWalLine;
    const schema_ver: u16 = if (obj.get("schema_ver")) |v| switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u16)) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else 1;
    const branch_gen: u32 = if (obj.get("branch_generation")) |v| switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else 0;
    const turn_id: u64 = if (obj.get("turn_id")) |v| switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else 0;
    const step_idx: u32 = if (obj.get("step_idx")) |v| switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else 0;
    const attempt_id: u64 = if (obj.get("attempt_id")) |v| switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else return error.CorruptWalLine,
        else => return error.CorruptWalLine,
    } else 0;
    const call_id_src = if (obj.get("call_id")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";

    const call_id = try alloc.dupe(u8, call_id_src);
    errdefer alloc.free(call_id);

    const payload_json = if (obj.get("payload")) |pv|
        try std.json.Stringify.valueAlloc(alloc, pv, .{})
    else
        try alloc.dupe(u8, "{}");

    return .{
        .schema_ver = schema_ver,
        .seq = seq,
        .branch_generation = branch_gen,
        .kind = kind,
        .turn_id = turn_id,
        .step_idx = step_idx,
        .attempt_id = attempt_id,
        .call_id = call_id,
        .payload_json = payload_json,
    };
}

test "FlockGuard prevents dual resume on same branch" {
    _ = mem_mod;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gpa = std.testing.allocator;
    const lock_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "branch.lock" });
    defer gpa.free(lock_path);

    var g1 = try FlockGuard.acquire(io, lock_path);
    defer g1.release();

    try std.testing.expectError(error.SessionLocked, FlockGuard.acquire(io, lock_path));
}

test "BlobStore atomic write and WAL torn_tail recovery vs mid_corrupt halt" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);
    var bs = BlobStore.init(blob_dir);
    const id = try bs.writeAtomic(io, "atomic blob data", "text/plain");
    const got = try bs.readImmutable(io, gpa, id);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("atomic blob data", got);

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "session.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1 });
        _ = try w.appendFsync(io, gpa, .{ .seq = 2, .kind = .turn_end, .turn_id = 1 });
    }

    const reader = WalReader.init(wal_path);
    try std.testing.expectEqual(WalHealth.healthy, try reader.auditHealth(io, gpa));

    // Append torn half line without newline -> recovered_torn_tail
    {
        var f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
        defer f.close(io);
        const len = try f.length(io);
        try f.writePositionalAll(io, "deadbeef|{\"partial\":", len);
    }
    try std.testing.expectEqual(WalHealth.recovered_torn_tail, try reader.auditHealth(io, gpa));

    const records = try reader.replayRange(io, gpa, 1, 10);
    defer WalReader.freeReplay(gpa, records);
    try std.testing.expectEqual(@as(usize, 2), records.len);

    // Corrupt first byte in middle -> halted_corrupt
    {
        var f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "XXXX", 0);
    }
    try std.testing.expectEqual(WalHealth.halted_corrupt, try reader.auditHealth(io, gpa));
}

test "BlobStore interleaved cross-session writes never collide and leave no temp files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "shared_blobs" });
    defer gpa.free(blob_dir);

    var sess_a = BlobStore.init(blob_dir);
    var sess_b = BlobStore.init(blob_dir);

    // Interleave writes across two independent BlobStore instances sharing one blobs/ directory.
    // After sess_a writes id=1 and sess_b writes id=2, sess_a still caches next_id=2 and MUST
    // detect PathAlreadyExists, rescan, and advance without overwriting sess_b's blob_2.dat.
    const r_a1 = try sess_a.writeAtomicWithSha256(io, "session-A-payload-1", "text/plain");
    const r_b1 = try sess_b.writeAtomicWithSha256(io, "session-B-payload-1", "text/plain");
    const r_a2 = try sess_a.writeAtomicWithSha256(io, "session-A-payload-2", "text/plain");
    const r_b2 = try sess_b.writeAtomicWithSha256(io, "session-B-payload-2", "text/plain");
    const r_a3 = try sess_a.writeAtomicWithSha256(io, "session-A-payload-3", "text/plain");
    const r_b3 = try sess_b.writeAtomicWithSha256(io, "session-B-payload-3", "text/plain");

    const results = [_]struct { res: BlobWriteResult, expected: []const u8 }{
        .{ .res = r_a1, .expected = "session-A-payload-1" },
        .{ .res = r_b1, .expected = "session-B-payload-1" },
        .{ .res = r_a2, .expected = "session-A-payload-2" },
        .{ .res = r_b2, .expected = "session-B-payload-2" },
        .{ .res = r_a3, .expected = "session-A-payload-3" },
        .{ .res = r_b3, .expected = "session-B-payload-3" },
    };

    // Every write gets a strictly distinct monotonic ID and its content + SHA-256 remain intact.
    for (results, 0..) |item, i| {
        try std.testing.expectEqual(@as(u64, i + 1), item.res.id);
        var expected_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(item.expected, &expected_sha, .{});
        try std.testing.expectEqualSlices(u8, &expected_sha, &item.res.sha256);

        const got = try sess_a.readImmutable(io, gpa, item.res.id);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(item.expected, got);
    }

    // Reopen monotonicity after interleaved writes.
    var sess_c = BlobStore.init(blob_dir);
    const r_c1 = try sess_c.writeAtomicWithSha256(io, "session-C-reopen", "text/plain");
    try std.testing.expectEqual(@as(u64, 7), r_c1.id);
    const got_c1 = try sess_b.readImmutable(io, gpa, r_c1.id);
    defer gpa.free(got_c1);
    try std.testing.expectEqualStrings("session-C-reopen", got_c1);

    // Concurrent writes from two independent instances via Io.Group never collide or corrupt.
    const WorkerCtx = struct {
        store: *BlobStore,
        io: std.Io,
        prefix: []const u8,
        ids: [8]u64 = @splat(0),
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            for (0..ctx.ids.len) |idx| {
                var buf: [64]u8 = undefined;
                const payload = std.fmt.bufPrint(&buf, "{s}-{d}", .{ ctx.prefix, idx }) catch |e| {
                    ctx.err = e;
                    return;
                };
                ctx.ids[idx] = ctx.store.writeAtomic(ctx.io, payload, "text/plain") catch |e| {
                    ctx.err = e;
                    return;
                };
            }
        }
    };

    var conc_a = BlobStore.init(blob_dir);
    var conc_b = BlobStore.init(blob_dir);
    var wa: WorkerCtx = .{ .store = &conc_a, .io = io, .prefix = "conc-A" };
    var wb: WorkerCtx = .{ .store = &conc_b, .io = io, .prefix = "conc-B" };
    var group: std.Io.Group = .init;
    try group.concurrent(io, WorkerCtx.run, .{&wa});
    try group.concurrent(io, WorkerCtx.run, .{&wb});
    try group.await(io);
    try std.testing.expect(wa.err == null);
    try std.testing.expect(wb.err == null);

    var seen_ids: std.AutoHashMap(u64, void) = .init(gpa);
    defer seen_ids.deinit();
    for (0..8) |idx| {
        try std.testing.expect(!seen_ids.contains(wa.ids[idx]));
        try seen_ids.put(wa.ids[idx], {});
        var exp_buf: [64]u8 = undefined;
        const exp = try std.fmt.bufPrint(&exp_buf, "conc-A-{d}", .{idx});
        const got = try conc_a.readImmutable(io, gpa, wa.ids[idx]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(exp, got);
    }
    for (0..8) |idx| {
        try std.testing.expect(!seen_ids.contains(wb.ids[idx]));
        try seen_ids.put(wb.ids[idx], {});
        var exp_buf: [64]u8 = undefined;
        const exp = try std.fmt.bufPrint(&exp_buf, "conc-B-{d}", .{idx});
        const got = try conc_b.readImmutable(io, gpa, wb.ids[idx]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(exp, got);
    }

    // Verify no stray .tmp files exist in the blob directory.
    var dir = try std.Io.Dir.cwd().openDir(io, blob_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var blob_count: usize = 0;
    while (try it.next(io)) |ent| {
        try std.testing.expect(!std.mem.endsWith(u8, ent.name, ".tmp"));
        try std.testing.expect(std.mem.startsWith(u8, ent.name, "blob_"));
        try std.testing.expect(std.mem.endsWith(u8, ent.name, ".dat"));
        blob_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 7 + 16), blob_count);
}

test "BlobStore propagates dir errors and cleans up temp file on interrupted publish" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Root path blocked by a regular file propagates creation/open error cleanly.
    try tmp.dir.writeFile(io, .{ .sub_path = "not_a_dir", .data = "blocker" });
    const bad_root = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "not_a_dir" });
    defer gpa.free(bad_root);
    var bad_bs = BlobStore.init(bad_root);
    try std.testing.expect(std.meta.isError(bad_bs.writeAtomic(io, "x", "text/plain")));

    // 2. Unreadable directory propagates enumeration/open error instead of swallowing it (non-root POSIX).
    if (@import("builtin").os.tag != .windows and std.posix.system.geteuid() != 0) {
        const perm_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "no_read_blobs" });
        defer gpa.free(perm_dir);
        try std.Io.Dir.cwd().createDirPath(io, perm_dir);
        var d = try std.Io.Dir.cwd().openDir(io, perm_dir, .{ .iterate = true });
        defer {
            d.setPermissions(io, .fromMode(0o755)) catch {};
            d.close(io);
        }
        try d.writeFile(io, .{ .sub_path = "blob_1.dat", .data = "existing-protected" });
        try d.setPermissions(io, .fromMode(0o300)); // write+exec only, no read for directory scan

        var perm_bs = BlobStore.init(perm_dir);
        try std.testing.expectError(error.AccessDenied, perm_bs.writeAtomic(io, "should-fail", "text/plain"));

        try d.setPermissions(io, .fromMode(0o755));
        const intact = try perm_bs.readImmutable(io, gpa, 1);
        defer gpa.free(intact);
        try std.testing.expectEqualStrings("existing-protected", intact);
    }

    // 3. Interrupted publish after temp file staging + collision rescan cleans up .tmp file and preserves existing blobs.
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cleanup_blobs" });
    defer gpa.free(blob_dir);
    var bs = BlobStore.init(blob_dir);
    const id1 = try bs.writeAtomic(io, "initial", "text/plain");
    try std.testing.expectEqual(@as(u64, 1), id1);

    // Externally occupy blob_2.dat (next_id) and maxInt(u64) so bs stages a temp file, hits
    // PathAlreadyExists on blob_2.dat, rescans, and fails with BlobIdOverflow.
    {
        var dir = try std.Io.Dir.cwd().openDir(io, blob_dir, .{ .iterate = true });
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "blob_2.dat", .data = "external-owner" });
        try dir.writeFile(io, .{ .sub_path = "blob_18446744073709551615.dat", .data = "max-sentinel" });
    }

    try std.testing.expectError(error.BlobIdOverflow, bs.writeAtomic(io, "must-cleanup-tmp", "text/plain"));

    // Confirm blob_2.dat was NOT overwritten and ZERO .tmp files leaked.
    const owner = try bs.readImmutable(io, gpa, 2);
    defer gpa.free(owner);
    try std.testing.expectEqualStrings("external-owner", owner);

    var dir = try std.Io.Dir.cwd().openDir(io, blob_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        try std.testing.expect(!std.mem.endsWith(u8, ent.name, ".tmp"));
    }
}

test "WAL forward compatibility and outcome_unknown replay summary" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "unknown.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .schema_ver = 2, .seq = 1, .kind = .turn_accepted, .turn_id = 4 });
        _ = try w.appendFsync(io, gpa, .{ .schema_ver = 2, .seq = 2, .kind = .tool_dispatched, .turn_id = 4, .call_id = "c_ok" });
        _ = try w.appendFsync(io, gpa, .{ .schema_ver = 2, .seq = 3, .kind = .tool_committed, .turn_id = 4, .call_id = "c_ok" });
        _ = try w.appendFsync(io, gpa, .{ .schema_ver = 2, .seq = 4, .kind = .tool_dispatched, .turn_id = 4, .call_id = "c_crash" });

        // Write a forward-compat line with an unknown field
        const body = "{\"schema_ver\":2,\"seq\":5,\"branch_generation\":0,\"kind\":\"prune_checkpoint\",\"turn_id\":4,\"step_idx\":0,\"attempt_id\":0,\"call_id\":\"\",\"future_flag\":true,\"payload\":{}}";
        const crc = Crc32.hash(body);
        const raw_line = try gpa.print("{x:0>8}|{s}\n", .{ crc, body });
        defer gpa.free(raw_line);
        try w.file.writePositionalAll(io, raw_line, w.offset);
        try w.file.sync(io);
    }

    const reader = WalReader.init(wal_path);
    try std.testing.expectEqual(WalHealth.healthy, try reader.auditHealth(io, gpa));
    var summary = try reader.summarizeReplay(io, gpa);
    defer summary.deinit(gpa);

    try std.testing.expectEqual(@as(u64, 5), summary.last_seq);
    try std.testing.expectEqual(@as(?u64, 5), summary.latest_prune_seq);
    try std.testing.expectEqual(@as(usize, 1), summary.committed_calls.len);
    try std.testing.expectEqualStrings("c_ok", summary.committed_calls[0]);
    try std.testing.expectEqual(@as(usize, 1), summary.unknown_calls.len);
    try std.testing.expectEqualStrings("c_crash", summary.unknown_calls[0]);
}

test "WAL appendBatchFsync, pre-checkpoint unknown preservation, and BlobStore reopen ID monotonicity" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    {
        var b1 = BlobStore.init(blob_dir);
        const id1 = try b1.writeAtomic(io, "first-blob", "text/plain");
        try std.testing.expectEqual(@as(u64, 1), id1);
    }
    {
        var b2 = BlobStore.init(blob_dir);
        const id2 = try b2.writeAtomic(io, "second-blob", "text/plain");
        try std.testing.expectEqual(@as(u64, 2), id2);
        const old = try b2.readImmutable(io, gpa, 1);
        defer gpa.free(old);
        try std.testing.expectEqualStrings("first-blob", old);
    }

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "batch.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        const last = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1 },
            .{ .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .call_id = "side_before_cp" },
            .{ .seq = 0, .kind = .compaction_checkpoint, .turn_id = 1 },
            .{ .seq = 0, .kind = .tool_committed, .turn_id = 1, .call_id = "side_before_cp", .payload_json = "{\"read_only\":true}" },
        });
        try std.testing.expectEqual(@as(u64, 4), last);
        try std.testing.expectEqual(@as(u64, 5), w.next_seq);
    }

    const reader = WalReader.init(wal_path);
    try std.testing.expectEqual(WalHealth.healthy, try reader.auditHealth(io, gpa));
    var summary = try reader.summarizeReplay(io, gpa);
    defer summary.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 4), summary.last_seq);
    try std.testing.expectEqual(@as(?u64, 3), summary.latest_compaction_seq);
    try std.testing.expectEqual(@as(usize, 1), summary.unknown_calls.len);
    try std.testing.expectEqualStrings("side_before_cp", summary.unknown_calls[0]);
}

test "computeWorkspaceSessionsDir and listSessionsInDir skip empty WALs and sort newest first" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(gdir);
    const sdir = try computeWorkspaceSessionsDir(io, gpa, gdir, ".");
    defer gpa.free(sdir);
    try std.testing.expect(std.mem.startsWith(u8, sdir, gdir));
    try std.testing.expect(std.mem.indexOf(u8, sdir, "/sessions/") != null);

    try std.Io.Dir.cwd().createDirPath(io, sdir);
    // Empty WAL with 0 turns should be ignored
    const empty_p = try std.fs.path.join(gpa, &.{ sdir, "s_100_0.wal" });
    defer gpa.free(empty_p);
    {
        var w = try WalWriter.open(io, empty_p);
        w.deinit(io);
    }

    const old_p = try std.fs.path.join(gpa, &.{ sdir, "s_1000_1.wal" });
    defer gpa.free(old_p);
    {
        var w = try WalWriter.open(io, old_p);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"older task\\nsecond line\"}" });
    }

    const new_p = try std.fs.path.join(gpa, &.{ sdir, "s_2000_2.wal" });
    defer gpa.free(new_p);
    {
        var w = try WalWriter.open(io, new_p);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"newest prompt\"}" });
        _ = try w.appendFsync(io, gpa, .{ .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"follow up\"}" });
    }

    const found = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, found);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("s_2000_2", found[0].id);
    try std.testing.expectEqual(@as(usize, 2), found[0].turns);
    try std.testing.expectEqualStrings("newest prompt", found[0].title);
    try std.testing.expectEqualStrings("s_1000_1", found[1].id);
    try std.testing.expectEqual(@as(usize, 1), found[1].turns);
    try std.testing.expectEqualStrings("older task second line", found[1].title);

    // Session rewound to turn 0 via branch_fork reports 0 active turns while keeping fallback title
    const rewound_p = try std.fs.path.join(gpa, &.{ sdir, "s_3000_3.wal" });
    defer gpa.free(rewound_p);
    {
        var w = try WalWriter.open(io, rewound_p);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"rewound goal\"}" },
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"second\"}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .branch_fork, .turn_id = 0, .payload_json = "{\"from_turn\":0}" },
        });
    }

    const found2 = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, found2);
    try std.testing.expectEqual(@as(usize, 3), found2.len);
    try std.testing.expectEqualStrings("s_3000_3", found2[0].id);
    try std.testing.expectEqual(@as(usize, 0), found2[0].turns);
    try std.testing.expectEqualStrings("rewound goal", found2[0].title);

    // Restoring abandoned branch via branch_restore recovers turns and excludes current tip from collectRestorableBranches
    {
        var w = try WalWriter.open(io, rewound_p);
        defer w.deinit(io);
        const pre_recs = try WalReader.init(rewound_p).replayRange(io, gpa, 1, 16);
        defer WalReader.freeReplay(gpa, pre_recs);
        w.next_seq = pre_recs[pre_recs.len - 1].seq + 1;

        const pre_branches = try collectRestorableBranches(gpa, pre_recs);
        defer freeRestorableBranches(gpa, pre_branches);
        try std.testing.expectEqual(@as(usize, 1), pre_branches.len);
        try std.testing.expectEqual(@as(u64, 2), pre_branches[0].restore_seq);
        try std.testing.expectEqual(@as(u32, 0), pre_branches[0].branch_generation);
        try std.testing.expectEqual(@as(usize, 2), pre_branches[0].turn_count);
        try std.testing.expectEqualStrings("second", pre_branches[0].prompt);

        _ = try w.appendFsync(io, gpa, .{
            .seq = 0,
            .branch_generation = 2,
            .kind = .branch_restore,
            .turn_id = 2,
            .payload_json = "{\"target_seq\":2}",
        });
    }

    const found3 = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, found3);
    try std.testing.expectEqualStrings("s_3000_3", found3[0].id);
    try std.testing.expectEqual(@as(usize, 2), found3[0].turns);
    try std.testing.expectEqualStrings("rewound goal", found3[0].title);

    const post_recs = try WalReader.init(rewound_p).replayRange(io, gpa, 1, 16);
    defer WalReader.freeReplay(gpa, post_recs);
    const post_branches = try collectRestorableBranches(gpa, post_recs);
    defer freeRestorableBranches(gpa, post_branches);
    try std.testing.expectEqual(@as(usize, 0), post_branches.len);
}

test "auditHealthReadOnly does not mutate torn WAL and enforces strictly increasing seq" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ro_torn.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"one\"}" });
        _ = try w.appendFsync(io, gpa, .{ .seq = 2, .kind = .turn_end, .turn_id = 1 });
    }

    // Append torn partial line without trailing newline
    {
        var f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
        defer f.close(io);
        const len = try f.length(io);
        try f.writePositionalAll(io, "deadbeef|{\"partial\":", len);
    }

    const before_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(1024 * 1024));
    defer gpa.free(before_bytes);

    const reader = WalReader.init(wal_path);
    try std.testing.expectEqual(WalHealth.torn_tail, try reader.auditHealthReadOnly(io, gpa));

    const after_ro_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(1024 * 1024));
    defer gpa.free(after_ro_bytes);
    try std.testing.expectEqualSlices(u8, before_bytes, after_ro_bytes);

    // Locked repair mode truncates torn tail and fsyncs
    try std.testing.expectEqual(WalHealth.recovered_torn_tail, try reader.auditHealth(io, gpa));
    try std.testing.expectEqual(WalHealth.healthy, try reader.auditHealthReadOnly(io, gpa));

    // Non-increasing seq (seq=2 repeated) must halt_corrupt without leaking parsed record slices
    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 2, .kind = .turn_end, .turn_id = 1, .call_id = "dup_seq" });
    }
    try std.testing.expectEqual(WalHealth.halted_corrupt, try reader.auditHealthReadOnly(io, gpa));
    try std.testing.expectEqual(WalHealth.halted_corrupt, try reader.auditHealth(io, gpa));
}

test "WalWriter.openExclusive rejects existing file without mutating and formatNewSessionWalPath is unique" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "excl_sessions" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const p1 = try formatNewSessionWalPath(io, gpa, sdir, 1);
    defer gpa.free(p1);
    const p2 = try formatNewSessionWalPath(io, gpa, sdir, 1);
    defer gpa.free(p2);
    try std.testing.expect(!std.mem.eql(u8, p1, p2));

    const base1 = std.fs.path.basename(p1);
    try std.testing.expect(std.mem.startsWith(u8, base1, "s_"));
    try std.testing.expect(std.mem.endsWith(u8, base1, ".wal"));
    try std.testing.expect(parseUpdatedSecFromSessionId(base1[0 .. base1.len - ".wal".len]) > 0);

    {
        var w = try WalWriter.openExclusive(io, p1);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"keep\"}" });
    }
    const orig = try std.Io.Dir.cwd().readFileAlloc(io, p1, gpa, .limited(1024 * 1024));
    defer gpa.free(orig);

    try std.testing.expectError(error.PathAlreadyExists, WalWriter.openExclusive(io, p1));

    const after = try std.Io.Dir.cwd().readFileAlloc(io, p1, gpa, .limited(1024 * 1024));
    defer gpa.free(after);
    try std.testing.expectEqualSlices(u8, orig, after);
}
