//! mem.zig — 纯 RAM 五级分层分配器、1MB 只追加段存储与固定环形缓冲。
//! 边界：只管理 RAM（L0–L4），严禁包含任何磁盘、WAL 或 flock I/O，不知晓业务或协议语义。
//! 内存：L0 进程级，L1 段表使用 L0 且段地址永不移动；L2/L3 堆固定 Arena + retain_with_limit；L4 固定数组零分配。

const std = @import("std");
const builtin = @import("builtin");

// ════════════════ § 1 公共 API ════════════════

pub const Allocators = struct {
    l0: std.mem.Allocator,
    telemetry: ?*MemoryTelemetry = null,

    pub fn init(backing: std.mem.Allocator) Allocators {
        return .{ .l0 = backing };
    }

    pub fn initWithTelemetry(backing: std.mem.Allocator, telemetry: *MemoryTelemetry) Allocators {
        return .{ .l0 = backing, .telemetry = telemetry };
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
    capacity_bytes: usize = 0,

    pub fn init() SegmentStore {
        return .{};
    }

    pub fn deinit(self: *SegmentStore, l0: std.mem.Allocator) void {
        for (self.segs.items) |seg| {
            l0.free(seg.buf);
        }
        self.insertions.deinit(l0);
        self.segs.deinit(l0);
        self.* = .{};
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
        self.capacity_bytes += cap;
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

/// 生产级轻量原子字节计数器：仅维护 `live_bytes` 与 `peak_live_bytes`，无 reset 接口以保证进程单调峰值语义。
pub const TrackingAllocator = struct {
    backing: std.mem.Allocator,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,

    pub fn init(backing: std.mem.Allocator) TrackingAllocator {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *TrackingAllocator) std.mem.Allocator {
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

    pub fn liveBytes(self: *const TrackingAllocator) usize {
        return @atomicLoad(usize, &self.live_bytes, .acquire);
    }

    pub fn peakLiveBytes(self: *const TrackingAllocator) usize {
        return @atomicLoad(usize, &self.peak_live_bytes, .acquire);
    }

    fn updatePeak(self: *TrackingAllocator, candidate: usize) void {
        var cur = @atomicLoad(usize, &self.peak_live_bytes, .monotonic);
        while (candidate > cur) {
            cur = @cmpxchgWeak(usize, &self.peak_live_bytes, cur, candidate, .acq_rel, .monotonic) orelse break;
        }
    }

    fn addLive(self: *TrackingAllocator, delta: usize) void {
        if (delta == 0) return;
        const prev = @atomicRmw(usize, &self.live_bytes, .Add, delta, .acq_rel);
        self.updatePeak(prev +| delta);
    }

    fn subLive(self: *TrackingAllocator, delta: usize) void {
        if (delta == 0) return;
        var cur = @atomicLoad(usize, &self.live_bytes, .monotonic);
        while (cur > 0) {
            const next = cur -| delta;
            cur = @cmpxchgWeak(usize, &self.live_bytes, cur, next, .acq_rel, .monotonic) orelse break;
        }
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.addLive(len);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.backing.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            if (new_len >= memory.len) {
                self.addLive(new_len - memory.len);
            } else {
                self.subLive(memory.len - new_len);
            }
        }
        return ok;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.addLive(new_len - memory.len);
        } else {
            self.subLive(memory.len - new_len);
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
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
            const n = buf.len;
            std.heap.page_allocator.free(buf);
            _ = g_trace_overflow_live_bytes.fetchSub(n, .acq_rel);
            self.overflow_owned = null;
        }
        self.slice = &.{};
    }
};

const TRACE_QUEUE_CAP: usize = 256;
pub const TRACE_SLOT_BYTES: usize = 4096;
const TRACE_OVERFLOW_MAX_SLOTS: usize = 16;
const TRACE_OVERFLOW_MAX_BYTES: usize = 2 * 1024 * 1024;

var g_trace_enabled: std.atomic.Value(bool) = .init(false);
var g_trace_dropped_ui: std.atomic.Value(u64) = .init(0);
var g_trace_dropped_critical: std.atomic.Value(u64) = .init(0);
var g_trace_overflow_live_bytes: std.atomic.Value(usize) = .init(0);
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
            const n = ov.len;
            std.heap.page_allocator.free(ov);
            _ = g_trace_overflow_live_bytes.fetchSub(n, .acq_rel);
            g_trace_overflows[idx] = null;
            g_trace_overflow_count -|= 1;
            g_trace_overflow_bytes -|= n;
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

pub fn traceOverflowLiveBytes() usize {
    return g_trace_overflow_live_bytes.load(.acquire);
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
            _ = g_trace_overflow_live_bytes.fetchAdd(ov.len, .acq_rel);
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

pub const OsSampleSource = enum {
    linux_status,
    darwin_vm,
    darwin_basic,
};

pub const OsMemorySample = struct {
    source: OsSampleSource,
    rss_kb: u64,
    rss_anon_kb: ?u64 = null,
    rss_file_kb: ?u64 = null,
    rss_shmem_kb: ?u64 = null,
    darwin_internal_kb: ?u64 = null,
    darwin_external_kb: ?u64 = null,
    compressed_kb: ?u64 = null,
    phys_footprint_kb: ?u64 = null,
};

pub const DarwinVmFields = struct {
    resident_size: u64,
    internal: u64,
    external: u64,
    compressed: u64,
    phys_footprint: u64,
};

pub const darwin_rev0_count: u32 = 36;
pub const darwin_rev1_count: u32 = 38;

/// Evaluates Darwin `TASK.VM.INFO` kernel return code, returned natural_t count, and fields.
/// Returns `null` when `kr != 0`, `count < darwin_rev0_count`, or `resident_size == 0`,
/// signalling callers to fall back to `MACH.TASK.BASIC.INFO`.
pub fn evalDarwinVmSample(kr: i32, count: u32, fields: DarwinVmFields) ?OsMemorySample {
    if (kr != 0 or count < darwin_rev0_count or fields.resident_size == 0) return null;
    const rss_kb = fields.resident_size / 1024;
    if (rss_kb == 0) return null;
    return .{
        .source = .darwin_vm,
        .rss_kb = rss_kb,
        .darwin_internal_kb = fields.internal / 1024,
        .darwin_external_kb = fields.external / 1024,
        .compressed_kb = fields.compressed / 1024,
        .phys_footprint_kb = if (count >= darwin_rev1_count) fields.phys_footprint / 1024 else null,
    };
}

pub const darwin_basic_min_count: u32 = 4;

/// Evaluates Darwin `MACH.TASK.BASIC.INFO` kernel return code, returned natural_t count, and resident_size.
pub fn evalDarwinBasicSample(kr: i32, count: u32, resident_size: u64) ?OsMemorySample {
    if (kr != 0 or count < darwin_basic_min_count or resident_size == 0) return null;
    const basic_rss = resident_size / 1024;
    if (basic_rss == 0) return null;
    return .{
        .source = .darwin_basic,
        .rss_kb = basic_rss,
    };
}

/// 读取当前进程 OS 物理内存采样（Linux 解析 `/proc/self/status`，macOS 优先 `TASK.VM.INFO` rev1 并回退 `MACH.TASK.BASIC.INFO`）。
pub fn readOsMemorySample(io: std.Io) ?OsMemorySample {
    if (comptime builtin.os.tag == .linux) {
        const f = std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{}) catch return null;
        defer f.close(io);
        return readLinuxStatusFromFd(f.handle);
    } else if (comptime builtin.os.tag == .macos) {
        const VmInfo = std.c.task_vm_info_data_t;
        const rev0_count: std.c.mach_msg_type_number_t = @offsetOf(VmInfo, "phys_footprint") / @sizeOf(std.c.natural_t);
        const rev1_count: std.c.mach_msg_type_number_t = @offsetOf(VmInfo, "min_address") / @sizeOf(std.c.natural_t);
        comptime {
            if (rev0_count != darwin_rev0_count or rev1_count != darwin_rev1_count) {
                @compileError("unexpected task_vm_info_data_t revision layout");
            }
            const basic_min: u32 = @offsetOf(std.c.mach_task_basic_info, "user_time") / @sizeOf(std.c.natural_t);
            if (basic_min != darwin_basic_min_count) {
                @compileError("unexpected mach_task_basic_info layout");
            }
        }
        var vm_info: VmInfo = std.mem.zeroes(VmInfo);
        var vm_count: std.c.mach_msg_type_number_t = rev1_count;
        const vm_kr = std.c.task_info(
            std.c.mach_task_self(),
            std.c.TASK.VM.INFO,
            @ptrCast(&vm_info),
            &vm_count,
        );
        if (evalDarwinVmSample(vm_kr, vm_count, .{
            .resident_size = vm_info.resident_size,
            .internal = vm_info.internal,
            .external = vm_info.external,
            .compressed = vm_info.compressed,
            .phys_footprint = vm_info.phys_footprint,
        })) |sample| {
            return sample;
        }

        var basic_info: std.c.mach_task_basic_info = std.mem.zeroes(std.c.mach_task_basic_info);
        var basic_count: std.c.mach_msg_type_number_t = std.c.MACH.TASK.BASIC.INFO_COUNT;
        const basic_kr = std.c.task_info(
            std.c.mach_task_self(),
            std.c.MACH.TASK.BASIC.INFO,
            @ptrCast(&basic_info),
            &basic_count,
        );
        return evalDarwinBasicSample(basic_kr, basic_count, basic_info.resident_size);
    } else {
        return null;
    }
}

/// 读取当前进程常驻集大小（RSS，单位 kB；失败或不支持平台返回 `null`）。
pub fn readSelfRssKb(io: std.Io) ?u64 {
    const sample = readOsMemorySample(io) orelse return null;
    return if (sample.rss_kb > 0) sample.rss_kb else null;
}

pub const AllocatorKind = enum {
    safe_page,
    smp,
    other,
};

pub const AttributionStatus = enum {
    complete,
    partial,
    stale,
    unavailable,
};

pub const SamplePhase = enum {
    startup,
    periodic,
    turn_post_reset,
    session_change,
    compaction,
    pre_teardown,
    shutdown,
};

pub const SessionMemorySnapshot = struct {
    session_epoch: u64 = 1,
    snapshot_ts_ms: i64 = 0,
    snapshot_seq: u64 = 0,
    l0_current_prompt_bytes: usize = 0,
    l0_retired_prompt_bytes: usize = 0,
    l1_segments_bytes: usize = 0,
    l1_used_bytes: usize = 0,
    history_conv_bytes: usize = 0,
    history_tool_result_bytes: usize = 0,
    history_tool_content_bytes: usize = 0,
    history_tool_display_bytes: usize = 0,
    history_index_bytes: usize = 0,
    l2_arena_bytes: usize = 0,
    l2_step_peak_bytes: usize = 0,
    l2_reset_ok: ?bool = null,
    keep_dirty: bool = false,
};

pub const TuiMemorySnapshot = struct {
    row_cache_capacity_bytes: usize = 0,
    frame_arena_capacity_bytes: usize = 0,
    markdown_owned_bytes: usize = 0,
    pending_stream_bytes: usize = 0,
};

pub const SessionLineageMeta = struct {
    session_id: []const u8,
    parent_session_id: []const u8,
    root_session_id: []const u8,
    role: []const u8,
    depth: u16 = 0,
    is_child: bool = false,
    wal_path: []const u8 = "",
    owner_id: ?u64 = null,
    session_epoch: ?u64 = null,
    branch_generation: ?u32 = null,
    turn_id: ?u64 = null,
};

pub const SessionTriggerInfo = struct {
    lineage: SessionLineageMeta,
    owner_parts: ?SessionMemorySnapshot = null,
};

pub const MAX_SESSION_SLOTS: usize = 128;

pub const SessionHandle = struct {
    slot_index: ?u16 = null,
    owner_id: u64 = 0,
    generation: u64 = 0,
};

pub const SessionSlot = struct {
    claimed: u8 = 0,
    seq: u64 = 0,
    active: u8 = 0,
    dirty: u8 = 0,
    owner_id: u64 = 0,
    generation: u64 = 0,
    session_epoch: u64 = 0,
    snapshot_ts_ms: i64 = 0,
    snapshot_seq: u64 = 0,
    l0_current_prompt_bytes: usize = 0,
    l0_retired_prompt_bytes: usize = 0,
    l1_segments_bytes: usize = 0,
    l1_used_bytes: usize = 0,
    history_conv_bytes: usize = 0,
    history_tool_result_bytes: usize = 0,
    history_tool_content_bytes: usize = 0,
    history_tool_display_bytes: usize = 0,
    history_index_bytes: usize = 0,
    l2_arena_bytes: usize = 0,
    l2_step_peak_bytes: usize = 0,
    l2_reset_ok_state: u8 = 0,
};

pub const ProcessMemoryView = struct {
    allocator_kind: AllocatorKind,
    zig_live_bytes: ?usize = null,
    zig_peak_bytes: ?usize = null,
    zig_backing_bytes: ?usize = null,
    trace_overflow_live_bytes: usize = 0,
    attribution_status: AttributionStatus = .unavailable,
    session_count: usize = 0,
    snapshot_age_ms: u64 = 0,
    l0_current_prompt_bytes: usize = 0,
    l0_retired_prompt_bytes: usize = 0,
    l0_registry_tools_bytes: usize = 0,
    l0_prefix_cache_bytes: usize = 0,
    l1_segments_bytes: usize = 0,
    l1_used_bytes: usize = 0,
    history_conv_bytes: usize = 0,
    history_tool_result_bytes: usize = 0,
    history_tool_content_bytes: usize = 0,
    history_tool_display_bytes: usize = 0,
    history_index_bytes: usize = 0,
    l2_arena_bytes: usize = 0,
    l2_step_peak_bytes: ?usize = null,
    l2_reset_ok: ?bool = null,
    tui_bytes: usize = 0,
    tui_detail_valid: bool = false,
    tui_row_cache_capacity_bytes: usize = 0,
    tui_frame_arena_capacity_bytes: usize = 0,
    tui_markdown_owned_bytes: usize = 0,
    tui_pending_stream_bytes: usize = 0,
};

/// 进程级无锁内存归因遥测注册表：汇总根/底层/TUI 分配器计数、全局 L0 资源与 128 槽 seqlock 会话快照。
pub const MemoryTelemetry = struct {
    run_id: [8]u8 = @splat('0'),
    sample_seq: std.atomic.Value(u64) = .init(0),
    allocator_kind: AllocatorKind = .other,
    root_counter: ?*const TrackingAllocator = null,
    backing_counter: ?*const TrackingAllocator = null,
    tui_counter: ?*TrackingAllocator = null,

    registry_tools_bytes: usize = 0,
    prefix_cache_bytes: usize = 0,

    tui_seq: u64 = 0,
    tui_published: u8 = 0,
    tui_snapshot_ts_ms: i64 = 0,
    tui_row_cache_capacity_bytes: usize = 0,
    tui_frame_arena_capacity_bytes: usize = 0,
    tui_markdown_owned_bytes: usize = 0,
    tui_pending_stream_bytes: usize = 0,

    next_owner_id: u64 = 0,
    overflow_active_sessions: u32 = 0,
    slots: [MAX_SESSION_SLOTS]SessionSlot = @splat(.{}),

    pub fn init(
        io: std.Io,
        allocator_kind: AllocatorKind,
        root_counter: ?*const TrackingAllocator,
        backing_counter: ?*const TrackingAllocator,
        tui_counter: ?*TrackingAllocator,
    ) MemoryTelemetry {
        var tel: MemoryTelemetry = .{
            .allocator_kind = allocator_kind,
            .root_counter = root_counter,
            .backing_counter = backing_counter,
            .tui_counter = tui_counter,
        };
        const now_ns: u64 = @bitCast(@as(i64, @truncate(std.Io.Timestamp.now(io, .real).nanoseconds)));
        const pid_u32: u32 = @bitCast(std.posix.system.getpid());
        var seed_buf: [24]u8 = undefined;
        std.mem.writeInt(u64, seed_buf[0..8], now_ns, .little);
        std.mem.writeInt(u32, seed_buf[8..12], pid_u32, .little);
        std.mem.writeInt(u32, seed_buf[12..16], @truncate(@intFromPtr(root_counter)), .little);
        std.mem.writeInt(u64, seed_buf[16..24], @as(u64, @bitCast(@as(i64, @truncate(std.Io.Timestamp.now(io, .awake).nanoseconds)))), .little);
        const h = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, &seed_buf);
        _ = std.fmt.bufPrint(&tel.run_id, "{x:0>8}", .{@as(u32, @truncate(h))}) catch {};
        return tel;
    }

    pub fn nextSampleSeq(self: *MemoryTelemetry) u64 {
        return self.sample_seq.fetchAdd(1, .acq_rel) + 1;
    }

    pub fn addRegistryToolsBytes(self: *MemoryTelemetry, bytes: usize) void {
        if (bytes == 0) return;
        _ = @atomicRmw(usize, &self.registry_tools_bytes, .Add, bytes, .acq_rel);
    }

    pub fn subRegistryToolsBytes(self: *MemoryTelemetry, bytes: usize) void {
        if (bytes == 0) return;
        var cur = @atomicLoad(usize, &self.registry_tools_bytes, .monotonic);
        while (cur > 0) {
            const next = cur -| bytes;
            cur = @cmpxchgWeak(usize, &self.registry_tools_bytes, cur, next, .acq_rel, .monotonic) orelse break;
        }
    }

    pub fn addPrefixCacheBytes(self: *MemoryTelemetry, bytes: usize) void {
        if (bytes == 0) return;
        _ = @atomicRmw(usize, &self.prefix_cache_bytes, .Add, bytes, .acq_rel);
    }

    pub fn subPrefixCacheBytes(self: *MemoryTelemetry, bytes: usize) void {
        if (bytes == 0) return;
        var cur = @atomicLoad(usize, &self.prefix_cache_bytes, .monotonic);
        while (cur > 0) {
            const next = cur -| bytes;
            cur = @cmpxchgWeak(usize, &self.prefix_cache_bytes, cur, next, .acq_rel, .monotonic) orelse break;
        }
    }

    pub fn registerSession(self: *MemoryTelemetry) SessionHandle {
        const owner_id = @atomicRmw(u64, &self.next_owner_id, .Add, 1, .acq_rel) + 1;
        for (&self.slots, 0..) |*slot, idx| {
            if (@cmpxchgStrong(u8, &slot.claimed, 0, 1, .acq_rel, .acquire) == null) {
                const prev_seq = @atomicLoad(u64, &slot.seq, .acquire);
                const odd = if ((prev_seq & 1) == 0) prev_seq +% 1 else prev_seq;
                @atomicStore(u64, &slot.seq, odd, .release);

                const gen = @atomicLoad(u64, &slot.generation, .acquire) +% 1;
                @atomicStore(u8, &slot.active, 1, .release);
                @atomicStore(u8, &slot.dirty, 0, .release);
                @atomicStore(u64, &slot.owner_id, owner_id, .release);
                @atomicStore(u64, &slot.generation, gen, .release);
                @atomicStore(u64, &slot.session_epoch, 1, .release);
                @atomicStore(i64, &slot.snapshot_ts_ms, 0, .release);
                @atomicStore(u64, &slot.snapshot_seq, 0, .release);
                @atomicStore(usize, &slot.l0_current_prompt_bytes, 0, .release);
                @atomicStore(usize, &slot.l0_retired_prompt_bytes, 0, .release);
                @atomicStore(usize, &slot.l1_segments_bytes, 0, .release);
                @atomicStore(usize, &slot.l1_used_bytes, 0, .release);
                @atomicStore(usize, &slot.history_conv_bytes, 0, .release);
                @atomicStore(usize, &slot.history_tool_result_bytes, 0, .release);
                @atomicStore(usize, &slot.history_tool_content_bytes, 0, .release);
                @atomicStore(usize, &slot.history_tool_display_bytes, 0, .release);
                @atomicStore(usize, &slot.history_index_bytes, 0, .release);
                @atomicStore(usize, &slot.l2_arena_bytes, 0, .release);
                @atomicStore(usize, &slot.l2_step_peak_bytes, 0, .release);
                @atomicStore(u8, &slot.l2_reset_ok_state, 0, .release);

                @atomicStore(u64, &slot.seq, odd +% 1, .release);
                return .{
                    .slot_index = @intCast(idx),
                    .owner_id = owner_id,
                    .generation = gen,
                };
            }
        }
        _ = @atomicRmw(u32, &self.overflow_active_sessions, .Add, 1, .acq_rel);
        return .{ .slot_index = null, .owner_id = owner_id, .generation = 0 };
    }

    pub fn unregisterSession(self: *MemoryTelemetry, handle: SessionHandle) void {
        const idx = handle.slot_index orelse {
            if (handle.owner_id > 0) {
                var cur = @atomicLoad(u32, &self.overflow_active_sessions, .monotonic);
                while (cur > 0) {
                    cur = @cmpxchgWeak(u32, &self.overflow_active_sessions, cur, cur - 1, .acq_rel, .monotonic) orelse break;
                }
            }
            return;
        };
        if (idx >= MAX_SESSION_SLOTS) return;
        const slot = &self.slots[idx];
        if (!isValidSlotHandle(slot, handle)) return;
        const prev_seq = @atomicLoad(u64, &slot.seq, .acquire);
        const odd = if ((prev_seq & 1) == 0) prev_seq +% 1 else prev_seq;
        @atomicStore(u64, &slot.seq, odd, .release);

        @atomicStore(u8, &slot.active, 0, .release);
        @atomicStore(u8, &slot.dirty, 0, .release);
        @atomicStore(u64, &slot.owner_id, 0, .release);
        @atomicStore(u64, &slot.session_epoch, 0, .release);
        @atomicStore(i64, &slot.snapshot_ts_ms, 0, .release);
        @atomicStore(u64, &slot.snapshot_seq, 0, .release);
        @atomicStore(usize, &slot.l0_current_prompt_bytes, 0, .release);
        @atomicStore(usize, &slot.l0_retired_prompt_bytes, 0, .release);
        @atomicStore(usize, &slot.l1_segments_bytes, 0, .release);
        @atomicStore(usize, &slot.l1_used_bytes, 0, .release);
        @atomicStore(usize, &slot.history_conv_bytes, 0, .release);
        @atomicStore(usize, &slot.history_tool_result_bytes, 0, .release);
        @atomicStore(usize, &slot.history_tool_content_bytes, 0, .release);
        @atomicStore(usize, &slot.history_tool_display_bytes, 0, .release);
        @atomicStore(usize, &slot.history_index_bytes, 0, .release);
        @atomicStore(usize, &slot.l2_arena_bytes, 0, .release);
        @atomicStore(usize, &slot.l2_step_peak_bytes, 0, .release);
        @atomicStore(u8, &slot.l2_reset_ok_state, 0, .release);

        @atomicStore(u64, &slot.seq, odd +% 1, .release);
        @atomicStore(u8, &slot.claimed, 0, .release);
    }

    pub fn markSessionDirty(self: *MemoryTelemetry, handle: SessionHandle) void {
        const idx = handle.slot_index orelse return;
        if (idx >= MAX_SESSION_SLOTS) return;
        const slot = &self.slots[idx];
        if (!isValidSlotHandle(slot, handle)) return;
        @atomicStore(u8, &slot.dirty, 1, .release);
    }

    pub fn publishSession(self: *MemoryTelemetry, handle: SessionHandle, snap: SessionMemorySnapshot) void {
        const idx = handle.slot_index orelse return;
        if (idx >= MAX_SESSION_SLOTS) return;
        const slot = &self.slots[idx];
        if (!isValidSlotHandle(slot, handle)) return;
        const prev_seq = @atomicLoad(u64, &slot.seq, .acquire);
        const odd = if ((prev_seq & 1) == 0) prev_seq +% 1 else prev_seq;
        @atomicStore(u64, &slot.seq, odd, .release);

        @atomicStore(u8, &slot.active, 1, .release);
        @atomicStore(u8, &slot.dirty, if (snap.keep_dirty) 1 else 0, .release);
        @atomicStore(u64, &slot.session_epoch, snap.session_epoch, .release);
        @atomicStore(i64, &slot.snapshot_ts_ms, snap.snapshot_ts_ms, .release);
        @atomicStore(u64, &slot.snapshot_seq, snap.snapshot_seq, .release);
        @atomicStore(usize, &slot.l0_current_prompt_bytes, snap.l0_current_prompt_bytes, .release);
        @atomicStore(usize, &slot.l0_retired_prompt_bytes, snap.l0_retired_prompt_bytes, .release);
        @atomicStore(usize, &slot.l1_segments_bytes, snap.l1_segments_bytes, .release);
        @atomicStore(usize, &slot.l1_used_bytes, snap.l1_used_bytes, .release);
        @atomicStore(usize, &slot.history_conv_bytes, snap.history_conv_bytes, .release);
        @atomicStore(usize, &slot.history_tool_result_bytes, snap.history_tool_result_bytes, .release);
        @atomicStore(usize, &slot.history_tool_content_bytes, snap.history_tool_content_bytes, .release);
        @atomicStore(usize, &slot.history_tool_display_bytes, snap.history_tool_display_bytes, .release);
        @atomicStore(usize, &slot.history_index_bytes, snap.history_index_bytes, .release);
        @atomicStore(usize, &slot.l2_arena_bytes, snap.l2_arena_bytes, .release);
        @atomicStore(usize, &slot.l2_step_peak_bytes, snap.l2_step_peak_bytes, .release);
        const reset_state: u8 = if (snap.l2_reset_ok) |ok| (if (ok) 2 else 1) else 0;
        @atomicStore(u8, &slot.l2_reset_ok_state, reset_state, .release);

        @atomicStore(u64, &slot.seq, odd +% 1, .release);
    }

    pub fn publishTuiSnapshot(self: *MemoryTelemetry, io: std.Io, snap: TuiMemorySnapshot) void {
        const prev_seq = @atomicLoad(u64, &self.tui_seq, .acquire);
        const odd = if ((prev_seq & 1) == 0) prev_seq +% 1 else prev_seq;
        @atomicStore(u64, &self.tui_seq, odd, .release);

        @atomicStore(u8, &self.tui_published, 1, .release);
        @atomicStore(i64, &self.tui_snapshot_ts_ms, traceNowMs(io), .release);
        @atomicStore(usize, &self.tui_row_cache_capacity_bytes, snap.row_cache_capacity_bytes, .release);
        @atomicStore(usize, &self.tui_frame_arena_capacity_bytes, snap.frame_arena_capacity_bytes, .release);
        @atomicStore(usize, &self.tui_markdown_owned_bytes, snap.markdown_owned_bytes, .release);
        @atomicStore(usize, &self.tui_pending_stream_bytes, snap.pending_stream_bytes, .release);

        @atomicStore(u64, &self.tui_seq, odd +% 1, .release);
    }

    pub fn clearTuiSnapshot(self: *MemoryTelemetry) void {
        const prev_seq = @atomicLoad(u64, &self.tui_seq, .acquire);
        const odd = if ((prev_seq & 1) == 0) prev_seq +% 1 else prev_seq;
        @atomicStore(u64, &self.tui_seq, odd, .release);

        @atomicStore(u8, &self.tui_published, 0, .release);
        @atomicStore(i64, &self.tui_snapshot_ts_ms, 0, .release);
        @atomicStore(usize, &self.tui_row_cache_capacity_bytes, 0, .release);
        @atomicStore(usize, &self.tui_frame_arena_capacity_bytes, 0, .release);
        @atomicStore(usize, &self.tui_markdown_owned_bytes, 0, .release);
        @atomicStore(usize, &self.tui_pending_stream_bytes, 0, .release);

        @atomicStore(u64, &self.tui_seq, odd +% 1, .release);
    }

    fn captureSnapshotOnce(self: *const MemoryTelemetry, now_ms: i64) struct { view: ProcessMemoryView, consistent: bool } {
        var view: ProcessMemoryView = .{
            .allocator_kind = self.allocator_kind,
            .zig_live_bytes = if (self.root_counter) |rc| rc.liveBytes() else null,
            .zig_peak_bytes = if (self.root_counter) |rc| rc.peakLiveBytes() else null,
            .zig_backing_bytes = if (self.backing_counter) |bc| bc.liveBytes() else null,
            .trace_overflow_live_bytes = traceOverflowLiveBytes(),
            .l0_registry_tools_bytes = @atomicLoad(usize, &self.registry_tools_bytes, .acquire),
            .l0_prefix_cache_bytes = @atomicLoad(usize, &self.prefix_cache_bytes, .acquire),
            .tui_bytes = if (self.tui_counter) |tc| tc.liveBytes() else 0,
        };

        if (view.zig_live_bytes == null) {
            view.attribution_status = .unavailable;
            return .{ .view = view, .consistent = true };
        }

        const overflow_sessions = @atomicLoad(u32, &self.overflow_active_sessions, .acquire);
        var partial = overflow_sessions > 0;
        var any_dirty = false;
        var oldest_ts: ?i64 = null;
        var max_l2_peak: usize = 0;
        var saw_l2_peak = false;
        var any_reset_reported = false;
        var all_reset_ok = true;

        for (&self.slots) |*slot| {
            if (@atomicLoad(u8, &slot.claimed, .acquire) == 0) continue;
            var accepted = false;
            var attempt: usize = 0;
            while (attempt < 4) : (attempt += 1) {
                const s1 = @atomicLoad(u64, &slot.seq, .acquire);
                if ((s1 & 1) != 0) continue;

                const active = @atomicLoad(u8, &slot.active, .acquire);
                const dirty = @atomicLoad(u8, &slot.dirty, .acquire);
                const snap_ts = @atomicLoad(i64, &slot.snapshot_ts_ms, .acquire);
                const l0_cur = @atomicLoad(usize, &slot.l0_current_prompt_bytes, .acquire);
                const l0_ret = @atomicLoad(usize, &slot.l0_retired_prompt_bytes, .acquire);
                const l1_cap = @atomicLoad(usize, &slot.l1_segments_bytes, .acquire);
                const l1_used = @atomicLoad(usize, &slot.l1_used_bytes, .acquire);
                const h_conv = @atomicLoad(usize, &slot.history_conv_bytes, .acquire);
                const h_tool = @atomicLoad(usize, &slot.history_tool_result_bytes, .acquire);
                const h_tcontent = @atomicLoad(usize, &slot.history_tool_content_bytes, .acquire);
                const h_tdisp = @atomicLoad(usize, &slot.history_tool_display_bytes, .acquire);
                const h_idx = @atomicLoad(usize, &slot.history_index_bytes, .acquire);
                const l2_cap = @atomicLoad(usize, &slot.l2_arena_bytes, .acquire);
                const l2_peak = @atomicLoad(usize, &slot.l2_step_peak_bytes, .acquire);
                const l2_reset_st = @atomicLoad(u8, &slot.l2_reset_ok_state, .acquire);

                const s2 = @atomicLoad(u64, &slot.seq, .acquire);
                if (s1 == s2) {
                    accepted = true;
                    if (active != 0) {
                        view.session_count += 1;
                        if (dirty != 0) any_dirty = true;
                        if (snap_ts > 0) {
                            oldest_ts = if (oldest_ts) |cur_old| @min(cur_old, snap_ts) else snap_ts;
                        }
                        view.l0_current_prompt_bytes +|= l0_cur;
                        view.l0_retired_prompt_bytes +|= l0_ret;
                        view.l1_segments_bytes +|= l1_cap;
                        view.l1_used_bytes +|= l1_used;
                        view.history_conv_bytes +|= h_conv;
                        view.history_tool_result_bytes +|= h_tool;
                        view.history_tool_content_bytes +|= h_tcontent;
                        view.history_tool_display_bytes +|= h_tdisp;
                        view.history_index_bytes +|= h_idx;
                        view.l2_arena_bytes +|= l2_cap;
                        if (l2_peak > 0) {
                            saw_l2_peak = true;
                            if (l2_peak > max_l2_peak) max_l2_peak = l2_peak;
                        }
                        if (l2_reset_st == 1) {
                            any_reset_reported = true;
                            all_reset_ok = false;
                        } else if (l2_reset_st == 2) {
                            any_reset_reported = true;
                        }
                    }
                    break;
                }
            }
            if (!accepted) {
                partial = true;
            }
        }
        view.session_count += overflow_sessions;

        if (saw_l2_peak) view.l2_step_peak_bytes = max_l2_peak;
        if (any_reset_reported) view.l2_reset_ok = all_reset_ok;

        // Read coherent TUI detail snapshot if published
        var tui_ok = false;
        var tui_attempt: usize = 0;
        while (tui_attempt < 4) : (tui_attempt += 1) {
            const ts1 = @atomicLoad(u64, &self.tui_seq, .acquire);
            if ((ts1 & 1) != 0) continue;
            const pub_flag = @atomicLoad(u8, &self.tui_published, .acquire);
            const rc_cap = @atomicLoad(usize, &self.tui_row_cache_capacity_bytes, .acquire);
            const fa_cap = @atomicLoad(usize, &self.tui_frame_arena_capacity_bytes, .acquire);
            const md_bytes = @atomicLoad(usize, &self.tui_markdown_owned_bytes, .acquire);
            const pend_bytes = @atomicLoad(usize, &self.tui_pending_stream_bytes, .acquire);
            const ts2 = @atomicLoad(u64, &self.tui_seq, .acquire);
            if (ts1 == ts2) {
                tui_ok = true;
                if (pub_flag != 0) {
                    view.tui_detail_valid = true;
                    view.tui_row_cache_capacity_bytes = rc_cap;
                    view.tui_frame_arena_capacity_bytes = fa_cap;
                    view.tui_markdown_owned_bytes = md_bytes;
                    view.tui_pending_stream_bytes = pend_bytes;
                }
                break;
            }
        }
        if (!tui_ok) partial = true;

        if (oldest_ts) |old_ms| {
            view.snapshot_age_ms = if (now_ms > old_ms) @intCast(now_ms - old_ms) else 0;
        }

        const parts_sum_opt = checkedPartsSum(view);
        const cross_source_ok = if (parts_sum_opt) |p_sum| p_sum <= view.zig_live_bytes.? else false;
        if (!cross_source_ok) {
            partial = true;
        }

        if (partial) {
            view.attribution_status = .partial;
        } else if (any_dirty) {
            view.attribution_status = .stale;
        } else {
            view.attribution_status = .complete;
        }
        return .{ .view = view, .consistent = cross_source_ok and !partial };
    }

    pub fn captureSnapshot(self: *const MemoryTelemetry, now_ms: i64) ProcessMemoryView {
        var attempt: usize = 0;
        var res = self.captureSnapshotOnce(now_ms);
        while (!res.consistent and attempt < 3) : (attempt += 1) {
            res = self.captureSnapshotOnce(now_ms);
        }
        return res.view;
    }

    pub fn formatSampleLine(
        self: *MemoryTelemetry,
        io: std.Io,
        out_buf: *[TRACE_SLOT_BYTES]u8,
        phase: SamplePhase,
        trigger: ?SessionTriggerInfo,
    ) ?[]const u8 {
        const os_sample = readOsMemorySample(io);
        const ts_ms = traceNowMs(io);
        const seq = self.nextSampleSeq();
        const view = self.captureSnapshot(ts_ms);
        const line = formatMemorySampleV2Buf(
            out_buf,
            ts_ms,
            &self.run_id,
            seq,
            phase,
            os_sample,
            view,
            trigger,
        );
        if (line == null) {
            recordTraceDrop(.ui);
        }
        return line;
    }

    pub fn emitMemorySample(
        self: *MemoryTelemetry,
        io: std.Io,
        phase: SamplePhase,
        trigger: ?SessionTriggerInfo,
    ) void {
        if (!isTraceEnabled()) return;
        var buf: [TRACE_SLOT_BYTES]u8 = undefined;
        const line = self.formatSampleLine(io, &buf, phase, trigger) orelse return;
        tryEmitTraceJsonLine(io, .ui, line);
    }
};

var g_active_telemetry: std.atomic.Value(?*MemoryTelemetry) = .init(null);

pub fn setActiveTelemetry(tel: ?*MemoryTelemetry) void {
    g_active_telemetry.store(tel, .release);
}

pub fn activeTelemetry() ?*MemoryTelemetry {
    return g_active_telemetry.load(.acquire);
}

var g_fallback_sample_seq: std.atomic.Value(u64) = .init(0);

pub fn formatMemorySampleV2Buf(
    out_buf: *[TRACE_SLOT_BYTES]u8,
    ts_ms: i64,
    run_id: *const [8]u8,
    sample_seq: u64,
    phase: SamplePhase,
    os_sample: ?OsMemorySample,
    view: ProcessMemoryView,
    trigger: ?SessionTriggerInfo,
) ?[]const u8 {
    if (writeMemorySampleV2Internal(out_buf, ts_ms, run_id, sample_seq, phase, os_sample, view, trigger, .full)) |line| {
        return line;
    }
    if (writeMemorySampleV2Internal(out_buf, ts_ms, run_id, sample_seq, phase, os_sample, view, trigger, .compact)) |line| {
        return line;
    }
    return writeMemorySampleV2Internal(out_buf, ts_ms, run_id, sample_seq, phase, os_sample, view, trigger, .minimal);
}

/// 采样当前进程内存状态并以 `.ui` 优先级非阻塞写入 L1 追踪队列（输出 `memory_sample` v2，向后兼容 v1）。
pub fn emitTraceMemorySample(io: std.Io) void {
    if (!isTraceEnabled()) return;
    if (activeTelemetry()) |tel| {
        tel.emitMemorySample(io, .periodic, null);
        return;
    }
    const os_sample = readOsMemorySample(io) orelse return;
    const ts_ms = traceNowMs(io);
    const seq = g_fallback_sample_seq.fetchAdd(1, .acq_rel) + 1;
    const run_id: [8]u8 = @splat('0');
    var buf: [TRACE_SLOT_BYTES]u8 = undefined;
    const line = formatMemorySampleV2Buf(
        &buf,
        ts_ms,
        &run_id,
        seq,
        .periodic,
        os_sample,
        .{
            .allocator_kind = .other,
            .trace_overflow_live_bytes = traceOverflowLiveBytes(),
            .attribution_status = .unavailable,
        },
        null,
    ) orelse {
        recordTraceDrop(.ui);
        return;
    };
    tryEmitTraceJsonLine(io, .ui, line);
}

// ════════════════ § 2 内部辅助与测试 ════════════════

const FormatTier = enum {
    full,
    compact,
    minimal,
};

fn isValidSlotHandle(slot: *const SessionSlot, handle: SessionHandle) bool {
    return @atomicLoad(u8, &slot.claimed, .acquire) != 0 and
        @atomicLoad(u64, &slot.generation, .acquire) == handle.generation and
        @atomicLoad(u64, &slot.owner_id, .acquire) == handle.owner_id;
}

fn checkedPartsSum(view: ProcessMemoryView) ?usize {
    const items = [_]usize{
        view.l0_current_prompt_bytes,
        view.l0_retired_prompt_bytes,
        view.l0_registry_tools_bytes,
        view.l0_prefix_cache_bytes,
        view.l1_segments_bytes,
        view.history_conv_bytes,
        view.history_tool_result_bytes,
        view.history_index_bytes,
        view.l2_arena_bytes,
        view.tui_bytes,
    };
    var total: usize = 0;
    for (items) |v| {
        total = std.math.add(usize, total, v) catch return null;
    }
    return total;
}

fn utf8ReplacementEscapeLen(s: []const u8, idx: usize) struct { step: usize, cp_slice: []const u8 } {
    const seq_len = std.unicode.utf8ByteSequenceLength(s[idx]) catch return .{ .step = 1, .cp_slice = "\xef\xbf\xbd" };
    if (idx + seq_len > s.len) return .{ .step = 1, .cp_slice = "\xef\xbf\xbd" };
    const candidate = s[idx .. idx + seq_len];
    _ = std.unicode.utf8Decode(candidate) catch return .{ .step = 1, .cp_slice = "\xef\xbf\xbd" };
    return .{ .step = seq_len, .cp_slice = candidate };
}

fn escapeSingleCodepoint(cp_slice: []const u8, buf: *[16]u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    std.json.Stringify.encodeJsonString(cp_slice, .{}, &w) catch return "\\ufffd";
    const written = w.buffered();
    if (written.len >= 2) return written[1 .. written.len - 1];
    return "\\ufffd";
}

fn writeBoundedJsonString(
    w: *std.Io.Writer,
    raw: []const u8,
    max_escaped_bytes: usize,
    keep_tail: bool,
) !bool {
    const trunc_marker = "...[truncated]";
    if (raw.len * 6 <= max_escaped_bytes and std.unicode.utf8ValidateSlice(raw)) {
        try std.json.Stringify.encodeJsonString(raw, .{}, w);
        return false;
    }

    var total_escaped: usize = 0;
    var cp_buf: [16]u8 = undefined;
    var i: usize = 0;
    while (i < raw.len) {
        const dec = utf8ReplacementEscapeLen(raw, i);
        const esc = escapeSingleCodepoint(dec.cp_slice, &cp_buf);
        total_escaped += esc.len;
        i += dec.step;
    }

    if (total_escaped <= max_escaped_bytes) {
        try w.writeByte('"');
        i = 0;
        while (i < raw.len) {
            const dec = utf8ReplacementEscapeLen(raw, i);
            const esc = escapeSingleCodepoint(dec.cp_slice, &cp_buf);
            try w.writeAll(esc);
            i += dec.step;
        }
        try w.writeByte('"');
        return false;
    }

    const budget = max_escaped_bytes -| trunc_marker.len;
    try w.writeByte('"');
    if (!keep_tail) {
        var used: usize = 0;
        i = 0;
        while (i < raw.len) {
            const dec = utf8ReplacementEscapeLen(raw, i);
            const esc = escapeSingleCodepoint(dec.cp_slice, &cp_buf);
            if (used + esc.len > budget) break;
            try w.writeAll(esc);
            used += esc.len;
            i += dec.step;
        }
        try w.writeAll(trunc_marker);
    } else {
        // Skip prefix codepoints until the remaining suffix fits within `budget`.
        var drop_escaped: usize = 0;
        const need_drop = total_escaped - budget;
        var start_idx: usize = 0;
        while (start_idx < raw.len and drop_escaped < need_drop) {
            const dec = utf8ReplacementEscapeLen(raw, start_idx);
            const esc = escapeSingleCodepoint(dec.cp_slice, &cp_buf);
            drop_escaped += esc.len;
            start_idx += dec.step;
        }
        try w.writeAll(trunc_marker);
        i = start_idx;
        while (i < raw.len) {
            const dec = utf8ReplacementEscapeLen(raw, i);
            const esc = escapeSingleCodepoint(dec.cp_slice, &cp_buf);
            try w.writeAll(esc);
            i += dec.step;
        }
    }
    try w.writeByte('"');
    return true;
}

fn readLinuxStatusFromFd(fd: std.posix.fd_t) ?OsMemorySample {
    var buf: [8192]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const rc = std.os.linux.read(fd, buf[total..].ptr, buf.len - total);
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
    return parseLinuxStatusMemory(buf[0..total]);
}

fn parseLinuxStatusKbValue(raw_rest: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, raw_rest, " \t\r");
    const sp = std.mem.indexOfAny(u8, trimmed, " \t") orelse return null;
    const num_str = trimmed[0..sp];
    if (num_str.len == 0) return null;
    for (num_str) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    const unit_str = std.mem.trim(u8, trimmed[sp..], " \t\r");
    if (!std.mem.eql(u8, unit_str, "kB")) return null;
    return std.fmt.parseInt(u64, num_str, 10) catch null;
}

