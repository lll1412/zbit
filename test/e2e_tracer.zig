//! test/e2e_tracer.zig — 阶段 1 步骤 2b 端到端 Tracer Bullet 实测（真实 zbit 子进程 + 本地 loopback mock SSE + read 工具 + WAL 磁盘核验）。

const std = @import("std");
const store = @import("store");

const MockE2ECtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    server: std.Io.net.Server,
    fixture_path: []const u8,

    fn serveTask(self: *MockE2ECtx) void {
        self.serve() catch {};
    }

    fn serve(self: *MockE2ECtx) !void {
        for (0..2) |_| {
            const stream = try self.server.accept(self.io);
            defer stream.close(self.io);

            var rbuf: [16 * 1024]u8 = undefined;
            var r = stream.reader(self.io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = stream.writer(self.io, &wbuf);

            var content_len: usize = 0;
            while (try r.interface.takeDelimiter('\n')) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
                    const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
                    content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                }
            }
            const body = try self.gpa.alloc(u8, content_len);
            defer self.gpa.free(body);
            if (content_len > 0) _ = try r.interface.readSliceAll(body);

            const has_tool_result = std.mem.indexOf(u8, body, "\"role\":\"tool\"") != null;
            var sse: std.Io.Writer.Allocating = .init(self.gpa);
            defer sse.deinit();

            if (!has_tool_result) {
                const args_inner = try std.json.Stringify.valueAlloc(self.gpa, .{ .path = self.fixture_path }, .{});
                defer self.gpa.free(args_inner);
                const args_escaped = try std.json.Stringify.valueAlloc(self.gpa, args_inner, .{});
                defer self.gpa.free(args_escaped);

                try sse.writer.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_e2e_1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":50,\"completion_tokens\":10,\"total_tokens\":60,\"prompt_tokens_details\":{{\"cached_tokens\":40}}}}}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{args_escaped},
                );
            } else {
                try sse.writer.writeAll(
                    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"e2e file verified\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{\"content\":\"E2E Verified: E2E_FIXTURE_PAYLOAD\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":80,\"completion_tokens\":12,\"total_tokens\":92,\"prompt_tokens_details\":{\"cached_tokens\":64}}}\n\n" ++
                        "data: [DONE]\n\n",
                );
            }

            const payload = sse.written();
            try w.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ payload.len, payload },
            );
            try w.interface.flush();
        }
    }
};

test "E2E Tracer Bullet: zbit run --json binary -> mock SSE -> read tool -> WAL fsync audit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "E2E_FIXTURE_PAYLOAD" });
    const fixture_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "target.txt" });
    defer gpa.free(fixture_path);

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const endpoint = try gpa.print("http://127.0.0.1:{d}/v1", .{port});
    defer gpa.free(endpoint);

    var mock_ctx: MockE2ECtx = .{
        .io = io,
        .gpa = gpa,
        .server = server,
        .fixture_path = fixture_path,
    };

    var group: std.Io.Group = .init;
    try group.concurrent(io, MockE2ECtx.serveTask, .{&mock_ctx});

    var child_env: std.process.Environ.Map = .init(gpa);
    defer child_env.deinit();
    try child_env.put("ZBIT_CONFIG_DIR", cfg_dir);

    const result = try std.process.run(gpa, io, .{
        .argv = &.{
            "zig-out/bin/zbit",
            "run",
            "--json",
            "--endpoint",
            endpoint,
            "please read target.txt",
        },
        .environ_map = &child_env,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    try group.await(io);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.UnexpectedTermination,
    }

    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"tool_start\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"tool_end\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "E2E_FIXTURE_PAYLOAD") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"reasoning_delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"text_delta\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"turn_stats\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"done\"") != null);

    // Verify WAL derived under ZBIT_CONFIG_DIR/sessions/<workspace_hash>/ is healthy and contains all 5 records:
    // turn_accepted, step_assistant(0), tool_committed(read_only), step_assistant(1), turn_end
    // (pure read-only built-in `read` skips the pre-dispatch barrier).
    const canon_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(canon_cwd);
    const sessions_dir = try store.computeWorkspaceSessionsDir(io, gpa, cfg_dir, canon_cwd);
    defer gpa.free(sessions_dir);
    const summaries = try store.listSessionsInDir(io, gpa, sessions_dir);
    defer store.freeSessionSummaries(gpa, summaries);
    try std.testing.expectEqual(@as(usize, 1), summaries.len);

    const wal_reader = store.WalReader.init(summaries[0].path);
    try std.testing.expectEqual(store.WalHealth.healthy, try wal_reader.auditHealth(io, gpa));
    const records = try wal_reader.replayRange(io, gpa, 1, 32);
    defer store.WalReader.freeReplay(gpa, records);
    try std.testing.expectEqual(@as(usize, 5), records.len);
    try std.testing.expectEqual(store.WalRecordKind.turn_accepted, records[0].kind);
    try std.testing.expectEqual(store.WalRecordKind.step_assistant, records[1].kind);
    try std.testing.expectEqual(store.WalRecordKind.tool_committed, records[2].kind);
    try std.testing.expectEqual(store.WalRecordKind.step_assistant, records[3].kind);
    try std.testing.expectEqual(store.WalRecordKind.turn_end, records[4].kind);
}
