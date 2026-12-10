//! serve.zig — 统一前端网关与 JSON-RPC 2.0 客户端/服务端（UnixSocketPair / stdio / 无头 JSONL）。
//! 边界：聚合 agent.zig / store.zig / net.zig / mem.zig；全部入口（TUI/headless/daemon rpc）统一经此接入。
//! 内存：订阅者写出帧借用连接级 scratch / L0 明确释放，前端慢绝不阻塞 Session Actor。

const std = @import("std");
const mem_mod = @import("mem.zig");
const store = @import("store.zig");
const net = @import("net.zig");
const agent = @import("agent.zig");

// ════════════════ § 1 公共 API ════════════════

pub const ClientRole = enum {
    observer,
    controller,
    approver,
    admin,
};

pub const RpcMessage = struct {
    raw_json: []u8, // owned_transfer（由 Client.freeMessage 释放）
    method: []const u8 = "",
    id: ?i64 = null,
};

pub const Client = struct {
    io: std.Io,
    l0: std.mem.Allocator,
    file: std.Io.File,
    read_buf: [64 * 1024]u8 = undefined,
    read_len: usize = 0,
    next_id: u64 = 1,

    pub fn connectFd(l0: std.mem.Allocator, io: std.Io, fd: std.posix.fd_t) Client {
        return .{
            .io = io,
            .l0 = l0,
            .file = .{ .handle = fd, .flags = .{ .nonblocking = false } },
        };
    }

    pub fn connectUds(l0: std.mem.Allocator, io: std.Io, path: []const u8) !Client {
        const ua = try std.Io.net.UnixAddress.init(path);
        const stream = try ua.connect(io);
        return connectFd(l0, io, stream.socket.handle);
    }

    pub fn deinit(self: *Client) void {
        self.file.close(self.io);
    }

    pub fn request(self: *Client, method: []const u8, params_json: []const u8) !u64 {
        const id = self.next_id;
        self.next_id += 1;

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();
        try w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{id});
        try std.json.Stringify.encodeJsonString(method, .{}, &w.writer);
        try w.writer.print(",\"params\":{s}}}\n", .{params_json});

        try self.file.writeStreamingAll(self.io, w.written());
        return id;
    }

    /// 阻塞读取下一条 NDJSON RPC 帧；EOF 返回 null。
    pub fn pollMessage(self: *Client) !?RpcMessage {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.read_buf[0..self.read_len], '\n')) |nl| {
                const line = std.mem.trimEnd(u8, self.read_buf[0..nl], "\r");
                const owned = try self.l0.dupe(u8, line);
                const rem = self.read_len - (nl + 1);
                if (rem > 0) std.mem.copyForwards(u8, self.read_buf[0..rem], self.read_buf[nl + 1 .. self.read_len]);
                self.read_len = rem;
                if (owned.len == 0) {
                    self.l0.free(owned);
                    continue;
                }
                return RpcMessage{ .raw_json = owned };
            }
            if (self.read_len >= self.read_buf.len) return error.RpcLineTooLarge;
            const space = self.read_buf[self.read_len..];
            var iov = [_][]u8{space};
            const n = self.file.readStreaming(self.io, &iov) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return err,
            };
            self.read_len += n;
        }
    }

    pub fn freeMessage(self: *const Client, msg: RpcMessage) void {
        self.l0.free(msg.raw_json);
    }
};

pub fn runEmbeddedServer(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    server_fd: std.posix.fd_t,
    role: ClientRole,
) !void {
    const server_file: std.Io.File = .{ .handle = server_fd, .flags = .{ .nonblocking = false } };
    defer server_file.close(io);

    var stop_flag: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    try group.concurrent(io, serverReaderTask, .{ io, l0, session, server_file, role, &stop_flag });
    try group.concurrent(io, serverEventPumpTask, .{ io, l0, session, server_file, &stop_flag });
    try group.await(io);
}

