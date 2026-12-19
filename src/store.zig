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
    /// An explicit inspection must distinguish a missing WAL from a new, empty WAL.
    require_existing: bool = false,
    /// Reject child metadata before any root-session repair, even after a file was moved.
    root_session_only: bool = false,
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
    outcome_unknown = 11,
    session_meta = 12,
    input_applied = 13,
    subagent_spawned = 14,
    subagent_report = 15,
    queue_change = 16,
    queue_steer = 17,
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
    host_op_id: [32]u8 = @splat('0'),
    payload_json: []const u8 = "{}",
};

/// Returns true when `id` is the all-zero sentinel (`0000...0000`) representing an absent 128-bit `host_op_id`.
pub fn isZeroHostOpId(id: [32]u8) bool {
    const zero: [32]u8 = @splat('0');
    return std.mem.eql(u8, &id, &zero);
}

/// Returns true when `s` (`borrowed_in_cb`) is a 32-character hexadecimal 128-bit operation ID.
pub fn isValidHexHostOpId(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// Copies a 32-character hex `raw` (`borrowed_in_cb`) into `dst` (`borrowed_in_cb`) normalized to lowercase.
/// Returns false if `raw` is not a valid 32-char hex ID.
pub fn copyHostOpIdLower(dst: *[32]u8, raw: []const u8) bool {
    if (!isValidHexHostOpId(raw)) return false;
    for (raw, 0..) |c, i| {
        dst[i] = std.ascii.toLower(c);
    }
    return true;
}

pub const FlockGuard = struct {
    fd: std.posix.fd_t,
    io: std.Io,

    pub fn acquire(io: std.Io, path: []const u8) !FlockGuard {
        var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer dir.close(io);
        if (std.fs.path.dirname(path)) |parent| {
            _ = try std.Io.Dir.createDirPathStatus(dir, io, parent, .fromMode(0o700));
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

        _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, self.root_dir, .fromMode(0o700));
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

    pub const max_immutable_blob_bytes: usize = 64 * 1024 * 1024;
    pub const max_wal_scan_bytes: usize = 128 * 1024 * 1024;

    /// Returns owned_transfer slice (`[]u8` owned by `alloc`, freed via `alloc.free`).
    pub fn readImmutable(self: *const BlobStore, io: std.Io, alloc: std.mem.Allocator, blob_id: u64) ![]u8 {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root_dir, .{});
        defer dir.close(io);

        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "blob_{d}.dat", .{blob_id});
        return dir.readFileAlloc(io, name, alloc, .limited(max_immutable_blob_bytes +| 1));
    }
};

pub const default_inline_payload_cap: usize = 4096;

/// Inline-or-BlobStore payload reference with SHA-256 integrity digest.
/// `inline_text` is owned by the caller's allocator and freed via `deinit`.
pub const OwnedPayloadRef = struct {
    inline_text: []u8 = &.{},
    blob_id: ?u64 = null,
    sha256: [32]u8 = @splat(0),
    sha256_hex: [64]u8 = @splat('0'),
    total_bytes: usize = 0,
    truncated_inline: bool = false,

    pub fn deinit(self: *OwnedPayloadRef, alloc: std.mem.Allocator) void {
        if (self.inline_text.len > 0) {
            alloc.free(self.inline_text);
            self.inline_text = &.{};
        }
    }

    pub fn clone(self: *const OwnedPayloadRef, alloc: std.mem.Allocator) !OwnedPayloadRef {
        const inline_dup: []u8 = if (self.inline_text.len > 0) try alloc.dupe(u8, self.inline_text) else &.{};
        return .{
            .inline_text = inline_dup,
            .blob_id = self.blob_id,
            .sha256 = self.sha256,
            .sha256_hex = self.sha256_hex,
            .total_bytes = self.total_bytes,
            .truncated_inline = self.truncated_inline,
        };
    }
};

fn clampUtf8Prefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var i: usize = 0;
    while (i < s.len) {
        const sl = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + sl > max_bytes) break;
        i += sl;
    }
    return s[0..i];
}

/// Stores `data` (`borrowed_in_cb`) inline when `<= inline_cap` or atomically into `blobs` (`borrowed_in_cb`) when larger.
/// Returns `owned_transfer` `OwnedPayloadRef` (freed via `deinit(alloc)`).
pub fn storePayloadWithRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*BlobStore,
    data: []const u8,
    inline_cap: usize,
    mime: []const u8,
) !OwnedPayloadRef {
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sha, .{});
    const sha_hex = std.fmt.bytesToHex(sha, .lower);

    if (data.len <= inline_cap) {
        const dup = if (data.len > 0) try alloc.dupe(u8, data) else @as([]u8, &.{});
        return .{
            .inline_text = dup,
            .blob_id = null,
            .sha256 = sha,
            .sha256_hex = sha_hex,
            .total_bytes = data.len,
            .truncated_inline = false,
        };
    }

    var blob_id: ?u64 = null;
    if (blobs) |bs| {
        if (bs.root_dir.len > 0) {
            const wres = try bs.writeAtomicWithSha256(io, data, mime);
            blob_id = wres.id;
        }
    }
    const preview_slice = clampUtf8Prefix(data, inline_cap);
    const dup = if (preview_slice.len > 0) try alloc.dupe(u8, preview_slice) else @as([]u8, &.{});
    return .{
        .inline_text = dup,
        .blob_id = blob_id,
        .sha256 = sha,
        .sha256_hex = sha_hex,
        .total_bytes = data.len,
        .truncated_inline = preview_slice.len < data.len,
    };
}

/// Resolves and SHA-256-verifies full payload bytes (`owned_transfer`) from `ref` (`borrowed_in_cb`) and optional `blobs`.
pub fn readPayloadFromRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*const BlobStore,
    ref: *const OwnedPayloadRef,
) ![]u8 {
    if (ref.blob_id) |bid| {
        if (blobs) |bs| {
            if (bs.root_dir.len > 0) {
                const bytes = try bs.readImmutable(io, alloc, bid);
                errdefer alloc.free(bytes);
                var actual: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                if (!std.mem.eql(u8, &actual, &ref.sha256)) {
                    return error.BlobDigestMismatch;
                }
                return bytes;
            }
        }
        return error.BlobStoreUnavailable;
    }
    if (!ref.truncated_inline) {
        var actual: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(ref.inline_text, &actual, .{});
        if (!std.mem.eql(u8, &actual, &ref.sha256)) {
            return error.BlobDigestMismatch;
        }
    }
    return alloc.dupe(u8, ref.inline_text);
}

/// Lossless bounded-or-BlobStore storage for structured payloads (e.g. `tool_calls_json`) that MUST NOT be sliced.
/// `data` and `blobs` and `mime` are `borrowed_in_cb`. Returns `owned_transfer` `OwnedPayloadRef` (freed via `deinit(alloc)`).
/// Fails with `error.PayloadTooLarge` / `error.BlobStoreUnavailable` if `data.len > inline_cap` and `blobs` is absent/over limit.
pub fn storePayloadExactWithRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*BlobStore,
    data: []const u8,
    inline_cap: usize,
    mime: []const u8,
) !OwnedPayloadRef {
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sha, .{});
    const sha_hex = std.fmt.bytesToHex(sha, .lower);

    if (data.len <= inline_cap) {
        const dup = if (data.len > 0) try alloc.dupe(u8, data) else @as([]u8, &.{});
        return .{
            .inline_text = dup,
            .blob_id = null,
            .sha256 = sha,
            .sha256_hex = sha_hex,
            .total_bytes = data.len,
            .truncated_inline = false,
        };
    }

    if (data.len > BlobStore.max_immutable_blob_bytes) return error.PayloadTooLarge;
    const bs = blobs orelse return error.BlobStoreUnavailable;
    if (bs.root_dir.len == 0) return error.BlobStoreUnavailable;

    const wres = try bs.writeAtomicWithSha256(io, data, mime);
    return .{
        .inline_text = &.{},
        .blob_id = wres.id,
        .sha256 = sha,
        .sha256_hex = sha_hex,
        .total_bytes = data.len,
        .truncated_inline = false,
    };
}

/// Validates that `json_bytes` (`borrowed_in_cb`) is syntactically valid JSON, then stores it losslessly
/// inline (`<= inline_cap`) or in `blobs` (`borrowed_in_cb`) with SHA-256 verification metadata.
/// Returns `owned_transfer` `OwnedPayloadRef` (freed via `deinit(alloc)`).
pub fn storeJsonPayloadWithRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*BlobStore,
    json_bytes: []const u8,
    inline_cap: usize,
) !OwnedPayloadRef {
    if (json_bytes.len == 0) return error.InvalidJsonPayload;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{}) catch return error.InvalidJsonPayload;
    parsed.deinit();
    return storePayloadExactWithRef(io, alloc, blobs, json_bytes, inline_cap, "application/json");
}

/// Lossless SHA-256-verified reader for `OwnedPayloadRef` (`ref` and `blobs` are `borrowed_in_cb`).
/// Refuses truncated inline payloads (`error.PayloadTruncated`) and byte-length mismatches (`error.BlobDigestMismatch`).
/// Returns `owned_transfer` slice freed via `alloc.free`.
pub fn readPayloadExactFromRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*const BlobStore,
    ref: *const OwnedPayloadRef,
) ![]u8 {
    if (ref.blob_id) |bid| {
        if (blobs) |bs| {
            if (bs.root_dir.len > 0) {
                const bytes = try bs.readImmutable(io, alloc, bid);
                errdefer alloc.free(bytes);
                if (bytes.len != ref.total_bytes) return error.BlobDigestMismatch;
                var actual: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                if (!std.mem.eql(u8, &actual, &ref.sha256)) {
                    return error.BlobDigestMismatch;
                }
                return bytes;
            }
        }
        return error.BlobStoreUnavailable;
    }
    if (ref.truncated_inline) return error.PayloadTruncated;
    if (ref.inline_text.len != ref.total_bytes) return error.BlobDigestMismatch;
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ref.inline_text, &actual, .{});
    if (!std.mem.eql(u8, &actual, &ref.sha256)) {
        return error.BlobDigestMismatch;
    }
    return alloc.dupe(u8, ref.inline_text);
}

/// Reads and verifies an `OwnedPayloadRef` (`ref` and `blobs` are `borrowed_in_cb`) and confirms it is valid JSON.
/// Returns `owned_transfer` slice freed via `alloc.free`.
pub fn readJsonPayloadFromRef(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: ?*const BlobStore,
    ref: *const OwnedPayloadRef,
) ![]u8 {
    const bytes = try readPayloadExactFromRef(io, alloc, blobs, ref);
    errdefer alloc.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidJsonPayload;
    parsed.deinit();
    return bytes;
}

pub fn writePayloadRefJson(w: *std.Io.Writer, ref: *const OwnedPayloadRef) !void {
    try w.print("{{\"sha256\":\"{s}\",\"total_bytes\":{d},\"truncated\":{},\"blob_id\":", .{
        ref.sha256_hex[0..],
        ref.total_bytes,
        ref.truncated_inline,
    });
    if (ref.blob_id) |bid| {
        try w.print("{d}", .{bid});
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"inline\":");
    try writeJsonString(w, ref.inline_text);
    try w.writeByte('}');
}

pub fn parsePayloadRefFromJsonValue(alloc: std.mem.Allocator, val: std.json.Value) !?OwnedPayloadRef {
    if (val != .object) return null;
    const obj = val.object;
    const sha_str = if (obj.get("sha256")) |sv| switch (sv) {
        .string => |s| s,
        else => return null,
    } else return null;
    if (sha_str.len != 64) return null;
    var sha: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&sha, sha_str) catch return null;
    var sha_hex: [64]u8 = undefined;
    @memcpy(&sha_hex, sha_str[0..64]);

    const total_bytes_u64 = if (obj.get("total_bytes")) |tv| parseJsonU64Value(tv) orelse 0 else 0;
    const truncated = if (obj.get("truncated")) |trv| switch (trv) {
        .bool => |b| b,
        else => false,
    } else false;
    const blob_id: ?u64 = if (obj.get("blob_id")) |bv| switch (bv) {
        .null => null,
        else => parseJsonU64Value(bv),
    } else null;
    const inline_slice = if (obj.get("inline")) |iv| switch (iv) {
        .string => |s| s,
        else => "",
    } else "";
    const inline_owned: []u8 = if (inline_slice.len > 0) try alloc.dupe(u8, inline_slice) else &.{};
    return .{
        .inline_text = inline_owned,
        .blob_id = blob_id,
        .sha256 = sha,
        .sha256_hex = sha_hex,
        .total_bytes = @intCast(total_bytes_u64),
        .truncated_inline = truncated,
    };
}

/// Formats an isolated child WAL path (`<sessions_dir>/subagents/<child_id>.wal`).
/// Returns `owned_transfer` slice freed by caller on `alloc`.
pub fn formatChildWalPath(alloc: std.mem.Allocator, sessions_dir: []const u8, child_id: []const u8) ![]u8 {
    return alloc.print("{s}/subagents/{s}.wal", .{
        std.mem.trimEnd(u8, sessions_dir, "/"),
        child_id,
    });
}

/// Returns true if `wal_path` (`borrowed_in_cb`) resides inside a `subagents/` directory.
pub fn isSubagentWalPath(wal_path: []const u8) bool {
    const parent = std.fs.path.dirname(wal_path) orelse return false;
    const trimmed = std.mem.trimEnd(u8, parent, "/\\");
    return std.mem.eql(u8, std.fs.path.basename(trimmed), "subagents");
}

