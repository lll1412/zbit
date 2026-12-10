//! bench/mock.zig — 本地 OpenAI Chat Completions SSE 模拟服务端，用于 Tracer Bullet、Golden 回放与无外网基准测试。

const std = @import("std");

const Scenario = enum {
    default,
    length_truncate,
    crlf_multiline,
    reasoning_drop,
    retry_429,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var port: u16 = 18083;
    var fixture_path: []const u8 = "README.md";
    var max_requests: usize = 0; // 0 = serve forever
    var scenario: Scenario = .default;
    var golden_file: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--fixture") and i + 1 < args.len) {
            i += 1;
            fixture_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--max-requests") and i + 1 < args.len) {
            i += 1;
            max_requests = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--scenario") and i + 1 < args.len) {
            i += 1;
            scenario = std.meta.stringToEnum(Scenario, args[i]) orelse return error.InvalidScenario;
        } else if (std.mem.eql(u8, args[i], "--golden-file") and i + 1 < args.len) {
            i += 1;
            golden_file = args[i];
        }
    }

    var golden_payload: ?[]u8 = null;
    defer if (golden_payload) |p| gpa.free(p);
    if (golden_file) |gf| {
        golden_payload = try std.Io.Dir.cwd().readFileAlloc(io, gf, gpa, .limited(8 * 1024 * 1024));
    }

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    var buf: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    try stdout.interface.print("mock listening on 127.0.0.1:{d}\n", .{server.socket.address.getPort()});
    try stdout.interface.flush();

    var served: usize = 0;
    var chat_idx: usize = 0;
    while (max_requests == 0 or served < max_requests) : (served += 1) {
        const stream = try server.accept(io);
        defer stream.close(io);
        const is_chat = try handleConnection(io, gpa, stream, fixture_path, scenario, golden_payload, chat_idx);
        if (is_chat) chat_idx += 1;
    }
}

fn handleConnection(
    io: std.Io,
    gpa: std.mem.Allocator,
    stream: std.Io.net.Stream,
    fixture_path: []const u8,
    scenario: Scenario,
    golden_payload: ?[]const u8,
    request_index: usize,
) !bool {
    var rbuf: [16 * 1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);

    const first_raw = (try r.interface.takeDelimiter('\n')) orelse return false;
    const req_line = std.mem.trimEnd(u8, first_raw, "\r");

    var content_len: usize = 0;
    while (try r.interface.takeDelimiter('\n')) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
            const v = std.mem.trim(u8, line["Content-Length:".len..], " \t");
            content_len = std.fmt.parseInt(usize, v, 10) catch 0;
        }
    }

    const body = try gpa.alloc(u8, content_len);
    defer gpa.free(body);
    if (content_len > 0) _ = try r.interface.readSliceAll(body);

    if (std.mem.startsWith(u8, req_line, "GET ") and std.mem.indexOf(u8, req_line, "/models") != null) {
        const models_body =
            "{\"object\":\"list\",\"data\":[" ++
            "{\"id\":\"qwen-35b\",\"owned_by\":\"mock\",\"context_length\":262144,\"max_output_tokens\":32768,\"supports_vision\":true,\"supported_parameters\":[\"reasoning_effort\"]}," ++
            "{\"id\":\"plain-chat\",\"owned_by\":\"mock\",\"context_length\":65536,\"max_output_tokens\":4096,\"supports_vision\":false,\"supports_reasoning\":false}" ++
            "]}";
        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ models_body.len, models_body },
        );
        try w.interface.flush();
        return false;
    }

    if (golden_payload) |gp| {
        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ gp.len, gp },
        );
        try w.interface.flush();
        return true;
    }

    if (scenario == .retry_429 and request_index == 0) {
        const err_body = "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit_error\"}}";
        try w.interface.print(
            "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 0\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ err_body.len, err_body },
        );
        try w.interface.flush();
        return true;
    }

    const has_tool_result = std.mem.indexOf(u8, body, "\"role\":\"tool\"") != null;

    var sse: std.Io.Writer.Allocating = .init(gpa);
    defer sse.deinit();

    switch (scenario) {
        .length_truncate => {
            try sse.writer.writeAll(
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_trunc_0\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"\"}}]}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_trunc_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":64,\"completion_tokens\":32,\"total_tokens\":96}}\n\n" ++
                    "data: [DONE]\n\n",
            );
        },
        .crlf_multiline => {
            try sse.writer.writeAll(
                ": keepalive\r\n\r\n" ++
                    "data: {\"choices\":[{\"delta\":\r\n" ++
                    "data: {\"content\":\"CRLF multiline ok\"}}]}\r\n\r\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":4,\"total_tokens\":24,\"prompt_tokens_details\":{\"cached_tokens\":16}}}\r\n\r\n" ++
                    "data: [DONE]\r\n\r\n",
            );
        },
        .reasoning_drop => {
            try sse.writer.writeAll(
                "data: {\"choices\":[{\"delta\":{\"reasoning\":\"internal thought A\",\"content\":null}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\" internal thought B\",\"content\":null}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{\"content\":\"Final concise answer.\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":30,\"completion_tokens\":10,\"total_tokens\":40,\"prompt_tokens_details\":{\"cached_tokens\":24}}}\n\n" ++
                    "data: [DONE]\n\n",
            );
        },
        .default, .retry_429 => {
            if (!has_tool_result) {
                const args_inner = try std.json.Stringify.valueAlloc(gpa, .{ .path = fixture_path }, .{});
                defer gpa.free(args_inner);
                const args_escaped = try std.json.Stringify.valueAlloc(gpa, args_inner, .{});
                defer gpa.free(args_escaped);

                try sse.writer.print(
                    "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"call_mock_1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}}}}]}}\n\n" ++
                        "data: {{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":42,\"completion_tokens\":9,\"total_tokens\":51,\"prompt_tokens_details\":{{\"cached_tokens\":32}}}}}}\n\n" ++
                        "data: [DONE]\n\n",
                    .{args_escaped},
                );
            } else {
                try sse.writer.writeAll(
                    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"inspected tool result\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{\"content\":\"Completed read cleanly.\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":72,\"completion_tokens\":11,\"total_tokens\":83,\"prompt_tokens_details\":{\"cached_tokens\":60}}}\n\n" ++
                        "data: [DONE]\n\n",
                );
            }
        },
    }

    const payload = sse.written();
    try w.interface.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ payload.len, payload },
    );
    try w.interface.flush();
    return true;
}
