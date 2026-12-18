//! mem.zig — 纯 RAM 五级分层分配器、1MB 只追加段存储与固定环形缓冲。
//! 边界：只管理 RAM（L0–L4），严禁包含任何磁盘、WAL 或 flock I/O，不知晓业务或协议语义。
//! 内存：L0 进程级，L1 段表使用 L0 且段地址永不移动；L2/L3 堆固定 Arena + retain_with_limit；L4 固定数组零分配。

const std = @import("std");
const builtin = @import("builtin");

// ════════════════ § 1 公共 API ════════════════

pub const Allocators = struct {
    l0: std.mem.Allocator,

    pub fn init(backing: std.mem.Allocator) Allocators {
        return .{ .l0 = backing };
    }

    /// 堆固定 ArenaAllocator：严禁在取 `.allocator()` 后搬迁宿主指针。
    pub fn createPinnedArena(self: *const Allocators) !*std.heap.ArenaAllocator {
        const ptr = try self.l0.create(std.heap.ArenaAllocator);
        ptr.* = .init(self.l0);
        return ptr;
    }

    pub fn destroyPinnedArena(self: *const Allocators, arena: *std.heap.ArenaAllocator) void {
        arena.deinit();
        self.l0.destroy(arena);
    }
};

pub const Segment = struct {
    buf: []u8,
    len: usize, // 显式记录已封口有效长度，发送路径绝不越过 len 读取未初始化字节
};

pub const SegmentStore = struct {
    pub const default_segment_bytes: usize = 1024 * 1024;

    /// Offsets in the serialized history where the transport inserts private
    /// immutable attachments. Binary content never lives in L1.
    pub const Attachment = struct { id: u64, sha256: [32]u8, size: usize };
    pub const Insertion = struct { offset: usize, attachment: Attachment };
    insertions: std.ArrayList(Insertion) = .empty,
    segs: std.ArrayList(Segment) = .empty,
    total_bytes: usize = 0,

    pub fn init() SegmentStore {
        return .{};
    }

    pub fn deinit(self: *SegmentStore, l0: std.mem.Allocator) void {
        for (self.segs.items) |seg| {
            l0.free(seg.buf);
        }
        self.insertions.deinit(l0);
        self.segs.deinit(l0);
        self.total_bytes = 0;
    }

    /// 追加定稿字节并返回 immutable_shared 切片；在未整体释放/压缩前地址永不移动。
    pub fn append(self: *SegmentStore, l0: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        if (bytes.len == 0) return "";
        if (self.segs.items.len > 0) {
            const last = &self.segs.items[self.segs.items.len - 1];
            if (last.len + bytes.len <= last.buf.len) {
                const start = last.len;
                @memcpy(last.buf[start .. start + bytes.len], bytes);
                last.len += bytes.len;
                self.total_bytes += bytes.len;
                return last.buf[start..last.len];
            }
        }
        const cap = @max(default_segment_bytes, bytes.len);
        const buf = try l0.alloc(u8, cap);
        errdefer l0.free(buf);
        @memcpy(buf[0..bytes.len], bytes);
        try self.segs.append(l0, .{ .buf = buf, .len = bytes.len });
        self.total_bytes += bytes.len;
        return buf[0..bytes.len];
    }

    pub fn fillIovecs(self: *const SegmentStore, out: []std.posix.iovec_const) usize {
        const count = @min(out.len, self.segs.items.len);
        for (0..count) |i| {
            const seg = self.segs.items[i];
            out[i] = .{
                .base = seg.buf.ptr,
                .len = seg.len,
            };
        }
        return count;
    }
};

pub fn RingBuffer(comptime N: usize) type {
    comptime {
        if (N == 0) @compileError("RingBuffer capacity must be > 0");
    }
    return struct {
        const Self = @This();

        items: [N]u8 = undefined,
        head: usize = 0,
        len: usize = 0,
        generation: u64 = 0,

        pub fn capacity(_: *const Self) usize {
            return N;
        }

        pub fn push(self: *Self, byte: u8) bool {
            if (self.len == N) return false;
            const tail = (self.head + self.len) % N;
            self.items[tail] = byte;
            self.len += 1;
            return true;
        }

        pub fn pop(self: *Self) ?u8 {
            if (self.len == 0) return null;
            const b = self.items[self.head];
            self.head = (self.head + 1) % N;
            self.len -= 1;
            return b;
        }

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.len = 0;
            self.generation +%= 1;
        }
    };
}