pub fn runHeadless(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    prompt: []const u8,
    json_mode: bool,
) !bool {
    var group: std.Io.Group = .init;
    try group.concurrent(io, sessionRunnerTask, .{session});

    try session.pushCommand(.{ .send_turn = .{
        .client_op_id = "headless_1",
        .prompt = prompt,
    } });

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    var ok = true;

    while (true) {
        if (session.pollEvent()) |ev| {
            defer session.freeEvent(ev);
            if (json_mode) {
                const json_line = try serializeEventNotification(l0, ev);
                defer l0.free(json_line);
                try stdout.interface.writeAll(json_line);
            } else switch (ev.payload) {
                .text_delta => |t| try stdout.interface.writeAll(t),
                .done => |d| {
                    if (!d.ok and d.err_msg.len > 0) {
                        try stdout.interface.print("\n[error] {s}\n", .{d.err_msg});
                    } else {
                        try stdout.interface.writeByte('\n');
                    }
                },
                else => {},
            }
            try stdout.interface.flush();

            switch (ev.payload) {
                .done => |d| {
                    ok = d.ok;
                    break;
                },
                else => {},
            }
        } else {
            try io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    try session.pushCommand(.close);
    try group.await(io);
    return ok;
}

pub fn runRpcStdio(io: std.Io, l0: std.mem.Allocator, session: *agent.Session) !void {
    const in_file = std.Io.File.stdin();
    const out_file = std.Io.File.stdout();
    var stop_flag: std.atomic.Value(bool) = .init(false);
    var group: std.Io.Group = .init;
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, serverReaderTask, .{ io, l0, session, in_file, .admin, &stop_flag });
    try group.concurrent(io, serverEventPumpTask, .{ io, l0, session, out_file, &stop_flag });
    try group.await(io);
}

// ════════════════ § 2 内部 JSON-RPC 帧分发与端到端 Tracer Bullet 测试 ════════════════

fn embeddedServerTask(io: std.Io, l0: std.mem.Allocator, session: *agent.Session, server_fd: std.posix.fd_t) void {
    runEmbeddedServer(io, l0, session, server_fd, .admin) catch {};
}

fn sessionRunnerTask(session: *agent.Session) void {
    session.run() catch {};
}

fn serverReaderTask(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    in_file: std.Io.File,
    role: ClientRole,
    stop_flag: *std.atomic.Value(bool),
) void {
    defer {
        stop_flag.store(true, .release);
        session.pushCommand(.close) catch {};
    }

    var buf: [64 * 1024]u8 = undefined;
    var len: usize = 0;

    while (!stop_flag.load(.acquire)) {
        if (std.mem.indexOfScalar(u8, buf[0..len], '\n')) |nl| {
            const line = std.mem.trimEnd(u8, buf[0..nl], "\r");
            const copy = l0.dupe(u8, line) catch return;
            defer l0.free(copy);

            const rem = len - (nl + 1);
            if (rem > 0) std.mem.copyForwards(u8, buf[0..rem], buf[nl + 1 .. len]);
            len = rem;

            if (copy.len == 0) continue;
            const should_stop = handleRpcRequest(io, l0, session, in_file, role, copy) catch return;
            if (should_stop) return;
            continue;
        }
        if (len >= buf.len) return;
        var iov = [_][]u8{buf[len..]};
        const n = in_file.readStreaming(io, &iov) catch return;
        len += n;
    }
}

fn serverEventPumpTask(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    out_file: std.Io.File,
    stop_flag: *std.atomic.Value(bool),
) void {
    while (true) {
        if (session.pollEvent()) |ev| {
            defer session.freeEvent(ev);
            const line = serializeEventNotification(l0, ev) catch return;
            defer l0.free(line);
            out_file.writeStreamingAll(io, line) catch return;
            continue;
        }
        if (stop_flag.load(.acquire)) return;
        io.sleep(.fromMilliseconds(2), .awake) catch return;
    }
}

fn handleRpcRequest(
    io: std.Io,
    l0: std.mem.Allocator,
    session: *agent.Session,
    out_file: std.Io.File,
    role: ClientRole,
    line: []const u8,
) !bool {
    const parsed = std.json.parseFromSlice(std.json.Value, l0, line, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;

    const id: i64 = if (obj.get("id")) |iv| if (iv == .integer) iv.integer else 0 else 0;
    const method = if (obj.get("method")) |mv| if (mv == .string) mv.string else "" else "";

    var res_json: []const u8 = "{\"ok\":true}";
    var stop = false;

    if (std.mem.eql(u8, method, "initialize")) {
        res_json = "{\"protocol_version\":1,\"role\":\"admin\",\"snapshot_at_seq\":0}";
    } else if (std.mem.eql(u8, method, "session/subscribe")) {
        res_json = "{\"snapshot_at_seq\":0,\"state\":\"online\"}";
    } else if (std.mem.eql(u8, method, "turn/send")) {
        if (role == .observer) {
            res_json = "{\"rejected\":\"observer_cannot_send\"}";
        } else {
            var prompt: []const u8 = "";
            if (obj.get("params")) |pv| if (pv == .object) {
                if (pv.object.get("prompt")) |pr| if (pr == .string) {
                    prompt = pr.string;
                };
            };
            try session.pushCommand(.{ .send_turn = .{ .client_op_id = "rpc_op", .prompt = prompt } });
            res_json = "{\"accepted\":true}";
        }
    } else if (std.mem.eql(u8, method, "turn/interrupt")) {
        try session.pushCommand(.interrupt);
        res_json = "{\"interrupted\":true}";
    } else if (std.mem.eql(u8, method, "session/close")) {
        res_json = "{\"closing\":true}";
        stop = true;
    }

    var w: std.Io.Writer.Allocating = .init(l0);
    defer w.deinit();
    try w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{ id, res_json });
    try out_file.writeStreamingAll(io, w.written());
    return stop;
}

fn serializeEventNotification(l0: std.mem.Allocator, ev: agent.Event) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(l0);
    errdefer w.deinit();
    try w.writer.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"seq\":{d},\"branch_generation\":{d},\"type\":\"{s}\"", .{
        ev.seq,
        ev.branch_generation,
        @tagName(ev.payload),
    });

    switch (ev.payload) {
        .text_delta => |t| {
            try w.writer.writeAll(",\"text\":");
            try std.json.Stringify.encodeJsonString(t, .{}, &w.writer);
        },
        .reasoning_delta => |r| {
            try w.writer.writeAll(",\"reasoning\":");
            try std.json.Stringify.encodeJsonString(r, .{}, &w.writer);
        },
        .tool_start => |ts| {
            try w.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.encodeJsonString(ts.call_id, .{}, &w.writer);
            try w.writer.writeAll(",\"name\":");
            try std.json.Stringify.encodeJsonString(ts.name, .{}, &w.writer);
        },
        .tool_end => |te| {
            try w.writer.writeAll(",\"call_id\":");
            try std.json.Stringify.encodeJsonString(te.call_id, .{}, &w.writer);
            try w.writer.writeAll(",\"name\":");
            try std.json.Stringify.encodeJsonString(te.name, .{}, &w.writer);
            try w.writer.print(",\"is_error\":{}", .{te.is_error});
            try w.writer.writeAll(",\"content\":");
            try std.json.Stringify.encodeJsonString(te.content, .{}, &w.writer);
        },
        .turn_stats => |st| {
            try w.writer.print(",\"cached_tokens\":{d},\"prompt_tokens\":{d},\"completion_tokens\":{d}", .{
                st.usage.cached_tokens,
                st.usage.prompt_tokens,
                st.usage.completion_tokens,
            });
        },
        .done => |d| {
            try w.writer.print(",\"turn_id\":{d},\"ok\":{}", .{ d.turn_id, d.ok });
            if (d.err_msg.len > 0) {
                try w.writer.writeAll(",\"err_msg\":");
                try std.json.Stringify.encodeJsonString(d.err_msg, .{}, &w.writer);
            }
        },
        else => {},
    }
    try w.writer.writeAll("}}\n");
    return w.toOwnedSlice();
}

const MockSseServerCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    fixture_path: []const u8,

    fn serveTwoRequestsTask(self: *MockSseServerCtx) void {
        self.serveTwoRequests() catch {};
    }

    fn serveTwoRequests(self: *MockSseServerCtx) !void {
        // Expect exactly 2 HTTP POSTs: step 0 (tool_call read) and step 1 (final text after tool result)
        for (0..2) |req_idx| {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);

            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);

            // Read HTTP headers to find Content-Length
            var content_len: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                    content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                }
            }
            if (content_len > 0) {
                const body = try self.gpa.alloc(u8, content_len);
                defer self.gpa.free(body);
                _ = try r.interface.readSliceAll(body);
            }

            var sse_body: std.Io.Writer.Allocating = .init(self.gpa);
            defer sse_body.deinit();

            if (req_idx == 0) {
                const args_inner = try std.json.Stringify.valueAlloc(self.gpa, .{ .path = self.fixture_path }, .{});
                defer self.gpa.free(args_inner);
                const args_escaped = try std.json.Stringify.valueAlloc(self.gpa, args_inner, .{});
                defer self.gpa.free(args_escaped);

                try sse_body.writer.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_tracer_1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":40,\"completion_tokens\":8,\"total_tokens\":48,\"prompt_tokens_details\":{{\"cached_tokens\":32}}}}}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{args_escaped},
                );
            } else {
                try sse_body.writer.writeAll(
                    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"verified fixture\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{\"content\":\"Tracer OK: ZBIT_TRACER_SECRET\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":60,\"completion_tokens\":10,\"total_tokens\":70,\"prompt_tokens_details\":{\"cached_tokens\":52}}}\n\n" ++
                        "data: [DONE]\n\n",
                );
            }

            const payload = sse_body.written();
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ payload.len, payload },
            );
            try w.interface.flush();
        }
    }
};

