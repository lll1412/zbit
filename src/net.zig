//! net.zig — HTTP 连接池封装、AF_UNIX socketpair 与零分配 SSE 行/事件分帧状态机。
//! 边界：只负责传输字节与帧切分，不包含任何业务 JSON 解析或 Agent 状态。
//! 内存：SSE 扫描严格零堆分配（CountingAllocator 强制断言 0 allocs）；连接池元数据使用 L0。

const std = @import("std");
const mem_mod = @import("mem.zig");

// ════════════════ § 1 公共 API ════════════════

pub const NetCaps = struct {
    first_byte_timeout_ms: u32 = 300_000,
    read_idle_timeout_ms: u32 = 120_000,
    attempt_timeout_ms: u32 = 0,
    max_sse_frame_bytes: usize = 2 * 1024 * 1024,
};

/// 跨线程 HTTP 传输取消与唤醒信号：通过非阻塞唤醒管道立即打断 poll 等待，并在锁保护下 shutdown 在途 socket。
pub const CancelSignal = struct {
    mutex: std.Io.Mutex = .init,
    read_fd: std.posix.fd_t = -1,
    write_fd: std.posix.fd_t = -1,
    active_sock_fd: std.posix.fd_t = -1,
    cancelled_through: std.atomic.Value(u64) = .init(0),
    cancelled_single: std.atomic.Value(u64) = .init(0),

    pub fn init(io: std.Io) !CancelSignal {
        const fds = try createNonBlockingPipe(io);
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
        };
    }

    pub fn deinit(self: *CancelSignal, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        const rfd = self.read_fd;
        const wfd = self.write_fd;
        self.read_fd = -1;
        self.write_fd = -1;
        self.active_sock_fd = -1;
        self.mutex.unlock(io);
        if (rfd >= 0) (std.Io.File{ .handle = rfd, .flags = .{ .nonblocking = true } }).close(io);
        if (wfd >= 0) (std.Io.File{ .handle = wfd, .flags = .{ .nonblocking = true } }).close(io);
    }

    /// 触发至 `epoch` 为止的取消信号，唤醒所有等待线程并立即打断在途 socket 读阻塞。
    pub fn triggerEpoch(self: *CancelSignal, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (epoch > self.cancelled_through.load(.acquire)) {
            self.cancelled_through.store(epoch, .release);
        }
        self.wakeLocked();
    }

    /// Wake the active request without cancelling earlier queued epochs.
    pub fn triggerSingle(self: *CancelSignal, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.cancelled_single.store(epoch, .release);
        self.wakeLocked();
    }

    /// 触发当前信号的简化入口（用于独立单次请求取消）。
    pub fn trigger(self: *CancelSignal, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = self.cancelled_through.load(.acquire);
        if (cur == 0) {
            self.cancelled_through.store(1, .release);
        } else {
            self.cancelled_through.store(cur, .release);
        }
        self.wakeLocked();
    }

    /// 仅当 `epoch` 尚未被取消时排空管道内旧唤醒字节；绝不误清已到达的新取消信号。
    pub fn prepareEpoch(self: *CancelSignal, io: std.Io, epoch: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.isCancelledFor(epoch)) return;
        self.drainPipeLocked();
    }

    pub fn isCancelledFor(self: *const CancelSignal, epoch: u64) bool {
        return self.cancelled_through.load(.acquire) >= epoch or self.cancelled_single.load(.acquire) == epoch;
    }

    /// 绑定当前尝试的底层 socket fd（`borrowed_in_cb` 至 `detachSocket` 为止）；若已取消则返回 `error.Interrupted`。
    pub fn attachSocket(self: *CancelSignal, io: std.Io, epoch: u64, sock_fd: std.posix.fd_t) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.isCancelledFor(epoch)) return error.Interrupted;
        self.active_sock_fd = sock_fd;
    }

    pub fn detachSocket(self: *CancelSignal, io: std.Io, sock_fd: std.posix.fd_t) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.active_sock_fd == sock_fd) self.active_sock_fd = -1;
    }

    fn wakeLocked(self: *CancelSignal) void {
        if (self.write_fd >= 0) {
            const byte = [1]u8{1};
            while (true) {
                const rc = std.posix.system.write(self.write_fd, &byte, 1);
                switch (std.posix.errno(rc)) {
                    .INTR => continue,
                    else => break,
                }
            }
        }
        if (self.active_sock_fd >= 0) {
            _ = std.posix.system.shutdown(self.active_sock_fd, std.posix.SHUT.RDWR);
        }
    }

    fn drainPipeLocked(self: *CancelSignal) void {
        if (self.read_fd < 0) return;
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = std.posix.system.read(self.read_fd, &buf, buf.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                },
                .INTR => continue,
                else => break,
            }
        }
    }
};