pub const BoundedOutput = struct {
    pub const preview_cap: usize = 32 * 1024;

    head_buf: [preview_cap]u8 = undefined,
    head_len: usize = 0,
    tail_buf: [preview_cap]u8 = undefined,
    tail_start: usize = 0,
    tail_len: usize = 0,
    total_bytes: usize = 0,
    truncated: bool = false,

    pub fn init() BoundedOutput {
        return .{};
    }

    pub fn append(self: *BoundedOutput, data: []const u8) void {
        if (data.len == 0) return;
        self.total_bytes += data.len;
        if (self.head_len < preview_cap) {
            const avail = preview_cap - self.head_len;
            const n = @min(avail, data.len);
            @memcpy(self.head_buf[self.head_len .. self.head_len + n], data[0..n]);
            self.head_len += n;
            if (data.len > n) {
                self.truncated = true;
                self.pushTail(data[n..]);
            }
            return;
        }
        self.truncated = true;
        self.pushTail(data);
    }

    fn pushTail(self: *BoundedOutput, data: []const u8) void {
        if (data.len >= preview_cap) {
            const src = data[data.len - preview_cap ..];
            @memcpy(self.tail_buf[0..preview_cap], src);
            self.tail_start = 0;
            self.tail_len = preview_cap;
            return;
        }
        for (data) |b| {
            if (self.tail_len < preview_cap) {
                const idx = (self.tail_start + self.tail_len) % preview_cap;
                self.tail_buf[idx] = b;
                self.tail_len += 1;
            } else {
                self.tail_buf[self.tail_start] = b;
                self.tail_start = (self.tail_start + 1) % preview_cap;
            }
        }
    }

    pub fn headSlice(self: *const BoundedOutput) []const u8 {
        return self.head_buf[0..self.head_len];
    }

    pub fn copyTail(self: *const BoundedOutput, out: []u8) usize {
        const n = @min(out.len, self.tail_len);
        const skip = self.tail_len - n;
        for (0..n) |i| {
            out[i] = self.tail_buf[(self.tail_start + skip + i) % preview_cap];
        }
        return n;
    }

    /// 构造 L3 截断尾注（owned_transfer）
    pub fn writeSpillSummary(self: *const BoundedOutput, alloc: std.mem.Allocator, blob_id: ?u64) ![]u8 {
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll(self.headSlice());
        if (self.truncated) {
            var tail_buf: [preview_cap]u8 = undefined;
            const tn = self.copyTail(&tail_buf);
            if (tn > 0) {
                try w.writer.writeAll("\n... [truncated middle] ...\n");
                try w.writer.writeAll(tail_buf[0..tn]);
            }
            if (blob_id) |bid| {
                try w.writer.print("\n[Output truncated: full log ({d} bytes) at blob_{d}.dat]", .{ self.total_bytes, bid });
            } else {
                try w.writer.print("\n[Output truncated: total {d} bytes]", .{self.total_bytes});
            }
        }
        return w.toOwnedSlice();
    }
};

