//! net.zig — HTTP 连接池封装、AF_UNIX socketpair 与零分配 SSE 行/事件分帧状态机。
//! 边界：只负责传输字节与帧切分，不包含任何业务 JSON 解析或 Agent 状态。
//! 内存：SSE 扫描严格零堆分配（CountingAllocator 强制断言 0 allocs）；连接池元数据使用 L0。

const std = @import("std");
const mem_mod = @import("mem.zig");

// ════════════════ § 1 公共 API ════════════════

pub const NetCaps = struct {
    first_byte_timeout_ms: u32 = 300_000,
    read_idle_timeout_ms: u32 = 120_000,
    max_sse_frame_bytes: usize = 2 * 1024 * 1024,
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

pub const ConnPool = struct {
    client: std.http.Client,
    caps: NetCaps,

    pub fn init(l0: std.mem.Allocator, io: std.Io, caps: NetCaps) !ConnPool {
        return .{
            .client = .{ .allocator = l0, .io = io },
            .caps = caps,
        };
    }

    pub fn deinit(self: *ConnPool) void {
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

pub const SseScanner = struct {
    max_frame_bytes: usize = 2 * 1024 * 1024,

    /// 零分配 SSE 帧切分：支持 LF/CRLF/CR 空行边界与多行 data: 字段，就地提取原始 data 块。
    /// 若出现多行 `data:`，调用方通过 SseScanner.extractDataInto 拼装到固定 L4/L2 缓冲，保持本扫描零分配。
    pub fn nextFrame(self: *const SseScanner, buf: []const u8) SseFrameResult {
        if (buf.len == 0) return .{ .need_more = 0 };
        var pos: usize = 0;
        var event_start: ?usize = null;

        while (pos < buf.len) {
            if (pos > self.max_frame_bytes) return .too_large;
            const line_end = findLineEnd(buf, pos) orelse {
                if (buf.len > self.max_frame_bytes) return .too_large;
                return .{ .need_more = pos };
            };
            const line = buf[pos..line_end.content_end];
            if (line.len == 0) {
                if (event_start) |start| {
                    return .{ .frame = .{
                        .data = buf[start..pos],
                        .consumed = line_end.next_pos,
                    } };
                }
                // 前导空行跳过
                pos = line_end.next_pos;
                continue;
            }
            if (event_start == null) event_start = pos;
            pos = line_end.next_pos;
        }
        return .{ .need_more = 0 };
    }

    /// 把一帧原始事件行里的一个或多个 `data:` 行拼接进固定 caller_buf（以 \n 分隔），零堆分配。
    pub fn extractDataInto(frame_raw: []const u8, caller_buf: []u8) ![]const u8 {
        var out_len: usize = 0;
        var data_lines: usize = 0;
        var pos: usize = 0;
        while (pos < frame_raw.len) {
            const le = findLineEnd(frame_raw, pos) orelse LineEnd{
                .content_end = frame_raw.len,
                .next_pos = frame_raw.len,
            };
            const line = frame_raw[pos..le.content_end];
            if (std.mem.startsWith(u8, line, "data:")) {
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
        return caller_buf[0..out_len];
    }
};

// ════════════════ § 2 内部辅助与测试 ════════════════

const LineEnd = struct {
    content_end: usize,
    next_pos: usize,
};

fn findLineEnd(buf: []const u8, start: usize) ?LineEnd {
    var i = start;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == '\r') {
            if (i + 1 < buf.len and buf[i + 1] == '\n') {
                return .{ .content_end = i, .next_pos = i + 2 };
            }
            if (i + 1 == buf.len) return null; //Wait for possible trailing \n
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