fn parseLinuxStatusMemory(buf: []const u8) ?OsMemorySample {
    var vm_rss: ?u64 = null;
    var rss_anon: ?u64 = null;
    var rss_file: ?u64 = null;
    var rss_shmem: ?u64 = null;
    var found_mask: u4 = 0;

    var lines = std.mem.splitScalar(u8, buf, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:")) {
            if (parseLinuxStatusKbValue(line["VmRSS:".len..])) |v| {
                if (v > 0) vm_rss = v;
            }
            found_mask |= 1;
        } else if (std.mem.startsWith(u8, line, "RssAnon:")) {
            rss_anon = parseLinuxStatusKbValue(line["RssAnon:".len..]);
            found_mask |= 2;
        } else if (std.mem.startsWith(u8, line, "RssFile:")) {
            rss_file = parseLinuxStatusKbValue(line["RssFile:".len..]);
            found_mask |= 4;
        } else if (std.mem.startsWith(u8, line, "RssShmem:")) {
            rss_shmem = parseLinuxStatusKbValue(line["RssShmem:".len..]);
            found_mask |= 8;
        }
        if (found_mask == 0b1111) break;
    }

    const rss = vm_rss orelse return null;
    return .{
        .source = .linux_status,
        .rss_kb = rss,
        .rss_anon_kb = rss_anon,
        .rss_file_kb = rss_file,
        .rss_shmem_kb = rss_shmem,
    };
}