pub const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_calls: usize = 0,
    resize_calls: usize = 0,
    remap_calls: usize = 0,
    free_calls: usize = 0,
    bytes_allocated: usize = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,

    pub fn init(backing: std.mem.Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    pub fn resetCounts(self: *CountingAllocator) void {
        @atomicStore(usize, &self.alloc_calls, 0, .release);
        @atomicStore(usize, &self.resize_calls, 0, .release);
        @atomicStore(usize, &self.remap_calls, 0, .release);
        @atomicStore(usize, &self.free_calls, 0, .release);
        @atomicStore(usize, &self.bytes_allocated, 0, .release);
        const cur_live = @atomicLoad(usize, &self.live_bytes, .acquire);
        @atomicStore(usize, &self.peak_live_bytes, cur_live, .release);
    }

    pub fn resetPeak(self: *CountingAllocator) void {
        const cur_live = @atomicLoad(usize, &self.live_bytes, .acquire);
        @atomicStore(usize, &self.peak_live_bytes, cur_live, .release);
    }

    fn updatePeak(self: *CountingAllocator, candidate: usize) void {
        var cur = @atomicLoad(usize, &self.peak_live_bytes, .monotonic);
        while (candidate > cur) {
            cur = @cmpxchgWeak(usize, &self.peak_live_bytes, cur, candidate, .acq_rel, .monotonic) orelse break;
        }
    }

    fn addLive(self: *CountingAllocator, delta: usize) void {
        const prev = @atomicRmw(usize, &self.live_bytes, .Add, delta, .acq_rel);
        self.updatePeak(prev +| delta);
    }

    fn subLive(self: *CountingAllocator, delta: usize) void {
        var cur = @atomicLoad(usize, &self.live_bytes, .monotonic);
        while (cur > 0) {
            const next = cur -| delta;
            cur = @cmpxchgWeak(usize, &self.live_bytes, cur, next, .acq_rel, .monotonic) orelse break;
        }
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = @atomicRmw(usize, &self.alloc_calls, .Add, 1, .monotonic);
        _ = @atomicRmw(usize, &self.bytes_allocated, .Add, len, .monotonic);
        self.addLive(len);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.backing.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            _ = @atomicRmw(usize, &self.resize_calls, .Add, 1, .monotonic);
            if (new_len >= memory.len) {
                const delta = new_len - memory.len;
                _ = @atomicRmw(usize, &self.bytes_allocated, .Add, delta, .monotonic);
                self.addLive(delta);
            } else {
                self.subLive(memory.len - new_len);
            }
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        _ = @atomicRmw(usize, &self.remap_calls, .Add, 1, .monotonic);
        if (new_len >= memory.len) {
            const delta = new_len - memory.len;
            _ = @atomicRmw(usize, &self.bytes_allocated, .Add, delta, .monotonic);
            self.addLive(delta);
        } else {
            self.subLive(memory.len - new_len);
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        _ = @atomicRmw(usize, &self.free_calls, .Add, 1, .monotonic);
        self.subLive(memory.len);
    }
};

pub const TracePriority = enum {
    critical,
    ui,
};

pub const TracePopped = struct {
    /// `borrowed_in_cb`: aliases caller's `inline_out` when `overflow_owned == null`,
    /// or `overflow_owned` until `deinit()` is called.
    slice: []const u8,
    /// `owned_transfer`: non-null only for oversized (> 4096B) lines; caller must call `deinit()`.
    overflow_owned: ?[]u8 = null,

    pub fn deinit(self: *TracePopped) void {
        if (self.overflow_owned) |buf| {
            std.heap.page_allocator.free(buf);
            self.overflow_owned = null;
        }
        self.slice = &.{};
    }
};

const TRACE_QUEUE_CAP: usize = 256;
const TRACE_SLOT_BYTES: usize = 4096;
const TRACE_OVERFLOW_MAX_SLOTS: usize = 16;
const TRACE_OVERFLOW_MAX_BYTES: usize = 2 * 1024 * 1024;

var g_trace_enabled: std.atomic.Value(bool) = .init(false);
var g_trace_dropped_ui: std.atomic.Value(u64) = .init(0);
var g_trace_dropped_critical: std.atomic.Value(u64) = .init(0);
var g_trace_wake: std.Io.Event = .unset;

var g_trace_queue_mutex: std.Io.Mutex = .init;
var g_trace_inline: [TRACE_QUEUE_CAP][TRACE_SLOT_BYTES]u8 = undefined;
var g_trace_lens: [TRACE_QUEUE_CAP]usize = @splat(0);
var g_trace_overflows: [TRACE_QUEUE_CAP]?[]u8 = @splat(null);
var g_trace_head: usize = 0;
var g_trace_tail: usize = 0;
var g_trace_count: usize = 0;
var g_trace_overflow_count: usize = 0;
var g_trace_overflow_bytes: usize = 0;

var g_trace_file_mutex: std.Io.Mutex = .init;
var g_trace_file: ?std.Io.File = null;
var g_trace_pos: u64 = 0;

fn recordTraceDrop(priority: TracePriority) void {
    switch (priority) {
        .ui => _ = g_trace_dropped_ui.fetchAdd(1, .monotonic),
        .critical => _ = g_trace_dropped_critical.fetchAdd(1, .monotonic),
    }
}

/// 打开指定路径追踪文件并启用非阻塞 RAM 队列（幂等：已打开时返回 `false`）。
/// `raw_path` 为 `borrowed_in_cb`（仅在调用期间使用）。
pub fn initTraceFile(io: std.Io, raw_path: []const u8, permissions: std.Io.File.Permissions) bool {
    if (raw_path.len == 0) return false;
    g_trace_file_mutex.lockUncancelable(io);
    defer g_trace_file_mutex.unlock(io);
    if (g_trace_file != null) return false;
    if (std.fs.path.dirname(raw_path)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    const f = std.Io.Dir.cwd().createFile(io, raw_path, .{
        .truncate = false,
        .permissions = permissions,
    }) catch return false;
    const end_pos = f.length(io) catch 0;
    g_trace_file = f;
    g_trace_pos = end_pos;
    g_trace_dropped_ui.store(0, .release);
    g_trace_dropped_critical.store(0, .release);
    g_trace_enabled.store(true, .release);
    return true;
}

/// 启用可选 L1 体验追踪（仅当环境变量 `ZBIT_TRACE_FILE` 存在且非空时生效，默认 0 开销）。
/// `env_map` 为 `borrowed_in_cb`（仅在调用期间读取）。
pub fn initTraceFromEnv(io: std.Io, env_map: *const std.process.Environ.Map) void {
    const raw_path = env_map.get("ZBIT_TRACE_FILE") orelse return;
    _ = initTraceFile(io, raw_path, .default_file);
}

/// 排空有界队列并关闭追踪文件（先停止接收新事件，再做有界 flush 保证测试与退出不丢关键记录）。
pub fn deinitTrace(io: std.Io) void {
    g_trace_enabled.store(false, .release);
    _ = flushTrace(io);

    // Clear any residual overflow allocations if flush couldn't write (e.g. null file).
    g_trace_queue_mutex.lockUncancelable(io);
    while (g_trace_count > 0) {
        const idx = g_trace_head;
        if (g_trace_overflows[idx]) |ov| {
            std.heap.page_allocator.free(ov);
            g_trace_overflows[idx] = null;
            g_trace_overflow_count -|= 1;
            g_trace_overflow_bytes -|= ov.len;
        }
        g_trace_lens[idx] = 0;
        g_trace_head = (idx + 1) % TRACE_QUEUE_CAP;
        g_trace_count -= 1;
    }
    g_trace_head = 0;
    g_trace_tail = 0;
    g_trace_overflow_count = 0;
    g_trace_overflow_bytes = 0;
    g_trace_queue_mutex.unlock(io);

    g_trace_file_mutex.lockUncancelable(io);
    defer g_trace_file_mutex.unlock(io);
    if (g_trace_file) |f| {
        f.close(io);
        g_trace_file = null;
    }
    g_trace_pos = 0;
}

pub inline fn isTraceEnabled() bool {
    return g_trace_enabled.load(.acquire);
}

pub fn traceDroppedUiCount() u64 {
    return g_trace_dropped_ui.load(.acquire);
}

pub fn traceDroppedCriticalCount() u64 {
    return g_trace_dropped_critical.load(.acquire);
}

pub fn traceDroppedCount() u64 {
    return traceDroppedUiCount() +% traceDroppedCriticalCount();
}

pub fn traceQueueLen(io: std.Io) usize {
    g_trace_queue_mutex.lockUncancelable(io);
    defer g_trace_queue_mutex.unlock(io);
    return g_trace_count;
}

pub fn resetTraceWake() void {
    g_trace_wake.reset();
}

pub fn wakeTraceWriter(io: std.Io) void {
    g_trace_wake.set(io);
}

pub fn waitTraceWake(io: std.Io, timeout_ms: u32) void {
    g_trace_wake.waitTimeout(io, .{
        .duration = .{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake },
    }) catch {};
}

pub fn traceNowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

/// 非阻塞写入有界 RAM 队列（互斥锁内绝不执行任何磁盘系统调用）。
/// `json_line` 为 `copied_by_callee`：内容会被复制到固定槽位或内部溢出缓冲，调用方返回后可立即复用或释放。
/// 队列满时立即丢弃并递增对应优先级原子计数。
pub fn tryEmitTraceJsonLine(io: std.Io, priority: TracePriority, json_line: []const u8) void {
    if (!isTraceEnabled()) return;
    if (json_line.len == 0) return;

    var enqueued = false;
    {
        g_trace_queue_mutex.lockUncancelable(io);
        defer g_trace_queue_mutex.unlock(io);

        if (g_trace_count >= TRACE_QUEUE_CAP) {
            recordTraceDrop(priority);
            return;
        }

        const idx = g_trace_tail;
        if (json_line.len <= TRACE_SLOT_BYTES) {
            @memcpy(g_trace_inline[idx][0..json_line.len], json_line);
            g_trace_lens[idx] = json_line.len;
            g_trace_overflows[idx] = null;
        } else {
            if (g_trace_overflow_count >= TRACE_OVERFLOW_MAX_SLOTS or
                g_trace_overflow_bytes + json_line.len > TRACE_OVERFLOW_MAX_BYTES)
            {
                recordTraceDrop(priority);
                return;
            }
            const ov = std.heap.page_allocator.alloc(u8, json_line.len) catch {
                recordTraceDrop(priority);
                return;
            };
            @memcpy(ov, json_line);
            g_trace_lens[idx] = json_line.len;
            g_trace_overflows[idx] = ov;
            g_trace_overflow_count += 1;
            g_trace_overflow_bytes += json_line.len;
        }
        g_trace_tail = (idx + 1) % TRACE_QUEUE_CAP;
        g_trace_count += 1;
        enqueued = true;
    }
    if (enqueued) g_trace_wake.set(io);
}

/// 兼容入口：以 `.critical` 优先级非阻塞入队一行完整 JSON（末尾无需换行；`json_line` 为 `copied_by_callee`）。
pub fn writeTraceJsonLine(io: std.Io, json_line: []const u8) void {
    tryEmitTraceJsonLine(io, .critical, json_line);
}

/// 从 RAM 队列弹出一条待写记录（零磁盘 I/O）。
/// `inline_out` 为 `borrowed_in_cb`（当行长 <= 4096 字节时写入调用方缓冲）；
/// 返回 `TracePopped` 中 `slice` 为 `borrowed_in_cb`（指向 `inline_out` 或 `overflow_owned`），
/// `overflow_owned` 为 `owned_transfer`（非空时调用方须调用 `deinit()` 释放）。
pub fn popTraceLine(io: std.Io, inline_out: *[TRACE_SLOT_BYTES]u8) ?TracePopped {
    g_trace_queue_mutex.lockUncancelable(io);
    defer g_trace_queue_mutex.unlock(io);
    if (g_trace_count == 0) return null;

    const idx = g_trace_head;
    const len = g_trace_lens[idx];
    const ov = g_trace_overflows[idx];
    g_trace_overflows[idx] = null;
    g_trace_lens[idx] = 0;
    g_trace_head = (idx + 1) % TRACE_QUEUE_CAP;
    g_trace_count -= 1;

    if (ov) |buf| {
        g_trace_overflow_count -|= 1;
        g_trace_overflow_bytes -|= buf.len;
        return .{ .slice = buf, .overflow_owned = buf };
    }
    @memcpy(inline_out[0..len], g_trace_inline[idx][0..len]);
    return .{ .slice = inline_out[0..len], .overflow_owned = null };
}

/// 将一批 JSON 行写入追踪文件（由后台写盘协程或 `flushTrace` 调用，绝不在入队热路径执行）。
/// `lines` 及其元素均为 `borrowed_in_cb`（仅在写盘期间只读借用）。
pub fn writeTraceBatchToFile(io: std.Io, lines: []const []const u8) void {
    if (lines.len == 0) return;
    g_trace_file_mutex.lockUncancelable(io);
    defer g_trace_file_mutex.unlock(io);
    const f = g_trace_file orelse return;

    var stack_buf: [8192]u8 = undefined;
    var used: usize = 0;
    for (lines) |line| {
        if (line.len == 0) continue;
        if (line.len + 1 <= stack_buf.len) {
            if (used + line.len + 1 > stack_buf.len) {
                f.writePositionalAll(io, stack_buf[0..used], g_trace_pos) catch return;
                g_trace_pos += used;
                used = 0;
            }
            @memcpy(stack_buf[used .. used + line.len], line);
            stack_buf[used + line.len] = '\n';
            used += line.len + 1;
        } else {
            if (used > 0) {
                f.writePositionalAll(io, stack_buf[0..used], g_trace_pos) catch return;
                g_trace_pos += used;
                used = 0;
            }
            f.writePositionalAll(io, line, g_trace_pos) catch return;
            g_trace_pos += line.len;
            f.writePositionalAll(io, "\n", g_trace_pos) catch return;
            g_trace_pos += 1;
        }
    }
    if (used > 0) {
        f.writePositionalAll(io, stack_buf[0..used], g_trace_pos) catch return;
        g_trace_pos += used;
    }
}

/// 有界排空当前 RAM 队列到追踪文件（最多处理 `TRACE_QUEUE_CAP` 条记录，返回写入条数）。
pub fn flushTrace(io: std.Io) usize {
    var total: usize = 0;
    var inline_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    while (total < TRACE_QUEUE_CAP) {
        var popped = popTraceLine(io, &inline_buf) orelse break;
        defer popped.deinit();
        const one = [_][]const u8{popped.slice};
        writeTraceBatchToFile(io, &one);
        total += 1;
    }
    return total;
}

/// 读取当前进程常驻集大小（RSS，单位 kB；失败或不支持平台返回 `null`）。
pub fn readSelfRssKb(io: std.Io) ?u64 {
    if (comptime builtin.os.tag == .linux) {
        const f = std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{}) catch return null;
        defer f.close(io);
        var buf: [4096]u8 = undefined;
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
        return parseLinuxStatusVmRssKb(buf[0..total]);
    } else if (comptime builtin.os.tag == .macos) {
        var info: std.c.mach_task_basic_info = std.mem.zeroes(std.c.mach_task_basic_info);
        var count: std.c.mach_msg_type_number_t = std.c.MACH.TASK.BASIC.INFO_COUNT;
        const kr = std.c.task_info(
            std.c.mach_task_self(),
            std.c.MACH.TASK.BASIC.INFO,
            @ptrCast(&info),
            &count,
        );
        if (kr != 0 or info.resident_size == 0) return null;
        return @intCast(info.resident_size / 1024);
    } else {
        return null;
    }
}

/// 采样当前进程 RSS 并以 `.ui` 优先级非阻塞写入 L1 追踪队列。
pub fn emitTraceMemorySample(io: std.Io) void {
    if (!isTraceEnabled()) return;
    const rss_kb = readSelfRssKb(io) orelse return;
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{{\"type\":\"memory_sample\",\"ts_ms\":{d},\"rss_kb\":{d}}}", .{
        traceNowMs(io),
        rss_kb,
    }) catch return;
    tryEmitTraceJsonLine(io, .ui, line);
}

// ════════════════ § 2 内部辅助与测试 ════════════════

fn parseLinuxStatusVmRssKb(buf: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, buf, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "VmRSS:")) continue;
        var rest = std.mem.trim(u8, line["VmRSS:".len..], " \t\r");
        const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        rest = rest[0..end];
        if (rest.len == 0) return null;
        const val = std.fmt.parseInt(u64, rest, 10) catch return null;
        return if (val > 0) val else null;
    }
    return null;
}

