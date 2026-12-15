//! llm.zig — OpenAI 兼容 Chat Completions 流式客户端、3 层解帧汇流与 Usage/缓存统计。
//! 边界：输入 = 已定稿消息片段(SendPart) + 冻结工具表；输出 = Delta 事件流与 TurnStats。
//! 不持有对话状态、不执行工具、不直接管理 TCP/TLS 连接池（由 net.zig 提供）。
//! 内存：请求组装临时使用 L2 (turn_arena)；SSE 解帧扫描复用调用方提供的 L4 frame_buf（热循环 0 分配）。

const std = @import("std");
const net = @import("net.zig");
const mem_mod = @import("mem.zig");

// ════════════════ § 1 公共 API ════════════════

pub const ConnPoolAlias = net.ConnPool;
pub const NetCapsAlias = net.NetCaps;
pub const CancelSignal = net.CancelSignal;
pub const CancelWatch = net.CancelWatch;

pub fn initConnPool(l0: std.mem.Allocator, io: std.Io) !ConnPoolAlias {
    return net.ConnPool.init(l0, io, .{});
}

pub fn initConnPoolWithCaps(l0: std.mem.Allocator, io: std.Io, caps: NetCapsAlias) !ConnPoolAlias {
    return net.ConnPool.init(l0, io, caps);
}

/// 全局 FIFO 推理许可闸门：严格仅包裹单次 HTTP 推理尝试，在工具执行、审批、子会话等待与重试退避前释放。
pub const InferenceGate = struct {
    const Waiter = struct {
        granted: bool = false,
        in_queue: bool = false,
        prev: ?*Waiter = null,
        next: ?*Waiter = null,
    };

    pub const Permit = struct {
        /// borrowed_in_cb: valid for the lifetime of the enclosing `InferenceGate`.
        gate: ?*InferenceGate = null,
        io: std.Io = undefined,
        released: bool = true,

        pub fn release(self: *Permit) void {
            if (self.released) return;
            self.released = true;
            if (self.gate) |g| {
                g.releaseSlot(self.io);
                self.gate = null;
            }
        }
    };

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    max_concurrent: u32 = 8,
    active: u32 = 0,
    head: ?*Waiter = null,
    tail: ?*Waiter = null,

    pub fn init(max_concurrent: u32) InferenceGate {
        return .{ .max_concurrent = max_concurrent };
    }

    pub fn activeCount(self: *InferenceGate, io: std.Io) u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.active;
    }

    pub fn wakeWaiters(self: *InferenceGate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }

    pub fn acquire(self: *InferenceGate, io: std.Io, watch: CancelWatch) !Permit {
        if (watch.isCancelled()) return error.Interrupted;
        if (self.max_concurrent == 0) return .{ .gate = null, .io = io, .released = true };

        self.mutex.lockUncancelable(io);
        if (self.head == null and self.active < self.max_concurrent) {
            self.active += 1;
            self.mutex.unlock(io);
            return .{ .gate = self, .io = io, .released = false };
        }

        var waiter: Waiter = .{};
        self.appendWaiterLocked(&waiter);

        while (!waiter.granted) {
            if (watch.isCancelled()) {
                self.removeWaiterLocked(&waiter);
                self.mutex.unlock(io);
                return error.Interrupted;
            }
            self.cond.waitTimeout(io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    if (waiter.granted) {
                        self.releaseLocked(io);
                    } else {
                        self.removeWaiterLocked(&waiter);
                    }
                    self.mutex.unlock(io);
                    return error.Canceled;
                },
            };
        }

        if (watch.isCancelled()) {
            self.releaseLocked(io);
            self.mutex.unlock(io);
            return error.Interrupted;
        }
        self.mutex.unlock(io);
        return .{ .gate = self, .io = io, .released = false };
    }

    fn releaseSlot(self: *InferenceGate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.releaseLocked(io);
        self.mutex.unlock(io);
    }

    fn releaseLocked(self: *InferenceGate, io: std.Io) void {
        if (self.active > 0) self.active -= 1;
        while (self.active < self.max_concurrent) {
            const first = self.popHeadLocked() orelse break;
            first.granted = true;
            self.active += 1;
        }
        self.cond.broadcast(io);
    }

    fn appendWaiterLocked(self: *InferenceGate, w: *Waiter) void {
        w.prev = self.tail;
        w.next = null;
        w.in_queue = true;
        if (self.tail) |t| {
            t.next = w;
        } else {
            self.head = w;
        }
        self.tail = w;
    }

    fn popHeadLocked(self: *InferenceGate) ?*Waiter {
        const first = self.head orelse return null;
        self.head = first.next;
        if (self.head) |h| {
            h.prev = null;
        } else {
            self.tail = null;
        }
        first.prev = null;
        first.next = null;
        first.in_queue = false;
        return first;
    }

    fn removeWaiterLocked(self: *InferenceGate, w: *Waiter) void {
        if (!w.in_queue) return;
        if (w.prev) |p| {
            p.next = w.next;
        } else {
            self.head = w.next;
        }
        if (w.next) |n| {
            n.prev = w.prev;
        } else {
            self.tail = w.prev;
        }
        w.prev = null;
        w.next = null;
        w.in_queue = false;
    }
};

pub const SendPart = union(enum) {
    raw_json: []const u8, // immutable_shared（L1 预序列化 JSON 片段）
    escaped_text: []const u8,
    attachment_blob: struct { id: u64, mime: []const u8, bytes: []const u8 }, // borrowed_in_cb: verified private blob, never a path
};

pub const FinishReason = enum {
    stop,
    tool_calls,
    length,
    content_filter,
    err,
    unknown,
};

pub const DiscardReason = enum {
    retryable_http,
    eof_before_commit,
    malformed_stream,
    truncated_length,
};

pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cache_reported: bool = false,
    prompt_estimated: bool = false,
    completion_estimated: bool = false,
    cache_n: u64 = 0,
    reasoning_tokens: ?u64 = null,
};

pub const TurnStats = struct {
    finish: FinishReason = .unknown,
    saw_finish_reason: bool = false,
    saw_terminal_finish: bool = false,
    saw_stream_error: bool = false,
    usage: Usage = .{},
    attempt_id: u64 = 0,
    sse_frames: u32 = 0,
    elapsed_ms: u64 = 0,
    decode_ms: u64 = 0,
    headers_ms: u64 = 0,
    ttft_ms: u64 = 0,
    first_text_ms: u64 = 0,
    retry_count: u8 = 0,
    tok_per_sec: f64 = 0,
    rate_estimated: bool = false,
};

pub const Delta = union(enum) {
    text: []const u8, // borrowed_in_cb
    reasoning: []const u8, // borrowed_in_cb
    tool_arg_bytes: usize,
    tool_begin: struct { index: u16, id: []const u8, name: []const u8 }, // borrowed_in_cb
    tool_args: struct { index: u16, chunk: []const u8 }, // borrowed_in_cb
    tool_ready: struct { index: u16, attempt_id: u64, args_sha256: [32]u8 },
    attempt_discarded: struct { attempt_id: u64, reason: DiscardReason },
    finish: FinishReason,
    usage: Usage,
};

pub const ReasoningHistory = enum { keep, drop };

pub const RetryPolicy = struct {
    max_retries: u8 = 3,
    base_backoff_ms: u32 = 250,
    max_backoff_ms: u32 = 4000,
};

pub const StreamOptions = struct {
    reasoning_effort: ?[]const u8 = null,
    enable_thinking: ?bool = null,
    preserve_thinking: ?bool = null,
    reasoning_history: ReasoningHistory = .keep,
    retry: RetryPolicy = .{},
    /// borrowed_in_cb: optional legacy atomic cancel flag.
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    /// borrowed_in_cb: optional generation-epoch + wakeup-pipe cancel watch.
    cancel_watch: ?CancelWatch = null,
    /// borrowed_in_cb: optional global FIFO concurrency gate (wraps strictly one HTTP attempt).
    inference_gate: ?*InferenceGate = null,
    /// Optional per-attempt wall-clock timeout override in ms (0 uses `pool.caps.attempt_timeout_ms`).
    attempt_timeout_ms: u32 = 0,
    /// borrowed_in_cb: optional pre-attempt admission hook invoked before each HTTP attempt (attempt_idx 0..N).
    before_attempt: ?*const fn (ctx: *anyopaque, attempt_idx: usize) anyerror!void = null,
    /// borrowed_in_cb: context pointer passed to `before_attempt`.
    before_attempt_ctx: ?*anyopaque = null,
    err_detail: ?*[]u8 = null,
};

pub const RequestParts = struct {
    endpoint_url: []const u8,
    api_key: []const u8 = "",
    header_json: []const u8,
    parts: []const SendPart,
    tools_json: []const u8 = "[]",
    tail_json: []const u8 = "",
    opts: StreamOptions = .{},
};