/// Inspects a `.session_meta` JSON payload (`borrowed_in_cb`) to determine whether the WAL belongs to a child session.
pub fn parseSessionMetaIsChild(payload_json: []const u8) bool {
    if (payload_json.len <= 2) return false;
    var fba_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(std.json.Value, fba.allocator(), payload_json, .{ .ignore_unknown_fields = true }) catch {
        return std.mem.indexOf(u8, payload_json, "\"is_child\":true") != null;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    if (obj.get("is_child")) |ic| {
        if (ic == .bool and ic.bool) return true;
    }
    if (obj.get("lineage")) |lin| {
        if (lin == .object) {
            if (lin.object.get("parent_session_id")) |pid| {
                if (pid == .string and pid.string.len > 0) return true;
            }
        }
    }
    if (obj.get("parent_session_id")) |pid| {
        if (pid == .string and pid.string.len > 0) return true;
    }
    return false;
}

pub const WalWriter = struct {
    // RPC queue updates may arrive while the actor commits a model step.
    write_mutex: std.Io.Mutex = .init,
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
            _ = try std.Io.Dir.createDirPathStatus(cwd, io, parent_sub, .fromMode(0o700));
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
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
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
            if (!isZeroHostOpId(rec.host_op_id)) {
                try body_w.writer.writeAll(",\"host_op_id\":");
                try writeJsonString(&body_w.writer, rec.host_op_id[0..]);
            }
            try body_w.writer.print(",\"payload\":{s}}}", .{rec.payload_json});

            const body = body_w.written();
            const crc = Crc32.hash(body);
            try batch_w.writer.print("{x:0>8}|{s}\n", .{ crc, body });
        }

        const staged = batch_w.written();
        // Never acknowledge a commit that would make the session too large
        // for the verified recovery reader.
        if (staged.len > BlobStore.max_wal_scan_bytes -| self.offset) return error.WalFull;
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

pub const PendingDispatchMeta = struct {
    branch_generation: u32,
    turn_id: u64,
    step_idx: u32,
    call_id: []u8, // owned_transfer
    host_op_id: [32]u8 = @splat('0'),
};

pub const DispatchMatchResult = union(enum) {
    matched: usize,
    not_found,
    ambiguous,
};

/// Reconciles a pending dispatch entry in `metas` (`borrowed_in_cb`) by exact 128-bit `host_op_id`
/// when supplied and non-zero, or by `call_id` (`borrowed_in_cb`) for legacy v1/v2 records.
/// Rejects ambiguous legacy call-only matches (multiple entries sharing `call_id`).
pub fn matchPendingDispatch(
    metas: []const PendingDispatchMeta,
    host_op_id_opt: ?[32]u8,
    call_id: []const u8,
) DispatchMatchResult {
    if (host_op_id_opt) |op_id| {
        if (!isZeroHostOpId(op_id)) {
            var found_idx: ?usize = null;
            for (metas, 0..) |m, idx| {
                if (!isZeroHostOpId(m.host_op_id) and std.mem.eql(u8, &m.host_op_id, &op_id)) {
                    if (found_idx != null) return .ambiguous;
                    found_idx = idx;
                }
            }
            if (found_idx) |idx| return .{ .matched = idx };
            return .not_found;
        }
    }
    if (call_id.len == 0) return .not_found;
    var found_idx: ?usize = null;
    for (metas, 0..) |m, idx| {
        if (std.mem.eql(u8, m.call_id, call_id)) {
            if (found_idx != null) return .ambiguous;
            found_idx = idx;
        }
    }
    if (found_idx) |idx| return .{ .matched = idx };
    return .not_found;
}

pub const WalVerifiedReplay = struct {
    health: WalHealth,
    records: []WalRecord, // owned_transfer
    summary: WalReplaySummary, // owned_transfer
    unknown_meta: []PendingDispatchMeta, // owned_transfer

    pub fn deinit(self: *WalVerifiedReplay, alloc: std.mem.Allocator) void {
        WalReader.freeReplay(alloc, self.records);
        self.summary.deinit(alloc);
        for (self.unknown_meta) |m| alloc.free(m.call_id);
        alloc.free(self.unknown_meta);
    }
};

pub const ChildRecoveryStatus = enum {
    not_started,
    completed,
    interrupted,
    failed,
    needs_reconciliation,
};

pub const PendingBgCompletionReport = struct {
    child_generation: u32 = 0,
    child_turn_id: u64 = 0,
    child_status: ChildRecoveryStatus = .completed,
    child_steps: u32 = 0,
    verified_report_json: []u8 = &.{}, // owned_transfer
    verified_report_ref: ?OwnedPayloadRef = null, // owned_transfer

    pub fn deinit(self: *PendingBgCompletionReport, alloc: std.mem.Allocator) void {
        if (self.verified_report_json.len > 0) alloc.free(self.verified_report_json);
        if (self.verified_report_ref) |*rr| rr.deinit(alloc);
        self.* = undefined;
    }
};

pub const ChildWalRecoveryReport = struct {
    child_id: []u8, // owned_transfer
    child_wal_path: []u8, // owned_transfer
    call_id: []u8, // owned_transfer
    host_op_id: [32]u8 = @splat('0'),
    parent_branch_generation: u32 = 0,
    parent_turn_id: u64 = 0,
    parent_step_idx: u32 = 0,
    parent_has_spawned: bool = false,
    parent_has_committed: bool = false,
    parent_is_background_receipt: bool = false,
    parent_has_subagent_report: bool = false,
    parent_wait_consumed: bool = false,
    role: []u8 = &.{}, // owned_transfer
    objective: []u8 = &.{}, // owned_transfer
    isolation: []u8 = &.{}, // owned_transfer
    child_cwd: []u8 = &.{}, // owned_transfer
    child_status: ChildRecoveryStatus = .not_started,
    child_wal_health: WalHealth = .healthy,
    child_generation: u32 = 0,
    child_turn_id: u64 = 0,
    child_steps: u32 = 0,
    child_unknown_calls: [][]u8 = &.{}, // owned_transfer
    child_unknown_meta: []PendingDispatchMeta = &.{}, // owned_transfer
    verified_report_json: []u8 = &.{}, // owned_transfer
    verified_report_ref: ?OwnedPayloadRef = null, // owned_transfer
    unconsumed_bg_completions: []PendingBgCompletionReport = &.{}, // owned_transfer
    needs_parent_not_started_backfill: bool = false,
    needs_parent_commit_backfill: bool = false,
    needs_child_interrupted_turn_end: bool = false,
    shared_workspace_fence: bool = false,
    nested_children: []ChildWalRecoveryReport = &.{}, // owned_transfer

    pub fn deinit(self: *ChildWalRecoveryReport, alloc: std.mem.Allocator) void {
        if (self.child_id.len > 0) alloc.free(self.child_id);
        if (self.child_wal_path.len > 0) alloc.free(self.child_wal_path);
        if (self.call_id.len > 0) alloc.free(self.call_id);
        if (self.role.len > 0) alloc.free(self.role);
        if (self.objective.len > 0) alloc.free(self.objective);
        if (self.isolation.len > 0) alloc.free(self.isolation);
        if (self.child_cwd.len > 0) alloc.free(self.child_cwd);
        for (self.child_unknown_calls) |u| alloc.free(u);
        if (self.child_unknown_calls.len > 0) alloc.free(self.child_unknown_calls);
        for (self.child_unknown_meta) |m| alloc.free(m.call_id);
        if (self.child_unknown_meta.len > 0) alloc.free(self.child_unknown_meta);
        if (self.verified_report_json.len > 0) alloc.free(self.verified_report_json);
        if (self.verified_report_ref) |*rr| rr.deinit(alloc);
        for (self.unconsumed_bg_completions) |*bg| bg.deinit(alloc);
        if (self.unconsumed_bg_completions.len > 0) alloc.free(self.unconsumed_bg_completions);
        for (self.nested_children) |*nc| nc.deinit(alloc);
        if (self.nested_children.len > 0) alloc.free(self.nested_children);
        self.* = undefined;
    }
};

pub const SessionTreeVerifiedReplay = struct {
    parent: WalVerifiedReplay, // owned_transfer
    children: []ChildWalRecoveryReport, // owned_transfer

    pub fn deinit(self: *SessionTreeVerifiedReplay, alloc: std.mem.Allocator) void {
        self.parent.deinit(alloc);
        for (self.children) |*c| c.deinit(alloc);
        if (self.children.len > 0) alloc.free(self.children);
    }
};

/// 返回进程内通过 store.zig 读取 WAL 文件的累计次数（用于回归测试验证单次扫描与索引命中）。
pub fn walReadCount() usize {
    return wal_read_counter.load(.monotonic);
}

pub const WalReader = struct {
    path: []const u8,

    pub fn init(path: []const u8) WalReader {
        return .{ .path = path };
    }

    /// lock_path is borrowed_in_cb. Validate imports before creating a sidecar.
    /// Existing sessions retain a lock file and only need the replay under flock.
    /// This read-only check never authorizes repairs or replaces locked verification.
    pub fn canLockForResume(self: *const WalReader, io: std.Io, gpa: std.mem.Allocator, lock_path: []const u8) !bool {
        if (isSubagentWalPath(self.path)) return error.ChildSessionCannotResumeAsRoot;
        const lock = std.Io.Dir.cwd().statFile(io, lock_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                const health = try self.auditHealthWithOptions(io, gpa, .{ .require_existing = true, .root_session_only = true });
                return health != .halted_corrupt;
            },
            else => return err,
        };
        return lock.kind == .file;
    }

    /// 锁定恢复路径校验：仅当调用方已持有对应 `<wal>.lock` 独占 FlockGuard 时可调用。
    /// 仅在已校验记录后存在残缺尾行时，原地截断并 fsync。首行不完整或中段损坏时停止恢复。
    pub fn auditHealth(self: *const WalReader, io: std.Io, gpa: std.mem.Allocator) !WalHealth {
        return self.auditHealthWithOptions(io, gpa, .{ .repair_torn_tail = true });
    }

    /// 只读健康校验（绝不打开写入句柄、绝不截断或修改文件）：适用于 `session inspect`、`doctor` 等无锁读路径。
    /// 已校验记录之后的半行返回 `.torn_tail`；无有效首行、中段损坏或 seq 非严格递增返回 `.halted_corrupt`。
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
        const bytes = readWalFileAlloc(io, gpa, self.path) catch |err| switch (err) {
            error.FileNotFound => {
                if (opts.require_existing) return error.FileNotFound;
                return .healthy;
            },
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
            if (opts.root_session_only and parsed.kind == .session_meta and parseSessionMetaIsChild(parsed.payload_json))
                return error.ChildSessionCannotResumeAsRoot;
            if (parsed.seq <= prev_seq) return .halted_corrupt;
            prev_seq = parsed.seq;
            last_valid_end = nl + 1;
            pos = nl + 1;
        }

        if (saw_torn_tail) {
            // Without a verified record, arbitrary text is indistinguishable from a torn first write.
            if (last_valid_end == 0) return .halted_corrupt;
            if (!opts.repair_torn_tail) return .torn_tail;
            var file = try std.Io.Dir.cwd().openFile(io, self.path, .{ .mode = .read_write });
            defer file.close(io);
            try file.setLength(io, last_valid_end);
            try file.sync(io);
            return .recovered_torn_tail;
        }
        return .healthy;
    }

    /// 单遍读取并校验 WAL：验证 CRC32 与严格递增 `seq`，按 `opts.repair_torn_tail` 决定是否截断尾部半行并 fsync，
    /// 同时返回全部已校验记录、`WalReplaySummary` 与精确的未决派发元数据（保留跨分支原始 `branch_generation` 与 `host_op_id`）。
    /// 返回 owned_transfer `WalVerifiedReplay`，由调用方 `deinit(alloc)` 释放。
    pub fn replayVerified(
        self: *const WalReader,
        io: std.Io,
        alloc: std.mem.Allocator,
        opts: WalAuditOptions,
    ) !WalVerifiedReplay {
        return replayVerifiedImpl(self, io, alloc, opts, null);
    }

    /// 联合会话树恢复校验（父 WAL + `<sessions_dir>/subagents/*.wal` + `BlobStore`）：
    /// 1) Crash 1: 父有 `task` `tool_dispatched`、无 `subagent_spawned` 且子 WAL 缺失或仅有头 -> 标记 `not_started`；
    /// 2) Crash 2: 子有未闭合写/命令调用 -> `needs_reconciliation` + 共享工作区写围栏；安全步边界 -> 保留前序步并标记 `interrupted`；
    /// 3) Crash 3: 子已写 `C3 turn_end` + SHA-256 校验报告、父缺 `P3 tool_committed` -> 校验报告后标记幂等补写，移除父悬空 `outcome_unknown`。
    /// `blobs_opt` 为 `borrowed_in_cb`（可为空，默认派生 `<sessions_dir>/blobs`）。返回 `owned_transfer` `SessionTreeVerifiedReplay`。
    pub fn replaySessionTreeVerified(
        self: *const WalReader,
        io: std.Io,
        alloc: std.mem.Allocator,
        blobs_opt: ?*const BlobStore,
        opts: WalAuditOptions,
    ) !SessionTreeVerifiedReplay {
        return replaySessionTreeVerifiedImpl(self, io, alloc, blobs_opt, opts);
    }

    /// 读取 from_seq 起最多 limit 条已校验记录（返回 owned_transfer，需调用方 freeReplay）
    pub fn replayRange(self: *const WalReader, io: std.Io, alloc: std.mem.Allocator, from_seq: u64, limit: usize) ![]WalRecord {
        const bytes = readWalFileAlloc(io, alloc, self.path) catch |err| switch (err) {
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
            host_op_id: [32]u8,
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
            if (rec.branch_generation > branch_gen) branch_gen = rec.branch_generation;
            if (rec.turn_id > last_turn_id) last_turn_id = rec.turn_id;

            if (rec.kind == .compaction_checkpoint) {
                latest_compaction_seq = rec.seq;
            } else if (rec.kind == .prune_checkpoint) {
                latest_prune_seq = rec.seq;
            }

            if (rec.call_id.len > 0 or !isZeroHostOpId(rec.host_op_id)) {
                if (rec.kind == .tool_dispatched or rec.kind == .outcome_unknown) {
                    var already_pending = false;
                    if (rec.kind == .outcome_unknown) {
                        for (pending.items) |p| {
                            if (dispatchIdentityMatches(p.branch_generation, p.call_id, p.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id)) {
                                already_pending = true;
                                break;
                            }
                        }
                    }
                    if (!already_pending) {
                        try pending.append(alloc, .{
                            .branch_generation = rec.branch_generation,
                            .call_id = try alloc.dupe(u8, rec.call_id),
                            .host_op_id = rec.host_op_id,
                        });
                    }
                } else if (rec.kind == .tool_committed) {
                    const is_read_only = std.mem.indexOf(u8, rec.payload_json, "\"read_only\":true") != null;
                    if (!is_read_only) {
                        var match_idx: ?usize = null;
                        for (pending.items, 0..) |p, pi| {
                            if (dispatchIdentityMatches(p.branch_generation, p.call_id, p.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id)) {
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
            .turn_accepted, .queue_steer, .step_assistant, .tool_committed => {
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

    var loaded_idx = loadSessionsIndex(io, alloc, dir);
    defer loaded_idx.deinit(alloc);

    var next_entries: std.ArrayList(SessionIndexEntry) = .empty;
    defer {
        for (next_entries.items) |*e| e.deinit(alloc);
        next_entries.deinit(alloc);
    }

    var matched_cached: usize = 0;
    var index_dirty = loaded_idx.invalid_file;

    const base_dir = std.mem.trimEnd(u8, dir_path, "/");
    if (std.mem.eql(u8, std.fs.path.basename(base_dir), "subagents")) {
        return try list.toOwnedSlice(alloc);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".wal")) continue;
        const id_slice = entry.name[0 .. entry.name.len - ".wal".len];
        if (id_slice.len == 0) continue;

        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file) continue;

        const cur_inode: u64 = @intCast(st.inode);
        const cur_size: u64 = st.size;
        const cur_mtime_ns: i96 = st.mtime.nanoseconds;
        const cur_ctime_ns: i96 = st.ctime.nanoseconds;

        if (loaded_idx.map.getPtr(entry.name)) |cached| {
            if (cached.inode == cur_inode and
                cached.size == cur_size and
                cached.mtime_ns == cur_mtime_ns and
                cached.ctime_ns == cur_ctime_ns)
            {
                matched_cached += 1;
                if (cached.ever_accepted_turn) {
                    const id_owned = try alloc.dupe(u8, id_slice);
                    errdefer alloc.free(id_owned);
                    const full_path = try alloc.print("{s}/{s}", .{ base_dir, entry.name });
                    errdefer alloc.free(full_path);
                    const title_owned = try alloc.dupe(u8, cached.title);
                    errdefer alloc.free(title_owned);
                    try list.append(alloc, .{
                        .id = id_owned,
                        .path = full_path,
                        .title = title_owned,
                        .turns = cached.active_turns,
                        .updated_sec = cached.updated_sec,
                    });
                }
                const entry_clone = try cached.clone(alloc);
                next_entries.append(alloc, entry_clone) catch |err| {
                    var tmp = entry_clone;
                    tmp.deinit(alloc);
                    return err;
                };
                continue;
            }
        }

        // Cache miss: open fd, stat before & after read to skip caching unstable concurrent writes.
        var f = dir.openFile(io, entry.name, .{ .mode = .read_only }) catch continue;
        defer f.close(io);
        const st_before = f.stat(io) catch continue;
        if (st_before.kind != .file) continue;

        const bytes = readOpenFileAlloc(io, f, alloc, 128 * 1024 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer alloc.free(bytes);
        _ = wal_read_counter.fetchAdd(1, .monotonic);

        const st_after = f.stat(io) catch continue;
        const is_stable = (st_before.inode == st.inode and
            st_before.inode == st_after.inode and
            st_before.size == st_after.size and
            st_before.mtime.nanoseconds == st_after.mtime.nanoseconds and
            st_before.ctime.nanoseconds == st_after.ctime.nanoseconds);

        var parsed_meta = parseWalBytesForSessionIndex(alloc, bytes, id_slice, st_after.mtime.nanoseconds) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed_meta.deinit(alloc);

        if (parsed_meta.ever_accepted_turn) {
            const id_owned = try alloc.dupe(u8, id_slice);
            errdefer alloc.free(id_owned);
            const full_path = try alloc.print("{s}/{s}", .{ base_dir, entry.name });
            errdefer alloc.free(full_path);
            const title_owned = try alloc.dupe(u8, parsed_meta.title);
            errdefer alloc.free(title_owned);
            try list.append(alloc, .{
                .id = id_owned,
                .path = full_path,
                .title = title_owned,
                .turns = parsed_meta.active_turns,
                .updated_sec = parsed_meta.updated_sec,
            });
        }

        if (is_stable) {
            const fname_dup = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(fname_dup);
            const title_dup = try alloc.dupe(u8, parsed_meta.title);
            errdefer alloc.free(title_dup);
            try next_entries.append(alloc, .{
                .filename = fname_dup,
                .inode = @intCast(st_after.inode),
                .size = st_after.size,
                .mtime_ns = st_after.mtime.nanoseconds,
                .ctime_ns = st_after.ctime.nanoseconds,
                .ever_accepted_turn = parsed_meta.ever_accepted_turn,
                .active_turns = parsed_meta.active_turns,
                .title = title_dup,
                .updated_sec = parsed_meta.updated_sec,
                .last_seq = parsed_meta.last_seq,
            });
            index_dirty = true;
        }
    }

    if (matched_cached != loaded_idx.map.count()) {
        index_dirty = true;
    }

    if (index_dirty and (next_entries.items.len > 0 or loaded_idx.had_file)) {
        writeSessionsIndexAtomic(io, alloc, dir, next_entries.items) catch {};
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

pub fn syncDirPath(io: std.Io, dir_path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    try syncDir(dir);
}

// ════════════════ § 2 内部实现与测试 ════════════════

const WaitCallRecord = struct {
    call_id: []u8,
    host_op_id: [32]u8 = @splat('0'),
    paired: bool = false,
};

const WaitConsumedTurn = struct {
    child_generation: u32,
    child_turn_id: u64,
};

const TrackedChildEntry = struct {
    child_id: []u8,
    call_id: []u8,
    host_op_id: [32]u8 = @splat('0'),
    parent_branch_generation: u32 = 0,
    parent_turn_id: u64 = 0,
    parent_step_idx: u32 = 0,
    parent_has_spawned: bool = false,
    parent_has_committed: bool = false,
    parent_is_background_receipt: bool = false,
    parent_has_subagent_report: bool = false,
    parent_has_fg_report: bool = false,
    wait_calls: std.ArrayList(WaitCallRecord) = .empty,
    consumed_turns: std.ArrayList(WaitConsumedTurn) = .empty,
    role: []u8 = &.{},
    isolation: []u8 = &.{},
    child_cwd: []u8 = &.{},

    fn deinit(self: *TrackedChildEntry, alloc: std.mem.Allocator) void {
        if (self.child_id.len > 0) alloc.free(self.child_id);
        if (self.call_id.len > 0) alloc.free(self.call_id);
        for (self.wait_calls.items) |wc| alloc.free(wc.call_id);
        self.wait_calls.deinit(alloc);
        self.consumed_turns.deinit(alloc);
        if (self.role.len > 0) alloc.free(self.role);
        if (self.isolation.len > 0) alloc.free(self.isolation);
        if (self.child_cwd.len > 0) alloc.free(self.child_cwd);
    }

    fn unpairedWaitCount(self: *const TrackedChildEntry) u32 {
        var n: u32 = 0;
        for (self.wait_calls.items) |wc| {
            if (!wc.paired) n +|= 1;
        }
        return n;
    }

    fn isTurnConsumed(self: *const TrackedChildEntry, child_gen: u32, child_turn_id: u64) bool {
        for (self.consumed_turns.items) |ct| {
            if (ct.child_generation == child_gen and ct.child_turn_id == child_turn_id) return true;
        }
        return false;
    }
};

const ExtractedTurnEndReport = struct {
    status: ChildRecoveryStatus = .completed,
    verified_ok: bool = true,
    report_json: []u8 = &.{},
    report_ref: ?OwnedPayloadRef = null,

    fn deinit(self: *ExtractedTurnEndReport, alloc: std.mem.Allocator) void {
        if (self.report_json.len > 0) alloc.free(self.report_json);
        if (self.report_ref) |*rr| rr.deinit(alloc);
        self.* = undefined;
    }
};

fn extractVerifiedTurnEndReport(
    io: std.Io,
    alloc: std.mem.Allocator,
    active_blobs: *const BlobStore,
    payload_json: []const u8,
    fallback_text: []const u8,
) !ExtractedTurnEndReport {
    var out: ExtractedTurnEndReport = .{};
    errdefer out.deinit(alloc);
    if (payload_json.len > 2) {
        const tep = std.json.parseFromSlice(std.json.Value, alloc, payload_json, .{ .ignore_unknown_fields = true }) catch null;
        if (tep) |p| {
            defer p.deinit();
            if (p.value == .object) {
                const teo = p.value.object;
                if (teo.get("status")) |sv| if (sv == .string) {
                    if (std.mem.eql(u8, sv.string, "interrupted")) {
                        out.status = .interrupted;
                    } else if (std.mem.eql(u8, sv.string, "failed")) {
                        out.status = .failed;
                    } else {
                        out.status = .completed;
                    }
                };
                if (teo.get("report_ref")) |rrv| {
                    if (parsePayloadRefFromJsonValue(alloc, rrv) catch null) |parsed_ref| {
                        var rref = parsed_ref;
                        errdefer rref.deinit(alloc);
                        if (teo.get("report_sha256")) |shv| {
                            if (shv != .string or !std.mem.eql(u8, shv.string, rref.sha256_hex[0..])) {
                                out.verified_ok = false;
                            }
                        }
                        if (out.verified_ok) {
                            if (readPayloadFromRef(io, alloc, active_blobs, &rref)) |full_bytes| {
                                out.report_json = full_bytes;
                                out.report_ref = rref;
                            } else |_| {
                                out.verified_ok = false;
                                rref.deinit(alloc);
                            }
                        } else {
                            rref.deinit(alloc);
                        }
                    } else {
                        out.verified_ok = false;
                    }
                } else if (fallback_text.len > 0) {
                    var rw: std.Io.Writer.Allocating = .init(alloc);
                    defer rw.deinit();
                    try rw.writer.writeAll("{\"summary\":");
                    try writeJsonString(&rw.writer, fallback_text);
                    try rw.writer.writeByte('}');
                    out.report_json = try rw.toOwnedSlice();
                    out.report_ref = try storePayloadWithRef(io, alloc, null, out.report_json, out.report_json.len, "application/json");
                }
            }
        }
    }
    return out;
}

fn replaceOptionalDup(alloc: std.mem.Allocator, slot: *[]u8, value: []const u8) !void {
    if (value.len == 0) return;
    const dup = try alloc.dupe(u8, value);
    if (slot.*.len > 0) alloc.free(slot.*);
    slot.* = dup;
}

fn dispatchIdentityMatches(
    a_gen: u32,
    a_call: []const u8,
    a_op: [32]u8,
    b_gen: u32,
    b_call: []const u8,
    b_op: [32]u8,
) bool {
    if (a_gen != b_gen) return false;
    if (!isZeroHostOpId(a_op) and !isZeroHostOpId(b_op)) {
        return std.mem.eql(u8, &a_op, &b_op);
    }
    return a_call.len > 0 and std.mem.eql(u8, a_call, b_call);
}

fn pendingMetaDuplicate(m: PendingDispatchMeta, p: PendingDispatchMeta) bool {
    if (m.branch_generation != p.branch_generation) return false;
    if (!isZeroHostOpId(m.host_op_id) and !isZeroHostOpId(p.host_op_id)) {
        return std.mem.eql(u8, &m.host_op_id, &p.host_op_id);
    }
    if (!isZeroHostOpId(m.host_op_id) or !isZeroHostOpId(p.host_op_id)) {
        return false;
    }
    return std.mem.eql(u8, m.call_id, p.call_id);
}

const ChildLineageExpectation = struct {
    child_id: []const u8,
    expected_parent_id: ?[]const u8,
    expected_host_op_id: [32]u8,
};

fn isSafeChildId(child_id: []const u8) bool {
    if (child_id.len == 0) return false;
    if (std.mem.eql(u8, child_id, ".") or std.mem.eql(u8, child_id, "..")) return false;
    for (child_id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return true;
}

fn deriveSessionIdFromWalPath(wal_path: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(wal_path);
    if (std.mem.endsWith(u8, base, ".wal") and base.len > ".wal".len) {
        return base[0 .. base.len - ".wal".len];
    }
    if (base.len > 0) return base;
    return null;
}

fn extractSessionIdFromRecords(alloc: std.mem.Allocator, records: []const WalRecord) ?[]u8 {
    for (records) |rec| {
        if (rec.kind != .session_meta or rec.payload_json.len <= 2) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, rec.payload_json, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        if (obj.get("lineage")) |lv| if (lv == .object) {
            if (lv.object.get("session_id")) |sv| if (sv == .string and sv.string.len > 0) {
                return alloc.dupe(u8, sv.string) catch null;
            };
        };
        if (obj.get("session_id")) |sv| if (sv == .string and sv.string.len > 0) {
            return alloc.dupe(u8, sv.string) catch null;
        };
    }
    return null;
}

fn validateChildWalLineage(
    alloc: std.mem.Allocator,
    records: []const WalRecord,
    exp: ChildLineageExpectation,
) bool {
    var saw_meta = false;
    for (records) |rec| {
        if (rec.kind != .session_meta or rec.payload_json.len <= 2) continue;
        saw_meta = true;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, rec.payload_json, .{ .ignore_unknown_fields = true }) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const obj = parsed.value.object;

        if (obj.get("is_child")) |ic| {
            if (ic == .bool and !ic.bool) return false;
        }
        const lin_obj = if (obj.get("lineage")) |lv| (if (lv == .object) lv.object else null) else null;

        const sid: ?[]const u8 = if (lin_obj) |lo| blk: {
            if (lo.get("session_id")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            if (obj.get("session_id")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            break :blk null;
        } else if (obj.get("session_id")) |v| (if (v == .string and v.string.len > 0) v.string else null) else null;

        const pid: ?[]const u8 = if (lin_obj) |lo| blk: {
            if (lo.get("parent_session_id")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            if (obj.get("parent_session_id")) |v| if (v == .string and v.string.len > 0) break :blk v.string;
            break :blk null;
        } else if (obj.get("parent_session_id")) |v| (if (v == .string and v.string.len > 0) v.string else null) else null;

        const is_child_meta = parseSessionMetaIsChild(rec.payload_json);
        if (!is_child_meta) return false;
        if (sid == null or !std.mem.eql(u8, sid.?, exp.child_id)) return false;
        if (pid == null) return false;
        if (std.mem.eql(u8, pid.?, exp.child_id)) return false;
        if (exp.expected_parent_id) |ep| {
            if (ep.len > 0 and !std.mem.eql(u8, pid.?, ep)) return false;
        }
        if (!isZeroHostOpId(exp.expected_host_op_id)) {
            if (obj.get("host_op_id")) |hv| {
                if (hv != .string) return false;
                var rec_op: [32]u8 = @splat('0');
                if (!copyHostOpIdLower(&rec_op, hv.string)) return false;
                if (!std.mem.eql(u8, &rec_op, &exp.expected_host_op_id)) return false;
            }
        }
        return true;
    }
    return saw_meta;
}

fn validateChildWalPathConfinement(
    io: std.Io,
    alloc: std.mem.Allocator,
    sessions_dir: []const u8,
    child_id: []const u8,
    child_wal_path: []const u8,
    visited_inodes: []const u64,
) !enum { missing, ok, unsafe } {
    if (!isSafeChildId(child_id) or !isSubagentWalPath(child_wal_path)) return .unsafe;

    const sub_dir = try std.fs.path.join(alloc, &.{ std.mem.trimEnd(u8, sessions_dir, "/"), "subagents" });
    defer alloc.free(sub_dir);
    const sub_st = std.Io.Dir.cwd().statFile(io, sub_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unsafe,
    };
    if (sub_st.kind != .directory) return .unsafe;

    const child_st = std.Io.Dir.cwd().statFile(io, child_wal_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unsafe,
    };
    if (child_st.kind != .file) return .unsafe;

    const child_inode: u64 = @intCast(child_st.inode);
    for (visited_inodes) |vin| {
        if (vin == child_inode) return .unsafe;
    }

    const sub_real = std.Io.Dir.cwd().realPathFileAlloc(io, sub_dir, alloc) catch return .unsafe;
    defer alloc.free(sub_real);
    const child_real = std.Io.Dir.cwd().realPathFileAlloc(io, child_wal_path, alloc) catch return .unsafe;
    defer alloc.free(child_real);

    const expected_base = try alloc.print("{s}.wal", .{child_id});
    defer alloc.free(expected_base);
    const parent_real = std.fs.path.dirname(child_real) orelse return .unsafe;
    if (!std.mem.eql(u8, parent_real, sub_real)) return .unsafe;
    if (!std.mem.eql(u8, std.fs.path.basename(child_real), expected_base)) return .unsafe;

    return .ok;
}

fn replayVerifiedImpl(
    self: *const WalReader,
    io: std.Io,
    alloc: std.mem.Allocator,
    opts: WalAuditOptions,
    child_lineage_opt: ?ChildLineageExpectation,
) !WalVerifiedReplay {
    const bytes = readWalFileAlloc(io, alloc, self.path) catch |err| switch (err) {
        error.FileNotFound => {
            if (opts.repair_torn_tail or opts.require_existing) return error.FileNotFound;
            return emptyVerifiedReplay(.healthy);
        },
        else => return err,
    };
    defer alloc.free(bytes);

    if (bytes.len == 0) return emptyVerifiedReplay(.healthy);

    var records: std.ArrayList(WalRecord) = .empty;
    errdefer {
        for (records.items) |r| {
            alloc.free(r.call_id);
            alloc.free(r.payload_json);
        }
        records.deinit(alloc);
    }

    var committed: std.ArrayList([]u8) = .empty;
    errdefer {
        for (committed.items) |c| alloc.free(c);
        committed.deinit(alloc);
    }

    var pending: std.ArrayList(PendingDispatchMeta) = .empty;
    defer {
        for (pending.items) |p| alloc.free(p.call_id);
        pending.deinit(alloc);
    }

    var pos: usize = 0;
    var last_valid_end: usize = 0;
    var prev_seq: u64 = 0;
    var branch_gen: u32 = 0;
    var last_turn_id: u64 = 0;
    var latest_compaction_seq: ?u64 = null;
    var latest_prune_seq: ?u64 = null;
    var saw_torn_tail = false;

    while (pos < bytes.len) {
        const nl_opt = std.mem.indexOfScalarPos(u8, bytes, pos, '\n');
        if (nl_opt == null) {
            saw_torn_tail = true;
            break;
        }
        const nl = nl_opt.?;
        const rec = parseAndVerifyLine(alloc, bytes[pos..nl]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                for (records.items) |r| {
                    alloc.free(r.call_id);
                    alloc.free(r.payload_json);
                }
                records.deinit(alloc);
                records = .empty;
                for (committed.items) |c| alloc.free(c);
                committed.deinit(alloc);
                committed = .empty;
                return emptyVerifiedReplay(.halted_corrupt);
            },
        };
        if (rec.seq <= prev_seq) {
            alloc.free(rec.call_id);
            alloc.free(rec.payload_json);
            for (records.items) |r| {
                alloc.free(r.call_id);
                alloc.free(r.payload_json);
            }
            records.deinit(alloc);
            records = .empty;
            for (committed.items) |c| alloc.free(c);
            committed.deinit(alloc);
            committed = .empty;
            return emptyVerifiedReplay(.halted_corrupt);
        }

        records.append(alloc, rec) catch |err| {
            alloc.free(rec.call_id);
            alloc.free(rec.payload_json);
            return err;
        };

        if (opts.root_session_only and rec.kind == .session_meta and parseSessionMetaIsChild(rec.payload_json))
            return error.ChildSessionCannotResumeAsRoot;
        prev_seq = rec.seq;
        if (rec.branch_generation > branch_gen) branch_gen = rec.branch_generation;
        if (rec.turn_id > last_turn_id) last_turn_id = rec.turn_id;

        if (rec.kind == .compaction_checkpoint) {
            latest_compaction_seq = rec.seq;
        } else if (rec.kind == .prune_checkpoint) {
            latest_prune_seq = rec.seq;
        }

        if (rec.call_id.len > 0 or !isZeroHostOpId(rec.host_op_id)) {
            if (rec.kind == .tool_dispatched or rec.kind == .outcome_unknown) {
                var already_pending = false;
                if (rec.kind == .outcome_unknown) {
                    for (pending.items) |p| {
                        if (dispatchIdentityMatches(p.branch_generation, p.call_id, p.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id)) {
                            already_pending = true;
                            break;
                        }
                    }
                }
                if (!already_pending) {
                    const cid_dup = try alloc.dupe(u8, rec.call_id);
                    pending.append(alloc, .{
                        .branch_generation = rec.branch_generation,
                        .turn_id = rec.turn_id,
                        .step_idx = rec.step_idx,
                        .call_id = cid_dup,
                        .host_op_id = rec.host_op_id,
                    }) catch |err| {
                        alloc.free(cid_dup);
                        return err;
                    };
                }
            } else if (rec.kind == .tool_committed) {
                const is_read_only = std.mem.indexOf(u8, rec.payload_json, "\"read_only\":true") != null;
                if (!is_read_only) {
                    var match_idx: ?usize = null;
                    for (pending.items, 0..) |p, pi| {
                        if (dispatchIdentityMatches(p.branch_generation, p.call_id, p.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id)) {
                            match_idx = pi;
                            break;
                        }
                    }
                    if (match_idx) |mi| {
                        const rem = pending.orderedRemove(mi);
                        alloc.free(rem.call_id);
                    }
                }
                const comm_dup = try alloc.dupe(u8, rec.call_id);
                committed.append(alloc, comm_dup) catch |err| {
                    alloc.free(comm_dup);
                    return err;
                };
            }
        }

        last_valid_end = nl + 1;
        pos = nl + 1;
    }

    if (child_lineage_opt) |exp| {
        if (last_valid_end > 0 and !validateChildWalLineage(alloc, records.items, exp)) {
            return error.InvalidChildLineage;
        }
    }

    var health: WalHealth = .healthy;
    if (saw_torn_tail) {
        // Never truncate a file with no verified WAL prefix.
        if (last_valid_end == 0) return emptyVerifiedReplay(.halted_corrupt);
        if (opts.repair_torn_tail) {
            var file = try std.Io.Dir.cwd().openFile(io, self.path, .{ .mode = .read_write });
            defer file.close(io);
            try file.setLength(io, last_valid_end);
            try file.sync(io);
            health = .recovered_torn_tail;
        } else {
            health = .torn_tail;
        }
    }

    var unknown: std.ArrayList([]u8) = .empty;
    errdefer {
        for (unknown.items) |u| alloc.free(u);
        unknown.deinit(alloc);
    }
    var unknown_meta: std.ArrayList(PendingDispatchMeta) = .empty;
    errdefer {
        for (unknown_meta.items) |m| alloc.free(m.call_id);
        unknown_meta.deinit(alloc);
    }

    for (pending.items) |p| {
        var dup_seen = false;
        for (unknown_meta.items) |m| {
            if (pendingMetaDuplicate(m, p)) {
                dup_seen = true;
                break;
            }
        }
        if (!dup_seen) {
            const u_dup = try alloc.dupe(u8, p.call_id);
            unknown.append(alloc, u_dup) catch |err| {
                alloc.free(u_dup);
                return err;
            };
            const m_dup = try alloc.dupe(u8, p.call_id);
            unknown_meta.append(alloc, .{
                .branch_generation = p.branch_generation,
                .turn_id = p.turn_id,
                .step_idx = p.step_idx,
                .call_id = m_dup,
                .host_op_id = p.host_op_id,
            }) catch |err| {
                alloc.free(m_dup);
                return err;
            };
        }
    }

    const owned_records = try records.toOwnedSlice(alloc);
    errdefer WalReader.freeReplay(alloc, owned_records);
    const owned_committed = try committed.toOwnedSlice(alloc);
    errdefer {
        for (owned_committed) |c| alloc.free(c);
        alloc.free(owned_committed);
    }
    const owned_unknown = try unknown.toOwnedSlice(alloc);
    errdefer {
        for (owned_unknown) |u| alloc.free(u);
        alloc.free(owned_unknown);
    }
    const owned_meta = try unknown_meta.toOwnedSlice(alloc);

    return .{
        .health = health,
        .records = owned_records,
        .summary = .{
            .last_seq = prev_seq,
            .branch_generation = branch_gen,
            .last_turn_id = last_turn_id,
            .latest_compaction_seq = latest_compaction_seq,
            .latest_prune_seq = latest_prune_seq,
            .committed_calls = owned_committed,
            .unknown_calls = owned_unknown,
        },
        .unknown_meta = owned_meta,
    };
}

fn copyHostOpIdHex(dst: *[32]u8, raw: []const u8) void {
    _ = copyHostOpIdLower(dst, raw);
}

fn extractConfigSnapshotFields(
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs: *const BlobStore,
    ref_val: std.json.Value,
    isolation_out: *[]u8,
    cwd_out: *[]u8,
    role_out: *[]u8,
) void {
    var ref = (parsePayloadRefFromJsonValue(alloc, ref_val) catch null) orelse return;
    defer ref.deinit(alloc);
    const bytes = readPayloadFromRef(io, alloc, blobs, &ref) catch return;
    defer alloc.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;
    if (obj.get("isolation")) |iv| if (iv == .string) {
        replaceOptionalDup(alloc, isolation_out, iv.string) catch {};
    };
    if (obj.get("cwd")) |cv| if (cv == .string) {
        replaceOptionalDup(alloc, cwd_out, cv.string) catch {};
    };
    if (role_out.*.len == 0) {
        if (obj.get("role")) |rv| if (rv == .string) {
            replaceOptionalDup(alloc, role_out, rv.string) catch {};
        };
    }
}

fn removeParentUnknownCallForBranch(
    alloc: std.mem.Allocator,
    parent: *WalVerifiedReplay,
    branch_gen: u32,
    host_op_id: [32]u8,
    call_id: []const u8,
) !void {
    if (call_id.len == 0 and isZeroHostOpId(host_op_id)) return;
    var kept_meta: std.ArrayList(PendingDispatchMeta) = .empty;
    errdefer {
        for (kept_meta.items) |m| alloc.free(m.call_id);
        kept_meta.deinit(alloc);
    }

    var removed_any = false;
    for (parent.unknown_meta) |m| {
        if (dispatchIdentityMatches(m.branch_generation, m.call_id, m.host_op_id, branch_gen, call_id, host_op_id)) {
            removed_any = true;
            alloc.free(m.call_id);
        } else {
            try kept_meta.append(alloc, m);
        }
    }
    if (!removed_any) {
        kept_meta.items.len = 0;
        kept_meta.deinit(alloc);
        return;
    }

    var new_unknown_calls: std.ArrayList([]u8) = .empty;
    errdefer {
        for (new_unknown_calls.items) |u| alloc.free(u);
        new_unknown_calls.deinit(alloc);
    }
    for (kept_meta.items) |m| {
        var dup_seen = false;
        for (new_unknown_calls.items) |u| {
            if (std.mem.eql(u8, u, m.call_id)) {
                dup_seen = true;
                break;
            }
        }
        if (!dup_seen) {
            try new_unknown_calls.append(alloc, try alloc.dupe(u8, m.call_id));
        }
    }

    alloc.free(parent.unknown_meta);
    parent.unknown_meta = try kept_meta.toOwnedSlice(alloc);
    for (parent.summary.unknown_calls) |u| alloc.free(u);
    alloc.free(parent.summary.unknown_calls);
    parent.summary.unknown_calls = try new_unknown_calls.toOwnedSlice(alloc);
}

fn replaySessionTreeVerifiedImpl(
    self: *const WalReader,
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs_opt: ?*const BlobStore,
    opts: WalAuditOptions,
) !SessionTreeVerifiedReplay {
    const sessions_dir = std.fs.path.dirname(self.path) orelse ".";
    var root_inode_buf: [1]u64 = undefined;
    var initial_inodes: []const u64 = &.{};
    if (std.Io.Dir.cwd().statFile(io, self.path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .file) {
            root_inode_buf[0] = @intCast(st.inode);
            initial_inodes = &root_inode_buf;
        }
    } else |_| {}
    return replaySessionTreeVerifiedDepth(
        self,
        io,
        alloc,
        blobs_opt,
        opts,
        opts.repair_torn_tail,
        sessions_dir,
        initial_inodes,
    );
}

fn replaySessionTreeVerifiedDepth(
    self: *const WalReader,
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs_opt: ?*const BlobStore,
    opts: WalAuditOptions,
    repair_descendants: bool,
    sessions_dir: []const u8,
    visited_inodes: []const u64,
) !SessionTreeVerifiedReplay {
    const parent = try replayVerifiedImpl(self, io, alloc, opts, null);
    return replaySessionTreeFromParent(
        self.path,
        parent,
        io,
        alloc,
        blobs_opt,
        repair_descendants,
        sessions_dir,
        null,
        0,
        &.{},
        visited_inodes,
    );
}

fn replaySessionTreeFromParent(
    wal_path: []const u8,
    parent_in: WalVerifiedReplay,
    io: std.Io,
    alloc: std.mem.Allocator,
    blobs_opt: ?*const BlobStore,
    repair_descendants: bool,
    sessions_dir: []const u8,
    expected_parent_id_arg: ?[]const u8,
    depth: usize,
    visited_ids: []const []const u8,
    visited_inodes: []const u64,
) anyerror!SessionTreeVerifiedReplay {
    const max_tree_depth: usize = 16;
    var parent = parent_in;
    errdefer parent.deinit(alloc);

    if (parent.health == .halted_corrupt) {
        return .{
            .parent = parent,
            .children = try alloc.alloc(ChildWalRecoveryReport, 0),
        };
    }

    const meta_sid = extractSessionIdFromRecords(alloc, parent.records);
    defer if (meta_sid) |ms| alloc.free(ms);
    const self_session_id: ?[]const u8 = expected_parent_id_arg orelse meta_sid orelse deriveSessionIdFromWalPath(wal_path);

    const default_blob_dir = try std.fs.path.join(alloc, &.{ sessions_dir, "blobs" });
    defer alloc.free(default_blob_dir);
    const local_blobs = BlobStore.init(default_blob_dir);
    const active_blobs: *const BlobStore = if (blobs_opt) |b|
        (if (b.root_dir.len > 0) b else &local_blobs)
    else
        &local_blobs;

    var tracked: std.ArrayList(TrackedChildEntry) = .empty;
    defer {
        for (tracked.items) |*t| t.deinit(alloc);
        tracked.deinit(alloc);
    }

    for (parent.records) |rec| {
        if (rec.payload_json.len <= 2) continue;
        if (rec.kind != .tool_dispatched and rec.kind != .subagent_spawned and rec.kind != .tool_committed and rec.kind != .subagent_report) {
            continue;
        }
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, rec.payload_json, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;

        switch (rec.kind) {
            .tool_dispatched => {
                const cid = if (obj.get("child_id")) |v| if (v == .string and v.string.len > 0) v.string else continue else continue;
                const mode_str = if (obj.get("mode")) |v| if (v == .string) v.string else "" else "";
                const has_cfg_ref = obj.get("config_ref") != null;
                const is_task = has_cfg_ref or std.mem.eql(u8, mode_str, "foreground") or std.mem.eql(u8, mode_str, "background");
                if (!is_task) continue;

                var existing_idx: ?usize = null;
                for (tracked.items, 0..) |t, idx| {
                    if (dispatchIdentityMatches(t.parent_branch_generation, t.call_id, t.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id) and
                        std.mem.eql(u8, t.child_id, cid))
                    {
                        existing_idx = idx;
                        break;
                    }
                }
                const entry_idx: usize = existing_idx orelse blk: {
                    const cid_d = try alloc.dupe(u8, cid);
                    errdefer alloc.free(cid_d);
                    const call_d = try alloc.dupe(u8, rec.call_id);
                    errdefer alloc.free(call_d);
                    try tracked.append(alloc, .{
                        .child_id = cid_d,
                        .call_id = call_d,
                        .host_op_id = rec.host_op_id,
                        .parent_branch_generation = rec.branch_generation,
                        .parent_turn_id = rec.turn_id,
                        .parent_step_idx = rec.step_idx,
                    });
                    break :blk tracked.items.len - 1;
                };
                const t = &tracked.items[entry_idx];
                t.parent_branch_generation = rec.branch_generation;
                t.parent_turn_id = rec.turn_id;
                t.parent_step_idx = rec.step_idx;
                if (!isZeroHostOpId(rec.host_op_id)) t.host_op_id = rec.host_op_id;
                if (obj.get("host_op_id")) |hv| if (hv == .string) copyHostOpIdHex(&t.host_op_id, hv.string);
                if (obj.get("role")) |rv| if (rv == .string) try replaceOptionalDup(alloc, &t.role, rv.string);
                if (obj.get("config_ref")) |crv| {
                    extractConfigSnapshotFields(io, alloc, active_blobs, crv, &t.isolation, &t.child_cwd, &t.role);
                }
            },
            .subagent_spawned => {
                const cid = if (obj.get("child_id")) |v| if (v == .string and v.string.len > 0) v.string else continue else continue;
                var match_idx: ?usize = null;
                for (tracked.items, 0..) |t, idx| {
                    if (t.parent_branch_generation == rec.branch_generation) {
                        const op_match = !isZeroHostOpId(t.host_op_id) and !isZeroHostOpId(rec.host_op_id) and std.mem.eql(u8, &t.host_op_id, &rec.host_op_id);
                        const call_match = rec.call_id.len > 0 and std.mem.eql(u8, t.call_id, rec.call_id) and (isZeroHostOpId(t.host_op_id) or isZeroHostOpId(rec.host_op_id));
                        const cid_match = std.mem.eql(u8, t.child_id, cid) and (isZeroHostOpId(t.host_op_id) or isZeroHostOpId(rec.host_op_id));
                        if (op_match or call_match or cid_match) {
                            match_idx = idx;
                            break;
                        }
                    }
                }
                const entry_idx: usize = match_idx orelse blk: {
                    const cid_d = try alloc.dupe(u8, cid);
                    errdefer alloc.free(cid_d);
                    const call_d = try alloc.dupe(u8, rec.call_id);
                    errdefer alloc.free(call_d);
                    try tracked.append(alloc, .{
                        .child_id = cid_d,
                        .call_id = call_d,
                        .host_op_id = rec.host_op_id,
                        .parent_branch_generation = rec.branch_generation,
                        .parent_turn_id = rec.turn_id,
                        .parent_step_idx = rec.step_idx,
                    });
                    break :blk tracked.items.len - 1;
                };
                const t = &tracked.items[entry_idx];
                t.parent_has_spawned = true;
                if (!isZeroHostOpId(rec.host_op_id)) t.host_op_id = rec.host_op_id;
                if (obj.get("host_op_id")) |hv| if (hv == .string) copyHostOpIdHex(&t.host_op_id, hv.string);
                if (obj.get("role")) |rv| if (rv == .string) try replaceOptionalDup(alloc, &t.role, rv.string);
            },
            .tool_committed => {
                if (obj.get("name")) |nv| if (nv == .string and std.mem.eql(u8, nv.string, "wait_agent")) {
                    if (obj.get("content")) |cv| if (cv == .string and cv.string.len > 2 and cv.string[0] == '{') {
                        if (parseJsonStringFieldAlloc(alloc, cv.string, "child_session_id") catch null) |waited_cid| {
                            defer alloc.free(waited_cid);
                            for (tracked.items) |*t| {
                                if (t.parent_branch_generation == rec.branch_generation and std.mem.eql(u8, t.child_id, waited_cid)) {
                                    const wc_cid = try alloc.dupe(u8, rec.call_id);
                                    errdefer alloc.free(wc_cid);
                                    try t.wait_calls.append(alloc, .{ .call_id = wc_cid, .host_op_id = rec.host_op_id });
                                }
                            }
                        }
                    };
                };
                if (rec.call_id.len == 0 and isZeroHostOpId(rec.host_op_id)) continue;
                for (tracked.items) |*t| {
                    if (dispatchIdentityMatches(t.parent_branch_generation, t.call_id, t.host_op_id, rec.branch_generation, rec.call_id, rec.host_op_id)) {
                        const is_bg_receipt = if (obj.get("background_receipt")) |bv| (bv == .bool and bv.bool) else false;
                        if (is_bg_receipt) {
                            t.parent_is_background_receipt = true;
                        } else {
                            t.parent_has_committed = true;
                        }
                        break;
                    }
                }
            },
            .subagent_report => {
                const cid_opt = if (obj.get("child_id")) |v| if (v == .string and v.string.len > 0) v.string else null else null;
                for (tracked.items) |*t| {
                    const op_match = !isZeroHostOpId(t.host_op_id) and !isZeroHostOpId(rec.host_op_id) and std.mem.eql(u8, &t.host_op_id, &rec.host_op_id);
                    const call_match = rec.call_id.len > 0 and std.mem.eql(u8, t.call_id, rec.call_id) and (isZeroHostOpId(t.host_op_id) or isZeroHostOpId(rec.host_op_id));
                    const cid_match = if (cid_opt) |c| std.mem.eql(u8, t.child_id, c) else false;
                    if (t.parent_branch_generation == rec.branch_generation and (op_match or call_match or cid_match)) {
                        t.parent_has_subagent_report = true;
                        const cgen: u32 = if (obj.get("child_generation")) |gv| if (gv == .integer and gv.integer >= 0) @intCast(gv.integer) else 0 else 0;
                        const ctid: u64 = if (obj.get("child_turn_id")) |tv| if (tv == .integer and tv.integer >= 0) @intCast(tv.integer) else 0 else 0;
                        var paired_wait = false;
                        if (rec.call_id.len > 0 or !isZeroHostOpId(rec.host_op_id)) {
                            for (t.wait_calls.items) |*wc| {
                                if (!wc.paired and !isZeroHostOpId(wc.host_op_id) and !isZeroHostOpId(rec.host_op_id) and
                                    std.mem.eql(u8, &wc.host_op_id, &rec.host_op_id))
                                {
                                    wc.paired = true;
                                    paired_wait = true;
                                    try t.consumed_turns.append(alloc, .{
                                        .child_generation = cgen,
                                        .child_turn_id = ctid,
                                    });
                                    break;
                                }
                            }
                            if (!paired_wait and rec.call_id.len > 0) {
                                const allow_call_wait_pair = t.parent_is_background_receipt or
                                    t.parent_has_fg_report or
                                    !std.mem.eql(u8, t.call_id, rec.call_id);
                                if (allow_call_wait_pair) {
                                    for (t.wait_calls.items) |*wc| {
                                        if (!wc.paired and wc.call_id.len > 0 and std.mem.eql(u8, wc.call_id, rec.call_id)) {
                                            wc.paired = true;
                                            paired_wait = true;
                                            try t.consumed_turns.append(alloc, .{
                                                .child_generation = cgen,
                                                .child_turn_id = ctid,
                                            });
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                        if (!paired_wait and (op_match or call_match) and !t.parent_is_background_receipt and !t.parent_has_fg_report) {
                            t.parent_has_fg_report = true;
                            try t.consumed_turns.append(alloc, .{
                                .child_generation = cgen,
                                .child_turn_id = ctid,
                            });
                        }
                        break;
                    }
                }
            },
            else => {},
        }
    }

    var reports: std.ArrayList(ChildWalRecoveryReport) = .empty;
    errdefer {
        for (reports.items) |*r| r.deinit(alloc);
        reports.deinit(alloc);
    }

    for (tracked.items) |*tc| {
        if (!isSafeChildId(tc.child_id)) {
            if (repair_descendants) return error.UnsafeChildWalPath;
            try reports.append(alloc, .{
                .child_id = try alloc.dupe(u8, tc.child_id),
                .child_wal_path = &.{},
                .call_id = try alloc.dupe(u8, tc.call_id),
                .host_op_id = tc.host_op_id,
                .parent_branch_generation = tc.parent_branch_generation,
                .parent_turn_id = tc.parent_turn_id,
                .parent_step_idx = tc.parent_step_idx,
                .parent_has_spawned = tc.parent_has_spawned,
                .parent_has_committed = tc.parent_has_committed,
                .parent_is_background_receipt = tc.parent_is_background_receipt,
                .parent_has_subagent_report = tc.parent_has_subagent_report,
                .child_status = .needs_reconciliation,
                .child_wal_health = .halted_corrupt,
                .parent_wait_consumed = (tc.unpairedWaitCount() >= 1),
            });
            continue;
        }

        const child_wal_path = try formatChildWalPath(alloc, sessions_dir, tc.child_id);
        errdefer alloc.free(child_wal_path);

        var visited_seen = false;
        if (self_session_id) |ssid| {
            if (std.mem.eql(u8, ssid, tc.child_id)) visited_seen = true;
        }
        for (visited_ids) |vid| {
            if (std.mem.eql(u8, vid, tc.child_id)) {
                visited_seen = true;
                break;
            }
        }

        const path_state = try validateChildWalPathConfinement(io, alloc, sessions_dir, tc.child_id, child_wal_path, visited_inodes);
        const unsafe_or_cycle = visited_seen or (path_state == .unsafe);

        // Initial descendant discovery is ALWAYS read-only and NEVER inherits `root_session_only` or `repair_torn_tail`.
        var c_self: WalVerifiedReplay = if (unsafe_or_cycle)
            emptyVerifiedReplay(.halted_corrupt)
        else if (path_state == .missing)
            emptyVerifiedReplay(.healthy)
        else
            try replayVerifiedImpl(&WalReader.init(child_wal_path), io, alloc, .{ .repair_torn_tail = false }, null);
        var c_self_owned = true;
        errdefer if (c_self_owned) c_self.deinit(alloc);

        // BUG-03: Repair a verified torn descendant under its own `<child>.wal.lock` BEFORE recursing into its children,
        // and release the child lock immediately before moving on.
        if (repair_descendants and !unsafe_or_cycle and c_self.health == .torn_tail) {
            const lineage_exp: ChildLineageExpectation = .{
                .child_id = tc.child_id,
                .expected_parent_id = self_session_id,
                .expected_host_op_id = tc.host_op_id,
            };
            if (!validateChildWalLineage(alloc, c_self.records, lineage_exp)) {
                return error.InvalidChildLineage;
            }

            const lock_path = try alloc.print("{s}.lock", .{child_wal_path});
            defer alloc.free(lock_path);
            if (std.Io.Dir.cwd().statFile(io, lock_path, .{ .follow_symlinks = false })) |lst| {
                if (lst.kind != .file) return error.UnsafeChildWalPath;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }

            var fg = try FlockGuard.acquire(io, lock_path);
            var fg_held = true;
            errdefer if (fg_held) fg.release();

            const locked_state = try validateChildWalPathConfinement(io, alloc, sessions_dir, tc.child_id, child_wal_path, visited_inodes);
            if (locked_state == .unsafe) return error.UnsafeChildWalPath;

            if (locked_state == .missing) {
                fg.release();
                fg_held = false;
                c_self.deinit(alloc);
                c_self = emptyVerifiedReplay(.healthy);
            } else {
                const c_locked = try replayVerifiedImpl(
                    &WalReader.init(child_wal_path),
                    io,
                    alloc,
                    .{ .repair_torn_tail = true },
                    lineage_exp,
                );
                fg.release();
                fg_held = false;
                c_self.deinit(alloc);
                c_self = c_locked;
            }
        }

        var child_inode_opt: ?u64 = null;
        if (!unsafe_or_cycle and c_self.health != .halted_corrupt) {
            if (std.Io.Dir.cwd().statFile(io, child_wal_path, .{ .follow_symlinks = false })) |cst| {
                if (cst.kind == .file) child_inode_opt = @intCast(cst.inode);
            } else |_| {}
        }

        var c_tree: SessionTreeVerifiedReplay = if (!unsafe_or_cycle and c_self.health != .halted_corrupt and c_self.records.len > 0 and depth + 1 < max_tree_depth) blk: {
            const next_visited = try alloc.alloc([]const u8, visited_ids.len + 1);
            defer alloc.free(next_visited);
            @memcpy(next_visited[0..visited_ids.len], visited_ids);
            next_visited[visited_ids.len] = tc.child_id;

            const next_inodes = if (child_inode_opt) |cin| blk_in: {
                const buf = try alloc.alloc(u64, visited_inodes.len + 1);
                @memcpy(buf[0..visited_inodes.len], visited_inodes);
                buf[visited_inodes.len] = cin;
                break :blk_in buf;
            } else try alloc.dupe(u64, visited_inodes);
            defer alloc.free(next_inodes);

            c_self_owned = false;
            break :blk try replaySessionTreeFromParent(
                child_wal_path,
                c_self,
                io,
                alloc,
                active_blobs,
                repair_descendants,
                sessions_dir,
                tc.child_id,
                depth + 1,
                next_visited,
                next_inodes,
            );
        } else blk: {
            c_self_owned = false;
            break :blk .{
                .parent = c_self,
                .children = try alloc.alloc(ChildWalRecoveryReport, 0),
            };
        };
        defer c_tree.deinit(alloc);

        const c_replay = c_tree.parent;

        var rep: ChildWalRecoveryReport = .{
            .child_id = try alloc.dupe(u8, tc.child_id),
            .child_wal_path = child_wal_path,
            .call_id = try alloc.dupe(u8, tc.call_id),
            .host_op_id = tc.host_op_id,
            .parent_branch_generation = tc.parent_branch_generation,
            .parent_turn_id = tc.parent_turn_id,
            .parent_step_idx = tc.parent_step_idx,
            .parent_has_spawned = tc.parent_has_spawned,
            .parent_has_committed = tc.parent_has_committed,
            .parent_is_background_receipt = tc.parent_is_background_receipt,
            .parent_has_subagent_report = tc.parent_has_subagent_report,
            .role = if (tc.role.len > 0) try alloc.dupe(u8, tc.role) else &.{},
            .isolation = if (tc.isolation.len > 0) try alloc.dupe(u8, tc.isolation) else &.{},
            .child_cwd = if (tc.child_cwd.len > 0) try alloc.dupe(u8, tc.child_cwd) else &.{},
            .child_wal_health = c_replay.health,
            .child_generation = c_replay.summary.branch_generation,
            .child_turn_id = c_replay.summary.last_turn_id,
        };
        errdefer rep.deinit(alloc);
        if (c_tree.children.len > 0) {
            rep.nested_children = c_tree.children;
            c_tree.children = &.{};
        }

        if (c_replay.health == .halted_corrupt) {
            rep.child_status = .needs_reconciliation;
            rep.parent_wait_consumed = (tc.unpairedWaitCount() >= 1);
            try reports.append(alloc, rep);
            continue;
        }

        var has_turn_accepted = false;
        var last_acc_idx: ?usize = null;
        var last_turn_end_idx: ?usize = null;
        var step_count: u32 = 0;
        var turn_steps: u32 = 0;
        var last_assistant_text: []const u8 = "";
        var turn_assistant_text: []const u8 = "";
        defer if (last_assistant_text.len > 0) alloc.free(last_assistant_text);
        defer if (turn_assistant_text.len > 0) alloc.free(turn_assistant_text);
        var pending_bg_list: std.ArrayList(PendingBgCompletionReport) = .empty;
        errdefer {
            for (pending_bg_list.items) |*bg| bg.deinit(alloc);
            pending_bg_list.deinit(alloc);
        }

        for (c_replay.records, 0..) |crec, ci| {
            if (crec.kind == .session_meta and crec.payload_json.len > 2) {
                const mp = std.json.parseFromSlice(std.json.Value, alloc, crec.payload_json, .{ .ignore_unknown_fields = true }) catch null;
                if (mp) |p| {
                    defer p.deinit();
                    if (p.value == .object) {
                        const mo = p.value.object;
                        if (mo.get("isolation")) |iv| if (iv == .string) {
                            replaceOptionalDup(alloc, &rep.isolation, iv.string) catch {};
                        };
                        if (mo.get("config_ref")) |crv| {
                            extractConfigSnapshotFields(io, alloc, active_blobs, crv, &rep.isolation, &rep.child_cwd, &rep.role);
                        }
                        if (rep.objective.len == 0) {
                            if (mo.get("objective_ref")) |orv| {
                                if (parsePayloadRefFromJsonValue(alloc, orv) catch null) |oref| {
                                    var tmp_ref = oref;
                                    defer tmp_ref.deinit(alloc);
                                    if (readPayloadFromRef(io, alloc, active_blobs, &tmp_ref) catch null) |obj_bytes| {
                                        rep.objective = obj_bytes;
                                    }
                                }
                            }
                        }
                        if (rep.role.len == 0) {
                            if (mo.get("lineage")) |lv| if (lv == .object) {
                                if (lv.object.get("role")) |rv| if (rv == .string) {
                                    replaceOptionalDup(alloc, &rep.role, rv.string) catch {};
                                };
                            };
                        }
                    }
                }
            } else if (crec.kind == .turn_accepted or crec.kind == .input_applied) {
                has_turn_accepted = true;
                if (crec.kind == .turn_accepted) {
                    last_acc_idx = ci;
                    turn_steps = 0;
                    if (turn_assistant_text.len > 0) {
                        alloc.free(turn_assistant_text);
                        turn_assistant_text = "";
                    }
                }
                if (rep.objective.len == 0 and crec.kind == .turn_accepted and crec.payload_json.len > 2) {
                    if (parseJsonStringFieldAlloc(alloc, crec.payload_json, "prompt") catch null) |pstr| {
                        rep.objective = pstr;
                    }
                }
            } else if (crec.kind == .step_assistant) {
                step_count +|= 1;
                turn_steps +|= 1;
                if (crec.payload_json.len > 2) {
                    if (parseJsonStringFieldAlloc(alloc, crec.payload_json, "content") catch null) |cstr| {
                        if (last_assistant_text.len > 0) alloc.free(last_assistant_text);
                        last_assistant_text = cstr;
                        if (turn_assistant_text.len > 0) alloc.free(turn_assistant_text);
                        turn_assistant_text = try alloc.dupe(u8, cstr);
                    }
                }
            } else if (crec.kind == .turn_end and crec.branch_generation == c_replay.summary.branch_generation) {
                const collect_unconsumed = tc.parent_is_background_receipt or tc.parent_has_committed;
                if (collect_unconsumed and !tc.isTurnConsumed(crec.branch_generation, crec.turn_id)) {
                    var ex = try extractVerifiedTurnEndReport(io, alloc, active_blobs, crec.payload_json, turn_assistant_text);
                    const eff_status: ChildRecoveryStatus = if (!ex.verified_ok) .needs_reconciliation else ex.status;
                    try pending_bg_list.append(alloc, .{
                        .child_generation = crec.branch_generation,
                        .child_turn_id = crec.turn_id,
                        .child_status = eff_status,
                        .child_steps = turn_steps,
                        .verified_report_json = ex.report_json,
                        .verified_report_ref = ex.report_ref,
                    });
                    ex.report_json = &.{};
                    ex.report_ref = null;
                }
                turn_steps = 0;
                if (turn_assistant_text.len > 0) {
                    alloc.free(turn_assistant_text);
                    turn_assistant_text = "";
                }
            }
        }

        rep.child_steps = step_count;
        if (last_acc_idx) |acc_i| {
            const acc_rec = c_replay.records[acc_i];
            for (c_replay.records[acc_i + 1 ..], acc_i + 1..) |cand, ci| {
                if (cand.kind == .turn_accepted or cand.kind == .branch_fork or cand.kind == .branch_restore) break;
                if (cand.kind == .turn_end and cand.turn_id == acc_rec.turn_id and cand.branch_generation == acc_rec.branch_generation) {
                    last_turn_end_idx = ci;
                    break;
                }
            }
        }

        const is_worktree = std.mem.eql(u8, rep.isolation, "worktree");

        // Crash 1: Parent has tool_dispatched (no final commit) and child WAL missing or header-only (never accepted a turn).
        if (!tc.parent_has_committed and !tc.parent_is_background_receipt and (!has_turn_accepted or c_replay.records.len == 0)) {
            rep.child_status = .not_started;
            rep.needs_parent_not_started_backfill = true;
            try removeParentUnknownCallForBranch(alloc, &parent, tc.parent_branch_generation, tc.host_op_id, tc.call_id);
        } else if (c_replay.summary.unknown_calls.len > 0) {
            // Crash 2 (unclosed mutating/bash/external tool): outcome_unknown + needs_reconciliation + shared workspace write fence.
            rep.child_status = .needs_reconciliation;
            const unk_list = try alloc.alloc([]u8, c_replay.summary.unknown_calls.len);
            var copied_u: usize = 0;
            errdefer {
                for (unk_list[0..copied_u]) |u| alloc.free(u);
                alloc.free(unk_list);
            }
            for (c_replay.summary.unknown_calls, 0..) |u, ui| {
                unk_list[ui] = try alloc.dupe(u8, u);
                copied_u += 1;
            }
            rep.child_unknown_calls = unk_list;

            const meta_list = try alloc.alloc(PendingDispatchMeta, c_replay.unknown_meta.len);
            var copied_m: usize = 0;
            errdefer {
                for (meta_list[0..copied_m]) |m| alloc.free(m.call_id);
                alloc.free(meta_list);
            }
            for (c_replay.unknown_meta, 0..) |m, mi| {
                meta_list[mi] = .{
                    .branch_generation = m.branch_generation,
                    .turn_id = m.turn_id,
                    .step_idx = m.step_idx,
                    .call_id = try alloc.dupe(u8, m.call_id),
                    .host_op_id = m.host_op_id,
                };
                copied_m += 1;
            }
            rep.child_unknown_meta = meta_list;
            rep.shared_workspace_fence = !is_worktree;

            if (!tc.parent_has_committed and !tc.parent_is_background_receipt) {
                rep.needs_parent_commit_backfill = true;
                try removeParentUnknownCallForBranch(alloc, &parent, tc.parent_branch_generation, tc.host_op_id, tc.call_id);
            }
        } else if (last_turn_end_idx) |te_idx| {
            // Crash 3: Child already wrote C3 turn_end with SHA-256 verified report.
            const te_rec = c_replay.records[te_idx];
            var ex = try extractVerifiedTurnEndReport(io, alloc, active_blobs, te_rec.payload_json, last_assistant_text);
            if (!ex.verified_ok) {
                ex.deinit(alloc);
                rep.child_status = .needs_reconciliation;
            } else {
                rep.child_status = ex.status;
                rep.verified_report_json = ex.report_json;
                rep.verified_report_ref = ex.report_ref;
                ex.report_json = &.{};
                ex.report_ref = null;
                if ((!tc.parent_has_committed and !tc.parent_is_background_receipt) or
                    (tc.parent_is_background_receipt and !tc.parent_has_subagent_report))
                {
                    rep.needs_parent_commit_backfill = true;
                    try removeParentUnknownCallForBranch(alloc, &parent, tc.parent_branch_generation, tc.host_op_id, tc.call_id);
                }
            }
        } else if (has_turn_accepted) {
            // Crash 2 (safe step boundary): preserve completed steps & mark interrupted without auto-burning tokens.
            rep.child_status = .interrupted;
            rep.needs_child_interrupted_turn_end = true;
            if (!tc.parent_has_committed and !tc.parent_is_background_receipt) {
                rep.needs_parent_commit_backfill = true;
                try removeParentUnknownCallForBranch(alloc, &parent, tc.parent_branch_generation, tc.host_op_id, tc.call_id);
            }
        } else {
            rep.child_status = .not_started;
            if (!tc.parent_has_committed and !tc.parent_is_background_receipt) {
                rep.needs_parent_not_started_backfill = true;
                try removeParentUnknownCallForBranch(alloc, &parent, tc.parent_branch_generation, tc.host_op_id, tc.call_id);
            }
        }

        const track_completions = tc.parent_is_background_receipt or tc.parent_has_committed;
        if (track_completions and
            (rep.child_status == .needs_reconciliation or
                (tc.parent_is_background_receipt and rep.child_status == .not_started)) and
            !tc.isTurnConsumed(rep.child_generation, rep.child_turn_id))
        {
            var already_queued = false;
            for (pending_bg_list.items) |bg| {
                if (bg.child_generation == rep.child_generation and bg.child_turn_id == rep.child_turn_id) {
                    already_queued = true;
                    break;
                }
            }
            if (!already_queued) {
                const synth_json: []u8 = if (rep.child_status == .not_started)
                    try alloc.dupe(u8, "{\"status\":\"not_started\",\"interrupted\":true,\"message\":\"Subagent did not start before crash (not_started).\"}")
                else
                    &.{};
                errdefer if (synth_json.len > 0) alloc.free(synth_json);
                try pending_bg_list.append(alloc, .{
                    .child_generation = rep.child_generation,
                    .child_turn_id = rep.child_turn_id,
                    .child_status = rep.child_status,
                    .child_steps = rep.child_steps,
                    .verified_report_json = synth_json,
                });
            }
        }
        var unpaired_waits = tc.unpairedWaitCount();
        if (tc.parent_has_committed and !tc.parent_is_background_receipt and !tc.parent_has_fg_report) {
            unpaired_waits +|= 1;
        }
        while (unpaired_waits > 0 and pending_bg_list.items.len > 0) {
            var dropped = pending_bg_list.orderedRemove(0);
            dropped.deinit(alloc);
            unpaired_waits -= 1;
        }
        if (pending_bg_list.items.len > 0) {
            rep.unconsumed_bg_completions = try pending_bg_list.toOwnedSlice(alloc);
        } else {
            pending_bg_list.deinit(alloc);
        }
        rep.parent_wait_consumed = (rep.unconsumed_bg_completions.len == 0);

        try reports.append(alloc, rep);
    }

    return .{
        .parent = parent,
        .children = try reports.toOwnedSlice(alloc),
    };
}

const sessions_index_filename = "sessions_index.json";
const sessions_index_schema_ver: u32 = 1;

var wal_read_counter: std.atomic.Value(usize) = .init(0);

fn readWalFileAlloc(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(BlobStore.max_wal_scan_bytes +| 1));
    _ = wal_read_counter.fetchAdd(1, .monotonic);
    return bytes;
}

fn readOpenFileAlloc(io: std.Io, file: std.Io.File, alloc: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var rbuf: [16 * 1024]u8 = undefined;
    var r = file.reader(io, &rbuf);
    return r.interface.allocRemaining(alloc, .limited(max_bytes));
}

fn emptyVerifiedReplay(health: WalHealth) WalVerifiedReplay {
    return .{
        .health = health,
        .records = &.{},
        .summary = .{
            .committed_calls = &.{},
            .unknown_calls = &.{},
        },
        .unknown_meta = &.{},
    };
}

const SessionIndexEntry = struct {
    filename: []u8,
    inode: u64,
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,
    ever_accepted_turn: bool,
    active_turns: usize,
    title: []u8,
    updated_sec: i64,
    last_seq: u64,

    fn deinit(self: *SessionIndexEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.filename);
        alloc.free(self.title);
    }

    fn clone(self: *const SessionIndexEntry, alloc: std.mem.Allocator) !SessionIndexEntry {
        const fname = try alloc.dupe(u8, self.filename);
        errdefer alloc.free(fname);
        const title_dup = try alloc.dupe(u8, self.title);
        return .{
            .filename = fname,
            .inode = self.inode,
            .size = self.size,
            .mtime_ns = self.mtime_ns,
            .ctime_ns = self.ctime_ns,
            .ever_accepted_turn = self.ever_accepted_turn,
            .active_turns = self.active_turns,
            .title = title_dup,
            .updated_sec = self.updated_sec,
            .last_seq = self.last_seq,
        };
    }
};

const LoadedSessionsIndex = struct {
    map: std.StringHashMapUnmanaged(SessionIndexEntry) = .empty,
    had_file: bool = false,
    invalid_file: bool = false,

    fn deinit(self: *LoadedSessionsIndex, alloc: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            kv.value_ptr.deinit(alloc);
        }
        self.map.deinit(alloc);
    }
};

fn parseJsonU64Value(v: std.json.Value) ?u64 {
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn parseJsonI64Value(v: std.json.Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn parseJsonI96Value(v: std.json.Value) ?i96 {
    return switch (v) {
        .string => |s| std.fmt.parseInt(i96, s, 10) catch null,
        .integer => |n| n,
        else => null,
    };
}

fn loadSessionsIndex(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) LoadedSessionsIndex {
    var out: LoadedSessionsIndex = .{};
    const raw = dir.readFileAlloc(io, sessions_index_filename, alloc, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return out,
        else => {
            out.had_file = true;
            out.invalid_file = true;
            return out;
        },
    };
    defer alloc.free(raw);
    out.had_file = true;

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .ignore_unknown_fields = true }) catch {
        out.invalid_file = true;
        return out;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        out.invalid_file = true;
        return out;
    }
    const root = parsed.value.object;
    const sv = if (root.get("schema_ver")) |v| parseJsonU64Value(v) else null;
    if (sv == null or sv.? != sessions_index_schema_ver) {
        out.invalid_file = true;
        return out;
    }
    const entries_val = root.get("entries") orelse {
        out.invalid_file = true;
        return out;
    };
    if (entries_val != .array) {
        out.invalid_file = true;
        return out;
    }

    for (entries_val.array.items) |item| {
        if (item != .object) {
            out.invalid_file = true;
            continue;
        }
        const obj = item.object;
        const fname = if (obj.get("filename")) |v| switch (v) {
            .string => |s| if (s.len > 0) s else null,
            else => null,
        } else null;
        const inode = if (obj.get("inode")) |v| parseJsonU64Value(v) else null;
        const size = if (obj.get("size")) |v| parseJsonU64Value(v) else null;
        const mtime_ns = if (obj.get("mtime_ns")) |v| parseJsonI96Value(v) else null;
        const ctime_ns = if (obj.get("ctime_ns")) |v| parseJsonI96Value(v) else null;
        const ever_turn = if (obj.get("ever_accepted_turn")) |v| switch (v) {
            .bool => |b| b,
            else => null,
        } else null;
        const active_turns_u64 = if (obj.get("active_turns")) |v| parseJsonU64Value(v) else null;
        const title_str = if (obj.get("title")) |v| switch (v) {
            .string => |s| s,
            else => null,
        } else null;
        const updated_sec = if (obj.get("updated_sec")) |v| parseJsonI64Value(v) else null;
        const last_seq = if (obj.get("last_seq")) |v| parseJsonU64Value(v) else null;

        if (fname == null or inode == null or size == null or mtime_ns == null or ctime_ns == null or
            ever_turn == null or active_turns_u64 == null or title_str == null or updated_sec == null or last_seq == null)
        {
            out.invalid_file = true;
            continue;
        }
        if (out.map.contains(fname.?)) {
            out.invalid_file = true;
            continue;
        }

        const fname_dup = alloc.dupe(u8, fname.?) catch {
            out.invalid_file = true;
            continue;
        };
        const title_dup = alloc.dupe(u8, title_str.?) catch {
            alloc.free(fname_dup);
            out.invalid_file = true;
            continue;
        };
        out.map.put(alloc, fname_dup, .{
            .filename = fname_dup,
            .inode = inode.?,
            .size = size.?,
            .mtime_ns = mtime_ns.?,
            .ctime_ns = ctime_ns.?,
            .ever_accepted_turn = ever_turn.?,
            .active_turns = @intCast(active_turns_u64.?),
            .title = title_dup,
            .updated_sec = updated_sec.?,
            .last_seq = last_seq.?,
        }) catch {
            alloc.free(fname_dup);
            alloc.free(title_dup);
            out.invalid_file = true;
            continue;
        };
    }

    return out;
}

fn writeSessionsIndexAtomic(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    entries: []const SessionIndexEntry,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();

    try w.writer.print("{{\"schema_ver\":{d},\"entries\":[", .{sessions_index_schema_ver});
    for (entries, 0..) |ent, idx| {
        if (idx > 0) try w.writer.writeByte(',');
        try w.writer.writeAll("{\"filename\":");
        try writeJsonString(&w.writer, ent.filename);
        try w.writer.print(
            ",\"inode\":\"{d}\",\"size\":{d},\"mtime_ns\":\"{d}\",\"ctime_ns\":\"{d}\",\"ever_accepted_turn\":{},\"active_turns\":{d},\"title\":",
            .{ ent.inode, ent.size, ent.mtime_ns, ent.ctime_ns, ent.ever_accepted_turn, ent.active_turns },
        );
        try writeJsonString(&w.writer, ent.title);
        try w.writer.print(",\"updated_sec\":{d},\"last_seq\":{d}}}", .{ ent.updated_sec, ent.last_seq });
    }
    try w.writer.writeAll("]}\n");

    const pid: i32 = std.posix.system.getpid();
    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_val = std.mem.readInt(u32, &rand_bytes, .big);

    var tmp_buf: [64]u8 = undefined;
    const tmp_name = try std.fmt.bufPrint(&tmp_buf, ".sessions_index_{d}_{x:0>8}.tmp", .{ pid, rand_val });

    var file = try dir.createFile(io, tmp_name, .{ .exclusive = true });
    var cleanup_tmp = true;
    defer if (cleanup_tmp) dir.deleteFile(io, tmp_name) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, w.written());
    }
    try dir.rename(tmp_name, dir, sessions_index_filename, io);
    cleanup_tmp = false;
}

const ParsedSessionIndexMeta = struct {
    ever_accepted_turn: bool,
    active_turns: usize,
    title: []u8,
    updated_sec: i64,
    last_seq: u64,

    fn deinit(self: *ParsedSessionIndexMeta, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
    }
};

fn parseWalBytesForSessionIndex(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    id_slice: []const u8,
    mtime_ns: i96,
) !ParsedSessionIndexMeta {
    var recs: std.ArrayList(WalRecord) = .empty;
    defer {
        for (recs.items) |r| {
            alloc.free(r.call_id);
            alloc.free(r.payload_json);
        }
        recs.deinit(alloc);
    }

    var pos: usize = 0;
    var last_seq: u64 = 0;
    while (pos < bytes.len) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse break;
        const rec = try parseAndVerifyLine(alloc, bytes[pos..nl]);
        recs.append(alloc, rec) catch |err| {
            alloc.free(rec.call_id);
            alloc.free(rec.payload_json);
            return err;
        };
        last_seq = rec.seq;
        pos = nl + 1;
    }

    const active_idxs = try computeActiveWalRecordIndices(alloc, recs.items, std.math.maxInt(u64));
    defer alloc.free(active_idxs);

    var ever_accepted_turn = false;
    var is_child_session = false;
    var fallback_title: ?[]u8 = null;
    defer if (fallback_title) |ft| alloc.free(ft);
    for (recs.items) |rec| {
        if (rec.kind == .session_meta and parseSessionMetaIsChild(rec.payload_json)) {
            is_child_session = true;
        }
        // An acknowledged first prompt can be the only complete WAL record
        // after a crash. Make that session discoverable even at zero turns.
        if (rec.kind == .queue_change and !ever_accepted_turn) {
            if (std.json.parseFromSlice(struct {
                kind: []const u8 = "",
                text: ?[]const u8 = null,
                accepted: bool = true,
            }, alloc, rec.payload_json, .{ .ignore_unknown_fields = true })) |parsed| {
                defer parsed.deinit();
                if (parsed.value.accepted and
                    (std.mem.eql(u8, parsed.value.kind, "send") or std.mem.eql(u8, parsed.value.kind, "inject")))
                {
                    if (parsed.value.text) |text| {
                        ever_accepted_turn = true;
                        fallback_title = try alloc.dupe(u8, text);
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        if (rec.kind == .turn_accepted) {
            ever_accepted_turn = true;
            if (fallback_title == null) {
                fallback_title = try parseJsonStringFieldAlloc(alloc, rec.payload_json, "prompt");
            }
        }
    }
    if (is_child_session) {
        ever_accepted_turn = false;
    }

    var active_turns: usize = 0;
    var active_title: ?[]u8 = null;
    defer if (active_title) |at| alloc.free(at);
    for (active_idxs) |ridx| {
        const rec = recs.items[ridx];
        if (rec.kind == .turn_accepted) {
            active_turns += 1;
            if (active_title == null) {
                active_title = try parseJsonStringFieldAlloc(alloc, rec.payload_json, "prompt");
            }
        }
    }

    const raw_title: ?[]const u8 = active_title orelse fallback_title;
    const title_owned = truncateSingleLineTitle(alloc, raw_title orelse "(untitled)", 72) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const mtime_s: i64 = @intCast(@divFloor(mtime_ns, std.time.ns_per_s));
    const updated_sec: i64 = if (mtime_s > 0) mtime_s else parseUpdatedSecFromSessionId(id_slice);

    return .{
        .ever_accepted_turn = ever_accepted_turn,
        .active_turns = active_turns,
        .title = title_owned,
        .updated_sec = updated_sec,
        .last_seq = last_seq,
    };
}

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
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, payload_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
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
            .turn_accepted, .queue_steer, .step_assistant, .tool_committed, .compaction_checkpoint => {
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

    var host_op_id: [32]u8 = @splat('0');
    if (obj.get("host_op_id")) |hv| {
        if (hv == .string) {
            _ = copyHostOpIdLower(&host_op_id, hv.string);
        }
    }

    const payload_json = if (obj.get("payload")) |pv| blk: {
        if (isZeroHostOpId(host_op_id) and pv == .object) {
            if (pv.object.get("host_op_id")) |phv| {
                if (phv == .string) {
                    _ = copyHostOpIdLower(&host_op_id, phv.string);
                }
            }
        }
        break :blk try std.json.Stringify.valueAlloc(alloc, pv, .{});
    } else try alloc.dupe(u8, "{}");

    return .{
        .schema_ver = schema_ver,
        .seq = seq,
        .branch_generation = branch_gen,
        .kind = kind,
        .turn_id = turn_id,
        .step_idx = step_idx,
        .attempt_id = attempt_id,
        .call_id = call_id,
        .host_op_id = host_op_id,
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

test "WAL repair requires an existing file with a verified record before truncation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "unrelated.wal" });
    defer gpa.free(path);
    const reader = WalReader.init(path);
    try std.testing.expectError(error.FileNotFound, reader.replayVerified(io, gpa, .{ .repair_torn_tail = true }));
    try std.testing.expectError(error.FileNotFound, reader.replayVerified(io, gpa, .{ .require_existing = true }));
    try std.testing.expectError(error.FileNotFound, reader.auditHealthWithOptions(io, gpa, .{ .require_existing = true }));
    try std.testing.expectEqual(WalHealth.healthy, try reader.auditHealthReadOnly(io, gpa));

    for ([_][]const u8{ "plain text without a newline", "deadbeef|{\"seq\":", "bad crc\npartial" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "unrelated.wal", .data = text });
        try std.testing.expectEqual(WalHealth.halted_corrupt, try reader.auditHealthReadOnly(io, gpa));
        try std.testing.expectEqual(WalHealth.halted_corrupt, try reader.auditHealth(io, gpa));
        var replay = try reader.replayVerified(io, gpa, .{ .repair_torn_tail = true });
        defer replay.deinit(gpa);
        try std.testing.expectEqual(WalHealth.halted_corrupt, replay.health);
        const after = try tmp.dir.readFileAlloc(io, "unrelated.wal", gpa, .limited(128));
        defer gpa.free(after);
        try std.testing.expectEqualStrings(text, after);
    }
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

test "sessions_index.json warm hit=0 parses, 1-changed=1 parse, replacement/delete/corrupt/unwritable fallback, zero-turn rewound visibility" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "idx_sessions" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    // 1. Seed 3 WALs: active 2-turn, zero-turn rewound (must remain visible), and 0-turn empty (must stay hidden)
    const p_active = try std.fs.path.join(gpa, &.{ sdir, "s_1000_active.wal" });
    defer gpa.free(p_active);
    {
        var w = try WalWriter.openExclusive(io, p_active);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"alpha session\"}" },
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"second turn\"}" },
        });
    }

    const p_rewound = try std.fs.path.join(gpa, &.{ sdir, "s_2000_rewound.wal" });
    defer gpa.free(p_rewound);
    {
        var w = try WalWriter.openExclusive(io, p_rewound);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"rewound prompt\"}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .branch_fork, .turn_id = 0, .payload_json = "{\"from_turn\":0}" },
        });
    }

    const p_empty = try std.fs.path.join(gpa, &.{ sdir, "s_3000_empty.wal" });
    defer gpa.free(p_empty);
    {
        var w = try WalWriter.openExclusive(io, p_empty);
        w.deinit(io);
    }

    // Cold list parses all 3 WAL files and writes sessions_index.json
    const reads_before_cold = walReadCount();
    const cold = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, cold);
    const cold_reads = walReadCount() - reads_before_cold;
    try std.testing.expectEqual(@as(usize, 3), cold_reads);
    try std.testing.expectEqual(@as(usize, 2), cold.len);

    // Verify zero-turn rewound session is visible with turns=0 and fallback title
    var saw_rewound = false;
    var saw_active = false;
    for (cold) |s| {
        if (std.mem.eql(u8, s.id, "s_2000_rewound")) {
            saw_rewound = true;
            try std.testing.expectEqual(@as(usize, 0), s.turns);
            try std.testing.expectEqualStrings("rewound prompt", s.title);
        } else if (std.mem.eql(u8, s.id, "s_1000_active")) {
            saw_active = true;
            try std.testing.expectEqual(@as(usize, 2), s.turns);
            try std.testing.expectEqualStrings("alpha session", s.title);
        }
    }
    try std.testing.expect(saw_rewound and saw_active);

    // Warm list: 0 WAL reads!
    const reads_before_warm = walReadCount();
    const warm = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, warm);
    try std.testing.expectEqual(@as(usize, 0), walReadCount() - reads_before_warm);
    try std.testing.expectEqual(@as(usize, 2), warm.len);

    // 2. Append to 1 WAL -> exactly 1 WAL read on next list
    {
        var w = try WalWriter.open(io, p_active);
        defer w.deinit(io);
        w.next_seq = 3;
        _ = try w.appendFsync(io, gpa, .{ .seq = 0, .kind = .turn_accepted, .turn_id = 3, .payload_json = "{\"prompt\":\"third turn\"}" });
    }
    const reads_before_one = walReadCount();
    const after_one = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, after_one);
    try std.testing.expectEqual(@as(usize, 1), walReadCount() - reads_before_one);
    for (after_one) |s| {
        if (std.mem.eql(u8, s.id, "s_1000_active")) {
            try std.testing.expectEqual(@as(usize, 3), s.turns);
        }
    }

    // 3. Same-size file replacement (delete + recreate with identical byte length, new inode) -> detected and re-parsed
    const p_replace = try std.fs.path.join(gpa, &.{ sdir, "s_4000_repl.wal" });
    defer gpa.free(p_replace);
    {
        var w = try WalWriter.openExclusive(io, p_replace);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"AAAA\"}" });
    }
    const st_orig = try std.Io.Dir.cwd().statFile(io, p_replace, .{ .follow_symlinks = false });
    {
        const pre = try listSessionsInDir(io, gpa, sdir);
        defer freeSessionSummaries(gpa, pre);
    }
    // Atomic rename replacement with identical byte length ("BBBB" same len as "AAAA")
    const p_replace_tmp = try std.fs.path.join(gpa, &.{ sdir, ".tmp_repl_wal" });
    defer gpa.free(p_replace_tmp);
    {
        var w = try WalWriter.openExclusive(io, p_replace_tmp);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"BBBB\"}" });
    }
    try std.Io.Dir.cwd().rename(p_replace_tmp, std.Io.Dir.cwd(), p_replace, io);
    const st_repl = try std.Io.Dir.cwd().statFile(io, p_replace, .{ .follow_symlinks = false });
    try std.testing.expectEqual(st_orig.size, st_repl.size);

    const reads_before_repl = walReadCount();
    const after_repl = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, after_repl);
    try std.testing.expectEqual(@as(usize, 1), walReadCount() - reads_before_repl);
    var saw_bbbb = false;
    for (after_repl) |s| {
        if (std.mem.eql(u8, s.id, "s_4000_repl")) {
            try std.testing.expectEqualStrings("BBBB", s.title);
            saw_bbbb = true;
        }
    }
    try std.testing.expect(saw_bbbb);

    // 4. Delete a WAL -> pruned from results and index updated
    try std.Io.Dir.cwd().deleteFile(io, p_replace);
    const after_del = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, after_del);
    try std.testing.expectEqual(@as(usize, 2), after_del.len);

    // 5. Corrupt sessions_index.json -> silent fallback, full rebuild, next call warm=0 reads
    const idx_path = try std.fs.path.join(gpa, &.{ sdir, sessions_index_filename });
    defer gpa.free(idx_path);
    {
        var f = try std.Io.Dir.cwd().createFile(io, idx_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "{not valid json!!!");
    }
    const after_corrupt = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, after_corrupt);
    try std.testing.expectEqual(@as(usize, 2), after_corrupt.len);
    const reads_after_heal = walReadCount();
    const warm2 = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, warm2);
    try std.testing.expectEqual(@as(usize, 0), walReadCount() - reads_after_heal);

    // 6. Unwritable index path (sessions_index.json replaced with a directory so rename fails) -> silent fallback, no stray .tmp
    try std.Io.Dir.cwd().deleteFile(io, idx_path);
    try std.Io.Dir.cwd().createDirPath(io, idx_path);
    const after_unwritable = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, after_unwritable);
    try std.testing.expectEqual(@as(usize, 2), after_unwritable.len);
    var chk_dir = try std.Io.Dir.cwd().openDir(io, sdir, .{ .iterate = true });
    defer chk_dir.close(io);
    var chk_it = chk_dir.iterate();
    while (try chk_it.next(io)) |ent| {
        try std.testing.expect(!std.mem.endsWith(u8, ent.name, ".tmp"));
    }
}