test "SegmentStore keeps immutable addresses across appends and fills iovecs" {
    const gpa = std.testing.allocator;
    var store = SegmentStore.init();
    defer store.deinit(gpa);

    const a = try store.append(gpa, "hello ");
    const b = try store.append(gpa, "world");
    try std.testing.expectEqual(@intFromPtr(a.ptr) + a.len, @intFromPtr(b.ptr));
    try std.testing.expectEqual(@as(usize, 11), store.total_bytes);

    var iov: [4]std.posix.iovec_const = undefined;
    const n = store.fillIovecs(&iov);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("hello world", iov[0].base[0..iov[0].len]);
}

test "ArenaPool retain_with_limit stabilizes across 1000 turns without leaks" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const allocs = Allocators.init(counting.allocator());
    const arena = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(arena);

    const l2 = arena.allocator();
    for (0..1000) |turn| {
        const buf = try l2.alloc(u8, 1024);
        @memset(buf, @truncate(turn));
        if (turn == 500) {
            // Spike once above 4MB then drop back
            _ = try l2.alloc(u8, 6 * 1024 * 1024);
        }
        _ = arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
        if (turn == 501) counting.resetCounts();
    }
    // Subsequent 1KB turns reuse retained arena memory with 0 backing allocations
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}

test "BoundedOutput captures head and rolling tail cleanly" {
    var bo = BoundedOutput.init();
    bo.append("HEAD_MARK:");
    var filler: [4096]u8 = undefined;
    @memset(&filler, 'x');
    for (0..16) |_| bo.append(&filler);
    bo.append(":TAIL_MARK");

    try std.testing.expect(bo.truncated);
    try std.testing.expect(std.mem.startsWith(u8, bo.headSlice(), "HEAD_MARK:"));
    var tail_out: [16]u8 = undefined;
    const tn = bo.copyTail(&tail_out);
    try std.testing.expect(std.mem.endsWith(u8, tail_out[0..tn], ":TAIL_MARK"));
}