/// 将不可变图片二进制编码为 OpenAI `data:{mime};base64,{b64}` URL（owned_transfer）
pub fn encodeDataUriBase64(alloc: std.mem.Allocator, mime: []const u8, bytes: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(bytes.len);
    const prefix = try alloc.print("data:{s};base64,", .{mime});
    defer alloc.free(prefix);
    const out = try alloc.alloc(u8, prefix.len + b64_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = enc.encode(out[prefix.len..], bytes);
    return out;
}

pub fn streamChat(
    io: std.Io,
    pool: *net.ConnPool,
    turn_arena: std.mem.Allocator,
    frame_buf: []u8,
    req_parts: RequestParts,
    attempt_id: u64,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
) !TurnStats {
    if (frame_buf.len < 512) return error.FrameBufferTooSmall;

    const url = try buildCompletionsUrl(turn_arena, req_parts.endpoint_url);
    const uri = try std.Uri.parse(url);
    const payload = try assembleRequestJson(turn_arena, req_parts);

    const auth_hdr: std.http.Client.Request.Headers.Value = if (req_parts.api_key.len > 0)
        .{ .override = try turn_arena.print("Bearer {s}", .{req_parts.api_key}) }
    else
        .omit;

    const max_attempts: usize = @as(usize, req_parts.opts.retry.max_retries) + 1;
    const watch = effectiveStreamWatch(req_parts.opts);
    const max_sse_frame_bytes: usize = @max(@as(usize, 256), pool.caps.max_sse_frame_bytes);
    const caller_half = frame_buf.len / 2;
    var raw_buf: []u8 = frame_buf[0..caller_half];
    var data_buf: []u8 = frame_buf[caller_half..];
    var leased_scratch: ?net.SseFrameScratch = null;
    defer if (leased_scratch) |ls| pool.releaseSseScratch(io, ls);
    var dom_arena: std.heap.ArenaAllocator = .init(pool.client.allocator);
    defer dom_arena.deinit();
    var attempt_idx: usize = 0;

    while (attempt_idx < max_attempts) : (attempt_idx += 1) {
        if (watch.isCancelled()) return error.Interrupted;
        if (req_parts.opts.before_attempt) |ba| {
            const ba_ctx = req_parts.opts.before_attempt_ctx orelse ctx;
            try ba(ba_ctx, attempt_idx);
        }
        const cur_attempt_id = attempt_id + attempt_idx;
        const outcome = try runSingleStreamAttempt(
            io,
            pool,
            turn_arena,
            &raw_buf,
            &data_buf,
            &leased_scratch,
            &dom_arena,
            max_sse_frame_bytes,
            req_parts,
            uri,
            auth_hdr,
            payload,
            cur_attempt_id,
            attempt_idx,
            max_attempts,
            watch,
            on_delta,
            ctx,
        );
        switch (outcome) {
            .ok => |stats| return stats,
            .retry => |r| {
                try on_delta(ctx, .{ .attempt_discarded = .{
                    .attempt_id = cur_attempt_id,
                    .reason = .retryable_http,
                } });
                try sleepCancelableWatch(io, r.delay_ms, watch);
            },
        }
    }

    return error.HttpRateLimited;
}

const AttemptOutcome = union(enum) {
    ok: TurnStats,
    retry: struct { delay_ms: u64 },
};

fn effectiveStreamWatch(opts: StreamOptions) CancelWatch {
    if (opts.cancel_watch) |cw| {
        return .{
            .signal = cw.signal,
            .epoch = cw.epoch,
            .cancel_flag = opts.cancel_flag orelse cw.cancel_flag,
        };
    }
    return .{ .cancel_flag = opts.cancel_flag };
}

fn remainingAttemptTimeoutMs(phase_cap_ms: u32, attempt_cap_ms: u32, attempt_start_ms: i64, io: std.Io) ?u32 {
    if (attempt_cap_ms == 0) return phase_cap_ms;
    const elapsed_i64 = nowMs(io) - attempt_start_ms;
    const elapsed: u64 = @intCast(@max(@as(i64, 0), elapsed_i64));
    if (elapsed >= attempt_cap_ms) return null;
    const rem_attempt: u32 = @intCast(@min(@as(u64, attempt_cap_ms) - elapsed, @as(u64, std.math.maxInt(u32))));
    if (phase_cap_ms == 0) return rem_attempt;
    return @min(phase_cap_ms, rem_attempt);
}

// Zig applies keep_alive when it receives response headers. Before then a
// cancelled or timed-out socket can still look idle to Request.deinit().
fn finishRequest(request: *std.http.Client.Request) void {
    if (!request.keep_alive) {
        if (request.connection) |conn| conn.closing = true;
    }
    request.deinit();
}

fn runSingleStreamAttempt(
    io: std.Io,
    pool: *net.ConnPool,
    turn_arena: std.mem.Allocator,
    raw_buf_ptr: *[]u8,
    data_buf_ptr: *[]u8,
    leased_scratch_ptr: *?net.SseFrameScratch,
    dom_arena: *std.heap.ArenaAllocator,
    max_sse_frame_bytes: usize,
    req_parts: RequestParts,
    uri: std.Uri,
    auth_hdr: std.http.Client.Request.Headers.Value,
    payload: []u8,
    cur_attempt_id: u64,
    attempt_idx: usize,
    max_attempts: usize,
    watch: CancelWatch,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
) !AttemptOutcome {
    var permit: ?InferenceGate.Permit = if (req_parts.opts.inference_gate) |gate|
        try gate.acquire(io, watch)
    else
        null;
    defer if (permit) |*p| p.release();

    if (watch.isCancelled()) return error.Interrupted;
    const attempt_start_ms = nowMs(io);
    const attempt_cap_ms: u32 = if (req_parts.opts.attempt_timeout_ms > 0)
        req_parts.opts.attempt_timeout_ms
    else
        pool.caps.attempt_timeout_ms;

    var request = pool.client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .authorization = auth_hdr,
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
    }) catch |err| {
        if (watch.isCancelled()) return error.Interrupted;
        if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
        }
        return err;
    };
    defer finishRequest(&request);

    const sock_fd: std.posix.fd_t = if (request.connection) |conn| conn.stream_reader.stream.socket.handle else -1;
    var attached_sock = false;
    if (watch.signal) |sig| {
        if (sock_fd >= 0) {
            try sig.attachSocket(io, watch.epoch, sock_fd);
            attached_sock = true;
        }
    }
    defer if (attached_sock) {
        if (watch.signal) |sig| sig.detachSocket(io, sock_fd);
    };

    const send_wait_ms = remainingAttemptTimeoutMs(pool.caps.first_byte_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse {
        if (attempt_idx + 1 < max_attempts) {
            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
        }
        return error.ConnectionTimedOut;
    };
    {
        var send_guard: net.SocketDeadlineGuard = .{
            .io = io,
            .sock_fd = sock_fd,
            .timeout_ms = send_wait_ms,
            .watch = watch,
        };
        send_guard.begin();
        defer send_guard.end();
        request.sendBodyComplete(payload) catch |err| {
            if (watch.isCancelled()) return error.Interrupted;
            if (send_guard.didTimeOut()) {
                if (attempt_idx + 1 < max_attempts) {
                    return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                }
                return error.ConnectionTimedOut;
            }
            if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
            }
            return err;
        };
    }

    if (sock_fd >= 0) {
        const wait_ms = remainingAttemptTimeoutMs(pool.caps.first_byte_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse {
            if (attempt_idx + 1 < max_attempts) {
                return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
            }
            return error.ConnectionTimedOut;
        };
        net.waitReadableOrCancel(io, sock_fd, watch, wait_ms) catch |err| switch (err) {
            error.Interrupted => return error.Interrupted,
            error.ConnectionTimedOut => {
                if (attempt_idx + 1 < max_attempts) {
                    return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                }
                return error.ConnectionTimedOut;
            },
            else => {
                if (watch.isCancelled()) return error.Interrupted;
                return error.HttpBodyReadFailed;
            },
        };
    }

    const head_wait_ms = remainingAttemptTimeoutMs(pool.caps.first_byte_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse {
        if (attempt_idx + 1 < max_attempts) {
            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
        }
        return error.ConnectionTimedOut;
    };

    var redirect_buf: [1024]u8 = undefined;
    var response = blk: {
        var head_guard: net.SocketDeadlineGuard = .{
            .io = io,
            .sock_fd = sock_fd,
            .timeout_ms = head_wait_ms,
            .watch = watch,
        };
        head_guard.begin();
        defer head_guard.end();
        break :blk request.receiveHead(&redirect_buf) catch |err| {
            if (watch.isCancelled()) return error.Interrupted;
            if (head_guard.didTimeOut()) {
                if (attempt_idx + 1 < max_attempts) {
                    return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                }
                return error.ConnectionTimedOut;
            }
            if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
            }
            return err;
        };
    };
    const headers_ms: u64 = @intCast(@max(@as(i64, 0), nowMs(io) - attempt_start_ms));

    if (isRetryableHttpStatus(response.head.status)) {
        // 必须在 response.reader() 覆盖 head buffer 之前解析 Retry-After！
        const explicit_ra = extractExplicitRetryAfterMs(response.head, req_parts.opts.retry);
        const delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, explicit_ra);
        const err_wait_ms = remainingAttemptTimeoutMs(pool.caps.read_idle_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse 1;
        var sink: [1024]u8 = undefined;
        const sn = readErrorBodyBounded(io, sock_fd, watch, err_wait_ms, &response, &sink) catch |err| switch (err) {
            error.Interrupted => return error.Interrupted,
            else => 0,
        };

        if (attempt_idx + 1 >= max_attempts) {
            const is_rate = response.head.status == .too_many_requests or response.head.status == .service_unavailable;
            const err_name = if (is_rate) "HttpRateLimited" else "HttpServerError";
            if (req_parts.opts.err_detail) |ed| {
                ed.* = formatHttpErrorDetail(turn_arena, err_name, response.head.status, sink[0..sn]) catch &.{};
            }
            return if (is_rate)
                error.HttpRateLimited
            else
                error.HttpServerError;
        }

        return .{ .retry = .{ .delay_ms = delay_ms } };
    }

    if (response.head.status == .bad_request) {
        const err_wait_ms = remainingAttemptTimeoutMs(pool.caps.read_idle_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse 1;
        var body_buf: [4096]u8 = undefined;
        const bn = readErrorBodyBounded(io, sock_fd, watch, err_wait_ms, &response, &body_buf) catch |err| switch (err) {
            error.Interrupted => return error.Interrupted,
            else => 0,
        };
        const err_body = body_buf[0..bn];
        if (isContextOverflowBody(err_body)) return error.ContextOverflow;
        if (req_parts.opts.err_detail) |ed| {
            ed.* = formatHttpErrorDetail(turn_arena, "HttpBadRequest", response.head.status, err_body) catch &.{};
        }
        return error.HttpBadRequest;
    }

    if (response.head.status != .ok) {
        const err_wait_ms = remainingAttemptTimeoutMs(pool.caps.read_idle_timeout_ms, attempt_cap_ms, attempt_start_ms, io) orelse 1;
        var body_buf: [4096]u8 = undefined;
        const bn = readErrorBodyBounded(io, sock_fd, watch, err_wait_ms, &response, &body_buf) catch |err| switch (err) {
            error.Interrupted => return error.Interrupted,
            else => 0,
        };
        const err_body = body_buf[0..bn];
        if (req_parts.opts.err_detail) |ed| {
            ed.* = formatHttpErrorDetail(turn_arena, "HttpUnexpectedStatus", response.head.status, err_body) catch &.{};
        }
        return error.HttpUnexpectedStatus;
    }

    var transfer_buf: [16 * 1024]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);

    // Fixed L4 framing buffers pre-reserved outside the SSE receive loop (0 framing allocs in hot loop).
    var raw_start: usize = 0;
    var raw_end: usize = 0;
    var sse_cursor: net.SseScanCursor = .{};

    const scanner: net.SseScanner = .{ .max_frame_bytes = max_sse_frame_bytes };
    var acc = StreamAcc.init(turn_arena, cur_attempt_id);
    try acc.reserveInitial();
    var stats: TurnStats = .{ .attempt_id = cur_attempt_id };
    var saw_done = false;
    var first_delta_ms: ?i64 = null;
    var first_text_abs_ms: ?i64 = null;

    while (true) {
        if (watch.isCancelled()) return error.Interrupted;
        var eof = false;

        if (raw_end == raw_buf_ptr.*.len) {
            if (raw_start > 0) {
                const rem = raw_end - raw_start;
                if (rem > 0) std.mem.copyForwards(u8, raw_buf_ptr.*[0..rem], raw_buf_ptr.*[raw_start..raw_end]);
                raw_start = 0;
                raw_end = rem;
            } else if (leased_scratch_ptr.* == null and max_sse_frame_bytes > raw_buf_ptr.*.len) {
                const ls = try pool.acquireSseScratch(io, max_sse_frame_bytes);
                @memcpy(ls.raw[0..raw_end], raw_buf_ptr.*[0..raw_end]);
                leased_scratch_ptr.* = ls;
                raw_buf_ptr.* = ls.raw;
                data_buf_ptr.* = ls.data;
            } else {
                acc.discard();
                return error.SseFrameTooLarge;
            }
        }

        const space = raw_buf_ptr.*[raw_end..];
        if (space.len > 0) {
            const phase_cap = if (first_delta_ms == null) pool.caps.first_byte_timeout_ms else pool.caps.read_idle_timeout_ms;
            const wait_ms = remainingAttemptTimeoutMs(phase_cap, attempt_cap_ms, attempt_start_ms, io) orelse {
                if (attempt_idx + 1 < max_attempts) {
                    return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                }
                return error.ConnectionTimedOut;
            };
            const has_buffered = body_reader.bufferedLen() > 0 or
                (if (request.connection) |conn| conn.reader().bufferedLen() > 0 or conn.stream_reader.interface.bufferedLen() > 0 else false);
            if (!has_buffered and sock_fd >= 0) {
                net.waitReadableOrCancel(io, sock_fd, watch, wait_ms) catch |err| switch (err) {
                    error.Interrupted => return error.Interrupted,
                    error.ConnectionTimedOut => {
                        if (attempt_idx + 1 < max_attempts) {
                            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                        }
                        return error.ConnectionTimedOut;
                    },
                    else => {
                        if (watch.isCancelled()) return error.Interrupted;
                        return error.HttpBodyReadFailed;
                    },
                };
            }

            var read_guard: net.SocketDeadlineGuard = .{
                .io = io,
                .sock_fd = sock_fd,
                .timeout_ms = wait_ms,
                .watch = watch,
            };
            const need_guard = (body_reader.bufferedLen() == 0 and sock_fd >= 0);
            if (need_guard) read_guard.begin();
            defer if (need_guard) read_guard.end();

            if (body_reader.peekGreedy(1)) |chunk| {
                const take_n = @min(space.len, chunk.len);
                @memcpy(space[0..take_n], chunk[0..take_n]);
                body_reader.toss(take_n);
                raw_end += take_n;
            } else |err| switch (err) {
                error.EndOfStream => {
                    if (watch.isCancelled()) return error.Interrupted;
                    if (need_guard and read_guard.didTimeOut()) {
                        if (attempt_idx + 1 < max_attempts) {
                            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                        }
                        return error.ConnectionTimedOut;
                    }
                    eof = true;
                },
                else => {
                    if (watch.isCancelled()) return error.Interrupted;
                    if (need_guard and read_guard.didTimeOut()) {
                        if (attempt_idx + 1 < max_attempts) {
                            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                        }
                        return error.ConnectionTimedOut;
                    }
                    if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                        return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
                    }
                    return error.HttpBodyReadFailed;
                },
            }
        }

        while (raw_start < raw_end) {
            switch (scanner.nextFrameIncremental(raw_buf_ptr.*[raw_start..raw_end], &sse_cursor, eof)) {
                .frame => |f| {
                    const frame_meta = net.SseScanner.extractFrameInto(f.data, data_buf_ptr.*) catch |err| switch (err) {
                        error.BufferTooSmall => blk: {
                            if (leased_scratch_ptr.* == null and max_sse_frame_bytes > data_buf_ptr.*.len and f.data.len <= max_sse_frame_bytes) {
                                const f_off = @intFromPtr(f.data.ptr) - @intFromPtr(raw_buf_ptr.*.ptr);
                                const ls = try pool.acquireSseScratch(io, max_sse_frame_bytes);
                                @memcpy(ls.raw[raw_start..raw_end], raw_buf_ptr.*[raw_start..raw_end]);
                                leased_scratch_ptr.* = ls;
                                raw_buf_ptr.* = ls.raw;
                                data_buf_ptr.* = ls.data;
                                const f_copy = raw_buf_ptr.*[f_off .. f_off + f.data.len];
                                break :blk net.SseScanner.extractFrameInto(f_copy, data_buf_ptr.*) catch {
                                    acc.discard();
                                    return error.SseFrameTooLarge;
                                };
                            }
                            acc.discard();
                            return error.SseFrameTooLarge;
                        },
                    };
                    const data = frame_meta.data;
                    raw_start += f.consumed;
                    if (raw_start == raw_end) {
                        raw_start = 0;
                        raw_end = 0;
                    }

                    if (frame_meta.is_error_event) {
                        stats.finish = .err;
                        stats.saw_stream_error = true;
                        stats.saw_terminal_finish = true;
                        acc.discard();
                        on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } }) catch {};
                        if (req_parts.opts.err_detail) |ed| {
                            ed.* = if (data.len > 0)
                                formatHttpErrorDetail(turn_arena, "ProviderStreamError", .ok, data) catch &.{}
                            else
                                turn_arena.dupe(u8, "ProviderStreamError: event=error") catch &.{};
                        }
                        return error.ProviderStreamError;
                    }
                    if (data.len == 0) continue;
                    stats.sse_frames += 1;
                    if (std.mem.eql(u8, std.mem.trim(u8, data, " \t"), "[DONE]")) {
                        saw_done = true;
                        break;
                    }
                    if (first_delta_ms == null) {
                        first_delta_ms = nowMs(io);
                    }
                    {
                        defer _ = dom_arena.reset(.{ .retain_with_limit = max_sse_frame_bytes });
                        processSseJsonWithDomAlloc(dom_arena.allocator(), data, &acc, &stats, on_delta, ctx, req_parts.opts.err_detail) catch |err| {
                            acc.discard();
                            on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } }) catch {};
                            return err;
                        };
                    }
                    if (first_text_abs_ms == null and stats.first_text_ms != 0) {
                        first_text_abs_ms = nowMs(io);
                    }
                },
                .need_more => break,
                .too_large => {
                    acc.discard();
                    return error.SseFrameTooLarge;
                },
                .protocol_err, .eof => break,
            }
        }
        if (saw_done or eof) break;
    }

    if (watch.isCancelled()) {
        acc.discard();
        return error.Interrupted;
    }

    // 流式未收到 [DONE] 且无任何 terminal finish_reason 的半截断连接，视为上游中途断连并安全回滚重试（Pi ended-without-finish 模式）
    if (!saw_done and !stats.saw_terminal_finish) {
        acc.discard();
        if (attempt_idx + 1 < max_attempts) {
            return .{ .retry = .{ .delay_ms = computeRetryDelayMs(req_parts.opts.retry, attempt_idx, null) } };
        }
        try on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .eof_before_commit } });
        return error.HttpBodyReadFailed;
    }

    if (saw_done and !stats.saw_terminal_finish) {
        if (acc.hasActiveCalls()) {
            acc.discard();
            try on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } });
            return error.HttpBodyReadFailed;
        }
        if (stats.finish == .unknown) {
            stats.finish = .stop;
        }
    }

    const end_ms = nowMs(io);
    stats.headers_ms = headers_ms;
    stats.retry_count = @intCast(attempt_idx);
    stats.elapsed_ms = @intCast(@max(@as(i64, 1), end_ms - attempt_start_ms));
    stats.ttft_ms = if (first_delta_ms) |fm|
        @intCast(@max(@as(i64, 0), fm - attempt_start_ms))
    else
        stats.elapsed_ms;
    stats.first_text_ms = if (first_text_abs_ms) |ftm|
        @intCast(@max(@as(i64, 0), ftm - attempt_start_ms))
    else
        stats.ttft_ms;
    stats.decode_ms = if (first_delta_ms) |fm|
        @intCast(@max(@as(i64, 1), end_ms - fm))
    else
        stats.elapsed_ms;
    if (stats.tok_per_sec <= 0 and stats.usage.completion_tokens > 0) {
        // A buffered response can arrive in a single clock tick. A rate
        // computed from the 1 ms floor would claim spurious decode speeds.
        stats.rate_estimated = stats.decode_ms <= 1;
        const measured_ms = if (stats.rate_estimated) stats.elapsed_ms else stats.decode_ms;
        stats.tok_per_sec = (@as(f64, @floatFromInt(stats.usage.completion_tokens)) * 1000.0) /
            @as(f64, @floatFromInt(measured_ms));
    }

    // Release InferenceGate permit BEFORE emitting final finish callbacks.
    if (permit) |*p| p.release();

    if (stats.saw_stream_error or stats.finish == .err or stats.finish == .unknown) {
        acc.discard();
        try on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } });
        return error.HttpBodyReadFailed;
    } else if (stats.finish == .length or stats.finish == .content_filter) {
        {
            defer acc.discard();
            try acc.emitPendingBeginsBeforeDiscard(on_delta, ctx);
        }
        try on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .truncated_length } });
    } else if (stats.finish == .tool_calls) {
        acc.flushReady(on_delta, ctx) catch |err| {
            acc.discard();
            on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } }) catch {};
            return err;
        };
    } else if (stats.finish == .stop) {
        if (stats.saw_terminal_finish and acc.hasActiveCalls()) {
            stats.finish = .tool_calls;
            acc.flushReady(on_delta, ctx) catch |err| {
                acc.discard();
                on_delta(ctx, .{ .attempt_discarded = .{ .attempt_id = cur_attempt_id, .reason = .malformed_stream } }) catch {};
                return err;
            };
        }
    }
    try on_delta(ctx, .{ .finish = stats.finish });
    return .{ .ok = stats };
}

pub const DiscoveredModel = struct {
    id: []u8,
    owned_by: []u8,
    context_window: u32 = default_discovered_context_window,
    max_output_tokens: u32 = default_discovered_max_output_tokens,
    supports_vision: bool = false,
    supports_reasoning: bool = false,

    pub fn deinit(self: *DiscoveredModel, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.owned_by);
    }
};

pub fn freeDiscoveredModels(alloc: std.mem.Allocator, models: []DiscoveredModel) void {
    for (models) |*m| m.deinit(alloc);
    alloc.free(models);
}

pub const FetchModelsOptions = struct {
    timeout_ms: u32 = 5_000,
    max_attempts: u8 = 1,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
};

/// 从 OpenAI 兼容 `{base_url}/models` 拉取可用模型列表，并解析或按家族推断上下文窗口、最大输出、视觉与思考能力。
/// owned_transfer: 返回切片及内部字符串需调用 freeDiscoveredModels(alloc, models) 释放。
pub fn fetchModels(
    io: std.Io,
    pool: *net.ConnPool,
    alloc: std.mem.Allocator,
    base_url: []const u8,
    api_key: []const u8,
) ![]DiscoveredModel {
    return fetchModelsWithOptions(io, pool, alloc, base_url, api_key, .{});
}

/// 带超时、重试次数与取消标记的模型目录拉取（用于后台非阻塞发现，避免单个慢 Provider 卡死调度）。
/// owned_transfer: 返回切片及内部字符串需调用 freeDiscoveredModels(alloc, models) 释放。
pub fn fetchModelsWithOptions(
    io: std.Io,
    pool: *net.ConnPool,
    alloc: std.mem.Allocator,
    base_url: []const u8,
    api_key: []const u8,
    opts: FetchModelsOptions,
) ![]DiscoveredModel {
    if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;

    const url = try buildModelsUrl(alloc, base_url);
    defer alloc.free(url);
    const uri = try std.Uri.parse(url);

    const auth_val: ?[]u8 = if (api_key.len > 0)
        try alloc.print("Bearer {s}", .{api_key})
    else
        null;
    defer if (auth_val) |av| alloc.free(av);

    const auth_hdr: std.http.Client.Request.Headers.Value = if (auth_val) |av|
        .{ .override = av }
    else
        .omit;

    const eff_timeout_ms: u32 = @max(@as(u32, 100), opts.timeout_ms);
    const start_ms = nowMs(io);
    var attempt_idx: usize = 0;
    const max_attempts: usize = @max(@as(usize, 1), @as(usize, opts.max_attempts));
    while (attempt_idx < max_attempts) : (attempt_idx += 1) {
        if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
        if (attempt_idx > 0 and nowMs(io) - start_ms >= eff_timeout_ms) {
            return error.ConnectionTimedOut;
        }

        var request = pool.client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .authorization = auth_hdr,
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
        }) catch |err| {
            if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
                continue;
            }
            return err;
        };
        defer finishRequest(&request);

        const sock_fd: std.posix.fd_t = if (request.connection) |conn| conn.stream_reader.stream.socket.handle else -1;

        const send_rem_ms = remainingFetchTimeoutMs(io, start_ms, eff_timeout_ms, eff_timeout_ms) orelse
            return error.ConnectionTimedOut;
        {
            var send_guard: net.SocketDeadlineGuard = .{
                .io = io,
                .sock_fd = sock_fd,
                .timeout_ms = send_rem_ms,
                .watch = .{ .cancel_flag = opts.cancel_flag },
            };
            send_guard.begin();
            defer send_guard.end();
            request.sendBodiless() catch |err| {
                if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
                if (send_guard.didTimeOut()) {
                    if (attempt_idx + 1 < max_attempts and remainingFetchTimeoutMs(io, start_ms, eff_timeout_ms, eff_timeout_ms) != null) {
                        try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
                        continue;
                    }
                    return error.ConnectionTimedOut;
                }
                if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                    try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
                    continue;
                }
                return err;
            };
        }

        const head_rem_ms = remainingFetchTimeoutMs(io, start_ms, eff_timeout_ms, pool.caps.first_byte_timeout_ms) orelse
            return error.ConnectionTimedOut;
        if (sock_fd >= 0) {
            try net.waitReadableOrCancel(io, sock_fd, .{ .cancel_flag = opts.cancel_flag }, head_rem_ms);
        }

        var redirect_buf: [1024]u8 = undefined;
        var response = blk: {
            var head_guard: net.SocketDeadlineGuard = .{
                .io = io,
                .sock_fd = sock_fd,
                .timeout_ms = head_rem_ms,
                .watch = .{ .cancel_flag = opts.cancel_flag },
            };
            head_guard.begin();
            defer head_guard.end();
            break :blk request.receiveHead(&redirect_buf) catch |err| {
                if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
                if (head_guard.didTimeOut()) {
                    if (attempt_idx + 1 < max_attempts and remainingFetchTimeoutMs(io, start_ms, eff_timeout_ms, eff_timeout_ms) != null) {
                        try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
                        continue;
                    }
                    return error.ConnectionTimedOut;
                }
                if (isRetryableTransportError(err) and attempt_idx + 1 < max_attempts) {
                    try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
                    continue;
                }
                return err;
            };
        };

        if (isRetryableHttpStatus(response.head.status) and attempt_idx + 1 < max_attempts) {
            try sleepCancelable(io, computeRetryDelayMs(.{}, attempt_idx, null), opts.cancel_flag);
            continue;
        }

        if (response.head.status == .unauthorized or response.head.status == .forbidden) {
            return error.Unauthorized;
        }
        if (response.head.status == .not_found or response.head.status == .method_not_allowed) {
            return error.ModelListUnsupported;
        }
        if (response.head.status != .ok) {
            return error.HttpUnexpectedStatus;
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        var body_w: std.Io.Writer.Allocating = .init(alloc);
        defer body_w.deinit();

        const max_body: usize = 4 * 1024 * 1024;
        while (body_w.written().len < max_body) {
            if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
            const rem_ms = remainingFetchTimeoutMs(io, start_ms, eff_timeout_ms, eff_timeout_ms) orelse
                return error.ConnectionTimedOut;
            const has_buf = body_reader.bufferedLen() > 0 or
                (if (request.connection) |conn| conn.reader().bufferedLen() > 0 or conn.stream_reader.interface.bufferedLen() > 0 else false);
            if (!has_buf and sock_fd >= 0) {
                try net.waitReadableOrCancel(io, sock_fd, .{ .cancel_flag = opts.cancel_flag }, rem_ms);
            }
            var body_guard: net.SocketDeadlineGuard = .{
                .io = io,
                .sock_fd = sock_fd,
                .timeout_ms = rem_ms,
                .watch = .{ .cancel_flag = opts.cancel_flag },
            };
            const need_guard = (body_reader.bufferedLen() == 0 and sock_fd >= 0);
            if (need_guard) body_guard.begin();
            defer if (need_guard) body_guard.end();

            var chunk_buf: [8192]u8 = undefined;
            const n = body_reader.readSliceShort(&chunk_buf) catch {
                if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
                if (need_guard and body_guard.didTimeOut()) return error.ConnectionTimedOut;
                return error.HttpBodyReadFailed;
            };
            if (isCancelRequested(opts.cancel_flag)) return error.Interrupted;
            if (need_guard and body_guard.didTimeOut() and n == 0) return error.ConnectionTimedOut;
            if (n == 0) break;
            try body_w.writer.writeAll(chunk_buf[0..n]);
        }

        return parseModelsResponse(alloc, body_w.written());
    }
    return error.HttpBodyReadFailed;
}