test "replayVerified single-pass, non-regressing branch_generation, and cross-branch reused call_id metadata" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "reused_cid.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .branch_generation = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"branch 0\"}" },
            .{ .seq = 0, .branch_generation = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 2, .call_id = "call_reuse", .payload_json = "{}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .branch_fork, .turn_id = 0, .payload_json = "{\"from_turn\":0}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"branch 1\"}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .tool_dispatched, .turn_id = 2, .step_idx = 7, .call_id = "call_reuse", .payload_json = "{}" },
            .{ .seq = 0, .branch_generation = 1, .kind = .tool_committed, .turn_id = 2, .step_idx = 7, .call_id = "call_reuse", .payload_json = "{\"read_only\":false,\"name\":\"edit\",\"content\":\"ok\"}" },
        });
    }

    const r0 = walReadCount();
    var rep = try WalReader.init(wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), walReadCount() - r0);
    try std.testing.expectEqual(WalHealth.healthy, rep.health);
    try std.testing.expectEqual(@as(u32, 1), rep.summary.branch_generation);
    try std.testing.expectEqual(@as(usize, 1), rep.unknown_meta.len);
    // Must point to the UNCOMMITTED branch 0 dispatch (turn=1, step=2), NOT the committed branch 1 dispatch!
    try std.testing.expectEqual(@as(u32, 0), rep.unknown_meta[0].branch_generation);
    try std.testing.expectEqual(@as(u64, 1), rep.unknown_meta[0].turn_id);
    try std.testing.expectEqual(@as(u32, 2), rep.unknown_meta[0].step_idx);
    try std.testing.expectEqualStrings("call_reuse", rep.unknown_meta[0].call_id);

    // Appending reconciliation commit for branch 0 must NOT regress summary.branch_generation below 1
    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        w.next_seq = rep.summary.last_seq + 1;
        _ = try w.appendFsync(io, gpa, .{
            .seq = 0,
            .branch_generation = 0,
            .kind = .tool_committed,
            .turn_id = 1,
            .step_idx = 2,
            .call_id = "call_reuse",
            .payload_json = "{\"reconciled\":true,\"note\":\"verified\"}",
        });
    }

    var rep2 = try WalReader.init(wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), rep2.summary.unknown_calls.len);
    try std.testing.expectEqual(@as(usize, 0), rep2.unknown_meta.len);
    try std.testing.expectEqual(@as(u32, 1), rep2.summary.branch_generation);
}