test "RingBuffer wraps and increments generation on clear" {
    var rb: RingBuffer(4) = .{};
    try std.testing.expect(rb.push('a'));
    try std.testing.expect(rb.push('b'));
    try std.testing.expect(rb.push('c'));
    try std.testing.expect(rb.push('d'));
    try std.testing.expect(!rb.push('e'));
    try std.testing.expectEqual(@as(?u8, 'a'), rb.pop());
    try std.testing.expect(rb.push('e'));
    rb.clear();
    try std.testing.expectEqual(@as(u64, 1), rb.generation);
    try std.testing.expectEqual(@as(?u8, null), rb.pop());
}

test "CountingAllocator negative-control canary catches 1-byte violation" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const a = counting.allocator();
    const byte = try a.alloc(u8, 1);
    defer a.free(byte);
    try std.testing.expect(counting.alloc_calls > 0);
    try std.testing.expectEqual(@as(usize, 1), counting.bytes_allocated);
}

test "L1 trace writes JSONL only when enabled via ZBIT_TRACE_FILE" {
    const io = std.testing.io;
    try std.testing.expect(!isTraceEnabled());
    writeTraceJsonLine(io, "{\"type\":\"ignored\"}");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const trace_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/trace.jsonl", .{tmp.sub_path});

    var env_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("ZBIT_TRACE_FILE", trace_path);
    initTraceFromEnv(io, &env_map);
    defer deinitTrace(io);

    try std.testing.expect(isTraceEnabled());
    writeTraceJsonLine(io, "{\"type\":\"hello\",\"ok\":true}");
    deinitTrace(io);
    try std.testing.expect(!isTraceEnabled());

    const got = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("{\"type\":\"hello\",\"ok\":true}\n", got);
}