pub const CancelWatch = struct {
    /// borrowed_in_cb: must remain valid for the duration of the wait/request.
    signal: ?*CancelSignal = null,
    epoch: u64 = 1,
    /// borrowed_in_cb: optional legacy atomic cancel flag.
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    pub fn isCancelled(self: CancelWatch) bool {
        if (self.cancel_flag) |cf| {
            if (cf.load(.acquire)) return true;
        }
        if (self.signal) |sig| {
            return sig.isCancelledFor(self.epoch);
        }
        return false;
    }
};

/// 等待 socket 可读或取消信号唤醒；超时返回 `error.ConnectionTimedOut`，取消返回 `error.Interrupted`。
pub fn waitReadableOrCancel(io: std.Io, sock_fd: std.posix.fd_t, watch: CancelWatch, timeout_ms: u32) !void {
    if (watch.isCancelled()) return error.Interrupted;
    if (sock_fd < 0) return;
    const os_tag = @import("builtin").os.tag;
    if (os_tag != .linux and !os_tag.isDarwin()) return;

    const start_ms = nowMonotonicMsNet(io);
    while (true) {
        if (watch.isCancelled()) return error.Interrupted;

        var slice_ms: i32 = -1;
        if (timeout_ms > 0) {
            const elapsed_i64 = nowMonotonicMsNet(io) - start_ms;
            const elapsed: u64 = @intCast(@max(@as(i64, 0), elapsed_i64));
            if (elapsed >= timeout_ms) return error.ConnectionTimedOut;
            const rem: u64 = @as(u64, timeout_ms) - elapsed;
            slice_ms = @intCast(@min(rem, @as(u64, std.math.maxInt(i32))));
        }

        const wake_fd: std.posix.fd_t = if (watch.signal) |sig| blk: {
            sig.mutex.lockUncancelable(io);
            defer sig.mutex.unlock(io);
            if (sig.isCancelledFor(watch.epoch)) return error.Interrupted;
            break :blk sig.read_fd;
        } else -1;

        if (watch.cancel_flag != null and (slice_ms < 0 or slice_ms > 25)) {
            slice_ms = 25;
        }

        var fds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 1;
        fds[0] = .{
            .fd = sock_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        };
        if (wake_fd >= 0) {
            fds[1] = .{
                .fd = wake_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            nfds = 2;
        }

        const ready = try std.posix.poll(fds[0..nfds], slice_ms);
        if (watch.isCancelled()) return error.Interrupted;
        if (ready == 0) continue;

        if (nfds == 2 and (fds[1].revents & std.posix.POLL.IN) != 0) {
            if (watch.signal) |sig| {
                sig.mutex.lockUncancelable(io);
                const cancelled = sig.isCancelledFor(watch.epoch);
                if (!cancelled) sig.drainPipeLocked();
                sig.mutex.unlock(io);
                if (cancelled) return error.Interrupted;
            }
        }

        const rev = fds[0].revents;
        if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
            return;
        }
    }
}