test "WalRecordKind.outcome_unknown preserves unknown fence across replay until reconciled" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "mcp_unknown.wal" });
    defer gpa.free(wal_path);

    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "mcp_c1", .payload_json = "{}" },
            .{ .seq = 0, .kind = .outcome_unknown, .turn_id = 1, .step_idx = 0, .call_id = "mcp_c1", .payload_json = "{\"outcome\":\"unknown\",\"name\":\"mcp_call\"}" },
        });
    }

    var rep = try WalReader.init(wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep.deinit(gpa);
    try std.testing.expectEqual(WalHealth.healthy, rep.health);
    try std.testing.expectEqual(@as(usize, 1), rep.summary.unknown_calls.len);
    try std.testing.expectEqualStrings("mcp_c1", rep.summary.unknown_calls[0]);

    var sum = try WalReader.init(wal_path).summarizeReplay(io, gpa);
    defer sum.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), sum.unknown_calls.len);
    try std.testing.expectEqualStrings("mcp_c1", sum.unknown_calls[0]);

    {
        var w = try WalWriter.open(io, wal_path);
        defer w.deinit(io);
        w.next_seq = rep.summary.last_seq + 1;
        _ = try w.appendFsync(io, gpa, .{
            .seq = 0,
            .kind = .tool_committed,
            .turn_id = 1,
            .step_idx = 0,
            .call_id = "mcp_c1",
            .payload_json = "{\"reconciled\":true,\"note\":\"inspected\"}",
        });
    }

    var rep2 = try WalReader.init(wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep2.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), rep2.summary.unknown_calls.len);
}