fn parseLinuxStatusVmRssKb(buf: []const u8) ?u64 {
    const sample = parseLinuxStatusMemory(buf) orelse return null;
    return sample.rss_kb;
}

fn writeMemorySampleV2Internal(
    out_buf: *[TRACE_SLOT_BYTES]u8,
    ts_ms: i64,
    run_id: *const [8]u8,
    sample_seq: u64,
    phase: SamplePhase,
    os_sample: ?OsMemorySample,
    view: ProcessMemoryView,
    trigger: ?SessionTriggerInfo,
    tier: FormatTier,
) ?[]const u8 {
    var w = std.Io.Writer.fixed(out_buf);
    var any_truncated = (tier != .full);
    w.print("{{\"type\":\"memory_sample\",\"v\":2,\"ts_ms\":{d},\"run_id\":\"{s}\",\"sample_seq\":{d},\"scope\":\"process\",\"phase\":\"{s}\"", .{
        ts_ms,
        run_id[0..],
        sample_seq,
        @tagName(phase),
    }) catch return null;

    if (os_sample) |os| {
        w.print(",\"source\":\"{s}\",\"rss_kb\":{d}", .{ @tagName(os.source), os.rss_kb }) catch return null;
        if (tier != .minimal) {
            if (os.rss_anon_kb) |v| w.print(",\"rss_anon_kb\":{d}", .{v}) catch return null;
            if (os.rss_file_kb) |v| w.print(",\"rss_file_kb\":{d}", .{v}) catch return null;
            if (os.rss_shmem_kb) |v| w.print(",\"rss_shmem_kb\":{d}", .{v}) catch return null;
            if (os.darwin_internal_kb) |v| w.print(",\"darwin_internal_kb\":{d}", .{v}) catch return null;
            if (os.darwin_external_kb) |v| w.print(",\"darwin_external_kb\":{d}", .{v}) catch return null;
            if (os.compressed_kb) |v| w.print(",\"compressed_kb\":{d}", .{v}) catch return null;
            if (os.phys_footprint_kb) |v| w.print(",\"phys_footprint_kb\":{d}", .{v}) catch return null;
        }
    }

    if (trigger) |tr| {
        const lin = tr.lineage;
        const id_cap: usize = switch (tier) {
            .full => 256,
            .compact => 96,
            .minimal => 48,
        };
        const role_cap: usize = switch (tier) {
            .full => 128,
            .compact => 48,
            .minimal => 32,
        };
        const wal_cap: usize = switch (tier) {
            .full => 512,
            .compact => 128,
            .minimal => 64,
        };
        w.writeAll(",\"session_id\":") catch return null;
        if (writeBoundedJsonString(&w, lin.session_id, id_cap, false) catch return null) any_truncated = true;
        w.writeAll(",\"parent_session_id\":") catch return null;
        if (writeBoundedJsonString(&w, lin.parent_session_id, id_cap, false) catch return null) any_truncated = true;
        w.writeAll(",\"root_session_id\":") catch return null;
        if (writeBoundedJsonString(&w, lin.root_session_id, id_cap, false) catch return null) any_truncated = true;
        w.writeAll(",\"role\":") catch return null;
        if (writeBoundedJsonString(&w, lin.role, role_cap, false) catch return null) any_truncated = true;
        w.print(",\"depth\":{d},\"is_child\":{s},\"wal_path\":", .{
            lin.depth,
            if (lin.is_child) "true" else "false",
        }) catch return null;
        if (writeBoundedJsonString(&w, lin.wal_path, wal_cap, true) catch return null) any_truncated = true;
        if (lin.owner_id) |oid| w.print(",\"owner_id\":{d}", .{oid}) catch return null;
        if (lin.session_epoch) |ep| w.print(",\"session_epoch\":{d}", .{ep}) catch return null;
        if (lin.branch_generation) |bg| w.print(",\"branch_generation\":{d}", .{bg}) catch return null;
        if (lin.turn_id) |tid| w.print(",\"turn_id\":{d}", .{tid}) catch return null;
    }

    w.print(",\"allocator\":\"{s}\"", .{@tagName(view.allocator_kind)}) catch return null;
    if (view.zig_live_bytes) |zl| w.print(",\"zig_live_bytes\":{d}", .{zl}) catch return null;
    if (view.zig_peak_bytes) |zp| w.print(",\"zig_peak_bytes\":{d}", .{zp}) catch return null;
    if (view.zig_backing_bytes) |zb| w.print(",\"zig_backing_bytes\":{d}", .{zb}) catch return null;
    w.print(",\"trace_overflow_live_bytes\":{d}", .{view.trace_overflow_live_bytes}) catch return null;

    w.print(",\"attribution_status\":\"{s}\",\"session_count\":{d},\"snapshot_age_ms\":{d}", .{
        @tagName(view.attribution_status),
        view.session_count,
        view.snapshot_age_ms,
    }) catch return null;

    if (view.attribution_status != .unavailable and tier != .minimal) {
        const l0_total = view.l0_current_prompt_bytes +| view.l0_retired_prompt_bytes +|
            view.l0_registry_tools_bytes +| view.l0_prefix_cache_bytes;
        w.print(",\"parts\":{{\"l0_bytes\":{d},\"l1_segments_bytes\":{d},\"history_conv_bytes\":{d},\"history_tool_result_bytes\":{d},\"history_index_bytes\":{d},\"l2_arena_bytes\":{d},\"tui_bytes\":{d}}}", .{
            l0_total,
            view.l1_segments_bytes,
            view.history_conv_bytes,
            view.history_tool_result_bytes,
            view.history_index_bytes,
            view.l2_arena_bytes,
            view.tui_bytes,
        }) catch return null;

        if (tier == .full) {
            if (trigger) |tr| {
                if (tr.owner_parts) |op| {
                    const op_l0 = op.l0_current_prompt_bytes +| op.l0_retired_prompt_bytes;
                    w.print(",\"owner_parts\":{{\"l0_bytes\":{d},\"l1_segments_bytes\":{d},\"history_conv_bytes\":{d},\"history_tool_result_bytes\":{d},\"history_index_bytes\":{d},\"l2_arena_bytes\":{d}}}", .{
                        op_l0,
                        op.l1_segments_bytes,
                        op.history_conv_bytes,
                        op.history_tool_result_bytes,
                        op.history_index_bytes,
                        op.l2_arena_bytes,
                    }) catch return null;
                }
            }

            const l1_slack = view.l1_segments_bytes -| view.l1_used_bytes;
            w.print(",\"detail\":{{\"l0_current_prompt_bytes\":{d},\"l0_retired_prompt_bytes\":{d},\"l0_registry_tools_bytes\":{d},\"l0_prefix_cache_bytes\":{d},\"l1_used_bytes\":{d},\"l1_slack_bytes\":{d},\"history_tool_content_bytes\":{d},\"history_tool_display_bytes\":{d}", .{
                view.l0_current_prompt_bytes,
                view.l0_retired_prompt_bytes,
                view.l0_registry_tools_bytes,
                view.l0_prefix_cache_bytes,
                view.l1_used_bytes,
                l1_slack,
                view.history_tool_content_bytes,
                view.history_tool_display_bytes,
            }) catch return null;

            const owner_l2_peak: ?usize = if (trigger) |tr|
                (if (tr.owner_parts) |op| (if (op.l2_step_peak_bytes > 0) op.l2_step_peak_bytes else null) else null)
            else
                view.l2_step_peak_bytes;
            const owner_l2_reset: ?bool = if (trigger) |tr|
                (if (tr.owner_parts) |op| op.l2_reset_ok else null)
            else
                view.l2_reset_ok;

            if (owner_l2_peak) |pk| w.print(",\"l2_step_peak_bytes\":{d}", .{pk}) catch return null;
            if (owner_l2_reset) |ok| w.print(",\"l2_reset_ok\":{s}", .{if (ok) "true" else "false"}) catch return null;
            if (view.tui_detail_valid) {
                w.print(",\"tui_row_cache_capacity_bytes\":{d},\"tui_frame_arena_capacity_bytes\":{d},\"tui_markdown_owned_bytes\":{d},\"tui_pending_stream_bytes\":{d}", .{
                    view.tui_row_cache_capacity_bytes,
                    view.tui_frame_arena_capacity_bytes,
                    view.tui_markdown_owned_bytes,
                    view.tui_pending_stream_bytes,
                }) catch return null;
            }
            w.writeByte('}') catch return null;
        }
    }

    if (any_truncated) {
        w.writeAll(",\"truncated\":true") catch return null;
    }

    w.writeByte('}') catch return null;
    return w.buffered();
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

test "SegmentStore 200-byte payload reports 1 MiB allocated capacity and maintains capacity across appends" {
    const gpa = std.testing.allocator;
    var store = SegmentStore.init();
    defer store.deinit(gpa);

    var payload: [200]u8 = @splat('x');
    _ = try store.append(gpa, &payload);
    try std.testing.expectEqual(@as(usize, 200), store.total_bytes);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), store.capacity_bytes);

    var extra: [500]u8 = @splat('y');
    _ = try store.append(gpa, &extra);
    try std.testing.expectEqual(@as(usize, 700), store.total_bytes);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), store.capacity_bytes);

    const big = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(big);
    @memset(big, 'z');
    _ = try store.append(gpa, big);
    try std.testing.expectEqual(@as(usize, 700 + 2 * 1024 * 1024), store.total_bytes);
    try std.testing.expectEqual(@as(usize, 3 * 1024 * 1024), store.capacity_bytes);

    store.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), store.capacity_bytes);
}