// ════════════════ § 2 内部组装、解析与测试 ════════════════

fn readErrorBodyBounded(
    io: std.Io,
    sock_fd: std.posix.fd_t,
    watch: CancelWatch,
    timeout_ms: u32,
    response: *std.http.Client.Response,
    out_buf: []u8,
) !usize {
    var err_tbuf: [4096]u8 = undefined;
    const er = response.reader(&err_tbuf);
    var guard: net.SocketDeadlineGuard = .{
        .io = io,
        .sock_fd = sock_fd,
        .timeout_ms = timeout_ms,
        .watch = watch,
    };
    guard.begin();
    defer guard.end();
    const n = er.readSliceShort(out_buf) catch |err| {
        if (watch.isCancelled()) return error.Interrupted;
        if (guard.didTimeOut()) return error.ConnectionTimedOut;
        return err;
    };
    if (watch.isCancelled()) return error.Interrupted;
    if (guard.didTimeOut()) return error.ConnectionTimedOut;
    return n;
}

fn remainingFetchTimeoutMs(io: std.Io, start_ms: i64, total_timeout_ms: u32, phase_cap_ms: u32) ?u32 {
    const elapsed_i64 = nowMs(io) - start_ms;
    const elapsed: u64 = @intCast(@max(@as(i64, 0), elapsed_i64));
    if (elapsed >= total_timeout_ms) return null;
    const rem: u64 = @as(u64, total_timeout_ms) - elapsed;
    return @intCast(@max(@as(u64, 1), @min(rem, @as(u64, phase_cap_ms))));
}

fn isCancelRequested(cancel_flag: ?*const std.atomic.Value(bool)) bool {
    const cf = cancel_flag orelse return false;
    return cf.load(.acquire);
}

fn isRetryableHttpStatus(status: std.http.Status) bool {
    return switch (status) {
        .request_timeout,
        .too_many_requests,
        .internal_server_error,
        .bad_gateway,
        .service_unavailable,
        .gateway_timeout,
        => true,
        else => false,
    };
}

fn isRetryableTransportError(err: anyerror) bool {
    return switch (err) {
        error.HttpConnectionClosing,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.EndOfStream,
        error.UnexpectedEndOfStream,
        error.ReadFailed,
        error.WouldBlock,
        error.ConnectionTimedOut,
        => true,
        else => false,
    };
}

fn computeRetryDelayMs(policy: RetryPolicy, attempt_idx: usize, retry_after_ms: ?u64) u64 {
    const max_ms: u64 = @max(@as(u64, 1), @as(u64, policy.max_backoff_ms));
    if (retry_after_ms) |ra| {
        return @min(ra, max_ms);
    }
    const base_ms: u64 = @max(@as(u64, 1), @as(u64, policy.base_backoff_ms));
    const shift: u6 = @intCast(@min(attempt_idx, 6));
    return @min(max_ms, base_ms << shift);
}

fn extractExplicitRetryAfterMs(head: std.http.Client.Response.Head, policy: RetryPolicy) ?u64 {
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            const trimmed = std.mem.trim(u8, h.value, " \t");
            if (std.fmt.parseInt(u32, trimmed, 10)) |secs| {
                const ms: u64 = @as(u64, secs) * 1000;
                return @min(ms, @as(u64, policy.max_backoff_ms));
            } else |_| {}
        }
    }
    return null;
}

fn sleepCancelable(io: std.Io, ms: u64, cancel_flag: ?*const std.atomic.Value(bool)) !void {
    return sleepCancelableWatch(io, ms, .{ .cancel_flag = cancel_flag });
}

fn sleepCancelableWatch(io: std.Io, ms: u64, watch: CancelWatch) !void {
    if (ms == 0) {
        if (watch.isCancelled()) return error.Interrupted;
        return;
    }
    var rem: u64 = ms;
    while (rem > 0) {
        if (watch.isCancelled()) return error.Interrupted;
        const slice: u64 = @min(rem, 25);
        try io.sleep(.fromMilliseconds(@intCast(slice)), .awake);
        rem -= slice;
    }
    if (watch.isCancelled()) return error.Interrupted;
}

fn buildModelsUrl(alloc: std.mem.Allocator, base: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    if (std.mem.endsWith(u8, trimmed, "/models")) return alloc.dupe(u8, trimmed);
    return alloc.print("{s}/models", .{trimmed});
}

fn parseModelsResponse(alloc: std.mem.Allocator, json_bytes: []const u8) ![]DiscoveredModel {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const arr_items: []const std.json.Value = switch (parsed.value) {
        .object => |obj| blk: {
            if (obj.get("data")) |dv| if (dv == .array) break :blk dv.array.items;
            if (obj.get("models")) |mv| if (mv == .array) break :blk mv.array.items;
            return error.InvalidModelsResponse;
        },
        .array => |arr| arr.items,
        else => return error.InvalidModelsResponse,
    };

    var out: std.ArrayList(DiscoveredModel) = .empty;
    errdefer {
        for (out.items) |*m| m.deinit(alloc);
        out.deinit(alloc);
    }

    for (arr_items) |entry| {
        if (entry != .object) continue;
        const obj = entry.object;
        const id_raw = if (obj.get("id")) |iv| if (iv == .string) iv.string else continue else continue;
        if (id_raw.len == 0) continue;

        const owned_by_raw = if (obj.get("owned_by")) |ov| if (ov == .string) ov.string else "" else "";

        const id_dup = try alloc.dupe(u8, id_raw);
        errdefer alloc.free(id_dup);
        const owner_dup = try alloc.dupe(u8, owned_by_raw);
        errdefer alloc.free(owner_dup);

        const caps = extractModelCapabilities(obj, id_raw);
        try out.append(alloc, .{
            .id = id_dup,
            .owned_by = owner_dup,
            .context_window = caps.context_window,
            .max_output_tokens = caps.max_output_tokens,
            .supports_vision = caps.supports_vision,
            .supports_reasoning = caps.supports_reasoning,
        });
    }

    return out.toOwnedSlice(alloc);
}

fn getJsonU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    if (obj.get(key)) |v| switch (v) {
        .integer => |iv| if (iv > 0 and iv <= std.math.maxInt(u32)) return @intCast(iv),
        else => {},
    };
    return null;
}

fn getJsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    if (obj.get(key)) |v| switch (v) {
        .bool => |bv| return bv,
        else => {},
    };
    return null;
}

fn arrayContainsStr(arr: []const std.json.Value, needle: []const u8) bool {
    for (arr) |item| {
        if (item == .string and std.ascii.eqlIgnoreCase(item.string, needle)) return true;
    }
    return false;
}

fn extractModelCapabilities(obj: std.json.ObjectMap, model_id: []const u8) struct {
    context_window: u32,
    max_output_tokens: u32,
    supports_vision: bool,
    supports_reasoning: bool,
} {
    var ctx_opt: ?u32 = getJsonU32(obj, "context_window") orelse
        getJsonU32(obj, "context_length") orelse
        getJsonU32(obj, "max_model_len") orelse
        getJsonU32(obj, "n_ctx");
    if (ctx_opt == null) {
        if (obj.get("meta")) |mv| if (mv == .object) {
            ctx_opt = getJsonU32(mv.object, "n_ctx_train") orelse getJsonU32(mv.object, "context_window");
        };
    }

    var out_opt: ?u32 = getJsonU32(obj, "max_output_tokens") orelse
        getJsonU32(obj, "max_completion_tokens");
    if (out_opt == null) {
        if (obj.get("top_provider")) |tp| if (tp == .object) {
            out_opt = getJsonU32(tp.object, "max_completion_tokens") orelse getJsonU32(tp.object, "max_output_tokens");
        };
    }

    var vision_opt: ?bool = getJsonBool(obj, "supports_vision") orelse
        getJsonBool(obj, "vision") orelse
        getJsonBool(obj, "multimodal");
    if (vision_opt == null) {
        if (obj.get("capabilities")) |cv| if (cv == .object) {
            vision_opt = getJsonBool(cv.object, "vision") orelse getJsonBool(cv.object, "supports_vision");
        };
    }
    if (vision_opt == null) {
        if (obj.get("architecture")) |av| if (av == .object) {
            if (av.object.get("input_modalities")) |im| if (im == .array) {
                vision_opt = arrayContainsStr(im.array.items, "image");
            };
        };
    }
    if (vision_opt == null) {
        if (obj.get("modalities")) |mm| if (mm == .array) {
            vision_opt = arrayContainsStr(mm.array.items, "image") or arrayContainsStr(mm.array.items, "vision");
        };
    }

    var reason_opt: ?bool = getJsonBool(obj, "supports_reasoning") orelse
        getJsonBool(obj, "supports_reasoning_effort") orelse
        getJsonBool(obj, "reasoning");
    if (reason_opt == null) {
        if (obj.get("capabilities")) |cv| if (cv == .object) {
            reason_opt = getJsonBool(cv.object, "reasoning") orelse getJsonBool(cv.object, "supports_reasoning");
        };
    }
    if (reason_opt == null) {
        if (obj.get("supported_parameters")) |sp| if (sp == .array) {
            if (arrayContainsStr(sp.array.items, "reasoning_effort") or arrayContainsStr(sp.array.items, "reasoning")) {
                reason_opt = true;
            }
        };
    }

    const is_qwen = std.ascii.findIgnoreCase(model_id, "qwen") != null;
    const is_gpt5 = std.ascii.findIgnoreCase(model_id, "gpt-5") != null;
    const is_o_series = std.ascii.startsWithIgnoreCase(model_id, "o1") or
        std.ascii.startsWithIgnoreCase(model_id, "o3") or
        std.ascii.startsWithIgnoreCase(model_id, "o4");
    const is_r1 = std.ascii.findIgnoreCase(model_id, "r1") != null or std.ascii.findIgnoreCase(model_id, "thinking") != null;

    const default_ctx: u32 = if (is_qwen or is_gpt5)
        long_context_window
    else if (is_o_series)
        o_series_context_window
    else
        default_discovered_context_window;
    const default_out: u32 = if (is_qwen or is_gpt5 or is_o_series)
        reasoning_max_output_tokens
    else
        default_discovered_max_output_tokens;
    const default_vision: bool = is_qwen or is_gpt5 or
        std.ascii.findIgnoreCase(model_id, "4o") != null or
        std.ascii.findIgnoreCase(model_id, "vision") != null or
        std.ascii.findIgnoreCase(model_id, "-vl") != null or
        std.ascii.findIgnoreCase(model_id, "gemini") != null or
        std.ascii.findIgnoreCase(model_id, "claude") != null;
    const default_reason: bool = is_qwen or is_gpt5 or is_o_series or is_r1;

    return .{
        .context_window = ctx_opt orelse default_ctx,
        .max_output_tokens = out_opt orelse default_out,
        .supports_vision = vision_opt orelse default_vision,
        .supports_reasoning = reason_opt orelse default_reason,
    };
}

fn parseRetryAfterMs(head: std.http.Client.Response.Head, policy: RetryPolicy) u32 {
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            const trimmed = std.mem.trim(u8, h.value, " \t");
            if (std.fmt.parseInt(u32, trimmed, 10)) |secs| {
                const ms = secs *| 1000;
                return @min(ms, policy.max_backoff_ms);
            } else |_| {}
        }
    }
    return @min(policy.base_backoff_ms, policy.max_backoff_ms);
}

fn isContextOverflowBody(body: []const u8) bool {
    return std.ascii.findIgnoreCase(body, "context") != null or
        std.ascii.findIgnoreCase(body, "too long") != null or
        std.ascii.findIgnoreCase(body, "exceeds") != null;
}