test "In-process Tracer Bullet: UnixSocketPair -> serve -> agent -> llm -> mock SSE -> read tool -> WAL fsync -> Client" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = "ZBIT_TRACER_SECRET" });
    const fixture_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "fixture.txt" });
    defer gpa.free(fixture_path);

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "tracer.wal" });
    defer gpa.free(wal_path);
    const blob_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    defer gpa.free(blob_dir);

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{port});
    defer gpa.free(endpoint);

    var mock_ctx: MockSseServerCtx = .{
        .io = io,
        .gpa = gpa,
        .server = server,
        .fixture_path = fixture_path,
    };

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try agent.ExtManager.load(gpa, io, ".zig-cache", true, .{});
    defer ext.deinit();
    var reg = try agent.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .endpoint_url = endpoint,
        .wal_path = wal_path,
        .blob_dir = blob_dir,
    }, &ext, &reg);
    defer session.deinit();

    const pair = try net.UnixSocketPair.create();

    var group: std.Io.Group = .init;
    try group.concurrent(io, MockSseServerCtx.serveTwoRequestsTask, .{&mock_ctx});
    try group.concurrent(io, sessionRunnerTask, .{session});
    try group.concurrent(io, embeddedServerTask, .{ io, gpa, session, pair.server_fd });

    var client = Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    _ = try client.request("initialize", "{}");
    _ = try client.request("turn/send", "{\"prompt\":\"read fixture\"}");

    var saw_tool_end = false;
    var saw_fixture_text = false;
    var saw_done_ok = false;

    while (try client.pollMessage()) |msg| {
        defer client.freeMessage(msg);
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"tool_end\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "ZBIT_TRACER_SECRET") != null)
        {
            saw_tool_end = true;
        }
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"text_delta\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "Tracer OK") != null)
        {
            saw_fixture_text = true;
        }
        if (std.mem.indexOf(u8, msg.raw_json, "\"type\":\"done\"") != null and
            std.mem.indexOf(u8, msg.raw_json, "\"ok\":true") != null)
        {
            saw_done_ok = true;
            _ = try client.request("session/close", "{}");
            break;
        }
    }

    try group.await(io);
    try std.testing.expect(saw_tool_end);
    try std.testing.expect(saw_fixture_text);
    try std.testing.expect(saw_done_ok);

    // Inspect WAL on disk
    const wal_reader = store.WalReader.init(wal_path);
    try std.testing.expectEqual(store.WalHealth.healthy, try wal_reader.auditHealth(io, gpa));
    const records = try wal_reader.replayRange(io, gpa, 1, 32);
    defer store.WalReader.freeReplay(gpa, records);
    try std.testing.expectEqual(@as(usize, 6), records.len);
}