test "TrackingAllocator tracks alloc, resize, remap, free, peak, and cross-thread ownership transfer" {
    var tracker = TrackingAllocator.init(std.testing.allocator);
    const a = tracker.allocator();

    var buf = try a.alloc(u8, 128);
    try std.testing.expectEqual(@as(usize, 128), tracker.liveBytes());
    try std.testing.expectEqual(@as(usize, 128), tracker.peakLiveBytes());

    if (a.resize(buf, 256)) {
        buf = buf.ptr[0..256];
        try std.testing.expectEqual(@as(usize, 256), tracker.liveBytes());
        try std.testing.expectEqual(@as(usize, 256), tracker.peakLiveBytes());
    }

    buf = try a.realloc(buf, 512);
    try std.testing.expectEqual(@as(usize, 512), tracker.liveBytes());
    try std.testing.expectEqual(@as(usize, 512), tracker.peakLiveBytes());

    buf = try a.realloc(buf, 64);
    try std.testing.expectEqual(@as(usize, 64), tracker.liveBytes());
    try std.testing.expect(tracker.peakLiveBytes() >= 512);

    a.free(buf);
    try std.testing.expectEqual(@as(usize, 0), tracker.liveBytes());

    // Cross-thread allocation and free on different threads
    const Shared = struct {
        alloc: std.mem.Allocator,
        slice: []u8 = &.{},
    };
    var shared: Shared = .{ .alloc = a };
    const t = try std.Thread.spawn(.{}, struct {
        fn run(s: *Shared) void {
            s.slice = s.alloc.alloc(u8, 4096) catch unreachable;
            @memset(s.slice, 0xAB);
        }
    }.run, .{&shared});
    t.join();
    try std.testing.expectEqual(@as(usize, 4096), tracker.liveBytes());
    try std.testing.expect(tracker.peakLiveBytes() >= 4096);
    a.free(shared.slice);
    try std.testing.expectEqual(@as(usize, 0), tracker.liveBytes());
}