test "v2 WAL record kinds preserve v1 compatibility, PayloadRef SHA-256, and subagents/ isolation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    const bdir = try std.fs.path.join(gpa, &.{ sdir, "blobs" });
    defer gpa.free(bdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    // 1. v1 WAL compatibility alongside v2 records
    const root_wal = try std.fs.path.join(gpa, &.{ sdir, "s_100_1_aaaa1111_1.wal" });
    defer gpa.free(root_wal);
    {
        var w = try WalWriter.openExclusive(io, root_wal);
        defer w.deinit(io);
        // Simulate v1 record (schema_ver=1, no branch_generation/call_id required) + v2 records
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 1, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"v1 root prompt\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "c1", .payload_json = "{\"host_op_id\":\"0123456789abcdef0123456789abcdef\",\"child_id\":\"child_a\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_report, .turn_id = 1, .step_idx = 0, .call_id = "c1", .payload_json = "{\"child_id\":\"child_a\",\"status\":\"completed\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .step_idx = 0, .payload_json = "{\"status\":\"completed\",\"report_sha256\":\"abcd\"}" },
        });
    }

    // 2. Child WAL under <sessions_dir>/subagents/<child_id>.wal with session_meta
    const child_wal = try formatChildWalPath(gpa, sdir, "child_a");
    defer gpa.free(child_wal);
    try std.testing.expect(isSubagentWalPath(child_wal));
    try std.testing.expect(!isSubagentWalPath(root_wal));
    {
        var cw = try WalWriter.openExclusive(io, child_wal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"is_child\":true,\"lineage\":{\"session_id\":\"child_a\",\"parent_session_id\":\"root\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .input_applied, .turn_id = 1, .payload_json = "{\"message_id\":\"m1\",\"mode\":\"initial\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"child objective\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
    }

    // 3. Even a misplaced child WAL directly inside sessions/ is excluded by session_meta check
    const misplaced_child = try std.fs.path.join(gpa, &.{ sdir, "s_101_1_bbbb2222_2.wal" });
    defer gpa.free(misplaced_child);
    {
        var mw = try WalWriter.openExclusive(io, misplaced_child);
        defer mw.deinit(io);
        _ = try mw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .turn_id = 0, .payload_json = "{\"is_child\":true}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"should never list\"}" },
        });
    }

    var rep = try WalReader.init(root_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep.deinit(gpa);
    try std.testing.expectEqual(WalHealth.healthy, rep.health);
    try std.testing.expectEqual(@as(usize, 4), rep.records.len);
    try std.testing.expectEqual(@as(u16, 1), rep.records[0].schema_ver);
    try std.testing.expectEqual(@as(u16, 2), rep.records[1].schema_ver);
    try std.testing.expectEqual(WalRecordKind.subagent_spawned, rep.records[1].kind);
    try std.testing.expectEqual(WalRecordKind.subagent_report, rep.records[2].kind);

    var crep = try WalReader.init(child_wal).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer crep.deinit(gpa);
    try std.testing.expectEqual(WalHealth.healthy, crep.health);
    try std.testing.expectEqual(WalRecordKind.session_meta, crep.records[0].kind);
    try std.testing.expectEqual(WalRecordKind.input_applied, crep.records[1].kind);
    try std.testing.expect(parseSessionMetaIsChild(crep.records[0].payload_json));

    // listSessionsInDir must ONLY return root_wal (never subagents/ and never misplaced child WAL)
    const listed = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, listed);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("s_100_1_aaaa1111_1", listed[0].id);

    const sub_dir = try std.fs.path.join(gpa, &.{ sdir, "subagents" });
    defer gpa.free(sub_dir);
    const listed_sub = try listSessionsInDir(io, gpa, sub_dir);
    defer freeSessionSummaries(gpa, listed_sub);
    try std.testing.expectEqual(@as(usize, 0), listed_sub.len);

    // 4. PayloadRef inline-vs-BlobStore + SHA-256 verification
    var bs = BlobStore.init(bdir);
    var small_ref = try storePayloadWithRef(io, gpa, &bs, "hello small", 4096, "text/plain");
    defer small_ref.deinit(gpa);
    try std.testing.expect(small_ref.blob_id == null);
    try std.testing.expect(!small_ref.truncated_inline);
    const small_read = try readPayloadFromRef(io, gpa, &bs, &small_ref);
    defer gpa.free(small_read);
    try std.testing.expectEqualStrings("hello small", small_read);

    const big_data = try gpa.alloc(u8, 6000);
    defer gpa.free(big_data);
    @memset(big_data, 'Z');
    var big_ref = try storePayloadWithRef(io, gpa, &bs, big_data, 4096, "application/json");
    defer big_ref.deinit(gpa);
    try std.testing.expect(big_ref.blob_id != null);
    try std.testing.expect(big_ref.truncated_inline);
    try std.testing.expectEqual(@as(usize, 4096), big_ref.inline_text.len);

    // Roundtrip JSON serialization + BlobStore read + SHA-256 verification
    var ref_w: std.Io.Writer.Allocating = .init(gpa);
    defer ref_w.deinit();
    try writePayloadRefJson(&ref_w.writer, &big_ref);
    const parsed_json = try std.json.parseFromSlice(std.json.Value, gpa, ref_w.written(), .{});
    defer parsed_json.deinit();
    var parsed_ref = (try parsePayloadRefFromJsonValue(gpa, parsed_json.value)).?;
    defer parsed_ref.deinit(gpa);
    const big_read = try readPayloadFromRef(io, gpa, &bs, &parsed_ref);
    defer gpa.free(big_read);
    try std.testing.expectEqualStrings(big_data, big_read);

    // Digest tampering must fail with BlobDigestMismatch
    parsed_ref.sha256[0] ^= 0xff;
    try std.testing.expectError(error.BlobDigestMismatch, readPayloadFromRef(io, gpa, &bs, &parsed_ref));
}

