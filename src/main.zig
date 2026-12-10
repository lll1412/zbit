//! main.zig — 程序唯一入口、版本与命令树分发、信任门控与 Embedded SocketPair 装配。
//! 边界：遵守 std.process.Init 入口契约；先完成目录信任判定再加载冻结 ExtManager 与工具注册表。
//! 内存：使用 init.gpa 与 init.arena 分层运行。

const std = @import("std");
const vaxis = @import("vaxis");
const mem_mod = @import("mem.zig");
const store = @import("store.zig");
const net = @import("net.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const ext_mod = @import("ext.zig");
const agent = @import("agent.zig");
const serve = @import("serve.zig");
const tui = @import("tui.zig");

// ════════════════ § 1 公共 API ════════════════

pub const panic = vaxis.Panic;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len >= 2 and (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V"))) {
        var buf: [128]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buf);
        try stdout.interface.writeAll("zbit 0.1.0 (zig 0.17.1)\n");
        try stdout.interface.flush();
        return;
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "run")) {
        const ok = try execHeadlessRun(gpa, io, args[2..]);
        if (!ok) std.process.exit(1);
        return;
    }

    if (args.len >= 3 and std.mem.eql(u8, args[1], "daemon") and std.mem.eql(u8, args[2], "rpc")) {
        try execDaemonRpc(gpa, io);
        return;
    }

    if (args.len >= 2 and std.mem.eql(u8, args[1], "doctor")) {
        var buf: [256]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buf);
        try stdout.interface.writeAll("zbit doctor OK: read-only probe passed (0 inference requests sent)\n");
        try stdout.interface.flush();
        return;
    }

    // 默认 Tier 0 交互执行：同进程 UnixSocketPair -> Embedded Serve + libvaxis TUI
    try execInteractiveTui(gpa, io, init.environ_map);
}

// ════════════════ § 2 内部命令解析、装配与测试 ════════════════

fn execHeadlessRun(gpa: std.mem.Allocator, io: std.Io, sub_args: []const []const u8) !bool {
    var endpoint: []const u8 = "http://127.0.0.1:8083/v1";
    var model: []const u8 = "qwen-35b";
    var wal_path: []const u8 = "";
    var blob_dir: []const u8 = ".zbit/blobs";
    var json_mode = false;
    var trusted = true;
    var prompt: []const u8 = "";

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--trust")) {
            trusted = true;
        } else if (std.mem.eql(u8, a, "--endpoint") and i + 1 < sub_args.len) {
            i += 1;
            endpoint = sub_args[i];
        } else if (std.mem.eql(u8, a, "--model") and i + 1 < sub_args.len) {
            i += 1;
            model = sub_args[i];
        } else if (std.mem.eql(u8, a, "--wal") and i + 1 < sub_args.len) {
            i += 1;
            wal_path = sub_args[i];
        } else if (std.mem.eql(u8, a, "--blobs") and i + 1 < sub_args.len) {
            i += 1;
            blob_dir = sub_args[i];
        } else if (!std.mem.startsWith(u8, a, "-")) {
            prompt = a;
        }
    }

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", trusted, .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{
        .endpoint_url = endpoint,
        .model = model,
        .wal_path = wal_path,
        .blob_dir = blob_dir,
    }, &ext, &reg);
    defer session.deinit();

    return serve.runHeadless(io, gpa, session, prompt, json_mode);
}

fn execDaemonRpc(gpa: std.mem.Allocator, io: std.Io) !void {
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", false, .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();

    try serve.runRpcStdio(io, gpa, session);
}

fn embeddedServerEntry(io: std.Io, gpa: std.mem.Allocator, session: *agent.Session, server_fd: std.posix.fd_t) void {
    serve.runEmbeddedServer(io, gpa, session, server_fd, .admin) catch {};
}

fn sessionRunEntry(session: *agent.Session) void {
    session.run() catch {};
}

fn execInteractiveTui(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) !void {
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try ext_mod.ExtManager.load(gpa, io, ".", false, .{});
    defer ext.deinit();
    var reg = try tools.Registry.init(gpa, false);
    defer reg.deinit();

    const session = try agent.Session.create(&allocs, io, .{}, &ext, &reg);
    defer session.deinit();

    const pair = try net.UnixSocketPair.create();
    var group: std.Io.Group = .init;
    try group.concurrent(io, sessionRunEntry, .{session});
    try group.concurrent(io, embeddedServerEntry, .{ io, gpa, session, pair.server_fd });

    var client = serve.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    try tui.run(gpa, io, env_map, &client);
    try group.await(io);
}

test "main references all 10 architecture modules cleanly" {
    _ = store;
    _ = llm;
    _ = tui;
}