test "Linux status parser handles zero components, missing fields, malformed fields, and chunked pipe reads" {
    const with_zeros =
        "Name:\tzbit\n" ++
        "VmRSS:\t   1024 kB\n" ++
        "RssAnon:\t     0 kB\n" ++
        "RssFile:\t  1024 kB\n" ++
        "RssShmem:\t     0 kB\n";
    const s1 = parseLinuxStatusMemory(with_zeros).?;
    try std.testing.expectEqual(OsSampleSource.linux_status, s1.source);
    try std.testing.expectEqual(@as(u64, 1024), s1.rss_kb);
    try std.testing.expectEqual(@as(?u64, 0), s1.rss_anon_kb);
    try std.testing.expectEqual(@as(?u64, 1024), s1.rss_file_kb);
    try std.testing.expectEqual(@as(?u64, 0), s1.rss_shmem_kb);

    const missing_and_malformed =
        "VmRSS:\t  2048 kB\n" ++
        "RssAnon:\t   abc kB\n" ++
        "RssFile:\t   512\n" ++
        "RssShmem:\t  10 MB\n";
    const s2 = parseLinuxStatusMemory(missing_and_malformed).?;
    try std.testing.expectEqual(@as(u64, 2048), s2.rss_kb);
    try std.testing.expectEqual(@as(?u64, null), s2.rss_anon_kb);
    try std.testing.expectEqual(@as(?u64, null), s2.rss_file_kb);
    try std.testing.expectEqual(@as(?u64, null), s2.rss_shmem_kb);

    const signed_and_underscored =
        "VmRSS:\t  2048 kB\n" ++
        "RssAnon:\t  +100 kB\n" ++
        "RssFile:\t  1_00 kB\n" ++
        "RssShmem:\t  -50 kB\n";
    const s_bad = parseLinuxStatusMemory(signed_and_underscored).?;
    try std.testing.expectEqual(@as(u64, 2048), s_bad.rss_kb);
    try std.testing.expectEqual(@as(?u64, null), s_bad.rss_anon_kb);
    try std.testing.expectEqual(@as(?u64, null), s_bad.rss_file_kb);
    try std.testing.expectEqual(@as(?u64, null), s_bad.rss_shmem_kb);

    if (comptime builtin.os.tag == .linux) {
        var fds: [2]std.posix.fd_t = undefined;
        const rc = std.os.linux.pipe2(&fds, .{ .CLOEXEC = true });
        try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(rc));
        const rd_fd = fds[0];
        const wr_fd = fds[1];
        defer _ = std.os.linux.close(rd_fd);

        const payload =
            "Name:\tzbit\nVmPeak:\t 9999 kB\nVmRSS:\t 4096 kB\n" ++
            "RssAnon:\t 3000 kB\nRssFile:\t 1000 kB\nRssShmem:\t 96 kB\n";
        const writer = try std.Thread.spawn(.{}, struct {
            fn writeChunks(fd: std.posix.fd_t, data: []const u8) void {
                var off: usize = 0;
                while (off < data.len) {
                    const n = @min(@as(usize, 11), data.len - off);
                    const wrc = std.os.linux.write(fd, data[off..].ptr, n);
                    if (std.os.linux.errno(wrc) != .SUCCESS) break;
                    off += @intCast(wrc);
                }
                _ = std.os.linux.close(fd);
            }
        }.writeChunks, .{ wr_fd, payload });
        const s3 = readLinuxStatusFromFd(rd_fd).?;
        writer.join();
        try std.testing.expectEqual(@as(u64, 4096), s3.rss_kb);
        try std.testing.expectEqual(@as(?u64, 3000), s3.rss_anon_kb);
        try std.testing.expectEqual(@as(?u64, 1000), s3.rss_file_kb);
        try std.testing.expectEqual(@as(?u64, 96), s3.rss_shmem_kb);
    }
}