fn isDetailTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn redactSecretsInline(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        if (i + 12 <= input.len and std.mem.startsWith(u8, input[i..], "sk-")) {
            if (std.mem.startsWith(u8, input[i..], "sk-***REDACTED***")) {
                try out.appendSlice(alloc, "sk-***REDACTED***");
                i += "sk-***REDACTED***".len;
                continue;
            }
            var j = i + 3;
            while (j < input.len and isDetailTokenChar(input[j])) : (j += 1) {}
            if (j - i >= 12) {
                try out.appendSlice(alloc, "sk-***REDACTED***");
                i = j;
                continue;
            }
        }
        if (i + 10 <= input.len and std.mem.startsWith(u8, input[i..], "Bearer ")) {
            var j = i + "Bearer ".len;
            while (j < input.len and isDetailTokenChar(input[j])) : (j += 1) {}
            if (j - (i + "Bearer ".len) >= 8) {
                try out.appendSlice(alloc, "Bearer sk-***REDACTED***");
                i = j;
                continue;
            }
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn extractHttpErrorText(alloc: std.mem.Allocator, raw_body: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
    var picked: []const u8 = trimmed;
    var parsed_opt: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{ .ignore_unknown_fields = true }) catch null;
    defer if (parsed_opt) |*p| p.deinit();

    if (parsed_opt) |p| {
        if (p.value == .object) {
            const obj = p.value.object;
            if (obj.get("error")) |ev| {
                if (ev == .object) {
                    if (ev.object.get("message")) |mv| if (mv == .string and mv.string.len > 0) {
                        picked = mv.string;
                    };
                } else if (ev == .string and ev.string.len > 0) {
                    picked = ev.string;
                }
            } else if (obj.get("message")) |mv| {
                if (mv == .string and mv.string.len > 0) picked = mv.string;
            } else if (obj.get("detail")) |dv| {
                if (dv == .string and dv.string.len > 0) picked = dv.string;
            }
        }
    }

    const redacted = try redactSecretsInline(alloc, picked);
    defer alloc.free(redacted);

    var collapsed: std.ArrayList(u8) = .empty;
    defer collapsed.deinit(alloc);
    var prev_space = true;
    for (redacted) |b| {
        const is_ws = (b == ' ' or b == '\r' or b == '\n' or b == '\t');
        if (is_ws) {
            if (!prev_space) {
                try collapsed.append(alloc, ' ');
                prev_space = true;
            }
        } else {
            try collapsed.append(alloc, b);
            prev_space = false;
        }
    }
    const clean = std.mem.trim(u8, collapsed.items, " ");
    const cap: usize = 240;
    if (clean.len <= cap) return alloc.dupe(u8, clean);
    var cut = cap;
    while (cut > 0 and (clean[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return alloc.dupe(u8, clean[0..cut]);
}

fn formatHttpErrorDetail(alloc: std.mem.Allocator, err_name: []const u8, status: std.http.Status, raw_body: []const u8) ![]u8 {
    const excerpt = try extractHttpErrorText(alloc, raw_body);
    defer alloc.free(excerpt);
    const code = @backingInt(status);
    if (excerpt.len == 0) {
        return alloc.print("{s} ({d})", .{ err_name, code });
    }
    return alloc.print("{s} ({d}): {s}", .{ err_name, code, excerpt });
}

const max_tool_call_slots: usize = 128;
const max_tool_meta_bytes: usize = 256;
const max_total_tool_arg_bytes: usize = 32 * 1024 * 1024;

const ToolSlotAcc = struct {
    active: bool = false,
    begun: bool = false,
    id_complete: bool = false,
    saw_explicit_idx: bool = false,
    id_buf: std.ArrayList(u8) = .empty,
    name_buf: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
    json_depth: u32 = 0,
    json_started: bool = false,
    json_closed: bool = false,
    json_invalid: bool = false,
    json_in_str: bool = false,
    json_escaped: bool = false,

    fn feedJsonArgs(self: *ToolSlotAcc, chunk: []const u8) void {
        if (self.json_invalid) return;
        for (chunk) |ch| {
            if (self.json_closed) {
                if (ch != ' ' and ch != '\t' and ch != '\r' and ch != '\n') {
                    self.json_invalid = true;
                    return;
                }
                continue;
            }
            if (!self.json_started) {
                if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
                if (ch != '{') {
                    self.json_invalid = true;
                    return;
                }
                self.json_started = true;
                self.json_depth = 1;
                continue;
            }
            if (self.json_in_str) {
                if (self.json_escaped) {
                    self.json_escaped = false;
                } else if (ch == '\\') {
                    self.json_escaped = true;
                } else if (ch == '"') {
                    self.json_in_str = false;
                }
                continue;
            }
            if (ch == '"') {
                self.json_in_str = true;
            } else if (ch == '{') {
                self.json_depth += 1;
            } else if (ch == '}') {
                if (self.json_depth == 0) {
                    self.json_invalid = true;
                    return;
                }
                self.json_depth -= 1;
                if (self.json_depth == 0) {
                    self.json_closed = true;
                }
            }
        }
    }

    fn hasCompleteJsonObject(self: *const ToolSlotAcc) bool {
        return self.json_started and self.json_closed and !self.json_invalid;
    }
};

const StreamAcc = struct {
    arena: std.mem.Allocator,
    attempt_id: u64,
    slots: std.ArrayList(ToolSlotAcc) = .empty,
    index_remap: [max_tool_call_slots]?u16 = @splat(null),
    last_slot_idx: ?u16 = null,
    positional_slots: std.ArrayList(u16) = .empty,
    total_arg_bytes: usize = 0,

    fn init(arena: std.mem.Allocator, attempt_id: u64) StreamAcc {
        return .{ .arena = arena, .attempt_id = attempt_id };
    }

    fn reserveInitial(self: *StreamAcc) !void {
        try self.slots.ensureTotalCapacity(self.arena, max_tool_call_slots);
        try self.positional_slots.ensureTotalCapacity(self.arena, max_tool_call_slots);
    }

    fn discard(self: *StreamAcc) void {
        self.slots.clearRetainingCapacity();
        self.index_remap = @splat(null);
        self.positional_slots.clearRetainingCapacity();
        self.last_slot_idx = null;
        self.total_arg_bytes = 0;
    }

    fn hasActiveCalls(self: *const StreamAcc) bool {
        for (self.slots.items) |slot| {
            if (slot.active) return true;
        }
        return false;
    }

    fn unfinishedActiveSlotCount(self: *const StreamAcc) usize {
        var c: usize = 0;
        for (self.slots.items) |slot| {
            if (slot.active and !slot.hasCompleteJsonObject()) c += 1;
        }
        return c;
    }

    fn indexedActiveSlotCount(self: *const StreamAcc) usize {
        var c: usize = 0;
        for (self.slots.items) |slot| {
            if (slot.active and slot.saw_explicit_idx) c += 1;
        }
        return c;
    }

    fn ensureSlot(self: *StreamAcc, idx: u16) !*ToolSlotAcc {
        if (idx >= max_tool_call_slots) return error.InvalidToolIndex;
        while (self.slots.items.len <= idx) {
            try self.slots.append(self.arena, .{});
        }
        return &self.slots.items[idx];
    }

    const SlotRef = struct { idx: u16, slot: *ToolSlotAcc };

    fn isSlotBoundToAnyWireIdx(self: *const StreamAcc, slot_idx: u16) bool {
        for (self.index_remap) |mapped| {
            if (mapped != null and mapped.? == slot_idx) return true;
        }
        return false;
    }

    fn allocNextFreeSlot(self: *StreamAcc) !SlotRef {
        for (self.slots.items, 0..) |*slot, i| {
            const idx: u16 = @intCast(i);
            if (!slot.active and !self.isSlotBoundToAnyWireIdx(idx)) {
                slot.* = .{};
                self.last_slot_idx = idx;
                return .{ .idx = idx, .slot = slot };
            }
        }
        const next_i = self.slots.items.len;
        if (next_i >= max_tool_call_slots) return error.TooManyToolCalls;
        const idx: u16 = @intCast(next_i);
        const slot = try self.ensureSlot(idx);
        self.last_slot_idx = idx;
        return .{ .idx = idx, .slot = slot };
    }

    fn findSlotById(self: *StreamAcc, id_str: []const u8) ?SlotRef {
        for (self.slots.items, 0..) |*slot, i| {
            if (slot.active and slot.id_buf.items.len > 0 and std.mem.eql(u8, slot.id_buf.items, id_str)) {
                return .{ .idx = @intCast(i), .slot = slot };
            }
        }
        return null;
    }

    fn isSlotBoundToOtherWireIdx(self: *const StreamAcc, slot_idx: u16, wire_idx: u16) bool {
        for (self.index_remap, 0..) |mapped, wi| {
            if (wi != wire_idx and mapped != null and mapped.? == slot_idx) return true;
        }
        return false;
    }

    fn resolveSlot(
        self: *StreamAcc,
        explicit_idx: ?i64,
        id_opt: ?[]const u8,
        name_opt: ?[]const u8,
        arr_pos: usize,
        arr_len: usize,
    ) !SlotRef {
        if (explicit_idx) |raw_idx| {
            if (raw_idx < 0 or raw_idx >= max_tool_call_slots) return error.InvalidToolIndex;
            const raw_u16: u16 = @intCast(raw_idx);
            const eff_idx: u16 = if (self.index_remap[raw_u16]) |mapped|
                mapped
            else if (self.isSlotBoundToOtherWireIdx(raw_u16, raw_u16)) blk: {
                const created = try self.allocNextFreeSlot();
                self.index_remap[raw_u16] = created.idx;
                break :blk created.idx;
            } else blk: {
                self.index_remap[raw_u16] = raw_u16;
                break :blk raw_u16;
            };
            const slot = try self.ensureSlot(eff_idx);
            slot.saw_explicit_idx = true;
            if (slot.active) {
                if (id_opt) |id_str| {
                    if (slot.id_buf.items.len > 0 and !std.mem.eql(u8, slot.id_buf.items, id_str)) {
                        // Index collision vs split ID fragment: collide when slot already began, has a complete
                        // JSON args object, carries a new function name when name is already set, or ID was finalized.
                        if (slot.begun or slot.hasCompleteJsonObject() or (name_opt != null and slot.name_buf.items.len > 0) or slot.id_complete) {
                            if (self.findSlotById(id_str)) |existing| {
                                self.index_remap[raw_u16] = existing.idx;
                                self.last_slot_idx = existing.idx;
                                return existing;
                            }
                            const created = try self.allocNextFreeSlot();
                            created.slot.saw_explicit_idx = true;
                            self.index_remap[raw_u16] = created.idx;
                            return created;
                        }
                    }
                }
            }
            self.last_slot_idx = eff_idx;
            return .{ .idx = eff_idx, .slot = slot };
        }

        if (id_opt) |id_str| {
            if (self.findSlotById(id_str)) |existing| {
                self.last_slot_idx = existing.idx;
                return existing;
            }
            // Single unindexed chunk carrying a partial ID may complete a pending slot whose ID isn't finalized yet.
            if (arr_len == 1) {
                if (self.last_slot_idx) |last_idx| {
                    if (last_idx < self.slots.items.len) {
                        const prev = &self.slots.items[last_idx];
                        if (prev.active and !prev.begun and !prev.hasCompleteJsonObject() and
                            ((prev.id_buf.items.len == 0 and (name_opt == null or prev.name_buf.items.len == 0)) or
                                (prev.id_buf.items.len > 0 and !prev.id_complete and (name_opt == null or prev.name_buf.items.len == 0))))
                        {
                            return .{ .idx = last_idx, .slot = prev };
                        }
                    }
                }
            }
            return try self.allocNextFreeSlot();
        }

        if (arr_len > 1) {
            if (name_opt == null) {
                if (self.positional_slots.items.len == arr_len and arr_pos < self.positional_slots.items.len) {
                    const mapped_idx = self.positional_slots.items[arr_pos];
                    if (mapped_idx < self.slots.items.len) {
                        self.last_slot_idx = mapped_idx;
                        return .{ .idx = mapped_idx, .slot = &self.slots.items[mapped_idx] };
                    }
                }
                return error.AmbiguousToolCallContinuation;
            }
            return try self.allocNextFreeSlot();
        }

        if (arr_pos == 0) {
            if (name_opt == null and (self.positional_slots.items.len > 1 or self.unfinishedActiveSlotCount() > 1 or self.indexedActiveSlotCount() > 1)) {
                return error.AmbiguousToolCallContinuation;
            }
            if (self.last_slot_idx) |last_idx| {
                if (last_idx < self.slots.items.len) {
                    const prev = &self.slots.items[last_idx];
                    const can_continue_unfinished = prev.active and !prev.begun and !prev.hasCompleteJsonObject() and (prev.args.items.len == 0 or prev.name_buf.items.len == 0);
                    if (name_opt != null and can_continue_unfinished) {
                        if (self.unfinishedActiveSlotCount() > 1) return error.AmbiguousToolCallContinuation;
                        return .{ .idx = last_idx, .slot = prev };
                    }
                    const starts_new = (name_opt != null) and !can_continue_unfinished;
                    if (!starts_new) {
                        return .{ .idx = last_idx, .slot = prev };
                    }
                }
            } else if (name_opt == null) {
                return error.AmbiguousToolCallContinuation;
            }
        }
        return try self.allocNextFreeSlot();
    }

    fn appendArgs(self: *StreamAcc, slot: *ToolSlotAcc, chunk: []const u8) !void {
        if (self.total_arg_bytes + chunk.len > max_total_tool_arg_bytes) {
            return error.ToolArgsTooLarge;
        }
        self.total_arg_bytes += chunk.len;
        slot.feedJsonArgs(chunk);
        try slot.args.appendSlice(self.arena, chunk);
    }

    fn maybeEmitBegin(
        self: *StreamAcc,
        idx: u16,
        slot: *ToolSlotAcc,
        force: bool,
        on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
        ctx: *anyopaque,
    ) !void {
        if (!slot.active or slot.begun) return;
        if (slot.id_buf.items.len == 0 or slot.name_buf.items.len == 0) return;
        if (!force and !(slot.args.items.len > 0 and slot.hasCompleteJsonObject())) return;

        slot.begun = true;
        try on_delta(ctx, .{ .tool_begin = .{
            .index = idx,
            .id = slot.id_buf.items,
            .name = slot.name_buf.items,
        } });
        if (slot.args.items.len > 0) {
            try on_delta(ctx, .{ .tool_args = .{
                .index = idx,
                .chunk = slot.args.items,
            } });
        }
        _ = self;
    }

    fn emitPendingBeginsBeforeDiscard(
        self: *StreamAcc,
        on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
        ctx: *anyopaque,
    ) !void {
        for (self.slots.items, 0..) |*slot, idx| {
            if (!slot.active or slot.begun) continue;
            if (slot.id_buf.items.len == 0 or slot.name_buf.items.len == 0) continue;
            slot.begun = true;
            try on_delta(ctx, .{ .tool_begin = .{
                .index = @intCast(idx),
                .id = slot.id_buf.items,
                .name = slot.name_buf.items,
            } });
        }
    }

    fn flushReady(
        self: *StreamAcc,
        on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
        ctx: *anyopaque,
    ) !void {
        for (self.slots.items) |slot| {
            if (!slot.active) continue;
            if (slot.name_buf.items.len == 0) return error.ProtocolError;
            if (slot.begun and !slot.hasCompleteJsonObject()) return error.ProtocolError;
        }
        for (self.slots.items, 0..) |*slot, idx| {
            if (!slot.active) continue;
            const slot_idx: u16 = @intCast(idx);
            if (slot.id_buf.items.len == 0) {
                var cand_seq: usize = idx;
                while (true) : (cand_seq += 1) {
                    const synth = try self.arena.print("call_{d}_{d}", .{ self.attempt_id, cand_seq });
                    var collision = false;
                    for (self.slots.items) |other| {
                        if (other.active and std.mem.eql(u8, other.id_buf.items, synth)) {
                            collision = true;
                            break;
                        }
                    }
                    if (!collision) {
                        try slot.id_buf.appendSlice(self.arena, synth);
                        break;
                    }
                }
            }
            try self.maybeEmitBegin(slot_idx, slot, true, on_delta, ctx);
            var sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(slot.args.items, &sha, .{});
            try on_delta(ctx, .{ .tool_ready = .{
                .index = slot_idx,
                .attempt_id = self.attempt_id,
                .args_sha256 = sha,
            } });
        }
    }
};

fn buildCompletionsUrl(arena: std.mem.Allocator, base: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    if (std.mem.endsWith(u8, trimmed, "/chat/completions")) return trimmed;
    return arena.print("{s}/chat/completions", .{trimmed});
}

fn assembleRequestJson(arena: std.mem.Allocator, req: RequestParts) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    try w.writer.writeAll(req.header_json);
    for (req.parts, 0..) |part, i| {
        switch (part) {
            .raw_json => |raw| {
                if (i > 0 and req.parts[i - 1] != .attachment_blob and raw.len > 0 and raw[0] != ',') try w.writer.writeByte(',');
                try w.writer.writeAll(raw);
            },
            .escaped_text => |txt| {
                if (i > 0) try w.writer.writeByte(',');
                try w.writer.writeAll("{\"role\":\"user\",\"content\":");
                try std.json.Stringify.encodeJsonString(txt, .{}, &w.writer);
                try w.writer.writeByte('}');
            },
            .attachment_blob => |image| {
                try w.writer.writeAll(",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
                try w.writer.writeAll(image.mime);
                try w.writer.writeAll(";base64,");
                // Complete triples between chunks. Only the final chunk may have padding.
                var buf: [8192]u8 = undefined;
                var remaining = image.bytes;
                while (remaining.len > 0) {
                    const n = @min(remaining.len, buf.len / 4 * 3);
                    try w.writer.writeAll(std.base64.standard.Encoder.encode(&buf, remaining[0..n]));
                    remaining = remaining[n..];
                }
                try w.writer.writeAll("\"}}");
            },
        }
    }
    try w.writer.writeAll("],\"tools\":");
    try w.writer.writeAll(req.tools_json);
    try w.writer.writeAll(req.tail_json);
    return w.toOwnedSlice();
}

const default_discovered_context_window: u32 = 128_000;
const o_series_context_window: u32 = 200_000;
const long_context_window: u32 = 262_144;
const default_discovered_max_output_tokens: u32 = 16_384;
const reasoning_max_output_tokens: u32 = 32_768;

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn applyFunctionDelta(
    acc: *StreamAcc,
    idx: u16,
    slot: *ToolSlotAcc,
    fn_obj: std.json.ObjectMap,
    name_opt: ?[]const u8,
    id_repeated: bool,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
) !void {
    if (name_opt) |name_str| {
        slot.active = true;
        if (slot.begun) {
            if (!std.mem.eql(u8, slot.name_buf.items, name_str)) {
                return error.ProtocolError;
            }
        } else {
            const is_repeated_meta = std.mem.eql(u8, slot.name_buf.items, name_str) and
                (id_repeated or fn_obj.get("arguments") != null);
            if (!is_repeated_meta) {
                if (slot.name_buf.items.len + name_str.len > max_tool_meta_bytes) {
                    return error.ToolMetadataTooLarge;
                }
                try slot.name_buf.appendSlice(acc.arena, name_str);
            }
        }
    }
    if (fn_obj.get("arguments")) |av| if (av == .string and av.string.len > 0) {
        slot.active = true;
        try on_delta(ctx, .{ .tool_arg_bytes = av.string.len });
        try acc.appendArgs(slot, av.string);
        if (slot.begun) {
            try on_delta(ctx, .{ .tool_args = .{
                .index = idx,
                .chunk = av.string,
            } });
        }
    };
}

fn processSseJson(
    arena: std.mem.Allocator,
    json_bytes: []const u8,
    acc: *StreamAcc,
    stats: *TurnStats,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
) !void {
    return processSseJsonWithErrDetail(arena, json_bytes, acc, stats, on_delta, ctx, null);
}

fn processSseJsonWithErrDetail(
    arena: std.mem.Allocator,
    json_bytes: []const u8,
    acc: *StreamAcc,
    stats: *TurnStats,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
    err_detail: ?*[]u8,
) !void {
    return processSseJsonWithDomAlloc(arena, json_bytes, acc, stats, on_delta, ctx, err_detail);
}

fn processSseJsonWithDomAlloc(
    dom_alloc: std.mem.Allocator,
    json_bytes: []const u8,
    acc: *StreamAcc,
    stats: *TurnStats,
    on_delta: *const fn (ctx: *anyopaque, delta: Delta) anyerror!void,
    ctx: *anyopaque,
    err_detail: ?*[]u8,
) !void {
    var stack_buf: [16 * 1024]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, dom_alloc);
    const parsed = try std.json.parseFromSlice(std.json.Value, bfa.allocator(), json_bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidSseJson,
    };

    if (root.get("error")) |ev| {
        if (ev != .null) {
            stats.finish = .err;
            stats.saw_stream_error = true;
            stats.saw_terminal_finish = true;
            stats.saw_finish_reason = true;
            if (isContextOverflowBody(json_bytes)) {
                return error.ContextOverflow;
            }
            if (err_detail) |ed| {
                const excerpt = extractHttpErrorText(acc.arena, json_bytes) catch "";
                ed.* = if (excerpt.len > 0)
                    acc.arena.print("ProviderStreamError: {s}", .{excerpt}) catch &.{}
                else
                    acc.arena.dupe(u8, "ProviderStreamError") catch &.{};
            }
            return error.ProviderStreamError;
        }
    }

    if (root.get("usage")) |uv| {
        if (uv == .object) {
            const uo = uv.object;
            if (uo.get("prompt_tokens")) |v| if (v == .integer) {
                stats.usage.prompt_tokens = @intCast(@max(0, v.integer));
            };
            if (uo.get("completion_tokens")) |v| if (v == .integer) {
                stats.usage.completion_tokens = @intCast(@max(0, v.integer));
            };
            if (uo.get("total_tokens")) |v| if (v == .integer) {
                stats.usage.total_tokens = @intCast(@max(0, v.integer));
            };
            if (uo.get("cached_tokens")) |v| if (v == .integer) {
                if (v.integer >= 0) stats.usage.cache_reported = true;
                stats.usage.cached_tokens = @intCast(@max(0, v.integer));
            };
            if (stats.usage.cached_tokens == 0) {
                if (uo.get("prompt_cache_hit_tokens")) |v| if (v == .integer) {
                    if (v.integer >= 0) stats.usage.cache_reported = true;
                    stats.usage.cached_tokens = @intCast(@max(0, v.integer));
                };
            }
            if (uo.get("prompt_tokens_details")) |pd| if (pd == .object) {
                if (pd.object.get("cached_tokens")) |cv| if (cv == .integer) {
                    if (cv.integer >= 0) stats.usage.cache_reported = true;
                    stats.usage.cached_tokens = @intCast(@max(0, cv.integer));
                };
            };
            if (uo.get("completion_tokens_details")) |cd| if (cd == .object) {
                if (cd.object.get("reasoning_tokens")) |rv| if (rv == .integer and rv.integer >= 0) {
                    stats.usage.reasoning_tokens = @intCast(rv.integer);
                };
            };
            if (stats.usage.reasoning_tokens == null) {
                if (uo.get("reasoning_tokens")) |rv| if (rv == .integer and rv.integer >= 0) {
                    stats.usage.reasoning_tokens = @intCast(rv.integer);
                };
            }
            try on_delta(ctx, .{ .usage = stats.usage });
        }
    }
    if (root.get("timings")) |tv| if (tv == .object) {
        if (tv.object.get("cache_n")) |cn| if (cn == .integer) {
            if (cn.integer >= 0) stats.usage.cache_reported = true;
            stats.usage.cache_n = @intCast(@max(0, cn.integer));
        };
        if (stats.usage.prompt_tokens == 0) {
            if (tv.object.get("prompt_n")) |pn| if (pn == .integer) {
                stats.usage.prompt_tokens = @intCast(@max(0, pn.integer));
            };
        }
        if (stats.usage.completion_tokens == 0) {
            if (tv.object.get("predicted_n")) |pn| if (pn == .integer) {
                stats.usage.completion_tokens = @intCast(@max(0, pn.integer));
            };
        }
        if (tv.object.get("predicted_per_second")) |pps| {
            if (pps == .float and pps.float > 0) {
                stats.tok_per_sec = pps.float;
            } else if (pps == .integer and pps.integer > 0) {
                stats.tok_per_sec = @floatFromInt(pps.integer);
            }
        }
    };

    const choices = if (root.get("choices")) |cv| switch (cv) {
        .array => |a| a.items,
        else => return,
    } else return;
    if (choices.len == 0) return;

    const ch0 = switch (choices[0]) {
        .object => |o| o,
        else => return,
    };

    if (ch0.get("delta")) |dv| if (dv == .object) {
        const do = dv.object;
        if (stats.saw_terminal_finish) {
            const has_post_delta =
                (if (do.get("reasoning_content")) |v| v == .string and v.string.len > 0 else false) or
                (if (do.get("reasoning")) |v| v == .string and v.string.len > 0 else false) or
                (if (do.get("content")) |v| v == .string and v.string.len > 0 else false) or
                (if (do.get("tool_calls")) |v| v == .array and v.array.items.len > 0 else false) or
                (if (do.get("function_call")) |v| v == .object else false);
            if (has_post_delta) {
                stats.finish = .err;
                stats.saw_stream_error = true;
                return error.ProtocolError;
            }
        }
        if (do.get("reasoning_content")) |rv| if (rv == .string and rv.string.len > 0) {
            if (stats.first_text_ms == 0) stats.first_text_ms = 1;
            try on_delta(ctx, .{ .reasoning = rv.string });
        };
        if (do.get("reasoning")) |rv| if (rv == .string and rv.string.len > 0) {
            if (stats.first_text_ms == 0) stats.first_text_ms = 1;
            try on_delta(ctx, .{ .reasoning = rv.string });
        };
        if (do.get("content")) |cv| if (cv == .string and cv.string.len > 0) {
            if (stats.first_text_ms == 0) stats.first_text_ms = 1;
            try on_delta(ctx, .{ .text = cv.string });
        };
        if (do.get("tool_calls")) |tcv| if (tcv == .array) {
            const arr_len = tcv.array.items.len;
            if (arr_len > max_tool_call_slots) return error.TooManyToolCalls;
            var frame_slots: [max_tool_call_slots]u16 = undefined;
            var frame_slot_count: usize = 0;
            for (tcv.array.items, 0..) |tc_val, arr_pos| {
                if (tc_val != .object) continue;
                const tco = tc_val.object;
                const explicit_idx: ?i64 = if (tco.get("index")) |iv| switch (iv) {
                    .integer => |n| n,
                    .null => null,
                    else => return error.InvalidToolIndex,
                } else null;
                const id_opt: ?[]const u8 = if (tco.get("id")) |idv|
                    if (idv == .string and idv.string.len > 0) idv.string else null
                else
                    null;
                const fn_obj: ?std.json.ObjectMap = if (tco.get("function")) |fv|
                    if (fv == .object) fv.object else null
                else
                    null;
                const name_opt: ?[]const u8 = if (fn_obj) |fo|
                    if (fo.get("name")) |nv|
                        if (nv == .string and nv.string.len > 0) nv.string else null
                    else
                        null
                else
                    null;

                const prev_last_slot = acc.last_slot_idx;
                const resolved = try acc.resolveSlot(explicit_idx, id_opt, name_opt, arr_pos, arr_len);
                const idx = resolved.idx;
                const slot = resolved.slot;
                // When streaming switches to a new tool slot, flush any previously completed slot so speculative
                // tool consumers (e.g. DST-3) observe `.tool_begin`+`.tool_args` without prematurely freezing an active slot's name.
                if (prev_last_slot) |prev_i| {
                    if (prev_i != idx and prev_i < acc.slots.items.len) {
                        try acc.maybeEmitBegin(prev_i, &acc.slots.items[prev_i], false, on_delta, ctx);
                    }
                }
                frame_slots[frame_slot_count] = idx;
                frame_slot_count += 1;

                var id_repeated = false;
                if (id_opt) |id_str| {
                    slot.active = true;
                    if (!std.mem.eql(u8, slot.id_buf.items, id_str)) {
                        if (slot.begun) return error.ProtocolError;
                        if (slot.id_buf.items.len + id_str.len > max_tool_meta_bytes) {
                            return error.ToolMetadataTooLarge;
                        }
                        try slot.id_buf.appendSlice(acc.arena, id_str);
                    } else if (slot.id_buf.items.len > 0) {
                        slot.id_complete = true;
                        id_repeated = true;
                    }
                }
                if (fn_obj) |fo| {
                    try applyFunctionDelta(acc, idx, slot, fo, name_opt, id_repeated, on_delta, ctx);
                }
            }
            if (arr_len > 1 and frame_slot_count > 0) {
                acc.positional_slots.clearRetainingCapacity();
                for (frame_slots[0..frame_slot_count]) |mapped| {
                    try acc.positional_slots.append(acc.arena, mapped);
                }
            } else if (arr_len == 1 and frame_slot_count == 1) {
                const tco0 = tcv.array.items[0];
                const has_explicit = (tco0 == .object) and (tco0.object.get("index") != null and tco0.object.get("index").? != .null);
                if (!has_explicit) {
                    acc.positional_slots.clearRetainingCapacity();
                    try acc.positional_slots.append(acc.arena, frame_slots[0]);
                }
            }
        };
        if (do.get("function_call")) |fcv| if (fcv == .object) {
            const fco = fcv.object;
            const name_opt: ?[]const u8 = if (fco.get("name")) |nv|
                if (nv == .string and nv.string.len > 0) nv.string else null
            else
                null;
            const resolved = try acc.resolveSlot(0, null, name_opt, 0, 1);
            try applyFunctionDelta(acc, resolved.idx, resolved.slot, fco, name_opt, false, on_delta, ctx);
        };
    };

    if (ch0.get("finish_reason")) |frv| if (frv != .null) {
        if (frv != .string) return error.InvalidFinishReason;
        const next_finish: FinishReason = if (std.mem.eql(u8, frv.string, "stop"))
            .stop
        else if (std.mem.eql(u8, frv.string, "tool_calls") or std.mem.eql(u8, frv.string, "function_call"))
            .tool_calls
        else if (std.mem.eql(u8, frv.string, "length"))
            .length
        else if (std.mem.eql(u8, frv.string, "content_filter"))
            .content_filter
        else if (std.mem.eql(u8, frv.string, "error"))
            .err
        else
            return error.InvalidFinishReason;

        if (stats.saw_terminal_finish) {
            if (stats.saw_stream_error or
                stats.finish == .err or
                stats.finish == .length or
                stats.finish == .content_filter or
                next_finish != stats.finish)
            {
                stats.finish = .err;
                stats.saw_stream_error = true;
                return error.ProtocolError;
            }
        } else {
            stats.finish = next_finish;
            stats.saw_finish_reason = true;
            stats.saw_terminal_finish = true;
            if (next_finish == .err) {
                stats.saw_stream_error = true;
            }
        }
    };
}

test "processSseJson parses reasoning_content, tool_calls, and trailing cached usage" {
    _ = mem_mod;
    var arena_inst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const State = struct {
        saw_reason: bool = false,
        saw_tool: bool = false,
        saw_ready: bool = false,
        cached: u64 = 0,
        fn cb(ctx: *anyopaque, d: Delta) !void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (d) {
                .reasoning => s.saw_reason = true,
                .tool_begin => s.saw_tool = true,
                .tool_ready => s.saw_ready = true,
                .usage => |u| s.cached = u.cached_tokens,
                else => {},
            }
        }
    };

    var st: State = .{};
    var acc = StreamAcc.init(arena, 7);
    var stats: TurnStats = .{ .attempt_id = 7 };

    try processSseJson(
        arena,
        "{\"choices\":[{\"delta\":{\"reasoning_content\":\"think\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}",
        &acc,
        &stats,
        State.cb,
        &st,
    );
    try processSseJson(
        arena,
        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":12,\"total_tokens\":112,\"prompt_tokens_details\":{\"cached_tokens\":88}}}",
        &acc,
        &stats,
        State.cb,
        &st,
    );
    try acc.flushReady(State.cb, &st);

    try std.testing.expect(st.saw_reason);
    try std.testing.expect(st.saw_tool);
    try std.testing.expect(st.saw_ready);
    try std.testing.expectEqual(FinishReason.tool_calls, stats.finish);
    try std.testing.expectEqual(@as(u64, 88), st.cached);
}

test "encodeDataUriBase64 produces valid data URI" {
    const gpa = std.testing.allocator;
    const uri = try encodeDataUriBase64(gpa, "image/png", "PNG!");
    defer gpa.free(uri);
    try std.testing.expectEqualStrings("data:image/png;base64,UE5HIQ==", uri);
}

const MockLlmScenario = enum {
    retry_429_then_ok,
    retry_502_then_ok,
    drop_conn_then_ok,
    mid_stream_drop_then_ok,
    overflow_400,
    bad_request_400_detail,
    unexpected_422_detail,
    truncated_length,
    tool_calls_finish_stop,
    tool_calls_finish_function_call,
};

const MockLlmServer = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    scenario: MockLlmScenario,

    fn serveTask(self: *MockLlmServer) void {
        self.serve() catch {};
    }

    fn serve(self: *MockLlmServer) !void {
        const count: usize = switch (self.scenario) {
            .retry_429_then_ok, .retry_502_then_ok, .drop_conn_then_ok, .mid_stream_drop_then_ok => 2,
            else => 1,
        };
        for (0..count) |i| {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);

            if (self.scenario == .drop_conn_then_ok and i == 0) {
                // Simulate premature EOF / HttpConnectionClosing before sending HTTP head
                continue;
            }

            var rbuf: [8192]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);

            var clen: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            if (clen > 0) {
                const body = try self.gpa.alloc(u8, clen);
                defer self.gpa.free(body);
                _ = try r.interface.readSliceAll(body);
            }

            switch (self.scenario) {
                .mid_stream_drop_then_ok => {
                    if (i == 0) {
                        // Partial SSE frame then abrupt TCP close without finish_reason / [DONE]
                        const partial = "data: {\"choices\":[{\"delta\":{\"content\":\"half_chunk\"}}]}\n\n";
                        try w.interface.print(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ partial.len, partial },
                        );
                    } else {
                        const sse =
                            "data: {\"choices\":[{\"delta\":{\"content\":\"clean_retry_ok\"}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":3}}\n\n" ++
                            "data: [DONE]\n\n";
                        try w.interface.print(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ sse.len, sse },
                        );
                    }
                },
                .retry_502_then_ok => {
                    if (i == 0) {
                        const err_body = "bad gateway";
                        try w.interface.print(
                            "HTTP/1.1 502 Bad Gateway\r\nRetry-After: 0\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ err_body.len, err_body },
                        );
                    } else {
                        const sse =
                            "data: {\"choices\":[{\"delta\":{\"content\":\"ok_after_502\"}}]}\n\n" ++
                            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":2}}\n\n" ++
                            "data: [DONE]\n\n";
                        try w.interface.print(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ sse.len, sse },
                        );
                    }
                },
                .drop_conn_then_ok => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"content\":\"ok_after_eof\"}}]}\n\n" ++
                        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":2,\"total_tokens\":10},\"timings\":{\"cache_n\":6}}\n\n" ++
                        "data: [DONE]\n\n";
                    try w.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ sse.len, sse },
                    );
                },
                .retry_429_then_ok => {
                    if (i == 0) {
                        const err_body = "rate limited";
                        try w.interface.print(
                            "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 0\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ err_body.len, err_body },
                        );
                    } else {
                        const sse =
                            "data: {\"choices\":[{\"delta\":{\"content\":\"ok_after_retry\"}}]}\n\n" ++
                            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":3,\"total_tokens\":13},\"timings\":{\"cache_n\":9}}\n\n" ++
                            "data: [DONE]\n\n";
                        try w.interface.print(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ sse.len, sse },
                        );
                    }
                },
                .overflow_400 => {
                    const err_body = "{\"error\":{\"message\":\"This model's maximum context length is 262144 tokens\"}}";
                    try w.interface.print(
                        "HTTP/1.1 400 Bad Request\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ err_body.len, err_body },
                    );
                },
                .bad_request_400_detail => {
                    const err_body = "{\"error\":{\"message\":\"Unrecognized request argument supplied: chat_template_kwargs (key sk-secret1234567890)\"}}";
                    try w.interface.print(
                        "HTTP/1.1 400 Bad Request\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ err_body.len, err_body },
                    );
                },
                .unexpected_422_detail => {
                    const err_body = "{\"detail\":\"invalid model parameters\"}";
                    try w.interface.print(
                        "HTTP/1.1 422 Unprocessable Entity\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ err_body.len, err_body },
                    );
                },
                .truncated_length => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    try w.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ sse.len, sse },
                    );
                },
                .tool_calls_finish_stop => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_stop\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    try w.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ sse.len, sse },
                    );
                },
                .tool_calls_finish_function_call => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_fc\",\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"hi\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"function_call\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    try w.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ sse.len, sse },
                    );
                },
            }
            try w.interface.flush();
        }
    }
};