/// Enforces a hard deadline on blocking socket reads (`receiveHead`, error-body reads, `fetchModels`)
/// without `SO_RCVTIMEO` (which triggers `EAGAIN` panics in Zig 0.17.1 Debug `netReadPosix`).
/// `watch` holds borrowed pointers valid between `begin()` and `end()`.
pub const SocketDeadlineGuard = struct {
    io: std.Io,
    sock_fd: std.posix.fd_t,
    timeout_ms: u32,
    watch: CancelWatch = .{},
    done_read_fd: std.posix.fd_t = -1,
    done_write_fd: std.posix.fd_t = -1,
    timed_out: std.atomic.Value(bool) = .init(false),
    group: std.Io.Group = .init,
    started: bool = false,

    pub fn begin(self: *SocketDeadlineGuard) void {
        if (self.sock_fd < 0 or self.timeout_ms == 0) return;
        const os_tag = @import("builtin").os.tag;
        if (os_tag != .linux and !os_tag.isDarwin()) return;
        const fds = createNonBlockingPipe(self.io) catch return;
        self.done_read_fd = fds[0];
        self.done_write_fd = fds[1];
        self.started = true;
        self.group.concurrent(self.io, watchTask, .{self}) catch {
            self.started = false;
            (std.Io.File{ .handle = self.done_read_fd, .flags = .{ .nonblocking = true } }).close(self.io);
            (std.Io.File{ .handle = self.done_write_fd, .flags = .{ .nonblocking = true } }).close(self.io);
            self.done_read_fd = -1;
            self.done_write_fd = -1;
        };
    }

    pub fn end(self: *SocketDeadlineGuard) void {
        if (self.started) {
            if (self.done_write_fd >= 0) {
                const byte = [1]u8{1};
                while (true) {
                    const rc = std.posix.system.write(self.done_write_fd, &byte, 1);
                    switch (std.posix.errno(rc)) {
                        .INTR => continue,
                        else => break,
                    }
                }
            }
            self.group.await(self.io) catch {};
            self.started = false;
        }
        if (self.done_read_fd >= 0) {
            (std.Io.File{ .handle = self.done_read_fd, .flags = .{ .nonblocking = true } }).close(self.io);
            self.done_read_fd = -1;
        }
        if (self.done_write_fd >= 0) {
            (std.Io.File{ .handle = self.done_write_fd, .flags = .{ .nonblocking = true } }).close(self.io);
            self.done_write_fd = -1;
        }
    }

    pub fn didTimeOut(self: *const SocketDeadlineGuard) bool {
        return self.timed_out.load(.acquire);
    }

    fn watchTask(self: *SocketDeadlineGuard) void {
        const start_ms = nowMonotonicMsNet(self.io);
        while (true) {
            if (self.watch.isCancelled()) {
                if (self.sock_fd >= 0) _ = std.posix.system.shutdown(self.sock_fd, std.posix.SHUT.RDWR);
                return;
            }
            const elapsed_i64 = nowMonotonicMsNet(self.io) - start_ms;
            const elapsed: u64 = @intCast(@max(@as(i64, 0), elapsed_i64));
            if (elapsed >= self.timeout_ms) {
                self.timed_out.store(true, .release);
                if (self.sock_fd >= 0) _ = std.posix.system.shutdown(self.sock_fd, std.posix.SHUT.RDWR);
                return;
            }
            const rem: u64 = @as(u64, self.timeout_ms) - elapsed;
            const slice_ms: i32 = if (self.watch.cancel_flag != null or self.watch.signal != null)
                @intCast(@min(rem, @as(u64, 25)))
            else
                @intCast(@min(rem, @as(u64, std.math.maxInt(i32))));

            var fds = [_]std.posix.pollfd{.{
                .fd = self.done_read_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&fds, slice_ms) catch return;
            if (ready > 0 and (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                return;
            }
        }
    }
};

/// 为底层 TCP/Unix socket 设置接收超时（POSIX SO_RCVTIMEO）；仅作尽最大努力保护，避免死连接永久挂死。
pub fn setSocketRecvTimeout(fd: std.posix.fd_t, timeout_ms: u32) void {
    const os_tag = @import("builtin").os.tag;
    if ((os_tag != .linux and !os_tag.isDarwin()) or fd < 0 or timeout_ms == 0) return;
    const tv = std.posix.timeval{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    std.posix.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&tv),
    ) catch {};
}

pub const SseFrameScratch = struct {
    /// borrowed_in_cb: valid until returned via `ConnPool.releaseSseScratch` or `ConnPool.deinit`.
    raw: []u8,
    /// borrowed_in_cb: valid until returned via `ConnPool.releaseSseScratch` or `ConnPool.deinit`.
    data: []u8,
};

pub const ConnPool = struct {
    client: std.http.Client,
    caps: NetCaps,
    scratch_mutex: std.Io.Mutex = .init,
    free_scratches: std.ArrayList(SseFrameScratch) = .empty,

    pub fn init(l0: std.mem.Allocator, io: std.Io, caps: NetCaps) !ConnPool {
        return .{
            .client = .{ .allocator = l0, .io = io },
            .caps = caps,
        };
    }

    /// Acquires reusable SSE framing buffers of at least `cap_bytes` (`borrowed_in_cb` until `releaseSseScratch`).
    pub fn acquireSseScratch(self: *ConnPool, io: std.Io, cap_bytes: usize) !SseFrameScratch {
        const alloc = self.client.allocator;
        self.scratch_mutex.lockUncancelable(io);
        while (self.free_scratches.items.len > 0) {
            const s = self.free_scratches.pop().?;
            if (s.raw.len >= cap_bytes and s.data.len >= cap_bytes) {
                self.scratch_mutex.unlock(io);
                return s;
            }
            alloc.free(s.raw);
            alloc.free(s.data);
        }
        self.scratch_mutex.unlock(io);
        const raw = try alloc.alloc(u8, cap_bytes);
        errdefer alloc.free(raw);
        const data = try alloc.alloc(u8, cap_bytes);
        return .{ .raw = raw, .data = data };
    }

    /// Returns leased SSE framing buffers (`borrowed_in_cb`) back to `ConnPool` for reuse.
    pub fn releaseSseScratch(self: *ConnPool, io: std.Io, scratch: SseFrameScratch) void {
        const alloc = self.client.allocator;
        self.scratch_mutex.lockUncancelable(io);
        defer self.scratch_mutex.unlock(io);
        self.free_scratches.append(alloc, scratch) catch {
            alloc.free(scratch.raw);
            alloc.free(scratch.data);
        };
    }

    pub fn deinit(self: *ConnPool) void {
        const alloc = self.client.allocator;
        for (self.free_scratches.items) |s| {
            alloc.free(s.raw);
            alloc.free(s.data);
        }
        self.free_scratches.deinit(alloc);
        self.client.deinit();
    }
};

pub const UnixSocketPair = struct {
    server_fd: std.posix.fd_t,
    client_fd: std.posix.fd_t,

    pub fn create() !UnixSocketPair {
        const os_tag = @import("builtin").os.tag;
        const native_sock_cloexec = comptime (os_tag == .linux);
        var fds: [2]std.posix.fd_t = .{ -1, -1 };
        const stype: u32 = if (native_sock_cloexec)
            @intCast(std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC)
        else
            @intCast(std.posix.SOCK.STREAM);
        const rc = std.posix.system.socketpair(std.posix.AF.UNIX, stype, 0, &fds);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (comptime !native_sock_cloexec) {
                    const cloexec_arg: c_int = @intCast(std.posix.FD_CLOEXEC);
                    _ = std.posix.system.fcntl(fds[0], std.posix.F.SETFD, cloexec_arg);
                    _ = std.posix.system.fcntl(fds[1], std.posix.F.SETFD, cloexec_arg);
                }
                if (comptime (os_tag.isDarwin() and @hasDecl(std.posix.SO, "NOSIGPIPE"))) {
                    const one: c_int = 1;
                    std.posix.setsockopt(fds[0], std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
                    std.posix.setsockopt(fds[1], std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&one)) catch {};
                }
                return .{ .server_fd = fds[0], .client_fd = fds[1] };
            },
            else => return error.SocketPairFailed,
        }
    }

    pub fn serverFile(self: UnixSocketPair) std.Io.File {
        return .{ .handle = self.server_fd, .flags = .{ .nonblocking = false } };
    }

    pub fn clientFile(self: UnixSocketPair) std.Io.File {
        return .{ .handle = self.client_fd, .flags = .{ .nonblocking = false } };
    }
};