test "Darwin task_vm_info revision 0, revision 1, and BASIC fallback handling" {
    const rev1 = evalDarwinVmSample(0, darwin_rev1_count, .{
        .resident_size = 10 * 1024 * 1024,
        .internal = 6 * 1024 * 1024,
        .external = 0,
        .compressed = 512 * 1024,
        .phys_footprint = 7 * 1024 * 1024,
    }).?;
    try std.testing.expectEqual(OsSampleSource.darwin_vm, rev1.source);
    try std.testing.expectEqual(@as(u64, 10240), rev1.rss_kb);
    try std.testing.expectEqual(@as(?u64, 6144), rev1.darwin_internal_kb);
    try std.testing.expectEqual(@as(?u64, 0), rev1.darwin_external_kb);
    try std.testing.expectEqual(@as(?u64, 512), rev1.compressed_kb);
    try std.testing.expectEqual(@as(?u64, 7168), rev1.phys_footprint_kb);

    const rev0 = evalDarwinVmSample(0, darwin_rev0_count, .{
        .resident_size = 4096 * 1024,
        .internal = 2048 * 1024,
        .external = 1024 * 1024,
        .compressed = 0,
        .phys_footprint = 999999,
    }).?;
    try std.testing.expectEqual(OsSampleSource.darwin_vm, rev0.source);
    try std.testing.expectEqual(@as(u64, 4096), rev0.rss_kb);
    try std.testing.expectEqual(@as(?u64, 2048), rev0.darwin_internal_kb);
    try std.testing.expectEqual(@as(?u64, 1024), rev0.darwin_external_kb);
    try std.testing.expectEqual(@as(?u64, 0), rev0.compressed_kb);
    try std.testing.expectEqual(@as(?u64, null), rev0.phys_footprint_kb);

    // Failures or truncated counts trigger BASIC fallback (null return)
    try std.testing.expectEqual(@as(?OsMemorySample, null), evalDarwinVmSample(1, darwin_rev1_count, .{
        .resident_size = 4096 * 1024,
        .internal = 0,
        .external = 0,
        .compressed = 0,
        .phys_footprint = 0,
    }));
    try std.testing.expectEqual(@as(?OsMemorySample, null), evalDarwinVmSample(0, darwin_rev0_count - 1, .{
        .resident_size = 4096 * 1024,
        .internal = 0,
        .external = 0,
        .compressed = 0,
        .phys_footprint = 0,
    }));

    // BASIC fallback count validation
    try std.testing.expectEqual(@as(?OsMemorySample, null), evalDarwinBasicSample(1, darwin_basic_min_count, 4096 * 1024));
    try std.testing.expectEqual(@as(?OsMemorySample, null), evalDarwinBasicSample(0, darwin_basic_min_count - 1, 4096 * 1024));
    try std.testing.expectEqual(@as(?OsMemorySample, null), evalDarwinBasicSample(0, darwin_basic_min_count, 0));
    const basic_ok = evalDarwinBasicSample(0, darwin_basic_min_count, 8192 * 1024).?;
    try std.testing.expectEqual(OsSampleSource.darwin_basic, basic_ok.source);
    try std.testing.expectEqual(@as(u64, 8192), basic_ok.rss_kb);

    if (comptime builtin.os.tag == .macos) {
        const os_sample = readOsMemorySample(std.testing.io) orelse return error.TestUnexpectedResult;
        try std.testing.expect(os_sample.rss_kb > 0);
        try std.testing.expect(os_sample.source == .darwin_vm or os_sample.source == .darwin_basic);
        if (os_sample.source == .darwin_vm) {
            try std.testing.expect(os_sample.darwin_internal_kb != null);
            try std.testing.expect(os_sample.darwin_external_kb != null);
            try std.testing.expect(os_sample.compressed_kb != null);
        }
    }
}