fn runLlmScenarioTest(scenario: MockLlmScenario) !struct {
    stats: ?TurnStats,
    err: ?anyerror,
    err_detail: []u8,
    saw_discarded_retry: bool,
    saw_discarded_trunc: bool,
    saw_tool_ready: bool,
} {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    var mock: MockLlmServer = .{ .io = io, .gpa = gpa, .server = server, .scenario = scenario };
    var group: std.Io.Group = .init;
    try group.concurrent(io, MockLlmServer.serveTask, .{&mock});

    var pool = try initConnPool(gpa, io);
    defer pool.deinit();

    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    var frame_buf: [16 * 1024]u8 = undefined;

    const CbCtx = struct {
        discarded_retry: bool = false,
        discarded_trunc: bool = false,
        tool_ready: bool = false,
        fn cb(ctx: *anyopaque, d: Delta) !void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (d) {
                .attempt_discarded => |ad| switch (ad.reason) {
                    .retryable_http => s.discarded_retry = true,
                    .truncated_length => s.discarded_trunc = true,
                    else => {},
                },
                .tool_ready => s.tool_ready = true,
                else => {},
            }
        }
    };
    var cb_ctx: CbCtx = .{};

    var err_detail_arena: []u8 = &.{};

    const res = streamChat(
        io,
        &pool,
        arena_inst.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"qwen-35b\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .err_detail = &err_detail_arena },
        },
        1,
        CbCtx.cb,
        &cb_ctx,
    );

    try group.await(io);
    const owned_detail = if (err_detail_arena.len > 0) try gpa.dupe(u8, err_detail_arena) else @as([]u8, &.{});
    if (res) |st| {
        return .{
            .stats = st,
            .err = null,
            .err_detail = owned_detail,
            .saw_discarded_retry = cb_ctx.discarded_retry,
            .saw_discarded_trunc = cb_ctx.discarded_trunc,
            .saw_tool_ready = cb_ctx.tool_ready,
        };
    } else |err| {
        return .{
            .stats = null,
            .err = err,
            .err_detail = owned_detail,
            .saw_discarded_retry = cb_ctx.discarded_retry,
            .saw_discarded_trunc = cb_ctx.discarded_trunc,
            .saw_tool_ready = cb_ctx.tool_ready,
        };
    }
}

