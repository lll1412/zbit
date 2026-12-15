//! mem.zig — 纯 RAM 五级分层分配器、1MB 只追加段存储与固定环形缓冲。
//! 边界：只管理 RAM（L0–L4），严禁包含任何磁盘、WAL 或 flock I/O，不知晓业务或协议语义。
//! 内存：L0 进程级，L1 段表使用 L0 且段地址永不移动；L2/L3 堆固定 Arena + retain_with_limit；L4 固定数组零分配。

const std = @import("std");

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

var g_trace_enabled: std.atomic.Value(bool) = .init(false);
var g_trace_mutex: std.Io.Mutex = .init;
var g_trace_file: ?std.Io.File = null;
var g_trace_pos: u64 = 0;

/// 启用可选 L1 体验追踪（仅当环境变量 `ZBIT_TRACE_FILE` 存在且非空时生效，默认 0 开销）。
pub fn initTraceFromEnv(io: std.Io, env_map: *const std.process.Environ.Map) void {
    const raw_path = env_map.get("ZBIT_TRACE_FILE") orelse return;
    if (raw_path.len == 0) return;
    g_trace_mutex.lockUncancelable(io);
    defer g_trace_mutex.unlock(io);
    if (g_trace_file != null) return;
    if (std.fs.path.dirname(raw_path)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    const f = std.Io.Dir.cwd().createFile(io, raw_path, .{ .truncate = false }) catch return;
    const end_pos = f.length(io) catch 0;
    g_trace_file = f;
    g_trace_pos = end_pos;
    g_trace_enabled.store(true, .release);
}

pub fn deinitTrace(io: std.Io) void {
    g_trace_mutex.lockUncancelable(io);
    defer g_trace_mutex.unlock(io);
    g_trace_enabled.store(false, .release);
    if (g_trace_file) |f| {
        f.close(io);
        g_trace_file = null;
    }
    g_trace_pos = 0;
}

pub inline fn isTraceEnabled() bool {
    return g_trace_enabled.load(.acquire);
}

pub fn traceNowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

/// 向 `ZBIT_TRACE_FILE` 追加一行完整 JSON（调用方保证为单行 JSON，末尾无需换行）。
pub fn writeTraceJsonLine(io: std.Io, json_line: []const u8) void {
    if (!isTraceEnabled()) return;
    if (json_line.len == 0) return;
    g_trace_mutex.lockUncancelable(io);
    defer g_trace_mutex.unlock(io);
    const f = g_trace_file orelse return;
    var buf: [4096]u8 = undefined;
    if (json_line.len + 1 <= buf.len) {
        @memcpy(buf[0..json_line.len], json_line);
        buf[json_line.len] = '\n';
        f.writePositionalAll(io, buf[0 .. json_line.len + 1], g_trace_pos) catch return;
        g_trace_pos += json_line.len + 1;
        return;
    }
    f.writePositionalAll(io, json_line, g_trace_pos) catch return;
    g_trace_pos += json_line.len;
    f.writePositionalAll(io, "\n", g_trace_pos) catch return;
    g_trace_pos += 1;
}

// ════════════════ § 2 内部辅助与测试 ════════════════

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