test "trace_overflow_live_bytes stays accounted across pop until TracePopped.deinit and deinitTrace" {
    const io = std.testing.io;
    try std.testing.expectEqual(@as(usize, 0), traceOverflowLiveBytes());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ov-live.jsonl" });
    defer std.testing.allocator.free(trace_path);

    try std.testing.expect(initTraceFile(io, trace_path, .fromMode(0o600)));
    defer deinitTrace(io);

    var big_a: [5000]u8 = @splat('a');
    big_a[0] = '{';
    big_a[big_a.len - 1] = '}';
    tryEmitTraceJsonLine(io, .critical, &big_a);
    try std.testing.expectEqual(@as(usize, 5000), traceOverflowLiveBytes());

    var pop_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    var popped = popTraceLine(io, &pop_buf).?;
    // Moving ownership out of queue into TracePopped must keep live gauge unchanged until actual free
    try std.testing.expectEqual(@as(usize, 5000), traceOverflowLiveBytes());
    popped.deinit();
    try std.testing.expectEqual(@as(usize, 0), traceOverflowLiveBytes());

    // Emit another overflow line and close trace without popping; deinitTrace frees and clears gauge
    tryEmitTraceJsonLine(io, .critical, &big_a);
    try std.testing.expectEqual(@as(usize, 5000), traceOverflowLiveBytes());
    deinitTrace(io);
    try std.testing.expectEqual(@as(usize, 0), traceOverflowLiveBytes());
}

test "MemoryTelemetry v2 serialization fits within inline slot and uses zero hot-path allocations" {
    const io = std.testing.io;
    var counting = CountingAllocator.init(std.testing.allocator);
    var root_tracker = TrackingAllocator.init(counting.allocator());
    var backing_tracker = TrackingAllocator.init(std.testing.allocator);
    var tui_tracker = TrackingAllocator.init(root_tracker.allocator());

    var tel = MemoryTelemetry.init(io, .safe_page, &root_tracker, &backing_tracker, &tui_tracker);
    const live_root_buf = try root_tracker.allocator().alloc(u8, 6 * 1024 * 1024);
    defer root_tracker.allocator().free(live_root_buf);
    const live_tui_buf = try tui_tracker.allocator().alloc(u8, 128 * 1024);
    defer tui_tracker.allocator().free(live_tui_buf);

    tel.addRegistryToolsBytes(12345);
    tel.addPrefixCacheBytes(23456);
    tel.publishTuiSnapshot(io, .{
        .row_cache_capacity_bytes = 65536,
        .frame_arena_capacity_bytes = 32768,
        .markdown_owned_bytes = 4096,
        .pending_stream_bytes = 512,
    });

    counting.resetCounts();
    const h = tel.registerSession();
    tel.publishSession(h, .{
        .session_epoch = 3,
        .snapshot_ts_ms = traceNowMs(io),
        .snapshot_seq = 9,
        .l0_current_prompt_bytes = 10000,
        .l0_retired_prompt_bytes = 2000,
        .l1_segments_bytes = 1048576,
        .l1_used_bytes = 200,
        .history_conv_bytes = 1024,
        .history_tool_result_bytes = 8192,
        .history_tool_content_bytes = 6000,
        .history_tool_display_bytes = 1500,
        .history_index_bytes = 512,
        .l2_arena_bytes = 4194304,
        .l2_step_peak_bytes = 8388608,
        .l2_reset_ok = true,
    });
    const view = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(AttributionStatus.complete, view.attribution_status);
    try std.testing.expectEqual(@as(usize, 1), view.session_count);

    var worst_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    var long_wal_buf: [512]u8 = @splat('w');
    @memcpy(long_wal_buf[0..5], "/tmp/");
    const line = formatMemorySampleV2Buf(
        &worst_buf,
        1800000000000,
        &tel.run_id,
        std.math.maxInt(u64),
        .turn_post_reset,
        .{
            .source = .linux_status,
            .rss_kb = 9999999,
            .rss_anon_kb = 8888888,
            .rss_file_kb = 1111111,
            .rss_shmem_kb = 0,
        },
        view,
        .{
            .lineage = .{
                .session_id = "sub_1234567890_abcdef",
                .parent_session_id = "root_1234567890",
                .root_session_id = "root_1234567890",
                .role = "implementer",
                .depth = 2,
                .is_child = true,
                .wal_path = &long_wal_buf,
                .owner_id = h.owner_id,
                .session_epoch = 3,
                .branch_generation = 4,
                .turn_id = 99,
            },
            .owner_parts = .{
                .l0_current_prompt_bytes = 10000,
                .l0_retired_prompt_bytes = 2000,
                .l1_segments_bytes = 1048576,
                .l1_used_bytes = 200,
                .history_conv_bytes = 1024,
                .history_tool_result_bytes = 8192,
                .history_tool_content_bytes = 6000,
                .history_tool_display_bytes = 1500,
                .history_index_bytes = 512,
                .l2_arena_bytes = 4194304,
                .l2_step_peak_bytes = 8388608,
                .l2_reset_ok = true,
            },
        },
    ).?;
    try std.testing.expect(line.len <= TRACE_SLOT_BYTES);
    tel.unregisterSession(h);
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 2), obj.get("v").?.integer);
    try std.testing.expectEqualStrings("turn_post_reset", obj.get("phase").?.string);
    try std.testing.expectEqualStrings("safe_page", obj.get("allocator").?.string);
    try std.testing.expect(obj.get("zig_backing_bytes") != null);
    try std.testing.expect(obj.get("parts") != null);
    try std.testing.expect(obj.get("owner_parts") != null);
    try std.testing.expect(obj.get("detail") != null);
    try std.testing.expectEqual(@as(i64, 0), obj.get("rss_shmem_kb").?.integer);

    // Enqueueing via trace queue must use inline slot, zero overflow allocations
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "v2-inline.jsonl" });
    defer std.testing.allocator.free(trace_path);
    try std.testing.expect(initTraceFile(io, trace_path, .fromMode(0o600)));
    defer deinitTrace(io);

    tryEmitTraceJsonLine(io, .ui, line);
    try std.testing.expectEqual(@as(usize, 0), traceOverflowLiveBytes());
    var pop_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    var popped = popTraceLine(io, &pop_buf).?;
    defer popped.deinit();
    try std.testing.expect(popped.overflow_owned == null);
    try std.testing.expectEqualStrings(line, popped.slice);
}