test "L1 trace bounded RAM queue drops overflow counts cleanly and flushes oversized L0 lines" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const trace_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/queue_trace.jsonl", .{tmp.sub_path});

    try std.testing.expect(initTraceFile(io, trace_path, .fromMode(0o600)));
    defer deinitTrace(io);

    // 1. Oversized line (> 4096 bytes) uses bounded overflow fallback and flushes intact
    var big_buf: [6000]u8 = undefined;
    @memcpy(big_buf[0..8], "{\"big\":\"");
    @memset(big_buf[8 .. big_buf.len - 2], 'x');
    @memcpy(big_buf[big_buf.len - 2 ..], "\"}");
    tryEmitTraceJsonLine(io, .critical, &big_buf);
    try std.testing.expectEqual(@as(usize, 1), traceQueueLen(io));

    // 2. Fill remaining 255 slots
    for (0..255) |i| {
        var sbuf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&sbuf, "{{\"seq\":{d}}}", .{i});
        tryEmitTraceJsonLine(io, .critical, line);
    }
    try std.testing.expectEqual(@as(usize, 256), traceQueueLen(io));
    try std.testing.expectEqual(@as(u64, 0), traceDroppedCount());

    // 3. Queue full: .ui and .critical drops increment separate atomic counters
    tryEmitTraceJsonLine(io, .ui, "{\"type\":\"ui_action\",\"action\":\"slow_frame\"}");
    tryEmitTraceJsonLine(io, .ui, "{\"type\":\"ui_action\",\"action\":\"resize\"}");
    tryEmitTraceJsonLine(io, .critical, "{\"type\":\"process_exit\"}");
    try std.testing.expectEqual(@as(u64, 2), traceDroppedUiCount());
    try std.testing.expectEqual(@as(u64, 1), traceDroppedCriticalCount());
    try std.testing.expectEqual(@as(u64, 3), traceDroppedCount());

    // 4. Pop one entry and verify a new slot opens
    var pop_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    var first = popTraceLine(io, &pop_buf).?;
    defer first.deinit();
    try std.testing.expectEqualStrings(&big_buf, first.slice);
    try std.testing.expect(first.overflow_owned != null);
    try std.testing.expectEqual(@as(usize, 255), traceQueueLen(io));

    tryEmitTraceJsonLine(io, .critical, "{\"type\":\"tail\"}");
    try std.testing.expectEqual(@as(usize, 256), traceQueueLen(io));

    deinitTrace(io);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "{\"seq\":0}\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "{\"type\":\"tail\"}\n") != null);
}