pub const SseFrameResult = union(enum) {
    frame: struct { data: []const u8, consumed: usize }, // borrowed_in_cb
    need_more: usize,
    eof,
    too_large,
    protocol_err,
};

pub const SseScanCursor = struct {
    line_start: usize = 0,
    scan_pos: usize = 0,
    event_start: ?usize = null,
    examined_bytes: usize = 0,

    pub fn reset(self: *SseScanCursor) void {
        self.line_start = 0;
        self.scan_pos = 0;
        self.event_start = null;
    }
};

pub const SseScanner = struct {
    max_frame_bytes: usize = 2 * 1024 * 1024,

    /// 零分配 SSE 帧切分：支持 LF/CRLF/CR 空行边界与多行 data: 字段，就地提取原始 data 块。
    /// 返回的 `.frame.data` 为 `borrowed_in_cb`（指向输入 `buf` 切片）；若出现多行 `data:`，调用方通过 `extractDataInto` 拼装到固定缓冲。
    pub fn nextFrame(self: *const SseScanner, buf: []const u8) SseFrameResult {
        var cursor: SseScanCursor = .{};
        return self.nextFrameIncremental(buf, &cursor, false);
    }

    /// 增量 SSE 帧切分：复用 `cursor` 避免半帧重复从头扫描，并在 `at_eof=true` 时提交末尾独立 `\r` 分隔符。
    /// `buf` 为 `borrowed_in_cb`；返回的 `.frame.data` 借用 `buf` 内存，有效至下次修改或消费 `buf` 为止。
    pub fn nextFrameIncremental(
        self: *const SseScanner,
        buf: []const u8,
        cursor: *SseScanCursor,
        at_eof: bool,
    ) SseFrameResult {
        if (buf.len == 0) {
            cursor.reset();
            return if (at_eof) .eof else .{ .need_more = 0 };
        }
        if (cursor.line_start > buf.len or cursor.scan_pos < cursor.line_start or cursor.scan_pos > buf.len) {
            cursor.reset();
        }

        while (cursor.line_start < buf.len) {
            const frame_origin = cursor.event_start orelse cursor.line_start;
            if (cursor.line_start - frame_origin > self.max_frame_bytes) return .too_large;

            const line_end = findLineEndEof(buf, cursor.scan_pos, at_eof, &cursor.examined_bytes) orelse {
                if (buf.len - frame_origin > self.max_frame_bytes) return .too_large;
                if (!at_eof and buf.len > cursor.line_start and buf[buf.len - 1] == '\r') {
                    cursor.scan_pos = buf.len - 1;
                } else {
                    cursor.scan_pos = buf.len;
                }
                return .{ .need_more = cursor.line_start };
            };
            const line = buf[cursor.line_start..line_end.content_end];
            if (line.len == 0) {
                if (cursor.event_start) |start| {
                    const res: SseFrameResult = .{ .frame = .{
                        .data = buf[start..cursor.line_start],
                        .consumed = line_end.next_pos,
                    } };
                    cursor.reset();
                    return res;
                }
                // 前导空行跳过
                cursor.line_start = line_end.next_pos;
                cursor.scan_pos = line_end.next_pos;
                continue;
            }
            if (cursor.event_start == null) cursor.event_start = cursor.line_start;
            cursor.line_start = line_end.next_pos;
            cursor.scan_pos = line_end.next_pos;
        }
        return if (at_eof) .eof else .{ .need_more = cursor.line_start };
    }

    pub const SseFrameMeta = struct {
        data: []const u8, // borrowed_in_cb（指向调用方传入的 caller_buf）
        is_error_event: bool = false,
    };

    /// 解析一帧原始 SSE 事件里的 `event:` 元信息与拼接后的 `data:` 行（零堆分配）。
    /// `frame_raw` 为 `borrowed_in_cb`；输出字节复制到 `caller_buf` 并返回 `borrowed_in_cb` 视图 `data`。
    pub fn extractFrameInto(frame_raw: []const u8, caller_buf: []u8) !SseFrameMeta {
        var out_len: usize = 0;
        var data_lines: usize = 0;
        var is_error_event = false;
        var pos: usize = 0;
        while (pos < frame_raw.len) {
            var dummy_examined: usize = 0;
            const le = findLineEndEof(frame_raw, pos, true, &dummy_examined) orelse LineEnd{
                .content_end = frame_raw.len,
                .next_pos = frame_raw.len,
            };
            const line = frame_raw[pos..le.content_end];
            if (std.mem.startsWith(u8, line, "event:")) {
                const ev_val = std.mem.trim(u8, line["event:".len..], " \t\r");
                if (std.mem.eql(u8, ev_val, "error")) {
                    is_error_event = true;
                }
            } else if (std.mem.startsWith(u8, line, "data:")) {
                var val = line["data:".len..];
                if (val.len > 0 and val[0] == ' ') val = val[1..];
                if (data_lines > 0) {
                    if (out_len + 1 > caller_buf.len) return error.BufferTooSmall;
                    caller_buf[out_len] = '\n';
                    out_len += 1;
                }
                if (out_len + val.len > caller_buf.len) return error.BufferTooSmall;
                @memcpy(caller_buf[out_len .. out_len + val.len], val);
                out_len += val.len;
                data_lines += 1;
            }
            pos = le.next_pos;
        }
        return .{
            .data = caller_buf[0..out_len],
            .is_error_event = is_error_event,
        };
    }

    /// 把一帧原始事件行里的一个或多个 `data:` 行拼接进固定 `caller_buf`（以 `\n` 分隔），零堆分配。
    /// `frame_raw` 为 `borrowed_in_cb`；返回的切片指向 `caller_buf`（`borrowed_in_cb`）。
    pub fn extractDataInto(frame_raw: []const u8, caller_buf: []u8) ![]const u8 {
        return (try extractFrameInto(frame_raw, caller_buf)).data;
    }
};