test "MemoryTelemetry trigger sample omits cross-session L2 details when owner lacks them" {
    const io = std.testing.io;
    var root_tracker = TrackingAllocator.init(std.testing.allocator);
    var tel = MemoryTelemetry.init(io, .other, &root_tracker, null, null);

    const h1 = tel.registerSession();
    defer tel.unregisterSession(h1);
    tel.publishSession(h1, .{
        .l2_arena_bytes = 4096,
        .l2_step_peak_bytes = 8388608,
        .l2_reset_ok = true,
    });

    const h2 = tel.registerSession();
    defer tel.unregisterSession(h2);

    var buf: [TRACE_SLOT_BYTES]u8 = undefined;
    const with_empty_owner = tel.formatSampleLine(io, &buf, .turn_post_reset, .{
        .lineage = .{ .session_id = "s_b", .parent_session_id = "", .root_session_id = "s_b", .role = "root", .owner_id = h2.owner_id },
        .owner_parts = .{
            .l2_step_peak_bytes = 0,
            .l2_reset_ok = null,
        },
    }).?;
    try std.testing.expect(std.mem.indexOf(u8, with_empty_owner, "\"l2_step_peak_bytes\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, with_empty_owner, "\"l2_reset_ok\"") == null);

    const without_owner = tel.formatSampleLine(io, &buf, .session_change, .{
        .lineage = .{ .session_id = "s_c", .parent_session_id = "", .root_session_id = "s_c", .role = "root", .owner_id = 99999 },
        .owner_parts = null,
    }).?;
    try std.testing.expect(std.mem.indexOf(u8, without_owner, "\"l2_step_peak_bytes\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_owner, "\"l2_reset_ok\"") == null);
}

test "MemoryTelemetry 128-slot saturation reports partial and recovers to complete on unregister" {
    const io = std.testing.io;
    var root_tracker = TrackingAllocator.init(std.testing.allocator);
    var tel = MemoryTelemetry.init(io, .other, &root_tracker, null, null);

    var handles: [MAX_SESSION_SLOTS]SessionHandle = undefined;
    for (&handles) |*h| {
        h.* = tel.registerSession();
        try std.testing.expect(h.slot_index != null);
    }
    const overflow_h = tel.registerSession();
    try std.testing.expect(overflow_h.slot_index == null);

    const v_partial = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(AttributionStatus.partial, v_partial.attribution_status);
    try std.testing.expectEqual(@as(usize, MAX_SESSION_SLOTS + 1), v_partial.session_count);

    tel.unregisterSession(overflow_h);
    const v_ok = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(AttributionStatus.complete, v_ok.attribution_status);
    try std.testing.expectEqual(@as(usize, MAX_SESSION_SLOTS), v_ok.session_count);

    for (handles) |h| tel.unregisterSession(h);
    const v_empty = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(@as(usize, 0), v_empty.session_count);
}

test "MemoryTelemetry rejects P > Z as partial while preserving raw values and rejects stale reused handles" {
    const io = std.testing.io;
    var root_tracker = TrackingAllocator.init(std.testing.allocator);
    var tel = MemoryTelemetry.init(io, .other, &root_tracker, null, null);

    // 1. P > Z must downgrade to .partial (never .complete) and keep raw counts
    const h1 = tel.registerSession();
    tel.publishSession(h1, .{
        .snapshot_ts_ms = traceNowMs(io),
        .l0_current_prompt_bytes = 4096,
        .l1_segments_bytes = 1048576,
    });
    const v_inconsistent = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(AttributionStatus.partial, v_inconsistent.attribution_status);
    try std.testing.expectEqual(@as(usize, 0), v_inconsistent.zig_live_bytes.?);
    try std.testing.expectEqual(@as(usize, 1048576), v_inconsistent.l1_segments_bytes);

    // 2. Slot reuse: stale handle from h1 cannot mark dirty, overwrite, or unregister h2
    tel.unregisterSession(h1);
    const buf = try root_tracker.allocator().alloc(u8, 2 * 1024 * 1024);
    defer root_tracker.allocator().free(buf);

    const h2 = tel.registerSession();
    try std.testing.expectEqual(h1.slot_index, h2.slot_index);
    try std.testing.expect(h2.generation > h1.generation);
    tel.publishSession(h2, .{
        .snapshot_ts_ms = traceNowMs(io),
        .l0_current_prompt_bytes = 1234,
    });

    // Stale h1 operations must all be ignored
    tel.markSessionDirty(h1);
    tel.publishSession(h1, .{ .l0_current_prompt_bytes = 999999 });
    tel.unregisterSession(h1);

    const v_h2 = tel.captureSnapshot(traceNowMs(io));
    try std.testing.expectEqual(AttributionStatus.complete, v_h2.attribution_status);
    try std.testing.expectEqual(@as(usize, 1), v_h2.session_count);
    try std.testing.expectEqual(@as(usize, 1234), v_h2.l0_current_prompt_bytes);

    tel.unregisterSession(h2);
}

test "MemoryTelemetry bounded formatting safely truncates multibyte UTF-8, control chars, and 4KB+ lineage fields" {
    const io = std.testing.io;
    var root_tracker = TrackingAllocator.init(std.testing.allocator);
    const buf = try root_tracker.allocator().alloc(u8, 2 * 1024 * 1024);
    defer root_tracker.allocator().free(buf);

    var tel = MemoryTelemetry.init(io, .safe_page, &root_tracker, &root_tracker, null);
    const h = tel.registerSession();
    defer tel.unregisterSession(h);

    // Construct pathological 4KB+ multibyte UTF-8 + control character lineage fields
    var utf8_wal: [1800]u8 = undefined;
    var wi: usize = 0;
    const utf8_unit = "/用户工作区\x01\"\\测试";
    while (wi + utf8_unit.len <= utf8_wal.len) : (wi += utf8_unit.len) {
        @memcpy(utf8_wal[wi .. wi + utf8_unit.len], utf8_unit);
    }
    @memset(utf8_wal[wi..], 'a');

    var huge_id: [1500]u8 = undefined;
    var hi: usize = 0;
    const id_unit = "会话\x02id_";
    while (hi + id_unit.len <= huge_id.len) : (hi += id_unit.len) {
        @memcpy(huge_id[hi .. hi + id_unit.len], id_unit);
    }
    @memset(huge_id[hi..], 'x');

    var out_buf: [TRACE_SLOT_BYTES]u8 = undefined;
    const line = formatMemorySampleV2Buf(
        &out_buf,
        std.math.maxInt(i64),
        &tel.run_id,
        std.math.maxInt(u64),
        .turn_post_reset,
        .{
            .source = .linux_status,
            .rss_kb = std.math.maxInt(u64),
            .rss_anon_kb = std.math.maxInt(u64),
            .rss_file_kb = std.math.maxInt(u64),
            .rss_shmem_kb = std.math.maxInt(u64),
        },
        .{
            .allocator_kind = .safe_page,
            .zig_live_bytes = std.math.maxInt(usize),
            .zig_peak_bytes = std.math.maxInt(usize),
            .zig_backing_bytes = std.math.maxInt(usize),
            .trace_overflow_live_bytes = std.math.maxInt(usize),
            .attribution_status = .complete,
            .session_count = std.math.maxInt(usize),
            .snapshot_age_ms = std.math.maxInt(u64),
            .l0_current_prompt_bytes = 1000,
            .l1_segments_bytes = 1048576,
        },
        .{
            .lineage = .{
                .session_id = &huge_id,
                .parent_session_id = &huge_id,
                .root_session_id = &huge_id,
                .role = &huge_id,
                .depth = 65535,
                .is_child = true,
                .wal_path = &utf8_wal,
                .owner_id = std.math.maxInt(u64),
                .session_epoch = std.math.maxInt(u64),
                .branch_generation = std.math.maxInt(u32),
                .turn_id = std.math.maxInt(u64),
            },
        },
    ).?;

    try std.testing.expect(line.len <= TRACE_SLOT_BYTES);
    try std.testing.expect(std.unicode.utf8ValidateSlice(line));
    try std.testing.expect(std.mem.indexOf(u8, line, "...[truncated]") != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("memory_sample", obj.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 2), obj.get("v").?.integer);
    try std.testing.expect(std.mem.endsWith(u8, obj.get("session_id").?.string, "...[truncated]"));
    try std.testing.expect(std.mem.startsWith(u8, obj.get("wal_path").?.string, "...[truncated]"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(obj.get("wal_path").?.string));
}