test "parseLinuxStatusVmRssKb parses valid /proc/self/status and rejects malformed lines" {
    const sample =
        "Name:\tzbit\n" ++
        "VmPeak:\t  123456 kB\n" ++
        "VmRSS:\t   45678 kB\n" ++
        "VmData:\t   10240 kB\n";
    try std.testing.expectEqual(@as(?u64, 45678), parseLinuxStatusVmRssKb(sample));
    try std.testing.expectEqual(@as(?u64, null), parseLinuxStatusVmRssKb("Name:\tzbit\nVmPeak:\t100 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), parseLinuxStatusVmRssKb("VmRSS:\t   abc kB\n"));
    try std.testing.expectEqual(@as(?u64, null), parseLinuxStatusVmRssKb("VmRSS:\t   0 kB\n"));
}

test "readSelfRssKb and emitTraceMemorySample record resident memory on supported hosts" {
    const io = std.testing.io;
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const rss = readSelfRssKb(io) orelse return error.TestUnexpectedResult;
        try std.testing.expect(rss > 0);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const trace_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "rss-trace.jsonl" });
    defer std.testing.allocator.free(trace_path);

    try std.testing.expect(initTraceFile(io, trace_path, .fromMode(0o600)));
    emitTraceMemorySample(io);
    deinitTrace(io);

    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const got = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, std.testing.allocator, .limited(64 * 1024));
        defer std.testing.allocator.free(got);
        try std.testing.expect(std.mem.indexOf(u8, got, "\"type\":\"memory_sample\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "\"rss_kb\":") != null);
    }
}