// ════════════════ § 2 内部辅助与测试 ════════════════

fn nowMonotonicMsNet(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn setCloexecAndNonblock(fd: std.posix.fd_t) !void {
    const cloexec_arg: c_int = @intCast(std.posix.FD_CLOEXEC);
    _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, cloexec_arg);
    const cur_fl = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (cur_fl < 0) return error.PipeFailed;
    const nonblock_bit: c_int = @intCast(@as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK"));
    const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, @as(c_int, @intCast(cur_fl)) | nonblock_bit);
    if (rc < 0) return error.PipeFailed;
}

fn createNonBlockingPipe(io: std.Io) ![2]std.posix.fd_t {
    const os_tag = @import("builtin").os.tag;
    var fds: [2]std.posix.fd_t = .{ -1, -1 };
    if (comptime os_tag == .linux) {
        const rc = std.posix.system.pipe2(&fds, std.posix.O{ .CLOEXEC = true, .NONBLOCK = true });
        switch (std.posix.errno(rc)) {
            .SUCCESS => return fds,
            else => return error.PipeFailed,
        }
    } else {
        const rc = std.posix.system.pipe(&fds);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                errdefer {
                    if (fds[0] >= 0) (std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } }).close(io);
                    if (fds[1] >= 0) (std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } }).close(io);
                }
                try setCloexecAndNonblock(fds[0]);
                try setCloexecAndNonblock(fds[1]);
                return fds;
            },
            else => return error.PipeFailed,
        }
    }
}