test "streamChat handles 429 Retry-After, 400 ContextOverflow, and finish_reason length rejection" {
    const r429 = try runLlmScenarioTest(.retry_429_then_ok);
    try std.testing.expect(r429.err == null);
    try std.testing.expect(r429.saw_discarded_retry);
    try std.testing.expectEqual(@as(u64, 9), r429.stats.?.usage.cache_n);

    const r400 = try runLlmScenarioTest(.overflow_400);
    try std.testing.expectEqual(@as(?anyerror, error.ContextOverflow), r400.err);

    const rlen = try runLlmScenarioTest(.truncated_length);
    try std.testing.expect(rlen.err == null);
    try std.testing.expect(rlen.saw_discarded_trunc);
    try std.testing.expect(!rlen.saw_tool_ready);

    try std.testing.expect(isRetryableTransportError(error.HttpConnectionClosing));
    try std.testing.expect(isRetryableHttpStatus(.bad_gateway));
    try std.testing.expect(isRetryableHttpStatus(.too_many_requests));
    try std.testing.expect(!isRetryableHttpStatus(.bad_request));
    try std.testing.expectEqual(@as(u64, 125), computeRetryDelayMs(.{ .base_backoff_ms = 125, .max_backoff_ms = 1000 }, 0, null));
    try std.testing.expectEqual(@as(u64, 500), computeRetryDelayMs(.{ .base_backoff_ms = 125, .max_backoff_ms = 1000 }, 2, null));
    try std.testing.expectEqual(@as(u64, 1000), computeRetryDelayMs(.{ .base_backoff_ms = 125, .max_backoff_ms = 1000 }, 5, null));

    const reof = try runLlmScenarioTest(.drop_conn_then_ok);
    try std.testing.expect(reof.err == null);
    try std.testing.expect(reof.saw_discarded_retry);
    try std.testing.expectEqual(@as(u64, 6), reof.stats.?.usage.cache_n);

    const r502 = try runLlmScenarioTest(.retry_502_then_ok);
    try std.testing.expect(r502.err == null);
    try std.testing.expect(r502.saw_discarded_retry);
    try std.testing.expectEqual(FinishReason.stop, r502.stats.?.finish);

    const rmid = try runLlmScenarioTest(.mid_stream_drop_then_ok);
    try std.testing.expect(rmid.err == null);
    try std.testing.expect(rmid.saw_discarded_retry);
    try std.testing.expectEqual(FinishReason.stop, rmid.stats.?.finish);

    // Pre-cancelled cancel_flag aborts sleepCancelable & streamChat immediately
    var cancelled: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Interrupted, sleepCancelable(std.testing.io, 100, &cancelled));
}

const MockModelsServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    saw_auth: bool = false,

    fn serveTask(self: *MockModelsServer) void {
        self.serve() catch {};
    }

    fn serve(self: *MockModelsServer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);

        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);

        while (try r.interface.takeDelimiter('\n')) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) break;
            if (std.ascii.eqlIgnoreCase(line, "Authorization: Bearer sk-test-key")) {
                self.saw_auth = true;
            }
        }

        const body =
            "{\"object\":\"list\",\"data\":[" ++
            "{\"id\":\"qwen3.5-35b-a3b\",\"owned_by\":\"basalt\",\"context_window\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supports_reasoning\":true}," ++
            "{\"id\":\"llama-3.1-8b\",\"owned_by\":\"local\",\"context_window\":32768,\"max_output_tokens\":4096,\"supports_vision\":false,\"supports_reasoning\":false}" ++
            "]}";
        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ body.len, body },
        );
        try w.interface.flush();
    }
};

test "fetchModels queries /v1/models with Bearer key and parses per-model capabilities" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const base_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(base_url);

    var mock: MockModelsServer = .{ .io = io, .server = server };
    var group: std.Io.Group = .init;
    try group.concurrent(io, MockModelsServer.serveTask, .{&mock});

    var pool = try initConnPool(gpa, io);
    defer pool.deinit();

    const models = try fetchModels(io, &pool, gpa, base_url, "sk-test-key");
    defer freeDiscoveredModels(gpa, models);
    try group.await(io);

    try std.testing.expect(mock.saw_auth);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("qwen3.5-35b-a3b", models[0].id);
    try std.testing.expectEqual(@as(u32, 262144), models[0].context_window);
    try std.testing.expectEqual(@as(u32, 32768), models[0].max_output_tokens);
    try std.testing.expect(models[0].supports_vision);
    try std.testing.expect(models[0].supports_reasoning);

    try std.testing.expectEqualStrings("llama-3.1-8b", models[1].id);
    try std.testing.expectEqual(@as(u32, 32768), models[1].context_window);
    try std.testing.expectEqual(@as(u32, 4096), models[1].max_output_tokens);
    try std.testing.expect(!models[1].supports_vision);
    try std.testing.expect(!models[1].supports_reasoning);
}

test "processSseJson extracts prompt_cache_hit_tokens, timings.cache_n, predicted_n, and predicted_per_second" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Dummy = struct {
        fn onDelta(_: *anyopaque, _: Delta) !void {}
    };
    var acc = StreamAcc.init(arena, 1);
    var stats: TurnStats = .{ .attempt_id = 1 };
    var dummy: u8 = 0;

    try processSseJson(
        arena,
        "{\"choices\":[],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":25,\"prompt_cache_hit_tokens\":400},\"timings\":{\"cache_n\":420,\"predicted_per_second\":162.5}}",
        &acc,
        &stats,
        Dummy.onDelta,
        &dummy,
    );
    try std.testing.expectEqual(@as(u64, 500), stats.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 400), stats.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 420), stats.usage.cache_n);
    try std.testing.expectApproxEqAbs(@as(f64, 162.5), stats.tok_per_sec, 0.01);
    try std.testing.expectEqual(@as(?u64, null), stats.usage.reasoning_tokens);
}

test "processSseJson parses completion_tokens_details.reasoning_tokens, fallback reasoning_tokens, and explicit zero" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Dummy = struct {
        fn onDelta(_: *anyopaque, _: Delta) !void {}
    };
    var dummy: u8 = 0;

    // 1. Nested completion_tokens_details.reasoning_tokens
    {
        var acc = StreamAcc.init(arena, 1);
        var stats: TurnStats = .{ .attempt_id = 1 };
        try processSseJson(
            arena,
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":40,\"completion_tokens_details\":{\"reasoning_tokens\":27}}}",
            &acc,
            &stats,
            Dummy.onDelta,
            &dummy,
        );
        try std.testing.expectEqual(@as(?u64, 27), stats.usage.reasoning_tokens);
    }

    // 2. Top-level reasoning_tokens fallback when details omitted
    {
        var acc = StreamAcc.init(arena, 1);
        var stats: TurnStats = .{ .attempt_id = 1 };
        try processSseJson(
            arena,
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":20,\"reasoning_tokens\":12}}",
            &acc,
            &stats,
            Dummy.onDelta,
            &dummy,
        );
        try std.testing.expectEqual(@as(?u64, 12), stats.usage.reasoning_tokens);
    }

    // 3. Explicit zero preserves ?u64(0) rather than null
    {
        var acc = StreamAcc.init(arena, 1);
        var stats: TurnStats = .{ .attempt_id = 1 };
        try processSseJson(
            arena,
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"completion_tokens_details\":{\"reasoning_tokens\":0}}}",
            &acc,
            &stats,
            Dummy.onDelta,
            &dummy,
        );
        try std.testing.expectEqual(@as(?u64, 0), stats.usage.reasoning_tokens);
    }
}

test "streamChat populates redacted err_detail on HTTP 400 and 422" {
    const gpa = std.testing.allocator;

    const r400 = try runLlmScenarioTest(.bad_request_400_detail);
    defer if (r400.err_detail.len > 0) gpa.free(r400.err_detail);
    try std.testing.expectEqual(@as(?anyerror, error.HttpBadRequest), r400.err);
    try std.testing.expectEqualStrings(
        "HttpBadRequest (400): Unrecognized request argument supplied: chat_template_kwargs (key sk-***REDACTED***)",
        r400.err_detail,
    );

    const r422 = try runLlmScenarioTest(.unexpected_422_detail);
    defer if (r422.err_detail.len > 0) gpa.free(r422.err_detail);
    try std.testing.expectEqual(@as(?anyerror, error.HttpUnexpectedStatus), r422.err);
    try std.testing.expectEqualStrings(
        "HttpUnexpectedStatus (422): invalid model parameters",
        r422.err_detail,
    );
}

test "fetchModelsWithOptions honors cancel_flag immediately before network request" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var pool = try initConnPool(gpa, io);
    defer pool.deinit();

    var canceled: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(
        error.Interrupted,
        fetchModelsWithOptions(io, &pool, gpa, "http://127.0.0.1:9/v1", "", .{
            .timeout_ms = 500,
            .cancel_flag = &canceled,
        }),
    );
}

test "InferenceGate enforces FIFO fairness, cancel wakeup, and releases before retry backoff" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var gate = InferenceGate.init(1);
    var p0 = try gate.acquire(io, .{});

    var order_mu: std.Io.Mutex = .init;
    var order_buf: [8]u8 = undefined;
    var order_len: usize = 0;

    const WaiterCtx = struct {
        io: std.Io,
        gate: *InferenceGate,
        id: u8,
        mu: *std.Io.Mutex,
        buf: *[8]u8,
        len: *usize,
        cancel: ?CancelWatch = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            var perm = self.gate.acquire(self.io, self.cancel orelse .{}) catch |e| {
                self.err = e;
                return;
            };
            defer perm.release();
            self.mu.lockUncancelable(self.io);
            self.buf[self.len.*] = self.id;
            self.len.* += 1;
            self.mu.unlock(self.io);
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    };

    var w1: WaiterCtx = .{ .io = io, .gate = &gate, .id = '1', .mu = &order_mu, .buf = &order_buf, .len = &order_len };
    var sig2 = try CancelSignal.init(io);
    defer sig2.deinit(io);
    sig2.prepareEpoch(io, 1);
    var w2: WaiterCtx = .{
        .io = io,
        .gate = &gate,
        .id = '2',
        .mu = &order_mu,
        .buf = &order_buf,
        .len = &order_len,
        .cancel = .{ .signal = &sig2, .epoch = 1 },
    };
    var w3: WaiterCtx = .{ .io = io, .gate = &gate, .id = '3', .mu = &order_mu, .buf = &order_buf, .len = &order_len };

    var g: std.Io.Group = .init;
    try g.concurrent(io, WaiterCtx.run, .{&w1});
    try io.sleep(.fromMilliseconds(5), .awake);
    try g.concurrent(io, WaiterCtx.run, .{&w2});
    try io.sleep(.fromMilliseconds(5), .awake);
    try g.concurrent(io, WaiterCtx.run, .{&w3});
    try io.sleep(.fromMilliseconds(10), .awake);

    // Cancel queued waiter w2 before p0 releases
    sig2.triggerEpoch(io, 1);
    gate.wakeWaiters(io);
    try io.sleep(.fromMilliseconds(15), .awake);

    p0.release();
    try g.await(io);

    try std.testing.expectEqual(@as(?anyerror, error.Interrupted), w2.err);
    try std.testing.expectEqualStrings("13", order_buf[0..order_len]);
    try std.testing.expectEqual(@as(u32, 0), gate.activeCount(io));

    // Verify streamChat releases InferenceGate BEFORE retry backoff sleep
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    const Retry429Server = struct {
        io: std.Io,
        server: std.Io.net.Server,
        fn run(self: *@This()) void {
            for (0..2) |attempt| {
                const stream = self.server.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(self.io, &rbuf);
                var clen: usize = 0;
                while (r.interface.takeDelimiter('\n') catch return) |raw| {
                    const line = std.mem.trimEnd(u8, raw, "\r");
                    if (line.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                    }
                }
                if (clen > 0) _ = r.interface.discardAll(clen) catch return;
                var wbuf: [4096]u8 = undefined;
                var w = stream.writer(self.io, &wbuf);
                if (attempt == 0) {
                    w.interface.writeAll("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 4\r\nConnection: close\r\n\r\nslow") catch return;
                } else {
                    const sse = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch return;
                }
                w.interface.flush() catch {};
            }
        }
    };
    var rmock: Retry429Server = .{ .io = io, .server = server };
    var srv_group: std.Io.Group = .init;
    try srv_group.concurrent(io, Retry429Server.run, .{&rmock});

    var pool = try initConnPool(gpa, io);
    defer pool.deinit();
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    var frame_buf: [16 * 1024]u8 = undefined;

    const BackoffProbe = struct {
        io: std.Io,
        gate: *InferenceGate,
        acquired_during_backoff: bool = false,
        fn onDelta(ctx_raw: *anyopaque, d: Delta) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx_raw));
            if (d == .attempt_discarded) {
                // During backoff (right after attempt_discarded), the permit MUST already be released.
                var p = try self.gate.acquire(self.io, .{});
                self.acquired_during_backoff = true;
                p.release();
            }
        }
    };
    var probe: BackoffProbe = .{ .io = io, .gate = &gate };
    const stats = try streamChat(
        io,
        &pool,
        arena_inst.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{
                .retry = .{ .max_retries = 1, .base_backoff_ms = 20, .max_backoff_ms = 50 },
                .inference_gate = &gate,
            },
        },
        1,
        BackoffProbe.onDelta,
        &probe,
    );
    try srv_group.await(io);
    try std.testing.expect(probe.acquired_during_backoff);
    try std.testing.expectEqual(@as(u8, 1), stats.retry_count);
    try std.testing.expectEqual(@as(u32, 0), gate.activeCount(io));
}

test "streamChat cancels stalled SSE inference immediately via CancelSignal" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    const StallMock = struct {
        io: std.Io,
        server: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch return) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            if (clen > 0) _ = r.interface.discardAll(clen) catch return;
            var wbuf: [1024]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            // Send headers + first SSE chunk, then stall mid-stream!
            w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n") catch return;
            w.interface.flush() catch return;
            while (!self.stop.load(.acquire)) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
        }
    };

    var mock: StallMock = .{ .io = io, .server = server };
    var sig = try CancelSignal.init(io);
    defer sig.deinit(io);
    sig.prepareEpoch(io, 1);

    const TriggerAfterFirstChunk = struct {
        io: std.Io,
        sig: *CancelSignal,
        saw_text: std.atomic.Value(bool) = .init(false),
        fn onDelta(ctx_raw: *anyopaque, d: Delta) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx_raw));
            if (d == .text) {
                self.saw_text.store(true, .release);
                self.sig.triggerEpoch(self.io, 1);
            }
        }
    };

    var trig: TriggerAfterFirstChunk = .{ .io = io, .sig = &sig };
    var srv_group: std.Io.Group = .init;
    try srv_group.concurrent(io, StallMock.run, .{&mock});

    var pool = try initConnPool(gpa, io);
    defer pool.deinit();
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    var frame_buf: [16 * 1024]u8 = undefined;

    const t0 = nowMs(io);
    const res = streamChat(
        io,
        &pool,
        arena_inst.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{
                .cancel_watch = .{ .signal = &sig, .epoch = 1 },
            },
        },
        1,
        TriggerAfterFirstChunk.onDelta,
        &trig,
    );
    const elapsed = nowMs(io) - t0;
    mock.stop.store(true, .release);
    try srv_group.await(io);

    try std.testing.expectError(error.Interrupted, res);
    try std.testing.expect(trig.saw_text.load(.acquire));
    try std.testing.expect(elapsed < 2_000);
}

test "streamChat and fetchModelsWithOptions bound partial-header stalls and release InferenceGate" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const PartialHeadMock = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),
        expected_conns: usize,

        fn run(s: *@This()) void {
            var idx: usize = 0;
            while (idx < s.expected_conns) : (idx += 1) {
                const stream = s.server.accept(s.io) catch break;
                defer stream.close(s.io);

                var rbuf: [4096]u8 = undefined;
                var r = stream.reader(s.io, &rbuf);
                var wbuf: [1024]u8 = undefined;
                var w = stream.writer(s.io, &wbuf);
                var clen: usize = 0;
                while (r.interface.takeDelimiter('\n') catch null) |raw| {
                    const line = std.mem.trimEnd(u8, raw, "\r");
                    if (line.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                        clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                    }
                }
                if (clen > 0) {
                    const body = s.gpa.alloc(u8, clen) catch break;
                    defer s.gpa.free(body);
                    _ = r.interface.readSliceAll(body) catch {};
                }
                // Send ONLY partial HTTP status line without final CRLFCRLF so poll succeeds but receiveHead blocks
                w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n") catch {};
                w.interface.flush() catch {};

                var wait_i: usize = 0;
                while (!s.stop.load(.acquire) and wait_i < 200) : (wait_i += 1) {
                    var tmp: [8]u8 = undefined;
                    const got = r.interface.readSliceShort(&tmp) catch 0;
                    if (got == 0) break;
                    s.io.sleep(.fromMilliseconds(10), .awake) catch {};
                }
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(endpoint);

    var mock: PartialHeadMock = .{ .io = io, .gpa = gpa, .server = srv, .expected_conns = 2 };
    var grp: std.Io.Group = .init;
    try grp.concurrent(io, PartialHeadMock.run, .{&mock});

    var pool = try initConnPoolWithCaps(gpa, io, .{ .first_byte_timeout_ms = 60, .read_idle_timeout_ms = 60 });
    defer pool.deinit();
    var gate = InferenceGate.init(1);
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    var frame_buf: [16 * 1024]u8 = undefined;

    const NoopCb = struct {
        fn onDelta(_: *anyopaque, _: Delta) !void {}
    };
    var dummy: u8 = 0;

    // 1. streamChat partial-header stall times out cleanly and releases InferenceGate permit
    const chat_res = streamChat(
        io,
        &pool,
        arena_inst.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{
                .inference_gate = &gate,
                .attempt_timeout_ms = 80,
                .retry = .{ .max_retries = 0 },
            },
        },
        1,
        NoopCb.onDelta,
        &dummy,
    );
    try std.testing.expectError(error.ConnectionTimedOut, chat_res);
    try std.testing.expectEqual(@as(u32, 0), gate.activeCount(io));

    // 2. fetchModelsWithOptions partial-header stall also times out cleanly
    const mod_res = fetchModelsWithOptions(io, &pool, gpa, endpoint, "", .{ .timeout_ms = 100, .max_attempts = 1 });
    try std.testing.expectError(error.ConnectionTimedOut, mod_res);

    mock.stop.store(true, .release);
    try grp.await(io);
}