test "BUG-03: safe locked torn child WAL tail repair, lock contention, lineage/alias refusal, and depth-limit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);
    const sub_dir = try std.fs.path.join(gpa, &.{ sdir, "subagents" });
    defer gpa.free(sub_dir);
    try std.Io.Dir.cwd().createDirPath(io, sub_dir);

    const pwal = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_root.wal" });
    defer gpa.free(pwal);
    const cwal_torn = try formatChildWalPath(gpa, sdir, "child_torn");
    defer gpa.free(cwal_torn);
    const cwal_healthy = try formatChildWalPath(gpa, sdir, "child_healthy_locked");
    defer gpa.free(cwal_healthy);
    const gcwal_torn = try formatChildWalPath(gpa, sdir, "grandchild_torn");
    defer gpa.free(gcwal_torn);

    const op_torn = "11111111111111111111111111111111".*;
    const op_healthy = "22222222222222222222222222222222".*;
    const op_gc = "33333333333333333333333333333333".*;

    // Grandchild (nested depth=2) with torn tail
    var gc_valid_len: u64 = 0;
    {
        var gw = try WalWriter.openExclusive(io, gcwal_torn);
        defer gw.deinit(io);
        _ = try gw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"33333333333333333333333333333333\",\"lineage\":{\"session_id\":\"grandchild_torn\",\"parent_session_id\":\"child_torn\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"gc\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
        gc_valid_len = gw.offset;
        try gw.file.writePositionalAll(io, "deadbeef|{\"partial_gc\":", gw.offset);
    }

    // Child 1 with torn tail AND spawning grandchild
    var child_valid_len: u64 = 0;
    {
        var cw = try WalWriter.openExclusive(io, cwal_torn);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"11111111111111111111111111111111\",\"lineage\":{\"session_id\":\"child_torn\",\"parent_session_id\":\"s_bug03_root\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"c1\"}" },
            .{
                .schema_ver = 2,
                .seq = 0,
                .kind = .tool_dispatched,
                .turn_id = 1,
                .step_idx = 0,
                .call_id = "call_gc",
                .host_op_id = op_gc,
                .payload_json = "{\"child_id\":\"grandchild_torn\",\"mode\":\"foreground\"}",
            },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "call_gc", .host_op_id = op_gc, .payload_json = "{\"child_id\":\"grandchild_torn\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .call_id = "call_gc", .host_op_id = op_gc, .payload_json = "{\"read_only\":false,\"name\":\"task\",\"is_error\":false,\"content\":\"ok\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_report, .turn_id = 1, .step_idx = 0, .call_id = "call_gc", .host_op_id = op_gc, .payload_json = "{\"child_id\":\"grandchild_torn\",\"child_generation\":0,\"child_turn_id\":1}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
        });
        child_valid_len = cw.offset;
        try cw.file.writePositionalAll(io, "12345678|{\"partial_child\":", cw.offset);
    }

    // Child 2 healthy (will be locked during parent recovery to prove healthy children are NOT locked)
    {
        var hw = try WalWriter.openExclusive(io, cwal_healthy);
        defer hw.deinit(io);
        _ = try hw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"22222222222222222222222222222222\",\"lineage\":{\"session_id\":\"child_healthy_locked\",\"parent_session_id\":\"s_bug03_root\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"healthy\"}" },
        });
    }

    // Root WAL referencing both children + missing child (Crash-1)
    {
        var pw = try WalWriter.openExclusive(io, pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"root\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "c_torn", .host_op_id = op_torn, .payload_json = "{\"child_id\":\"child_torn\",\"mode\":\"foreground\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "c_torn", .host_op_id = op_torn, .payload_json = "{\"child_id\":\"child_torn\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "c_healthy", .host_op_id = op_healthy, .payload_json = "{\"child_id\":\"child_healthy_locked\",\"mode\":\"background\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "c_healthy", .host_op_id = op_healthy, .payload_json = "{\"child_id\":\"child_healthy_locked\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .call_id = "c_healthy", .host_op_id = op_healthy, .payload_json = "{\"read_only\":false,\"name\":\"task\",\"background_receipt\":true,\"is_error\":false}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "c_missing", .payload_json = "{\"child_id\":\"child_missing_c1\",\"mode\":\"foreground\"}" },
        });
    }

    // 1. Read-only inspection leaves both torn tails intact
    {
        var ro_tree = try WalReader.init(pwal).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = false });
        defer ro_tree.deinit(gpa);
        try std.testing.expectEqual(WalHealth.torn_tail, ro_tree.children[0].child_wal_health);
        try std.testing.expectEqual(WalHealth.torn_tail, ro_tree.children[0].nested_children[0].child_wal_health);
        try std.testing.expect((try std.Io.Dir.cwd().statFile(io, cwal_torn, .{})).size > child_valid_len);
        try std.testing.expect((try std.Io.Dir.cwd().statFile(io, gcwal_torn, .{})).size > gc_valid_len);
    }

    // 2. Contention: holding <child_torn>.wal.lock fails with SessionLocked and leaves child_torn untouched
    const torn_lock_path = try gpa.print("{s}.lock", .{cwal_torn});
    defer gpa.free(torn_lock_path);
    const healthy_lock_path = try gpa.print("{s}.lock", .{cwal_healthy});
    defer gpa.free(healthy_lock_path);

    {
        var fg_torn = try FlockGuard.acquire(io, torn_lock_path);
        defer fg_torn.release();
        try std.testing.expectError(
            error.SessionLocked,
            WalReader.init(pwal).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = true, .root_session_only = true }),
        );
        try std.testing.expect((try std.Io.Dir.cwd().statFile(io, cwal_torn, .{})).size > child_valid_len);
    }

    // 3. After releasing torn child lock (while healthy child remains locked!), recovery succeeds,
    //    repairs both torn child & torn grandchild, preserves Crash-1 missing child, and releases child locks.
    {
        var fg_healthy = try FlockGuard.acquire(io, healthy_lock_path);
        defer fg_healthy.release();

        var tree = try WalReader.init(pwal).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = true, .root_session_only = true });
        defer tree.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 3), tree.children.len);
        try std.testing.expectEqual(WalHealth.recovered_torn_tail, tree.children[0].child_wal_health);
        try std.testing.expectEqual(WalHealth.recovered_torn_tail, tree.children[0].nested_children[0].child_wal_health);
        try std.testing.expectEqual(ChildRecoveryStatus.completed, tree.children[0].child_status);
        try std.testing.expectEqual(ChildRecoveryStatus.not_started, tree.children[2].child_status);
        try std.testing.expectEqual(child_valid_len, (try std.Io.Dir.cwd().statFile(io, cwal_torn, .{})).size);
        try std.testing.expectEqual(gc_valid_len, (try std.Io.Dir.cwd().statFile(io, gcwal_torn, .{})).size);

        // Child locks were released immediately after repair
        var reacquire = try FlockGuard.acquire(io, torn_lock_path);
        reacquire.release();
    }

    // 4. Repeated resume sees healthy WALs
    {
        var tree2 = try WalReader.init(pwal).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = true, .root_session_only = true });
        defer tree2.deinit(gpa);
        try std.testing.expectEqual(WalHealth.healthy, tree2.children[0].child_wal_health);
        try std.testing.expectEqual(WalHealth.healthy, tree2.children[0].nested_children[0].child_wal_health);
    }

    // 5. Reject symlink alias and wrong-lineage torn child before any truncation
    const pwal_bad = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_bad.wal" });
    defer gpa.free(pwal_bad);
    const outside_wal = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "outside_torn.wal" });
    defer gpa.free(outside_wal);
    var outside_len: u64 = 0;
    {
        var ow = try WalWriter.openExclusive(io, outside_wal);
        defer ow.deinit(io);
        _ = try ow.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"lineage\":{\"session_id\":\"alias_child\",\"parent_session_id\":\"s_bug03_bad\"}}" },
        });
        try ow.file.writePositionalAll(io, "99999999|{\"partial\":", ow.offset);
        outside_len = (try std.Io.Dir.cwd().statFile(io, outside_wal, .{})).size;
    }
    const cwal_alias = try formatChildWalPath(gpa, sdir, "alias_child");
    defer gpa.free(cwal_alias);
    const outside_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, outside_wal, gpa);
    defer gpa.free(outside_abs);
    var sub_d = try std.Io.Dir.cwd().openDir(io, sub_dir, .{});
    defer sub_d.close(io);
    try sub_d.symLink(io, outside_abs, "alias_child.wal", .{});

    {
        var bw = try WalWriter.openExclusive(io, pwal_bad);
        defer bw.deinit(io);
        _ = try bw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"bad\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "c_al", .payload_json = "{\"child_id\":\"alias_child\",\"mode\":\"foreground\"}" },
        });
    }
    // Symlink target must remain untouched
    {
        var ro_bad = try WalReader.init(pwal_bad).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = false });
        defer ro_bad.deinit(gpa);
        try std.testing.expectEqual(ChildRecoveryStatus.needs_reconciliation, ro_bad.children[0].child_status);
        try std.testing.expectEqual(outside_len, (try std.Io.Dir.cwd().statFile(io, outside_wal, .{})).size);
    }

    // Wrong parent lineage must refuse repair
    const pwal_lin = try std.fs.path.join(gpa, &.{ sdir, "s_bug03_lin.wal" });
    defer gpa.free(pwal_lin);
    const cwal_wrong_lin = try formatChildWalPath(gpa, sdir, "wrong_lin");
    defer gpa.free(cwal_wrong_lin);
    var wrong_lin_len: u64 = 0;
    {
        var cw = try WalWriter.openExclusive(io, cwal_wrong_lin);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"lineage\":{\"session_id\":\"wrong_lin\",\"parent_session_id\":\"other_parent\"}}" },
        });
        try cw.file.writePositionalAll(io, "11111111|{\"partial\":", cw.offset);
        wrong_lin_len = (try std.Io.Dir.cwd().statFile(io, cwal_wrong_lin, .{})).size;
    }
    {
        var lw = try WalWriter.openExclusive(io, pwal_lin);
        defer lw.deinit(io);
        _ = try lw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"lin\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "c_wl", .payload_json = "{\"child_id\":\"wrong_lin\",\"mode\":\"foreground\"}" },
        });
    }
    try std.testing.expectError(
        error.InvalidChildLineage,
        WalReader.init(pwal_lin).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = true }),
    );
    try std.testing.expectEqual(wrong_lin_len, (try std.Io.Dir.cwd().statFile(io, cwal_wrong_lin, .{})).size);
}