const LineEnd = struct {
    content_end: usize,
    next_pos: usize,
};

fn findLineEnd(buf: []const u8, start: usize) ?LineEnd {
    var examined: usize = 0;
    return findLineEndEof(buf, start, false, &examined);
}

fn findLineEndEof(buf: []const u8, start: usize, at_eof: bool, examined_bytes: *usize) ?LineEnd {
    var i = start;
    while (i < buf.len) : (i += 1) {
        examined_bytes.* += 1;
        if (buf[i] == '\r') {
            if (i + 1 < buf.len) {
                examined_bytes.* += 1;
                if (buf[i + 1] == '\n') {
                    return .{ .content_end = i, .next_pos = i + 2 };
                }
            }
            if (i + 1 == buf.len and !at_eof) return null; //Wait for possible trailing \n
            return .{ .content_end = i, .next_pos = i + 1 };
        }
        if (buf[i] == '\n') {
            return .{ .content_end = i, .next_pos = i + 1 };
        }
    }
    return null;
}

test "SseScanner zero allocations across LF, CRLF, CR and multiline data" {
    var counting = mem_mod.CountingAllocator.init(std.testing.allocator);
    _ = counting.allocator();
    const scanner: SseScanner = .{};

    const stream = ": keepalive\r\n\r\ndata: {\"a\":1}\r\ndata: {\"b\":2}\r\n\r\ndata: [DONE]\n\n";
    var out_buf: [256]u8 = undefined;

    // Frame 1: comment only -> extractDataInto produces empty
    const r1 = scanner.nextFrame(stream);
    switch (r1) {
        .frame => |f| {
            const d1 = try SseScanner.extractDataInto(f.data, &out_buf);
            try std.testing.expectEqualStrings("", d1);

            // Frame 2: multiline data
            const r2 = scanner.nextFrame(stream[f.consumed..]);
            switch (r2) {
                .frame => |f2| {
                    const d2 = try SseScanner.extractDataInto(f2.data, &out_buf);
                    try std.testing.expectEqualStrings("{\"a\":1}\n{\"b\":2}", d2);

                    // Frame 3: [DONE]
                    const r3 = scanner.nextFrame(stream[f.consumed + f2.consumed ..]);
                    switch (r3) {
                        .frame => |f3| {
                            const d3 = try SseScanner.extractDataInto(f3.data, &out_buf);
                            try std.testing.expectEqualStrings("[DONE]", d3);
                        },
                        else => return error.TestUnexpectedResult,
                    }
                },
                else => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}

test "UnixSocketPair creates bidirectional connected fds" {
    const io = std.testing.io;
    const pair = try UnixSocketPair.create();
    const s = pair.serverFile();
    const c = pair.clientFile();
    defer s.close(io);
    defer c.close(io);

    try c.writeStreamingAll(io, "ping");
    var buf: [16]u8 = undefined;
    var r = s.reader(io, &buf);
    const line = try r.interface.take(4);
    try std.testing.expectEqualStrings("ping", line);
    setSocketRecvTimeout(pair.client_fd, 50);
}

test "SseScanner handles split CRLF boundary and too_large with zero allocations" {
    var counting = mem_mod.CountingAllocator.init(std.testing.allocator);
    _ = counting.allocator();
    const scanner: SseScanner = .{ .max_frame_bytes = 64 };

    // Split right after trailing '\r' (could be followed by '\n')
    const partial = "data: hello\r";
    switch (scanner.nextFrame(partial)) {
        .need_more => {},
        else => return error.TestUnexpectedResult,
    }

    var big: [128]u8 = undefined;
    @memset(&big, 'a');
    switch (scanner.nextFrame(&big)) {
        .too_large => {},
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}

test "SseScanner incremental cursor avoids rescanning and flushes trailing CR at EOF" {
    var counting = mem_mod.CountingAllocator.init(std.testing.allocator);
    _ = counting.allocator();
    const scanner: SseScanner = .{ .max_frame_bytes = 256 };

    const stream = "data: {\"a\":1}\r\rdata: [DONE]\r\r";
    var cursor: SseScanCursor = .{};

    // Feed up to the first frame + partial second frame ending in first \r
    const split1 = "data: {\"a\":1}\r\rdata: [DONE]\r".len;
    switch (scanner.nextFrameIncremental(stream[0..split1], &cursor, false)) {
        .frame => |f| {
            var out: [64]u8 = undefined;
            const d = try SseScanner.extractDataInto(f.data, &out);
            try std.testing.expectEqualStrings("{\"a\":1}", d);
            // Remaining starts at `data: [DONE]\r` without final `\r`
            const rem = stream[f.consumed..split1];
            switch (scanner.nextFrameIncremental(rem, &cursor, false)) {
                .need_more => {},
                else => return error.TestUnexpectedResult,
            }
            // Now deliver final `\r` at EOF
            switch (scanner.nextFrameIncremental(stream[f.consumed..], &cursor, true)) {
                .frame => |f2| {
                    const d2 = try SseScanner.extractDataInto(f2.data, &out);
                    try std.testing.expectEqualStrings("[DONE]", d2);
                },
                else => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}

test "CancelSignal wakes waitReadableOrCancel immediately on stalled socket and honors timeout" {
    const io = std.testing.io;
    const pair = try UnixSocketPair.create();
    const s = pair.serverFile();
    const c = pair.clientFile();
    defer s.close(io);
    defer c.close(io);

    // 1. Timeout when no data arrives and not cancelled
    try std.testing.expectError(
        error.ConnectionTimedOut,
        waitReadableOrCancel(io, pair.server_fd, .{}, 25),
    );

    // 2. CancelSignal wakes blocked waitReadableOrCancel immediately (before 5s timeout)
    var sig = try CancelSignal.init(io);
    defer sig.deinit(io);
    sig.prepareEpoch(io, 1);

    const Trigger = struct {
        io: std.Io,
        sig: *CancelSignal,
        fn run(self: @This()) void {
            self.io.sleep(.fromMilliseconds(15), .awake) catch {};
            self.sig.triggerEpoch(self.io, 1);
        }
    };
    var g: std.Io.Group = .init;
    try g.concurrent(io, Trigger.run, .{Trigger{ .io = io, .sig = &sig }});
    const t0 = nowMonotonicMsNet(io);
    try std.testing.expectError(
        error.Interrupted,
        waitReadableOrCancel(io, pair.server_fd, .{ .signal = &sig, .epoch = 1 }, 5_000),
    );
    const elapsed = nowMonotonicMsNet(io) - t0;
    try g.await(io);
    try std.testing.expect(elapsed < 1_000);

    // 3. Epoch separation: epoch 2 is NOT cancelled by epoch 1 trigger, and prepareEpoch(2) drains pipe
    sig.prepareEpoch(io, 2);
    try std.testing.expect(!sig.isCancelledFor(2));
    try c.writeStreamingAll(io, "ok");
    try waitReadableOrCancel(io, pair.server_fd, .{ .signal = &sig, .epoch = 2 }, 500);
}

test "SocketDeadlineGuard shuts down stalled blocking read after timeout" {
    const io = std.testing.io;
    const pair = try UnixSocketPair.create();
    const s = pair.serverFile();
    const c = pair.clientFile();
    defer s.close(io);
    defer c.close(io);

    var guard: SocketDeadlineGuard = .{
        .io = io,
        .sock_fd = pair.server_fd,
        .timeout_ms = 30,
    };
    guard.begin();
    defer guard.end();

    var buf: [16]u8 = undefined;
    var r = s.reader(io, &buf);
    var dst: [8]u8 = undefined;
    const n = r.interface.readSliceShort(&dst) catch 0;
    try std.testing.expectEqual(@as(usize, 0), n);
    try std.testing.expect(guard.didTimeOut());
}

test "qa SseScanner incremental >32 KiB frame advances scan_pos monotonically with 0 allocations" {
    const gpa = std.testing.allocator;
    var counting = mem_mod.CountingAllocator.init(gpa);
    _ = counting.allocator();
    const scanner: SseScanner = .{ .max_frame_bytes = 256 * 1024 };

    const body_len: usize = 40 * 1024;
    var frame_buf = try gpa.alloc(u8, body_len + 32);
    defer gpa.free(frame_buf);
    @memcpy(frame_buf[0..6], "data: ");
    @memset(frame_buf[6 .. 6 + body_len], 'a');
    frame_buf[6 + body_len] = '\r';
    frame_buf[6 + body_len + 1] = '\r';
    const total_len = 6 + body_len + 2;

    var cursor: SseScanCursor = .{};
    var pos: usize = 1024;
    var prev_scan_pos: usize = 0;
    var scan_work_bytes: usize = 0;
    while (pos < total_len - 1) : (pos += 1024) {
        switch (scanner.nextFrameIncremental(frame_buf[0..pos], &cursor, false)) {
            .need_more => {
                try std.testing.expect(cursor.scan_pos >= prev_scan_pos);
                scan_work_bytes += (pos - prev_scan_pos);
                prev_scan_pos = cursor.scan_pos;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    switch (scanner.nextFrameIncremental(frame_buf[0..total_len], &cursor, true)) {
        .frame => |f| {
            scan_work_bytes += (total_len - prev_scan_pos);
            try std.testing.expectEqual(total_len, f.consumed);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(scan_work_bytes <= total_len + 1024);
    try std.testing.expect(cursor.examined_bytes <= total_len + 1024);
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}

test "qa SseScanner 1-byte CRLF fragmentation scans linearly with error event detection" {
    const gpa = std.testing.allocator;
    var counting = mem_mod.CountingAllocator.init(gpa);
    _ = counting.allocator();
    const scanner: SseScanner = .{ .max_frame_bytes = 64 * 1024 };

    const stream =
        "event: message\r\ndata: {\"a\":1}\r\n\r\n" ++
        "event: error\r\ndata: {\"error\":\"boom\"}\r\n\r\n";

    var cursor: SseScanCursor = .{};
    var frame_count: usize = 0;
    var err_events: usize = 0;
    var start: usize = 0;
    var end: usize = 1;
    var scan_advances: usize = 0;
    var last_scan: usize = 0;
    var data_buf: [256]u8 = undefined;

    while (end <= stream.len) : (end += 1) {
        const prev_scan = last_scan;
        switch (scanner.nextFrameIncremental(stream[start..end], &cursor, end == stream.len)) {
            .need_more => {
                try std.testing.expect(cursor.scan_pos >= prev_scan);
                scan_advances += (cursor.scan_pos - prev_scan);
                last_scan = cursor.scan_pos;
            },
            .frame => |f| {
                const meta = try SseScanner.extractFrameInto(f.data, &data_buf);
                if (meta.is_error_event) err_events += 1;
                frame_count += 1;
                start += f.consumed;
                last_scan = 0;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 2), frame_count);
    try std.testing.expectEqual(@as(usize, 1), err_events);
    try std.testing.expect(scan_advances <= stream.len);
    try std.testing.expect(cursor.examined_bytes <= stream.len + 16);
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_calls);
}