test "streamChat bounds blocking request body uploads with attempt_timeout_ms" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const StallReadServer = struct {
        io: std.Io,
        server: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(s: *@This()) void {
            const stream = s.server.accept(s.io) catch return;
            defer stream.close(s.io);
            // Accept connection and intentionally do NOT drain socket so a large request upload stalls
            var n: usize = 0;
            while (!s.stop.load(.acquire) and n < 500) : (n += 1) {
                s.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
    };

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
    defer gpa.free(endpoint);

    var mock: StallReadServer = .{ .io = io, .server = srv };
    var grp: std.Io.Group = .init;
    try grp.concurrent(io, StallReadServer.run, .{&mock});

    var pool = try initConnPoolWithCaps(gpa, io, .{ .first_byte_timeout_ms = 5_000, .read_idle_timeout_ms = 5_000 });
    defer pool.deinit();
    var gate = InferenceGate.init(1);
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    var frame_buf: [16 * 1024]u8 = undefined;

    // 8 MiB payload exceeds kernel loopback send buffer so sendBodyComplete blocks unless guarded
    const big_prompt = try gpa.alloc(u8, 8 * 1024 * 1024);
    defer gpa.free(big_prompt);
    @memset(big_prompt, 'a');

    const NoopCb = struct {
        fn onDelta(_: *anyopaque, _: Delta) !void {}
    };
    var dummy: u8 = 0;
    const t0 = nowMs(io);
    const res = streamChat(
        io,
        &pool,
        arena_inst.allocator(),
        &frame_buf,
        .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = big_prompt }},
            .tail_json = ",\"stream\":true}",
            .opts = .{
                .inference_gate = &gate,
                .attempt_timeout_ms = 80,
                .retry = .{ .max_retries = 0 },
            },
        },
        1,
        NoopCb.onDelta,
        &dummy,
    );
    const elapsed = nowMs(io) - t0;
    mock.stop.store(true, .release);
    try grp.await(io);

    try std.testing.expectError(error.ConnectionTimedOut, res);
    try std.testing.expect(elapsed < 2_000);
    try std.testing.expectEqual(@as(u32, 0), gate.activeCount(io));
}

const CapturedToolCall = struct {
    index: u16,
    id: []const u8,
    name: []const u8,
    args: std.ArrayList(u8) = .empty,
    ready: bool = false,
    sha: [32]u8 = undefined,
};

const ToolDeltaRecorder = struct {
    alloc: std.mem.Allocator,
    calls: std.ArrayList(CapturedToolCall) = .empty,
    saw_empty_begin: bool = false,
    saw_orphan_args: bool = false,
    tool_arg_bytes_total: usize = 0,
    finish: ?FinishReason = null,

    fn cb(ctx: *anyopaque, d: Delta) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        switch (d) {
            .tool_begin => |tb| {
                if (tb.id.len == 0 or tb.name.len == 0) self.saw_empty_begin = true;
                try self.calls.append(self.alloc, .{
                    .index = tb.index,
                    .id = try self.alloc.dupe(u8, tb.id),
                    .name = try self.alloc.dupe(u8, tb.name),
                });
            },
            .tool_args => |ta| {
                var matched = false;
                for (self.calls.items) |*c| {
                    if (c.index == ta.index) {
                        try c.args.appendSlice(self.alloc, ta.chunk);
                        matched = true;
                        break;
                    }
                }
                if (!matched) self.saw_orphan_args = true;
            },
            .tool_ready => |tr| {
                for (self.calls.items) |*c| {
                    if (c.index == tr.index) {
                        c.ready = true;
                        c.sha = tr.args_sha256;
                        break;
                    }
                }
            },
            .tool_arg_bytes => |nb| {
                self.tool_arg_bytes_total += nb;
            },
            .finish => |f| self.finish = f,
            else => {},
        }
    }
};

test "processSseJson handles 24 parallel tool calls and out-of-range index guards" {
    var arena_inst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    var rec: ToolDeltaRecorder = .{ .alloc = arena };
    var acc = StreamAcc.init(arena, 11);
    var stats: TurnStats = .{ .attempt_id = 11 };

    // Out-of-range / negative indices must be rejected explicitly as protocol errors without panic.
    try std.testing.expectError(error.InvalidToolIndex, processSseJson(
        arena,
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":-1,\"id\":\"neg\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}",
        &acc,
        &stats,
        ToolDeltaRecorder.cb,
        &rec,
    ));
    try std.testing.expectError(error.InvalidToolIndex, processSseJson(
        arena,
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":999,\"id\":\"oom\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}",
        &acc,
        &stats,
        ToolDeltaRecorder.cb,
        &rec,
    ));

    for (0..24) |i| {
        const frame = try arena.print(
            "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_{d}\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"idx\\\":{d}}}\"}}}}]}}}}]}}",
            .{ i, i, i },
        );
        try processSseJson(arena, frame, &acc, &stats, ToolDeltaRecorder.cb, &rec);
    }
    try processSseJson(arena, "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
    try acc.flushReady(ToolDeltaRecorder.cb, &rec);

    try std.testing.expect(!rec.saw_empty_begin);
    try std.testing.expect(!rec.saw_orphan_args);
    try std.testing.expectEqual(@as(usize, 24), rec.calls.items.len);
    for (rec.calls.items, 0..) |c, i| {
        try std.testing.expectEqual(@as(u16, @intCast(i)), c.index);
        try std.testing.expect(c.ready);
        const exp_id = try arena.print("call_{d}", .{i});
        const exp_args = try arena.print("{{\"idx\":{d}}}", .{i});
        try std.testing.expectEqualStrings(exp_id, c.id);
        try std.testing.expectEqualStrings("read", c.name);
        try std.testing.expectEqualStrings(exp_args, c.args.items);
    }
}

test "processSseJson handles split id, multi-chunk function name, early arguments, and omitted id synthesis" {
    var arena_inst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // 1. id in chunk 1 + early args + streamed name across chunks + trailing args
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 7);
        var stats: TurnStats = .{ .attempt_id = 7 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_split\",\"function\":{\"arguments\":\"{\\\"path\\\":\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items.len);

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"re\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"ad\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items.len);

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.txt\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);

        try std.testing.expect(!rec.saw_empty_begin);
        try std.testing.expect(!rec.saw_orphan_args);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        const c = rec.calls.items[0];
        try std.testing.expectEqualStrings("call_split", c.id);
        try std.testing.expectEqualStrings("read", c.name);
        try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", c.args.items);
        try std.testing.expect(c.ready);
        var exp_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("{\"path\":\"a.txt\"}", &exp_sha, .{});
        try std.testing.expectEqualSlices(u8, &exp_sha, &c.sha);
    }

    // 2. Omitted id across entire stream -> deterministic call_{attempt_id}_{idx} synthesized in flushReady
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 42);
        var stats: TurnStats = .{ .attempt_id = 42 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"foo\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items.len);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);

        try std.testing.expect(!rec.saw_empty_begin);
        try std.testing.expect(!rec.saw_orphan_args);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("call_42_0", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("grep", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"pattern\":\"foo\"}", rec.calls.items[0].args.items);
        try std.testing.expect(rec.calls.items[0].ready);
    }
}

test "processSseJson maps omitted index across multiple parallel tool calls" {
    var arena_inst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // 1. Multi-frame omitted index with distinct ids and continuation without id
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 5);
        var stats: TurnStats = .{ .attempt_id = 5 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_a\",\"function\":{\"name\":\"read\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_a\",\"function\":{\"arguments\":\"{\\\"path\\\":\\\"1\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_b\",\"function\":{\"name\":\"grep\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{\\\"pattern\\\":\\\"x\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);

        try std.testing.expect(!rec.saw_empty_begin);
        try std.testing.expect(!rec.saw_orphan_args);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqual(@as(u16, 0), rec.calls.items[0].index);
        try std.testing.expectEqualStrings("call_a", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"1\"}", rec.calls.items[0].args.items);
        try std.testing.expectEqual(@as(u16, 1), rec.calls.items[1].index);
        try std.testing.expectEqualStrings("call_b", rec.calls.items[1].id);
        try std.testing.expectEqualStrings("grep", rec.calls.items[1].name);
        try std.testing.expectEqualStrings("{\"pattern\":\"x\"}", rec.calls.items[1].args.items);
    }

    // 2. Single-frame array with 2 items omitting both index and id
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 9);
        var stats: TurnStats = .{ .attempt_id = 9 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}},{\"function\":{\"name\":\"find\",\"arguments\":\"{}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);

        try std.testing.expect(!rec.saw_empty_begin);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("call_9_0", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("call_9_1", rec.calls.items[1].id);
        try std.testing.expectEqualStrings("find", rec.calls.items[1].name);
    }
}

test "streamChat flushes active tool calls on finish_reason stop and function_call" {
    const r_stop = try runLlmScenarioTest(.tool_calls_finish_stop);
    try std.testing.expect(r_stop.err == null);
    try std.testing.expectEqual(FinishReason.tool_calls, r_stop.stats.?.finish);
    try std.testing.expect(r_stop.saw_tool_ready);
    try std.testing.expect(!r_stop.saw_discarded_trunc);

    const r_fc = try runLlmScenarioTest(.tool_calls_finish_function_call);
    try std.testing.expect(r_fc.err == null);
    try std.testing.expectEqual(FinishReason.tool_calls, r_fc.stats.?.finish);
    try std.testing.expect(r_fc.saw_tool_ready);
    try std.testing.expect(!r_fc.saw_discarded_trunc);
}

test "processSseJson hardens split id, late name after partial args, index 0 collision, parallel positional continuation, legacy function_call, and error/unknown finish" {
    var arena_inst: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // 1. M2: Split ID across chunks + name fragment arriving after partial args
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 10);
        var stats: TurnStats = .{ .attempt_id = 10 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_\"}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"abc\"}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"re\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items.len);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"ad\",\"arguments\":\"\\\"f.txt\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("call_abc", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"f.txt\"}", rec.calls.items[0].args.items);
    }

    // 2. M2: index:0 collision with distinct id routes to new slot instead of clobbering
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 11);
        var stats: TurnStats = .{ .attempt_id = 11 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_first\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_second\",\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"b\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("call_first", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("call_second", rec.calls.items[1].id);
        try std.testing.expectEqualStrings("grep", rec.calls.items[1].name);
    }

    // 3. M1: Parallel omitted-index positional continuations + ambiguous layout rejection
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 12);
        var stats: TurnStats = .{ .attempt_id = 12 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}},{\"function\":{\"name\":\"find\",\"arguments\":\"{\\\"pattern\\\":\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"\\\"a.txt\\\"}\"}},{\"function\":{\"arguments\":\"\\\"*.zig\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", rec.calls.items[0].args.items);
        try std.testing.expectEqualStrings("{\"pattern\":\"*.zig\"}", rec.calls.items[1].args.items);
    }

    // 4. M3: Legacy delta.function_call into slot 0
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 13);
        var stats: TurnStats = .{ .attempt_id = 13 };

        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"function_call\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"function_call\":{\"arguments\":\"\\\"leg.txt\\\"}\"}},\"finish_reason\":\"function_call\"}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"leg.txt\"}", rec.calls.items[0].args.items);
    }

    // 5. H8: Provider JSON error object and unknown finish_reason fail closed
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 14);
        var stats: TurnStats = .{ .attempt_id = 14 };
        try std.testing.expectError(error.ProviderStreamError, processSseJson(arena, "{\"error\":{\"message\":\"upstream failure\"}}", &acc, &stats, ToolDeltaRecorder.cb, &rec));
        try std.testing.expectEqual(FinishReason.err, stats.finish);
        try std.testing.expectError(error.InvalidFinishReason, processSseJson(arena, "{\"choices\":[{\"delta\":{},\"finish_reason\":\"mystery_reason\"}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec));
    }
}

test "streamChat handles >32 KiB SSE frame via dynamic overflow without looping and rejects provider error frames" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const LargeSseServer = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        mode: enum { big_48k, error_after_tool },

        fn run(self: *@This()) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch return) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            if (clen > 0) {
                const body = self.gpa.alloc(u8, clen) catch return;
                defer self.gpa.free(body);
                _ = r.interface.readSliceAll(body) catch return;
            }

            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            if (self.mode == .big_48k) {
                const pad = self.gpa.alloc(u8, 48 * 1024) catch return;
                defer self.gpa.free(pad);
                @memset(pad, 'x');
                const frame1 = self.gpa.print("data: {{\"choices\":[{{\"delta\":{{\"content\":\"{s}\"}},\"finish_reason\":\"stop\"}}]}}\n\ndata: [DONE]\n\n", .{pad}) catch return;
                defer self.gpa.free(frame1);
                w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ frame1.len, frame1 }) catch return;
            } else {
                const sse =
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_err\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}\n\n" ++
                    "data: {\"error\":{\"message\":\"stream aborted\"}}\n\n" ++
                    "data: [DONE]\n\n";
                w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch return;
            }
            w.interface.flush() catch {};
        }
    };

    // 1. 48 KiB single SSE frame succeeds cleanly with 64 KiB frame_buf (32 KiB raw half)
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);

        var mock: LargeSseServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .big_48k };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, LargeSseServer.run, .{&mock});

        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        var text_len: usize = 0;
        const Cb = struct {
            fn cb(ctx: *anyopaque, d: Delta) !void {
                const p: *usize = @ptrCast(@alignCast(ctx));
                if (d == .text) p.* += d.text.len;
            }
        };
        const stats = try streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 1, Cb.cb, &text_len);
        try grp.await(io);
        try std.testing.expectEqual(FinishReason.stop, stats.finish);
        try std.testing.expectEqual(@as(usize, 48 * 1024), text_len);
    }

    // 2. Provider JSON error frame discards pending tool calls and fails streamChat
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);

        var mock: LargeSseServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .error_after_tool };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, LargeSseServer.run, .{&mock});

        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        const Track = struct {
            discarded: bool = false,
            ready: bool = false,
            fn cb(ctx: *anyopaque, d: Delta) !void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                switch (d) {
                    .attempt_discarded => s.discarded = true,
                    .tool_ready => s.ready = true,
                    else => {},
                }
            }
        };
        var tr: Track = .{};
        const res = streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 1, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectError(error.ProviderStreamError, res);
        try std.testing.expect(tr.discarded);
        try std.testing.expect(!tr.ready);
    }
}

test "qa streamChat >2 MiB frame returns SseFrameTooLarge, unknown finish_reason rejected, and 2000-chunk SSE bounded" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const QaSseServer = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        mode: enum { over_2mb, unknown_finish, chunks_2000 },

        fn run(self: *@This()) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch return) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            if (clen > 0) {
                const body = self.gpa.alloc(u8, clen) catch return;
                defer self.gpa.free(body);
                _ = r.interface.readSliceAll(body) catch return;
            }

            var wbuf: [8192]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            switch (self.mode) {
                .over_2mb => {
                    const pad_len: usize = 2 * 1024 * 1024 + 4096;
                    const hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"";
                    w.interface.writeAll(hdr) catch return;
                    const chunk: [4096]u8 = @splat('x');
                    var rem: usize = pad_len;
                    while (rem > 0) {
                        const n = @min(rem, chunk.len);
                        w.interface.writeAll(chunk[0..n]) catch return;
                        rem -= n;
                    }
                    w.interface.writeAll("\"}}]}\n\n") catch return;
                },
                .unknown_finish => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_unk\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"weird_stop\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch return;
                },
                .chunks_2000 => {
                    w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
                    w.interface.writeAll("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_2k\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"x\\\",\\\"content\\\":\\\"\"}}]}}]}\n\n") catch return;
                    for (0..1998) |_| {
                        w.interface.writeAll("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"a\"}}]}}]}\n\n") catch return;
                    }
                    w.interface.writeAll("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n") catch return;
                },
            }
            w.interface.flush() catch {};
        }
    };

    // 1. >2 MiB SSE frame fails with SseFrameTooLarge cleanly (no infinite loop)
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);

        var mock: QaSseServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .over_2mb };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, QaSseServer.run, .{&mock});

        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        const Noop = struct {
            fn cb(_: *anyopaque, _: Delta) !void {}
        };
        var dummy: u8 = 0;
        const res = streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 1, Noop.cb, &dummy);
        try grp.await(io);
        try std.testing.expectError(error.SseFrameTooLarge, res);
    }

    // 2. Unknown finish_reason over loopback rejects stream and discards pending call
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);

        var mock: QaSseServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .unknown_finish };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, QaSseServer.run, .{&mock});

        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        const Track = struct {
            discarded: bool = false,
            ready: bool = false,
            fn cb(ctx: *anyopaque, d: Delta) !void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                switch (d) {
                    .attempt_discarded => s.discarded = true,
                    .tool_ready => s.ready = true,
                    else => {},
                }
            }
        };
        var tr: Track = .{};
        const res = streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 2, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectError(error.InvalidFinishReason, res);
        try std.testing.expect(tr.discarded);
        try std.testing.expect(!tr.ready);
    }

    // 3. 2,000-chunk SSE stream under CountingAllocator: bounded turn_arena memory
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);

        var mock: QaSseServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .chunks_2000 };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, QaSseServer.run, .{&mock});

        var counting = mem_mod.CountingAllocator.init(gpa);
        var pool = try initConnPool(counting.allocator(), io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(counting.allocator());
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        const Track = struct {
            arg_bytes: usize = 0,
            ready: bool = false,
            fn cb(ctx: *anyopaque, d: Delta) !void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                switch (d) {
                    .tool_args => |ta| s.arg_bytes += ta.chunk.len,
                    .tool_ready => s.ready = true,
                    else => {},
                }
            }
        };
        var tr: Track = .{};
        const stats = try streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 3, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectEqual(FinishReason.tool_calls, stats.finish);
        try std.testing.expect(tr.ready);
        try std.testing.expectEqual(@as(usize, 2023), tr.arg_bytes);
        try std.testing.expect(counting.live_bytes < 512 * 1024);
    }
}