test "BUG-04: exact N-1, N, N+1 boundaries for 64 MiB BlobStore and 128 MiB WAL reads" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const bdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(bdir);
    try std.Io.Dir.cwd().createDirPath(io, bdir);
    var bdir_handle = try std.Io.Dir.cwd().openDir(io, bdir, .{});
    defer bdir_handle.close(io);

    const chunk = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(chunk);
    @memset(chunk, 'B');

    const writeSizedFile = struct {
        fn run(io_arg: std.Io, dir: std.Io.Dir, name: []const u8, total: usize, fill: []const u8) !void {
            var f = try dir.createFile(io_arg, name, .{ .truncate = true });
            defer f.close(io_arg);
            var off: usize = 0;
            while (off < total) {
                const n = @min(fill.len, total - off);
                try f.writePositionalAll(io_arg, fill[0..n], off);
                off += n;
            }
        }
    }.run;

    const bs = BlobStore.init(bdir);
    const blob_max = BlobStore.max_immutable_blob_bytes;
    try writeSizedFile(io, bdir_handle, "blob_1.dat", blob_max - 1, chunk);
    try writeSizedFile(io, bdir_handle, "blob_2.dat", blob_max, chunk);
    try writeSizedFile(io, bdir_handle, "blob_3.dat", blob_max + 1, chunk);

    {
        const b1 = try bs.readImmutable(io, gpa, 1);
        defer gpa.free(b1);
        try std.testing.expectEqual(blob_max - 1, b1.len);
    }
    {
        const b2 = try bs.readImmutable(io, gpa, 2);
        defer gpa.free(b2);
        try std.testing.expectEqual(blob_max, b2.len);
    }
    try std.testing.expectError(error.StreamTooLong, bs.readImmutable(io, gpa, 3));

    const wal_max = BlobStore.max_wal_scan_bytes;
    const w1_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wal_minus1.wal" });
    defer gpa.free(w1_path);
    const w2_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wal_exact.wal" });
    defer gpa.free(w2_path);
    const w3_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "wal_plus1.wal" });
    defer gpa.free(w3_path);

    var root_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer root_dir.close(io);
    try writeSizedFile(io, root_dir, w1_path, wal_max - 1, chunk);
    try writeSizedFile(io, root_dir, w2_path, wal_max, chunk);
    try writeSizedFile(io, root_dir, w3_path, wal_max + 1, chunk);

    {
        const r1 = try readWalFileAlloc(io, gpa, w1_path);
        defer gpa.free(r1);
        try std.testing.expectEqual(wal_max - 1, r1.len);
    }
    {
        const r2 = try readWalFileAlloc(io, gpa, w2_path);
        defer gpa.free(r2);
        try std.testing.expectEqual(wal_max, r2.len);
    }
    try std.testing.expectError(error.StreamTooLong, WalReader.init(w3_path).replayVerified(io, gpa, .{ .repair_torn_tail = false }));
}