test "qa streamChat Pass-2 SSE integrity: error latch over stop, event:error, ID-bearing unindexed & split IDs, >32KB reuse" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const AdvServer = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        server: std.Io.net.Server,
        mode: enum { err_then_stop, event_error, big_frames_reuse },

        fn run(self: *@This()) void {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var clen: usize = 0;
            while (r.interface.takeDelimiter('\n') catch return) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    clen = std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \t"), 10) catch 0;
                }
            }
            if (clen > 0) {
                const body = self.gpa.alloc(u8, clen) catch return;
                defer self.gpa.free(body);
                _ = r.interface.readSliceAll(body) catch return;
            }
            var wbuf: [8192]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);
            switch (self.mode) {
                .err_then_stop => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_lat\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"error\"}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch return;
                },
                .event_error => {
                    const sse =
                        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_ev\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}\n\n" ++
                        "event: error\r\ndata: {\"message\":\"stream aborted\"}\r\n\r\n";
                    w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ sse.len, sse }) catch return;
                },
                .big_frames_reuse => {
                    w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n") catch return;
                    const big_pad = self.gpa.alloc(u8, 40 * 1024) catch return;
                    defer self.gpa.free(big_pad);
                    @memset(big_pad, 'z');
                    @memcpy(big_pad[0..4], "\\\"\\n");
                    for (0..30) |_| {
                        w.interface.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"") catch return;
                        w.interface.writeAll(big_pad) catch return;
                        w.interface.writeAll("\"}}]}\n\n") catch return;
                    }
                    w.interface.writeAll("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n") catch return;
                },
            }
            w.interface.flush() catch {};
        }
    };

    const Track = struct {
        discarded: bool = false,
        ready_count: usize = 0,
        text_bytes: usize = 0,
        fn cb(ctx: *anyopaque, d: Delta) !void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            switch (d) {
                .attempt_discarded => s.discarded = true,
                .tool_ready => s.ready_count += 1,
                .text => |t| s.text_bytes += t.len,
                else => {},
            }
        }
    };

    // 1. Real stream: pending valid call + finish_reason:"error" + finish_reason:"stop" + [DONE] => 0 executable calls
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);
        var mock: AdvServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .err_then_stop };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, AdvServer.run, .{&mock});
        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        var tr: Track = .{};
        const res = streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 10, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectError(error.ProtocolError, res);
        try std.testing.expect(tr.discarded);
        try std.testing.expectEqual(@as(usize, 0), tr.ready_count);
    }

    // 2. event: error terminates stream & discards calls
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);
        var mock: AdvServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .event_error };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, AdvServer.run, .{&mock});
        var pool = try initConnPool(gpa, io);
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        var tr: Track = .{};
        const res = streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 11, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectError(error.ProviderStreamError, res);
        try std.testing.expect(tr.discarded);
        try std.testing.expectEqual(@as(usize, 0), tr.ready_count);
    }

    // 3. Multiple >32 KiB SSE frames reuse fixed pre-reserved pool buffer with zero hot-loop allocations
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{srv.socket.address.getPort()});
        defer gpa.free(endpoint);
        var mock: AdvServer = .{ .io = io, .gpa = gpa, .server = srv, .mode = .big_frames_reuse };
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, AdvServer.run, .{&mock});
        var counting = mem_mod.CountingAllocator.init(gpa);
        var pool = try initConnPoolWithCaps(counting.allocator(), io, .{ .max_sse_frame_bytes = 96 * 1024 });
        defer pool.deinit();
        var arena: std.heap.ArenaAllocator = .init(counting.allocator());
        defer arena.deinit();
        var frame_buf: [64 * 1024]u8 = undefined;
        var tr: Track = .{};
        const stats = try streamChat(io, &pool, arena.allocator(), &frame_buf, .{
            .endpoint_url = endpoint,
            .header_json = "{\"model\":\"m\",\"messages\":[",
            .parts = &.{.{ .escaped_text = "hi" }},
            .tail_json = ",\"stream\":true}",
            .opts = .{ .retry = .{ .max_retries = 0 } },
        }, 12, Track.cb, &tr);
        try grp.await(io);
        try std.testing.expectEqual(FinishReason.stop, stats.finish);
        // 30 frames each emit `"` + `\n` + (40 KiB - 4) 'z' = 30 * (40 KiB - 2) bytes after JSON unescaping.
        try std.testing.expectEqual(@as(usize, 30 * (40 * 1024 - 2)), tr.text_bytes);
        try std.testing.expect(counting.peak_live_bytes < 512 * 1024);
        try std.testing.expect(counting.alloc_calls <= 24);
        try std.testing.expect(counting.resize_calls <= 8);
    }

    // 4. Unit M1 + M2: ID-bearing unindexed multi-call positional continuation, split ID after name, & interleaved name fragments
    {
        var arena_inst: std.heap.ArenaAllocator = .init(gpa);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 99);
        var stats: TurnStats = .{ .attempt_id = 99 };

        // ID-bearing unindexed multi-call announcement followed by anonymous positional arg continuations
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"read\"}},{\"id\":\"c2\",\"function\":{\"name\":\"edit\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}},{\"function\":{\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("c1", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", rec.calls.items[0].args.items);
        try std.testing.expectEqualStrings("c2", rec.calls.items[1].id);
        try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", rec.calls.items[1].args.items);

        // Split ID after name & interleaved index name fragments (re -> partial args -> index 1 -> ad)
        var rec2: ToolDeltaRecorder = .{ .alloc = arena };
        var acc2 = StreamAcc.init(arena, 100);
        var stats2: TurnStats = .{ .attempt_id = 100 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"re\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}", &acc2, &stats2, ToolDeltaRecorder.cb, &rec2);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"id_first\"}]}}]}", &acc2, &stats2, ToolDeltaRecorder.cb, &rec2);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"id_second\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}}]}}]}", &acc2, &stats2, ToolDeltaRecorder.cb, &rec2);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"ad\",\"arguments\":\"\\\"f.txt\\\"}\"}}]}}]}", &acc2, &stats2, ToolDeltaRecorder.cb, &rec2);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}", &acc2, &stats2, ToolDeltaRecorder.cb, &rec2);
        try acc2.flushReady(ToolDeltaRecorder.cb, &rec2);
        try std.testing.expectEqual(@as(usize, 2), rec2.calls.items.len);
        var seen_first = false;
        var seen_second = false;
        for (rec2.calls.items) |c| {
            if (c.index == 0) {
                try std.testing.expectEqualStrings("id_first", c.id);
                try std.testing.expectEqualStrings("read", c.name);
                try std.testing.expectEqualStrings("{\"path\":\"f.txt\"}", c.args.items);
                seen_first = true;
            } else if (c.index == 1) {
                try std.testing.expectEqualStrings("id_second", c.id);
                try std.testing.expectEqualStrings("write", c.name);
                seen_second = true;
            }
        }
        try std.testing.expect(seen_first and seen_second);
        try std.testing.expect(!rec2.saw_empty_begin and !rec2.saw_orphan_args);
        try std.testing.expectEqual(@as(usize, "{\"path\":\"f.txt\"}".len + "{}".len), rec2.tool_arg_bytes_total);
    }
}

test "qa Pass-4 SSE hardening: P1-4 empty name fail-closed, P1-5 index collision remap, P2-1 emitPendingBeginsBeforeDiscard" {
    const gpa = std.testing.allocator;
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // P1-4: active tool slot without function.name rejects with ProtocolError instead of silently dropping
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 201);
        var stats: TurnStats = .{ .attempt_id = 201 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"nameless\",\"function\":{\"arguments\":\"{}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectError(error.ProtocolError, acc.flushReady(ToolDeltaRecorder.cb, &rec));
    }

    // P1-5: distinct IDs colliding on same wire index remap cleanly without merging calls
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 202);
        var stats: TurnStats = .{ .attempt_id = 202 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id_a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id_b\",\"function\":{\"name\":\"write\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("id_a", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", rec.calls.items[0].args.items);
        try std.testing.expectEqualStrings("id_b", rec.calls.items[1].id);
        try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", rec.calls.items[1].args.items);
    }

    // P2-1: emitPendingBeginsBeforeDiscard emits .tool_begin ONLY (never .tool_args or .tool_ready) and discards slot state
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 203);
        var stats: TurnStats = .{ .attempt_id = 203 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"len_call\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"unterminated\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items.len);
        try std.testing.expect(rec.tool_arg_bytes_total > 0);
        try acc.emitPendingBeginsBeforeDiscard(ToolDeltaRecorder.cb, &rec);
        acc.discard();
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("len_call", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("write", rec.calls.items[0].name);
        try std.testing.expectEqual(@as(usize, 0), rec.calls.items[0].args.items.len);
        try std.testing.expect(!rec.calls.items[0].ready);
        try std.testing.expect(!acc.hasActiveCalls());
    }

    // M1/M2 regressions: split ID + name, split ID after args, two indexed singletons + anonymous singleton, consecutive identical name fragments
    {
        // Split ID + function.name on final ID chunk
        var rec1: ToolDeltaRecorder = .{ .alloc = arena };
        var acc1 = StreamAcc.init(arena, 204);
        var st1: TurnStats = .{ .attempt_id = 204 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_\"}]}}]}", &acc1, &st1, ToolDeltaRecorder.cb, &rec1);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"abc\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", &acc1, &st1, ToolDeltaRecorder.cb, &rec1);
        try acc1.flushReady(ToolDeltaRecorder.cb, &rec1);
        try std.testing.expectEqual(@as(usize, 1), rec1.calls.items.len);
        try std.testing.expectEqualStrings("call_abc", rec1.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec1.calls.items[0].name);

        // Split ID after arguments already started
        var rec2: ToolDeltaRecorder = .{ .alloc = arena };
        var acc2 = StreamAcc.init(arena, 205);
        var st2: TurnStats = .{ .attempt_id = 205 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"p\\\":\"}}]}}]}", &acc2, &st2, ToolDeltaRecorder.cb, &rec2);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"xyz\",\"function\":{\"arguments\":\"1}\"}}]}}]}", &acc2, &st2, ToolDeltaRecorder.cb, &rec2);
        try acc2.flushReady(ToolDeltaRecorder.cb, &rec2);
        try std.testing.expectEqual(@as(usize, 1), rec2.calls.items.len);
        try std.testing.expectEqualStrings("call_xyz", rec2.calls.items[0].id);
        try std.testing.expectEqualStrings("{\"p\":1}", rec2.calls.items[0].args.items);

        // Two separate indexed singletons followed by anonymous singleton MUST reject
        var rec3: ToolDeltaRecorder = .{ .alloc = arena };
        var acc3 = StreamAcc.init(arena, 206);
        var st3: TurnStats = .{ .attempt_id = 206 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\"}}]}}]}", &acc3, &st3, ToolDeltaRecorder.cb, &rec3);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"write\"}}]}}]}", &acc3, &st3, ToolDeltaRecorder.cb, &rec3);
        try std.testing.expectError(error.AmbiguousToolCallContinuation, processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{}\"}}]}}]}", &acc3, &st3, ToolDeltaRecorder.cb, &rec3));

        // Consecutive identical name fragments (`b` + `b` -> `bb`) vs repeated complete metadata (`c1` + `read` repeated with id/args -> `read`)
        var rec4: ToolDeltaRecorder = .{ .alloc = arena };
        var acc4 = StreamAcc.init(arena, 207);
        var st4: TurnStats = .{ .attempt_id = 207 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id_frag\",\"function\":{\"name\":\"b\"}}]}}]}", &acc4, &st4, ToolDeltaRecorder.cb, &rec4);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"b\"}}]}}]}", &acc4, &st4, ToolDeltaRecorder.cb, &rec4);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{}\"}}]}}]}", &acc4, &st4, ToolDeltaRecorder.cb, &rec4);
        try acc4.flushReady(ToolDeltaRecorder.cb, &rec4);
        try std.testing.expectEqual(@as(usize, 1), rec4.calls.items.len);
        try std.testing.expectEqualStrings("bb", rec4.calls.items[0].name);
    }

    // Pass-5 M1+M2 regressions:
    // (a) Unindexed singleton split name (`id="call_a",name="re"` -> `name="ad"` -> `arguments="{}"`)
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 208);
        var stats: TurnStats = .{ .attempt_id = 208 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_a\",\"function\":{\"name\":\"re\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"ad\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"{\\\"path\\\":\\\"p\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("call_a", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"p\"}", rec.calls.items[0].args.items);
    }
    // (b) Remapped wire index 0 -> slot 1 must NOT alias fresh wire index 1 arriving without ID
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 209);
        var stats: TurnStats = .{ .attempt_id = 209 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id_0\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id_1\",\"function\":{\"name\":\"write\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"name\":\"bash\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}", &acc, &stats, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 3), rec.calls.items.len);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("write", rec.calls.items[1].name);
        try std.testing.expectEqualStrings("bash", rec.calls.items[2].name);
        try std.testing.expectEqualStrings("{\"command\":\"ls\"}", rec.calls.items[2].args.items);
    }
}

test "qa Pass-6 SSE hardening: sparse index 127 reuse, separate ID-less vs ID call, and late name fragment after complete args" {
    const gpa = std.testing.allocator;
    var arena_inst: std.heap.ArenaAllocator = .init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // 1. Complete ID-less unindexed call followed by ID-bearing unindexed call stay distinct
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 301);
        var st: TurnStats = .{ .attempt_id = 301 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_2\",\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"x\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("grep", rec.calls.items[1].name);
        try std.testing.expectEqualStrings("call_2", rec.calls.items[1].id);
    }

    // 2. Indexed call with name="re" + complete args "{}" followed by name="ad" merges cleanly into "read"
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 302);
        var st: TurnStats = .{ .attempt_id = 302 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_split_fn\",\"function\":{\"name\":\"re\",\"arguments\":\"{}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"ad\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
    }

    // 3. Sparse explicit index 127 leaves 0..126 reusable for unindexed calls
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 303);
        var st: TurnStats = .{ .attempt_id = 303 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":127,\"id\":\"c_hi\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c_lo\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("c_hi", rec.calls.items[0].id);
        try std.testing.expectEqual(@as(u16, 127), rec.calls.items[0].index);
        try std.testing.expectEqualStrings("c_lo", rec.calls.items[1].id);
        try std.testing.expectEqual(@as(u16, 0), rec.calls.items[1].index);
    }

    // 4. Pass-7 P1: late valid JSON arg chunks after speculative slot-switch `.tool_begin` forward cleanly
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 304);
        var st: TurnStats = .{ .attempt_id = 304 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c_fwd\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c_other\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\" \"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("{} ", rec.calls.items[0].args.items);
        var exp_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("{} ", &exp_sha, .{});
        try std.testing.expectEqualSlices(u8, &exp_sha, &rec.calls.items[0].sha);
    }

    // 5. Pass-8 P2: flushReady validates ALL active slots before publishing any .tool_ready
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 305);
        var st: TurnStats = .{ .attempt_id = 305 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c0\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c1\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        // Trigger speculative begin of c1 via another slot switch, then corrupt c1's trailing JSON
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":2,\"id\":\"c2\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"GARBAGE\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try std.testing.expectError(error.ProtocolError, acc.flushReady(ToolDeltaRecorder.cb, &rec));
        for (rec.calls.items) |c| try std.testing.expect(!c.ready);
    }

    // 6. Pass-9 P2: unindexed call receiving partial args before late name continues slot 0; synthesized ID avoids colliding with provider ID
    {
        var rec: ToolDeltaRecorder = .{ .alloc = arena };
        var acc = StreamAcc.init(arena, 1);
        var st: TurnStats = .{ .attempt_id = 1 };
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_1_1\",\"function\":{\"arguments\":\"{\\\"path\\\":\\\"a\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"read\",\"arguments\":\".txt\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try processSseJson(arena, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"x\\\"}\"}}]}}]}", &acc, &st, ToolDeltaRecorder.cb, &rec);
        try acc.flushReady(ToolDeltaRecorder.cb, &rec);
        try std.testing.expectEqual(@as(usize, 2), rec.calls.items.len);
        try std.testing.expectEqualStrings("read", rec.calls.items[0].name);
        try std.testing.expectEqualStrings("call_1_1", rec.calls.items[0].id);
        try std.testing.expectEqualStrings("grep", rec.calls.items[1].name);
        try std.testing.expect(!std.mem.eql(u8, rec.calls.items[0].id, rec.calls.items[1].id));
    }
}