test "D-2: durable host_op_id disambiguates reused call_ids and lossless JSON PayloadRef avoids slicing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "d2.wal" });
    defer gpa.free(wal_path);
    const bdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(bdir);

    const op_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const op_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    {
        var w = try WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"d2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "dup_call", .host_op_id = op_a, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "dup_call", .host_op_id = op_b, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .call_id = "dup_call", .host_op_id = op_a, .payload_json = "{\"read_only\":false,\"name\":\"write\"}" },
        });
    }

    var rep = try WalReader.init(wal_path).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), rep.unknown_meta.len);
    try std.testing.expectEqualSlices(u8, &op_b, &rep.unknown_meta[0].host_op_id);
    try std.testing.expectEqualStrings("dup_call", rep.unknown_meta[0].call_id);

    var sum = try WalReader.init(wal_path).summarizeReplay(io, gpa);
    defer sum.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), sum.unknown_calls.len);
    try std.testing.expectEqualStrings("dup_call", sum.unknown_calls[0]);

    // Unresolved batch with two reused call_ids keeps both in unknown_meta and rejects call-only ambiguity
    const wal_ambig = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "d2_ambig.wal" });
    defer gpa.free(wal_ambig);
    {
        var w = try WalWriter.openExclusive(io, wal_ambig);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "dup_call", .host_op_id = op_a, .payload_json = "{}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "dup_call", .host_op_id = op_b, .payload_json = "{}" },
        });
    }
    var rep_ambig = try WalReader.init(wal_ambig).replayVerified(io, gpa, .{ .repair_torn_tail = false });
    defer rep_ambig.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), rep_ambig.unknown_meta.len);
    try std.testing.expectEqual(DispatchMatchResult.ambiguous, matchPendingDispatch(rep_ambig.unknown_meta, null, "dup_call"));
    try std.testing.expectEqual(DispatchMatchResult{ .matched = 0 }, matchPendingDispatch(rep_ambig.unknown_meta, op_a, "dup_call"));
    try std.testing.expectEqual(DispatchMatchResult{ .matched = 1 }, matchPendingDispatch(rep_ambig.unknown_meta, op_b, "dup_call"));

    // Lossless JSON PayloadRef: 9,500-byte valid tool_calls_json stored in BlobStore (never sliced)
    var bs = BlobStore.init(bdir);
    var big_json_w: std.Io.Writer.Allocating = .init(gpa);
    defer big_json_w.deinit();
    try big_json_w.writer.writeAll("[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"");
    var pad: usize = 0;
    while (pad < 9500) : (pad += 1) try big_json_w.writer.writeByte('x');
    try big_json_w.writer.writeAll("\"}}]");
    const big_json = big_json_w.written();

    try std.testing.expectError(error.BlobStoreUnavailable, storeJsonPayloadWithRef(io, gpa, null, big_json, default_inline_payload_cap));
    try std.testing.expectError(error.InvalidJsonPayload, storeJsonPayloadWithRef(io, gpa, &bs, "{\"broken\":", default_inline_payload_cap));

    var ref = try storeJsonPayloadWithRef(io, gpa, &bs, big_json, default_inline_payload_cap);
    defer ref.deinit(gpa);
    try std.testing.expect(ref.blob_id != null);
    try std.testing.expect(!ref.truncated_inline);
    try std.testing.expectEqual(@as(usize, 0), ref.inline_text.len);

    const restored = try readJsonPayloadFromRef(io, gpa, &bs, &ref);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings(big_json, restored);

    ref.truncated_inline = true;
    ref.blob_id = null;
    try std.testing.expectError(error.PayloadTruncated, readPayloadExactFromRef(io, gpa, &bs, &ref));

    // Foreground child reused via send_input: wait_agent subagent_report carries spawn host_op_id;
    // it MUST pair the wait call so unconsumed turn 3 is not dropped during recovery.
    const fg_sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "fg_reuse_sessions" });
    defer gpa.free(fg_sdir);
    try std.Io.Dir.cwd().createDirPath(io, fg_sdir);
    const fg_pwal = try std.fs.path.join(gpa, &.{ fg_sdir, "s_fg_reuse.wal" });
    defer gpa.free(fg_pwal);
    const fg_cwal = try formatChildWalPath(gpa, fg_sdir, "child_fg_reuse");
    defer gpa.free(fg_cwal);
    const op_spawn = "cccccccccccccccccccccccccccccccc".*;
    {
        var cw = try WalWriter.openExclusive(io, fg_cwal);
        defer cw.deinit(io);
        _ = try cw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .session_meta, .payload_json = "{\"is_child\":true,\"host_op_id\":\"cccccccccccccccccccccccccccccccc\",\"lineage\":{\"session_id\":\"child_fg_reuse\",\"parent_session_id\":\"s_fg_reuse\"}}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"t1\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 1, .payload_json = "{\"status\":\"completed\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 2, .payload_json = "{\"prompt\":\"t2\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 2, .payload_json = "{\"status\":\"completed\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 3, .payload_json = "{\"prompt\":\"t3\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_end, .turn_id = 3, .payload_json = "{\"status\":\"completed\"}" },
        });
    }
    {
        var pw = try WalWriter.openExclusive(io, fg_pwal);
        defer pw.deinit(io);
        _ = try pw.appendBatchFsync(io, gpa, &.{
            .{ .schema_ver = 2, .seq = 0, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"spawn fg\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_dispatched, .turn_id = 1, .step_idx = 0, .call_id = "call_fg_1", .host_op_id = op_spawn, .payload_json = "{\"child_id\":\"child_fg_reuse\",\"mode\":\"foreground\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_spawned, .turn_id = 1, .step_idx = 0, .call_id = "call_fg_1", .host_op_id = op_spawn, .payload_json = "{\"child_id\":\"child_fg_reuse\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 1, .step_idx = 0, .call_id = "call_fg_1", .host_op_id = op_spawn, .payload_json = "{\"read_only\":false,\"name\":\"task\",\"is_error\":false}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_report, .turn_id = 1, .step_idx = 0, .call_id = "call_fg_1", .host_op_id = op_spawn, .payload_json = "{\"child_id\":\"child_fg_reuse\",\"child_generation\":0,\"child_turn_id\":1}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .tool_committed, .turn_id = 2, .step_idx = 0, .call_id = "call_wait_2", .payload_json = "{\"read_only\":true,\"name\":\"wait_agent\",\"content\":\"{\\\"child_session_id\\\":\\\"child_fg_reuse\\\"}\"}" },
            .{ .schema_ver = 2, .seq = 0, .kind = .subagent_report, .turn_id = 2, .step_idx = 0, .call_id = "call_wait_2", .host_op_id = op_spawn, .payload_json = "{\"child_id\":\"child_fg_reuse\",\"child_generation\":0,\"child_turn_id\":2}" },
        });
    }
    var fg_tree = try WalReader.init(fg_pwal).replaySessionTreeVerified(io, gpa, null, .{ .repair_torn_tail = false });
    defer fg_tree.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), fg_tree.children.len);
    try std.testing.expectEqual(@as(usize, 1), fg_tree.children[0].unconsumed_bg_completions.len);
    try std.testing.expectEqual(@as(u64, 3), fg_tree.children[0].unconsumed_bg_completions[0].child_turn_id);
}

test "listSessionsInDir excludes brand-new session with only rejected if_active queue_change" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const rej_wal = try std.fs.path.join(gpa, &.{ sdir, "s_rejected_only.wal" });
    defer gpa.free(rej_wal);
    {
        var w = try WalWriter.openExclusive(io, rej_wal);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{.{
            .schema_ver = 2,
            .seq = 0,
            .kind = .queue_change,
            .payload_json = "{\"kind\":\"inject\",\"op\":\"op1\",\"mode\":\"steer\",\"text\":\"stale steer\",\"if_active\":true,\"accepted\":false}",
        }});
    }

    const items = try listSessionsInDir(io, gpa, sdir);
    defer freeSessionSummaries(gpa, items);
    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "parseWalBytesForSessionIndex propagates OutOfMemory on queue_change parsing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "oom_idx" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);
    const wal_path = try std.fs.path.join(gpa, &.{ sdir, "s_send_oom.wal" });
    defer gpa.free(wal_path);
    {
        var w = try WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendBatchFsync(io, gpa, &.{.{
            .schema_ver = 2,
            .seq = 0,
            .kind = .queue_change,
            .payload_json = "{\"kind\":\"send\",\"op\":\"op1\",\"text\":\"first prompt\"}",
        }});
    }
    const wal_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(64 * 1024));
    defer gpa.free(wal_bytes);

    var saw_oom = false;
    var succeeded = false;
    for (0..32) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        const res = parseWalBytesForSessionIndex(failing.allocator(), wal_bytes, "s_send_oom", 100);
        if (res) |*summary| {
            var s = summary.*;
            s.deinit(failing.allocator());
            try std.testing.expect(s.ever_accepted_turn);
            succeeded = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom and succeeded);

    // Confirm listSessionsInDir also propagates OOM instead of writing ever_accepted_turn=false to cache.
    var list_oom = false;
    for (0..32) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        const res = listSessionsInDir(io, failing.allocator(), sdir);
        if (res) |found| {
            freeSessionSummaries(failing.allocator(), found);
            try std.testing.expectEqual(@as(usize, 1), found.len);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            list_oom = true;
        }
    }
    try std.testing.expect(list_oom);
}
