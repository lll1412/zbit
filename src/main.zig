//! main.zig — 程序唯一入口、Tier 0/1 正交命令树分发、信任门控、退出码纪律与 Embedded SocketPair 装配。
//! 边界：遵守 std.process.Init 入口契约；先完成目录信任判定再加载冻结 ExtManager 与工具注册表。
//! 内存：使用 init.gpa 与 init.arena 分层运行。

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const mem_mod = @import("mem.zig");
const store_mod = @import("store.zig");
const net_mod = @import("net.zig");
const llm_mod = @import("llm.zig");
const tools_mod = @import("tools.zig");
const ext_mod = @import("ext.zig");
const agent_mod = @import("agent.zig");
const serve_mod = @import("serve.zig");
const tui_mod = @import("tui.zig");

// ════════════════ § 1 公共 API ════════════════

pub const panic = vaxis.Panic;

// Capability and resize diagnostics on the same TTY overwrite the first frame.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{
        .{ .scope = .vaxis, .level = .warn },
        .{ .scope = .vaxis_parser, .level = .warn },
    },
};

pub const ZBIT_VERSION: []const u8 = "0.5.0";
pub const DEFAULT_UPDATE_REPO: []const u8 = "lll1412/zbit";

/// 统一模块命名空间导出（供 test-dst / test-golden / bench 通过单一 zbit 模块引用，避免 Zig 0.17 多模块重复归属冲突）。
pub const modules = struct {
    pub const mem = mem_mod;
    pub const store = store_mod;
    pub const net = net_mod;
    pub const llm = llm_mod;
    pub const tools = tools_mod;
    pub const ext = ext_mod;
    pub const agent = agent_mod;
    pub const serve = serve_mod;
    pub const tui = tui_mod;
};

pub const HelpTopic = enum {
    root,
    run,
    provider,
    model,
    session,
    config,
    ext,
    plugin,
    doctor,
    rpc,
    version,
    update,
};

pub const ToolsProfile = enum {
    core,
    full,
    minimal,
};

pub const ProviderAction = enum {
    list,
    add,
    set,
    remove,
    default,
    test_conn,
};

pub const ModelAction = enum {
    list,
    use,
    refresh,
};

pub const SessionAction = enum {
    list,
    inspect,
    resume_cmd,
};

pub const ConfigAction = enum {
    show,
    get,
    set,
    unset,
    list,
    explain,
    path,
};

pub const ExtAction = enum {
    list,
    inspect,
    reload,
};

pub const PluginAction = enum {
    list,
    add,
    enable,
    disable,
    remove,
    inspect,
    run,
};

pub const RunOptions = struct {
    prompt: []const u8 = "",
    read_stdin: bool = false,
    print_mode: bool = false,
    json_mode: bool = false,
    tools_profile: ToolsProfile = .core,
    provider: []const u8 = "",
    provider_explicit: bool = false,
    endpoint: []const u8 = ext_mod.default_endpoint_url,
    api_key: []const u8 = "",
    endpoint_explicit: bool = false,
    model: []const u8 = ext_mod.default_model_alias,
    model_explicit: bool = false,
    effort: ext_mod.EffortLevel = .xhigh,
    effort_explicit: bool = false,
    permission_mode: ext_mod.PermissionMode = .ask,
    permission_mode_explicit: bool = false,
    dangerously_bypass: bool = false,
    sandbox: ext_mod.SandboxMode = .workspace_write,
    sandbox_explicit: bool = false,
    sandbox_enforcement: ext_mod.SandboxEnforcement = .auto,
    sandbox_enforcement_explicit: bool = false,
    max_turns: u32 = 200,
    max_budget_tokens: u64 = 0,
    no_save: bool = false,
    cwd: []const u8 = ".",
    resume_id: []const u8 = "",
    continue_latest: bool = false,
    no_color: bool = false,
    dump_system_prompt: bool = false,
    read_only_discovery: bool = false,
    discovery_lock_timeout_ms: u64 = 5_000,
};

pub const ParsedCommand = union(enum) {
    version: struct { verbose: bool = false },
    help: HelpTopic,
    interactive: RunOptions,
    run: RunOptions,
    provider: struct {
        action: ProviderAction = .list,
        id: []const u8 = "",
        base_url: []const u8 = "",
        api_key: []const u8 = "",
        set_default: bool = false,
        json_mode: bool = false,
        cwd: []const u8 = ".",
    },
    model: struct {
        action: ModelAction = .list,
        target: []const u8 = "",
        provider: []const u8 = "",
        effort: ?ext_mod.EffortLevel = null,
        json_mode: bool = false,
        cwd: []const u8 = ".",
    },
    session: struct {
        action: SessionAction = .list,
        target: []const u8 = "",
        dir: []const u8 = ".zbit/sessions",
        json_mode: bool = false,
        prompt: []const u8 = "",
    },
    config: struct {
        action: ConfigAction = .show,
        key: []const u8 = "",
        value: []const u8 = "",
        json_mode: bool = false,
    },
    ext: struct {
        action: ExtAction = .list,
        target: []const u8 = "",
        json_mode: bool = false,
        cwd: []const u8 = ".",
    },
    plugin: struct {
        action: PluginAction = .list,
        target: []const u8 = "",
        from_path: []const u8 = "",
        repo: []const u8 = "",
        version: []const u8 = "",
        force: bool = false,
        json_mode: bool = false,
        cwd: []const u8 = ".",
        run_args: []const []const u8 = &.{},
    },
    attach: []const u8,
    rpc: struct {
        cwd: []const u8 = ".",
        tools_profile: ToolsProfile = .core,
    },
    doctor: struct {
        json_mode: bool = false,
        provider: []const u8 = "",
        endpoint: []const u8 = "",
        cwd: []const u8 = ".",
    },
    update: struct {
        check_only: bool = false,
        force: bool = false,
        yes: bool = false,
        target_version: []const u8 = "",
        repo: []const u8 = "",
        json_mode: bool = false,
    },
};

pub const CliParseError = error{
    InvalidFlag,
    UnsupportedFork,
    InvalidNoSave,
    MissingValue,
    UnknownSubcommand,
    InvalidEnumValue,
    MissingArgument,
};

/// 纯函数解析正交命令行树（args[0] 为 argv0，与 std.process.Init 一致）。
pub fn parseCliArgs(args: []const []const u8) CliParseError!ParsedCommand {
    if (args.len <= 1) {
        return .{ .interactive = .{} };
    }

    const first = args[1];
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) {
        return .{ .help = .root };
    }
    if (std.mem.eql(u8, first, "help")) {
        if (args.len <= 2) return .{ .help = .root };
        const topic = parseHelpTopic(args[2]) orelse return error.UnknownSubcommand;
        return .{ .help = topic };
    }
    if (std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V") or std.mem.eql(u8, first, "version")) {
        return parseVersionArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "-u") or std.mem.eql(u8, first, "--update") or std.mem.eql(u8, first, "update")) {
        return parseUpdateArgs(args[2..]);
    }

    if (std.mem.eql(u8, first, "run")) {
        if (hasHelpFlag(args[2..])) return .{ .help = .run };
        const opts = try parseRunOptions(args[2..], true);
        return .{ .run = opts };
    }
    if (std.mem.eql(u8, first, "provider")) {
        return parseProviderArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "model")) {
        return parseModelArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "session")) {
        return parseSessionArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "config")) {
        return parseConfigArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "ext")) {
        return parseExtArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "plugin") or std.mem.eql(u8, first, "plugins")) {
        return parsePluginArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "doctor")) {
        return parseDoctorArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "rpc")) {
        return parseRpcArgs(args[2..]);
    }

    // Top-level shorthand `zbit -p "..."` -> headless run; otherwise interactive `zbit [PROMPT]`
    var is_headless_shorthand = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return .{ .help = .root };
        }
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) {
            is_headless_shorthand = true;
        }
    }
    const opts = try parseRunOptions(args[1..], is_headless_shorthand);
    if (is_headless_shorthand) return .{ .run = opts };
    return .{ .interactive = opts };
}

fn isPluginJsonCliError(args: []const []const u8) bool {
    const base: usize = if (args.len > 2 and std.mem.eql(u8, args[1], "ext")) 2 else 1;
    if (args.len <= base) return false;
    if (!std.mem.eql(u8, args[base], "plugin") and !std.mem.eql(u8, args[base], "plugins")) return false;
    const start = base + 1;
    var j: usize = start;
    while (j < args.len) : (j += 1) {
        if (j == start and (std.mem.eql(u8, args[j], "run") or std.mem.eql(u8, args[j], "exec"))) return false;
        if (std.mem.eql(u8, args[j], "--json")) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--internal-sandbox")) {
        const code = tools_mod.runInternalSandboxLauncher(io, gpa, args[2..], init.environ_map);
        std.process.exit(code);
    }

    const cmd = parseCliArgs(args) catch |err| {
        var ebuf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &ebuf);
        if (isPluginJsonCliError(args)) {
            var msg_buf: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "invalid CLI arguments ({s}). Run `zbit --help` for usage.", .{@errorName(err)}) catch "invalid CLI arguments.";
            printPluginErr(&stderr.interface, true, msg);
        } else switch (err) {
            error.UnsupportedFork => try stderr.interface.writeAll("zbit: --fork is unsupported. No session was copied or changed.\n"),
            error.InvalidNoSave => try stderr.interface.writeAll("zbit: --no-save requires a fresh headless turn. Use zbit run --no-save without --resume or --continue.\n"),
            else => try stderr.interface.print("zbit: invalid CLI arguments ({s}). Run `zbit --help` for usage.\n", .{@errorName(err)}),
        }
        try stderr.interface.flush();
        std.process.exit(serve_mod.ExitCode.cli_error);
    };

    // Zig's logger caches its own stderr mode on first use, independently of the TUI.
    switch (cmd) {
        .interactive, .run => |opts| if (opts.no_color) {
            _ = try std.Options.debug_io.lockStderr(&.{}, .no_color);
            std.Options.debug_io.unlockStderr();
        },
        else => {},
    }
    // Long-lived hosts pass events and histories across threads. On targets
    // where the process allocator keeps per-thread free lists, reclaim these
    // allocations by bucket even when the consumer releases the producer's data.
    const is_smp = (gpa.vtable == std.heap.smp_allocator.vtable);
    const session_heap = (cmd == .rpc or cmd == .attach or cmd == .interactive) and is_smp;
    const alloc_kind: mem_mod.AllocatorKind = if (session_heap)
        .safe_page
    else if (is_smp)
        .smp
    else
        .other;

    var backing_counter: mem_mod.TrackingAllocator = .init(std.heap.page_allocator);
    var heap: std.heap.SafeAllocator = undefined;
    if (session_heap) heap = .init(backing_counter.allocator(), .{});
    defer if (session_heap) {
        _ = heap.deinit();
    };

    var root_counter: mem_mod.TrackingAllocator = .init(if (session_heap) heap.allocator() else gpa);
    const root_alloc = root_counter.allocator();

    var tui_counter: mem_mod.TrackingAllocator = .init(root_alloc);
    const track_tui = (cmd == .interactive or cmd == .attach);

    var telemetry: mem_mod.MemoryTelemetry = .init(
        io,
        alloc_kind,
        &root_counter,
        if (session_heap) &backing_counter else null,
        if (track_tui) &tui_counter else null,
    );
    mem_mod.setActiveTelemetry(&telemetry);
    defer mem_mod.setActiveTelemetry(null);

    mem_mod.initTraceFromEnv(io, init.environ_map);
    var trace_rt: TraceRuntime = .{ .telemetry = &telemetry };
    defer trace_rt.shutdown(io);
    if (mem_mod.isTraceEnabled()) {
        trace_rt.ensureStarted(io) catch {};
    }

    const code = dispatchCommandWithTrace(root_alloc, io, init.environ_map, cmd, &trace_rt) catch |err| switch (err) {
        error.InvalidWorkspaceRoot => {
            var ebuf: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &ebuf);
            stderr.interface.writeAll("zbit: invalid workspace root (directory does not exist or cannot be canonicalized)\n") catch {};
            stderr.interface.flush() catch {};
            trace_rt.shutdown(io);
            mem_mod.setActiveTelemetry(null);
            if (session_heap) _ = heap.deinit();
            std.process.exit(serve_mod.ExitCode.cli_error);
        },
        error.PluginLockTimeout => {
            var ebuf: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &ebuf);
            stderr.interface.writeAll("zbit: plugin state is locked by another operation; retry shortly\n") catch {};
            stderr.interface.flush() catch {};
            trace_rt.shutdown(io);
            mem_mod.setActiveTelemetry(null);
            if (session_heap) _ = heap.deinit();
            std.process.exit(serve_mod.ExitCode.runtime_error);
        },
        else => return err,
    };
    if (code != serve_mod.ExitCode.ok) {
        trace_rt.shutdown(io);
        mem_mod.setActiveTelemetry(null);
        if (session_heap) _ = heap.deinit();
        std.process.exit(code);
    }
}

// ════════════════ § 2 内部命令解析、装配与单元测试 ════════════════

fn hasHelpFlag(sub_args: []const []const u8) bool {
    for (sub_args) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return true;
    }
    return false;
}

fn parseHelpTopic(raw: []const u8) ?HelpTopic {
    if (std.mem.eql(u8, raw, "run")) return .run;
    if (std.mem.eql(u8, raw, "provider")) return .provider;
    if (std.mem.eql(u8, raw, "model")) return .model;
    if (std.mem.eql(u8, raw, "session")) return .session;
    if (std.mem.eql(u8, raw, "config")) return .config;
    if (std.mem.eql(u8, raw, "ext")) return .ext;
    if (std.mem.eql(u8, raw, "plugin") or std.mem.eql(u8, raw, "plugins")) return .plugin;
    if (std.mem.eql(u8, raw, "doctor")) return .doctor;
    if (std.mem.eql(u8, raw, "rpc")) return .rpc;
    if (std.mem.eql(u8, raw, "version")) return .version;
    if (std.mem.eql(u8, raw, "update")) return .update;
    return null;
}

fn parseVersionArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .version };
    var verbose = false;
    for (sub_args) |a| {
        if (std.mem.eql(u8, a, "--verbose")) {
            verbose = true;
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .version = .{ .verbose = verbose } };
}

fn parseRunOptions(sub_args: []const []const u8, is_run: bool) CliParseError!RunOptions {
    var opts: RunOptions = .{};
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) {
            opts.print_mode = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json_mode = true;
        } else if (std.mem.eql(u8, a, "--dangerously-bypass-approvals")) {
            opts.dangerously_bypass = true;
        } else if (std.mem.eql(u8, a, "--no-color")) {
            opts.no_color = true;
        } else if (std.mem.eql(u8, a, "--fork")) {
            return error.UnsupportedFork;
        } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--continue")) {
            opts.continue_latest = true;
        } else if (std.mem.eql(u8, a, "--dump-system-prompt")) {
            opts.dump_system_prompt = true;
        } else if (std.mem.eql(u8, a, "--provider")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.provider = sub_args[i];
            opts.provider_explicit = true;
        } else if (std.mem.eql(u8, a, "--endpoint") or std.mem.eql(u8, a, "--base-url")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.endpoint = sub_args[i];
            opts.endpoint_explicit = true;
        } else if (std.mem.eql(u8, a, "--api-key")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.api_key = sub_args[i];
        } else if (std.mem.eql(u8, a, "--model") or std.mem.eql(u8, a, "-m")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.model = sub_args[i];
            opts.model_explicit = true;
        } else if (std.mem.eql(u8, a, "--effort")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.effort = ext_mod.parseEnumValue(ext_mod.EffortLevel, sub_args[i]) orelse return error.InvalidEnumValue;
            opts.effort_explicit = true;
        } else if (std.mem.eql(u8, a, "--permission-mode")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.permission_mode = ext_mod.parseEnumValue(ext_mod.PermissionMode, sub_args[i]) orelse return error.InvalidEnumValue;
            opts.permission_mode_explicit = true;
        } else if (std.mem.eql(u8, a, "--sandbox")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.sandbox = ext_mod.parseEnumValue(ext_mod.SandboxMode, sub_args[i]) orelse return error.InvalidEnumValue;
            opts.sandbox_explicit = true;
        } else if (std.mem.eql(u8, a, "--sandbox-enforcement")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.sandbox_enforcement = ext_mod.parseEnumValue(ext_mod.SandboxEnforcement, sub_args[i]) orelse return error.InvalidEnumValue;
            opts.sandbox_enforcement_explicit = true;
        } else if (std.mem.eql(u8, a, "--tools")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.eql(u8, sub_args[i], "core") or std.mem.eql(u8, sub_args[i], "coding")) {
                opts.tools_profile = .core;
            } else if (std.mem.eql(u8, sub_args[i], "minimal")) {
                opts.tools_profile = .minimal;
            } else if (std.mem.eql(u8, sub_args[i], "full")) {
                opts.tools_profile = .full;
            } else {
                return error.InvalidEnumValue;
            }
        } else if (std.mem.eql(u8, a, "--max-turns")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.max_turns = std.fmt.parseInt(u32, sub_args[i], 10) catch return error.InvalidEnumValue;
        } else if (std.mem.eql(u8, a, "--max-budget-tokens")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.max_budget_tokens = std.fmt.parseInt(u64, sub_args[i], 10) catch return error.InvalidEnumValue;
        } else if (std.mem.eql(u8, a, "--no-save")) {
            opts.no_save = true;
        } else if (std.mem.eql(u8, a, "--resume")) {
            if (i + 1 >= sub_args.len or sub_args[i + 1].len == 0) return error.MissingValue;
            i += 1;
            opts.resume_id = sub_args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            opts.cwd = sub_args[i];
        } else if (std.mem.eql(u8, a, "-")) {
            if (is_run) opts.read_stdin = true else return error.InvalidFlag;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else {
            opts.prompt = a;
        }
    }
    if (opts.no_save and (!is_run or opts.resume_id.len > 0 or opts.continue_latest)) return error.InvalidNoSave;
    return opts;
}

fn parseProviderArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .provider };
    var action: ProviderAction = .list;
    var flag_start: usize = 0;
    if (sub_args.len > 0 and !std.mem.startsWith(u8, sub_args[0], "-")) {
        const act_str = sub_args[0];
        if (std.mem.eql(u8, act_str, "list")) {
            action = .list;
        } else if (std.mem.eql(u8, act_str, "add")) {
            action = .add;
        } else if (std.mem.eql(u8, act_str, "set")) {
            action = .set;
        } else if (std.mem.eql(u8, act_str, "remove")) {
            action = .remove;
        } else if (std.mem.eql(u8, act_str, "default")) {
            action = .default;
        } else if (std.mem.eql(u8, act_str, "test")) {
            action = .test_conn;
        } else {
            return error.UnknownSubcommand;
        }
        flag_start = 1;
    }

    var id: []const u8 = "";
    var base_url: []const u8 = "";
    var api_key: []const u8 = "";
    var set_default = false;
    var json_mode = false;
    var cwd: []const u8 = ".";

    var i: usize = flag_start;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--default")) {
            set_default = true;
        } else if (std.mem.eql(u8, a, "--base-url") or std.mem.eql(u8, a, "--endpoint")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            base_url = sub_args[i];
        } else if (std.mem.eql(u8, a, "--api-key")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            api_key = sub_args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (id.len == 0) {
            id = a;
        } else {
            return error.InvalidFlag;
        }
    }

    if ((action == .add or action == .set or action == .remove or action == .default) and id.len == 0) {
        return error.MissingArgument;
    }

    return .{ .provider = .{
        .action = action,
        .id = id,
        .base_url = base_url,
        .api_key = api_key,
        .set_default = set_default,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parseModelArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .model };
    var action: ModelAction = .list;
    var flag_start: usize = 0;
    if (sub_args.len > 0 and !std.mem.startsWith(u8, sub_args[0], "-")) {
        const act_str = sub_args[0];
        if (std.mem.eql(u8, act_str, "list")) {
            action = .list;
        } else if (std.mem.eql(u8, act_str, "use")) {
            action = .use;
        } else if (std.mem.eql(u8, act_str, "refresh")) {
            action = .refresh;
        } else {
            return error.UnknownSubcommand;
        }
        flag_start = 1;
    }

    var target: []const u8 = "";
    var provider: []const u8 = "";
    var effort: ?ext_mod.EffortLevel = null;
    var json_mode = false;
    var cwd: []const u8 = ".";

    var i: usize = flag_start;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--provider")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            provider = sub_args[i];
        } else if (std.mem.eql(u8, a, "--effort")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            effort = ext_mod.parseEnumValue(ext_mod.EffortLevel, sub_args[i]) orelse return error.InvalidEnumValue;
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target.len == 0) {
            target = a;
        } else {
            return error.InvalidFlag;
        }
    }

    if (action == .use and target.len == 0) return error.MissingArgument;

    return .{ .model = .{
        .action = action,
        .target = target,
        .provider = provider,
        .effort = effort,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parseSessionArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .session };
    var action: SessionAction = .list;
    var flag_start: usize = 0;
    if (sub_args.len > 0 and !std.mem.startsWith(u8, sub_args[0], "-")) {
        const act_str = sub_args[0];
        if (std.mem.eql(u8, act_str, "attach")) {
            if (sub_args.len != 3 or !std.mem.eql(u8, sub_args[1], "--socket") or !std.fs.path.isAbsolute(sub_args[2])) return error.InvalidFlag;
            return .{ .attach = sub_args[2] };
        }
        if (std.mem.eql(u8, act_str, "list")) {
            action = .list;
        } else if (std.mem.eql(u8, act_str, "inspect")) {
            action = .inspect;
        } else if (std.mem.eql(u8, act_str, "resume")) {
            action = .resume_cmd;
        } else {
            return error.UnknownSubcommand;
        }
        flag_start = 1;
    }

    var target: []const u8 = "";
    var dir: []const u8 = ".zbit/sessions";
    var json_mode = false;
    var prompt: []const u8 = "";

    var i: usize = flag_start;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--workspace") and action == .list) {
            // Explicitly use the same workspace key as rpc, even if a legacy
            // .zbit/sessions directory exists in the project.
            dir = "";
        } else if (std.mem.eql(u8, a, "--dir")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            dir = sub_args[i];
        } else if (std.mem.eql(u8, a, "--prompt") or std.mem.eql(u8, a, "-p")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            prompt = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target.len == 0) {
            target = a;
        } else {
            return error.InvalidFlag;
        }
    }

    if ((action == .inspect or action == .resume_cmd) and target.len == 0) {
        return error.MissingArgument;
    }

    return .{ .session = .{
        .action = action,
        .target = target,
        .dir = dir,
        .json_mode = json_mode,
        .prompt = prompt,
    } };
}

fn parseConfigArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .config };
    if (sub_args.len == 0) {
        return .{ .config = .{ .action = .show } };
    }
    const act_str = sub_args[0];
    var flag_start: usize = 1;
    const action: ConfigAction = if (std.mem.eql(u8, act_str, "show"))
        .show
    else if (std.mem.startsWith(u8, act_str, "-")) blk: {
        flag_start = 0;
        break :blk .show;
    } else if (std.mem.eql(u8, act_str, "get"))
        .get
    else if (std.mem.eql(u8, act_str, "set"))
        .set
    else if (std.mem.eql(u8, act_str, "unset"))
        .unset
    else if (std.mem.eql(u8, act_str, "list"))
        .list
    else if (std.mem.eql(u8, act_str, "explain"))
        .explain
    else if (std.mem.eql(u8, act_str, "path"))
        .path
    else
        return error.UnknownSubcommand;

    var key: []const u8 = "";
    var val: []const u8 = "";
    var json_mode = false;
    var pos: usize = 0;

    for (sub_args[flag_start..]) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else {
            if (pos == 0) key = a else if (pos == 1) val = a else return error.InvalidFlag;
            pos += 1;
        }
    }

    if ((action == .get or action == .unset) and key.len == 0) return error.MissingArgument;
    if (action == .set and (key.len == 0 or val.len == 0)) return error.MissingArgument;

    return .{ .config = .{
        .action = action,
        .key = key,
        .value = val,
        .json_mode = json_mode,
    } };
}

fn parseExtArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (sub_args.len > 0 and (std.mem.eql(u8, sub_args[0], "plugin") or std.mem.eql(u8, sub_args[0], "plugins"))) {
        return parsePluginArgs(sub_args[1..]);
    }
    if (hasHelpFlag(sub_args)) return .{ .help = .ext };
    var action: ExtAction = .list;
    var flag_start: usize = 0;
    if (sub_args.len > 0 and !std.mem.startsWith(u8, sub_args[0], "-")) {
        const act_str = sub_args[0];
        if (std.mem.eql(u8, act_str, "list")) {
            action = .list;
        } else if (std.mem.eql(u8, act_str, "inspect")) {
            action = .inspect;
        } else if (std.mem.eql(u8, act_str, "reload")) {
            action = .reload;
        } else {
            return error.UnknownSubcommand;
        }
        flag_start = 1;
    }

    var target: []const u8 = "";
    var json_mode = false;
    var cwd: []const u8 = ".";
    var i: usize = flag_start;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target.len == 0) {
            target = a;
        } else {
            return error.InvalidFlag;
        }
    }
    if (action == .inspect and target.len == 0) return error.MissingArgument;

    return .{ .ext = .{
        .action = action,
        .target = target,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parsePluginArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    var action: PluginAction = .list;
    var flag_start: usize = 0;
    if (sub_args.len > 0 and !std.mem.startsWith(u8, sub_args[0], "-")) {
        const act_str = sub_args[0];
        if (std.mem.eql(u8, act_str, "list")) {
            action = .list;
        } else if (std.mem.eql(u8, act_str, "add") or std.mem.eql(u8, act_str, "install")) {
            action = .add;
        } else if (std.mem.eql(u8, act_str, "enable")) {
            action = .enable;
        } else if (std.mem.eql(u8, act_str, "disable")) {
            action = .disable;
        } else if (std.mem.eql(u8, act_str, "remove") or std.mem.eql(u8, act_str, "uninstall") or std.mem.eql(u8, act_str, "rm")) {
            action = .remove;
        } else if (std.mem.eql(u8, act_str, "inspect") or std.mem.eql(u8, act_str, "info")) {
            action = .inspect;
        } else if (std.mem.eql(u8, act_str, "run") or std.mem.eql(u8, act_str, "exec")) {
            action = .run;
        } else {
            return error.UnknownSubcommand;
        }
        flag_start = 1;
    }

    var target: []const u8 = "";
    var from_path: []const u8 = "";
    var repo: []const u8 = "";
    var version: []const u8 = "";
    var force = false;
    var json_mode = false;
    var cwd: []const u8 = ".";

    if (action == .run) {
        var after_double_dash = false;
        var i: usize = flag_start;
        while (i < sub_args.len) : (i += 1) {
            const a = sub_args[i];
            if (!after_double_dash and std.mem.eql(u8, a, "--")) {
                after_double_dash = true;
                continue;
            }
            if (!after_double_dash and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
                return .{ .help = .plugin };
            } else if (!after_double_dash and (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd"))) {
                if (i + 1 >= sub_args.len) return error.MissingValue;
                i += 1;
                if (std.mem.trim(u8, sub_args[i], " \t\r\n").len == 0) return error.MissingValue;
                cwd = sub_args[i];
            } else if (!after_double_dash and std.mem.startsWith(u8, a, "-")) {
                return error.InvalidFlag;
            } else {
                target = a;
                if (std.mem.trim(u8, target, " \t\r\n").len == 0) return error.MissingArgument;
                var rest = sub_args[i + 1 ..];
                if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) {
                    rest = rest[1..];
                }
                return .{ .plugin = .{
                    .action = .run,
                    .target = target,
                    .cwd = cwd,
                    .run_args = rest,
                } };
            }
        }
        return error.MissingArgument;
    }

    var after_double_dash = false;
    var i: usize = flag_start;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (!after_double_dash and std.mem.eql(u8, a, "--")) {
            after_double_dash = true;
            continue;
        }
        if (!after_double_dash and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
            return .{ .help = .plugin };
        } else if (!after_double_dash and std.mem.eql(u8, a, "--from")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.trim(u8, sub_args[i], " \t\r\n").len == 0) return error.MissingValue;
            from_path = sub_args[i];
        } else if (!after_double_dash and std.mem.eql(u8, a, "--repo")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.trim(u8, sub_args[i], " \t\r\n").len == 0) return error.MissingValue;
            repo = sub_args[i];
        } else if (!after_double_dash and std.mem.eql(u8, a, "--version")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.trim(u8, sub_args[i], " \t\r\n").len == 0) return error.MissingValue;
            version = sub_args[i];
        } else if (!after_double_dash and std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (!after_double_dash and std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (!after_double_dash and (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd"))) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.trim(u8, sub_args[i], " \t\r\n").len == 0) return error.MissingValue;
            cwd = sub_args[i];
        } else if (!after_double_dash and std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target.len == 0) {
            target = a;
        } else {
            return error.InvalidFlag;
        }
    }

    if (action != .list and std.mem.trim(u8, target, " \t\r\n").len == 0) return error.MissingArgument;
    if (action != .add and (from_path.len > 0 or repo.len > 0 or version.len > 0 or force)) {
        return error.InvalidFlag;
    }
    if (action == .add and from_path.len > 0 and (repo.len > 0 or version.len > 0)) {
        return error.InvalidFlag;
    }

    return .{ .plugin = .{
        .action = action,
        .target = target,
        .from_path = from_path,
        .repo = repo,
        .version = version,
        .force = force,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parseRpcArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .rpc };
    var profile: ToolsProfile = .core;
    var cwd: []const u8 = ".";
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.eql(u8, a, "--tools")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            profile = if (std.mem.eql(u8, sub_args[i], "coding")) .core else std.meta.stringToEnum(ToolsProfile, sub_args[i]) orelse return error.InvalidEnumValue;
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .rpc = .{ .cwd = cwd, .tools_profile = profile } };
}

fn parseDoctorArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .doctor };
    var json_mode = false;
    var provider: []const u8 = "";
    var endpoint: []const u8 = "";
    var cwd: []const u8 = ".";
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--provider")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            provider = sub_args[i];
        } else if (std.mem.eql(u8, a, "--endpoint") or std.mem.eql(u8, a, "--base-url")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            endpoint = sub_args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .doctor = .{
        .json_mode = json_mode,
        .provider = provider,
        .endpoint = endpoint,
        .cwd = cwd,
    } };
}

fn resolveConfigDir(gpa: std.mem.Allocator, env_map: *std.process.Environ.Map) ![]u8 {
    if (env_map.get("ZBIT_CONFIG_DIR")) |dir| {
        if (dir.len > 0) return gpa.dupe(u8, dir);
    }
    if (env_map.get("HOME")) |home| {
        if (home.len > 0) return std.fs.path.join(gpa, &.{ home, ".config", "zbit" });
    }
    return gpa.dupe(u8, ".zbit");
}

const default_insights_native_traces_dir = "/data/AI/outputs/zbit-insights/native-traces";

const TraceRuntime = struct {
    started: bool = false,
    finished: bool = false,
    stop_flag: std.atomic.Value(bool) = .init(false),
    group: std.Io.Group = .init,
    telemetry: ?*mem_mod.MemoryTelemetry = null,

    fn ensureStarted(self: *TraceRuntime, io: std.Io) !void {
        if (self.started or self.finished or !mem_mod.isTraceEnabled()) return;
        self.stop_flag.store(false, .release);
        self.group = .init;
        try self.group.concurrent(io, traceWriterTask, .{ io, &self.stop_flag, self.telemetry });
        self.started = true;
    }

    fn shutdown(self: *TraceRuntime, io: std.Io) void {
        if (self.finished) return;
        self.finished = true;
        if (mem_mod.isTraceEnabled()) {
            emitTraceSampleWithTelemetry(io, self.telemetry, .shutdown);
            var exit_buf: [160]u8 = undefined;
            if (std.fmt.bufPrint(&exit_buf, "{{\"type\":\"process_exit\",\"ts_ms\":{d},\"dropped_events\":{d}}}", .{
                mem_mod.traceNowMs(io),
                mem_mod.traceDroppedCount(),
            })) |line| {
                mem_mod.tryEmitTraceJsonLine(io, .critical, line);
            } else |_| {}
        }
        if (self.started) {
            self.stop_flag.store(true, .release);
            mem_mod.wakeTraceWriter(io);
            self.group.await(io) catch {};
            self.started = false;
        }
        mem_mod.deinitTrace(io);
    }
};

fn emitTraceSampleWithTelemetry(io: std.Io, telemetry: ?*mem_mod.MemoryTelemetry, phase: mem_mod.SamplePhase) void {
    if (telemetry) |tel| {
        tel.emitMemorySample(io, phase, null);
    } else {
        mem_mod.emitTraceMemorySample(io);
    }
}

fn drainTraceBatchToDisk(io: std.Io) usize {
    const batch_cap: usize = 8;
    var bufs: [batch_cap][4096]u8 = undefined;
    var popped: [batch_cap]mem_mod.TracePopped = undefined;
    var slices: [batch_cap][]const u8 = undefined;
    var count: usize = 0;

    while (count < batch_cap) {
        popped[count] = mem_mod.popTraceLine(io, &bufs[count]) orelse break;
        slices[count] = popped[count].slice;
        count += 1;
    }
    if (count == 0) return 0;
    defer {
        for (popped[0..count]) |*p| p.deinit();
    }
    mem_mod.writeTraceBatchToFile(io, slices[0..count]);
    return count;
}

fn traceWriterTask(
    io: std.Io,
    stop_flag: *std.atomic.Value(bool),
    telemetry: ?*mem_mod.MemoryTelemetry,
) void {
    traceWriterLoop(io, stop_flag, telemetry, 2 * std.time.ns_per_s);
}

fn writeDirectTelemetrySample(io: std.Io, telemetry: ?*mem_mod.MemoryTelemetry, phase: mem_mod.SamplePhase) void {
    if (telemetry) |tel| {
        var buf: [mem_mod.TRACE_SLOT_BYTES]u8 = undefined;
        if (tel.formatSampleLine(io, &buf, phase, null)) |line| {
            mem_mod.writeTraceBatchToFile(io, &.{line});
        }
    } else {
        mem_mod.emitTraceMemorySample(io);
    }
}

fn traceWriterLoop(
    io: std.Io,
    stop_flag: *std.atomic.Value(bool),
    telemetry: ?*mem_mod.MemoryTelemetry,
    sample_interval_ns: i96,
) void {
    writeDirectTelemetrySample(io, telemetry, .startup);
    var last_sample_ns: i96 = std.Io.Timestamp.now(io, .awake).nanoseconds;
    while (true) {
        if (!stop_flag.load(.acquire)) {
            const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (now_ns - last_sample_ns >= sample_interval_ns) {
                writeDirectTelemetrySample(io, telemetry, .periodic);
                last_sample_ns = now_ns;
            }
        }
        if (drainTraceBatchToDisk(io) > 0) continue;
        if (stop_flag.load(.acquire)) {
            _ = mem_mod.flushTrace(io);
            return;
        }
        mem_mod.resetTraceWake();
        if (mem_mod.traceQueueLen(io) > 0 or stop_flag.load(.acquire)) continue;
        mem_mod.waitTraceWake(io, 100);
    }
}

fn isDirOwnedAndWritableByCurrentUid(io: std.Io, dir_path: []const u8) bool {
    if (dir_path.len == 0 or !std.fs.path.isAbsolute(dir_path)) return false;
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return false;
    defer dir.close(io);
    const st = dir.stat(io) catch return false;
    if (st.kind != .directory) return false;
    const mode = st.permissions.toMode();
    if (comptime builtin.os.tag == .linux) {
        var stx = std.mem.zeroes(std.os.linux.Statx);
        const rc = std.os.linux.statx(dir.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true }, &stx);
        if (std.os.linux.errno(rc) != .SUCCESS) return false;
        const euid = std.os.linux.geteuid();
        if (stx.uid != euid) return false;
        if (euid != 0 and (mode & 0o200) == 0) return false;
    } else if (comptime builtin.os.tag.isDarwin()) {
        var pst = std.mem.zeroes(std.posix.Stat);
        const rc = std.posix.system.fstat(dir.handle, &pst);
        if (std.posix.errno(rc) != .SUCCESS) return false;
        const euid = std.posix.system.geteuid();
        if (pst.uid != euid) return false;
        if (euid != 0 and (mode & 0o200) == 0) return false;
    }
    dir.access(io, ".", .{ .write = true }) catch return false;
    return true;
}

fn resolveAutoTraceDirAlloc(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    insights_dir_override: ?[]const u8,
) ![]u8 {
    const insights_dir = insights_dir_override orelse default_insights_native_traces_dir;
    if (isDirOwnedAndWritableByCurrentUid(io, insights_dir)) {
        return gpa.dupe(u8, insights_dir);
    }
    const home = env_map.get("HOME") orelse "";
    const fallback = if (home.len > 0)
        try std.fs.path.join(gpa, &.{ home, ".local", "share", "zbit", "traces" })
    else
        try gpa.dupe(u8, ".zbit/traces");
    errdefer gpa.free(fallback);
    _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, fallback, .fromMode(0o700));
    var dir = try std.Io.Dir.cwd().openDir(io, fallback, .{ .iterate = true });
    defer dir.close(io);
    dir.setPermissions(io, .fromMode(0o700)) catch {};
    return fallback;
}

fn maybeEnableAutoTrace(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *const std.process.Environ.Map,
    trace_rt_opt: ?*TraceRuntime,
    trace_auto_enabled: bool,
    no_save: bool,
) void {
    const trace_rt = trace_rt_opt orelse return;
    if (!no_save and trace_auto_enabled and !mem_mod.isTraceEnabled()) {
        const dir_path = resolveAutoTraceDirAlloc(gpa, io, env_map, null) catch return;
        defer gpa.free(dir_path);
        const ts_ms = mem_mod.traceNowMs(io);
        const pid: i32 = std.posix.system.getpid();
        const trace_path = gpa.print("{s}/trace-{d}-{d}.jsonl", .{
            std.mem.trimEnd(u8, dir_path, "/"),
            ts_ms,
            pid,
        }) catch return;
        defer gpa.free(trace_path);
        _ = mem_mod.initTraceFile(io, trace_path, .fromMode(0o600));
    }
    if (mem_mod.isTraceEnabled()) {
        trace_rt.ensureStarted(io) catch {};
    }
}

fn dispatchCommand(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    cmd: ParsedCommand,
) !u8 {
    return dispatchCommandWithTrace(gpa, io, env_map, cmd, null);
}

fn dispatchCommandWithTrace(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    cmd: ParsedCommand,
    trace_rt_opt: ?*TraceRuntime,
) !u8 {
    switch (cmd) {
        .version => |v| {
            var buf: [256]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &buf);
            if (v.verbose) {
                try stdout.interface.print("zbit {s} (zig 0.17.1, libvaxis 0.6.0, schema_ver 1)\n", .{ZBIT_VERSION});
            } else {
                try stdout.interface.print("zbit {s} (zig 0.17.1)\n", .{ZBIT_VERSION});
            }
            try stdout.interface.flush();
            return serve_mod.ExitCode.ok;
        },
        .help => |topic| {
            var buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &buf);
            try printHelpTopic(topic, &stdout.interface);
            try stdout.interface.flush();
            return serve_mod.ExitCode.ok;
        },
        .run => |opts| return execHeadlessRunWithTrace(gpa, io, env_map, opts, trace_rt_opt),
        .interactive => |opts| return execInteractiveTuiWithTrace(gpa, io, env_map, opts, trace_rt_opt),
        .session => |s| return execSessionCmd(gpa, io, env_map, s.action, s.target, s.dir, s.json_mode, s.prompt),
        .ext => |e| return execExtCmd(gpa, io, env_map, e.action, e.target, e.cwd, e.json_mode),
        .attach => |socket| {
            const tui_alloc: std.mem.Allocator = if (trace_rt_opt) |rt|
                if (rt.telemetry) |tel|
                    if (tel.tui_counter) |tc| tc.allocator() else gpa
                else
                    gpa
            else
                gpa;
            var client = try serve_mod.Client.connectUds(tui_alloc, io, socket);
            defer client.deinit();
            _ = try tui_mod.run(tui_alloc, io, env_map, &client);
            return serve_mod.ExitCode.ok;
        },
        .rpc => |r| {
            try execDaemonRpcWithTrace(gpa, io, env_map, r.cwd, r.tools_profile, trace_rt_opt);
            return serve_mod.ExitCode.ok;
        },
        .config, .doctor, .provider, .model, .update, .plugin => {
            var out_buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &out_buf);
            var err_buf: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &err_buf);
            const code = switch (cmd) {
                .config => |c| try execConfigCmd(gpa, io, env_map, c.action, c.key, c.value, c.json_mode, &stdout.interface, &stderr.interface),
                .doctor => |doc| try execDoctor(gpa, io, env_map, doc.provider, doc.endpoint, doc.cwd, doc.json_mode, &stdout.interface),
                .provider => |p| try execProviderCmd(gpa, io, env_map, p.action, p.id, p.base_url, p.api_key, p.set_default, p.cwd, p.json_mode, &stdout.interface, &stderr.interface),
                .model => |m| try execModelCmd(gpa, io, env_map, m.action, m.target, m.provider, m.effort, m.cwd, m.json_mode, &stdout.interface, &stderr.interface),
                .update => |up| try execUpdateCmd(gpa, io, env_map, up.check_only, up.force, up.yes, up.target_version, up.repo, up.json_mode, &stdout.interface, &stderr.interface),
                .plugin => |pl| try execPluginCmd(gpa, io, env_map, pl.action, pl.target, pl.from_path, pl.repo, pl.version, pl.force, pl.cwd, pl.json_mode, pl.run_args, &stdout.interface, &stderr.interface),
                else => unreachable,
            };
            try stdout.interface.flush();
            try stderr.interface.flush();
            return code;
        },
    }
}

fn loadRuntimeExt(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    cwd: []const u8,
    opts: RunOptions,
) !ext_mod.ExtManager {
    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);

    var env_pairs: std.ArrayList(ext_mod.EnvPair) = .empty;
    defer env_pairs.deinit(gpa);
    var env_it = env_map.iterator();
    while (env_it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (k.len == 0 or v.len == 0) continue;
        try env_pairs.append(gpa, .{ .key = k, .value = v });
    }

    return ext_mod.ExtManager.load(gpa, io, cwd, .{
        .global_dir = cfg_dir,
        .home_dir = env_map.get("HOME"),
        .env_pairs = env_pairs.items,
        .provider = if (opts.provider_explicit) opts.provider else null,
        .endpoint_override = if (opts.endpoint_explicit) opts.endpoint else null,
        .api_key = if (opts.api_key.len > 0) opts.api_key else null,
        .model = if (opts.model_explicit) opts.model else null,
        .effort = if (opts.effort_explicit) opts.effort else null,
        .permission_mode = if (opts.dangerously_bypass) .full_access else if (opts.permission_mode_explicit) opts.permission_mode else null,
        .sandbox = if (opts.sandbox_explicit) opts.sandbox else null,
        .sandbox_enforcement = if (opts.sandbox_enforcement_explicit) opts.sandbox_enforcement else null,
        .read_only_discovery = opts.read_only_discovery,
        .discovery_lock_timeout_ms = opts.discovery_lock_timeout_ms,
    });
}

fn readStdinAll(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const stdin_file = std.Io.File.stdin();
    var buf: [4096]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = stdin_file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
        if (out.items.len >= 4 * 1024 * 1024) break;
    }
    return out.toOwnedSlice(gpa);
}

const ResumeResolution = union(enum) {
    none,
    no_previous_for_continue,
    matched: struct { id: []u8, path: []u8 },
    not_found,
    ambiguous,

    fn deinit(self: *ResumeResolution, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .matched => |m| {
                gpa.free(m.id);
                gpa.free(m.path);
            },
            else => {},
        }
        self.* = .none;
    }
};

fn isResumeFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .file and st.size > 0;
}

fn canLockResumeWal(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const lock_path = try gpa.print("{s}.lock", .{path});
    defer gpa.free(lock_path);
    return store_mod.WalReader.init(path).canLockForResume(io, gpa, lock_path) catch |err| switch (err) {
        error.ChildSessionCannotResumeAsRoot => false,
        else => return err,
    };
}

fn reportCorruptWal(io: std.Io, writer: ?*std.Io.Writer, target: []const u8) u8 {
    var buf: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buf);
    const out = writer orelse &stderr.interface;
    out.print("zbit: invalid or corrupt root session WAL '{s}'\n", .{target}) catch {};
    out.flush() catch {};
    return serve_mod.ExitCode.wal_corrupt;
}

// A read-only visit does not change the WAL's mtime. Record the session that
// actually closed, including a switch made from the in-app /resume picker.
const last_tui_session = ".last-tui-session";

// Neither a consumed turn id nor a system note proves a turn was accepted.
// Without a known accepted turn, check the index (rewind to zero is resumable).
fn indexedSession(io: std.Io, alloc: std.mem.Allocator, sessions_dir: []const u8, path: []const u8) bool {
    const items = store_mod.listSessionsInDir(io, alloc, sessions_dir) catch return false;
    defer store_mod.freeSessionSummaries(alloc, items);
    for (items) |item| {
        if (std.mem.eql(u8, std.Io.Dir.path.basename(path), std.Io.Dir.path.basename(item.path))) return true;
    }
    return false;
}

fn rememberTuiSession(io: std.Io, sessions_dir: []const u8, path: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path) orelse ".";
    const name = std.Io.Dir.path.basename(path);
    if (!std.mem.endsWith(u8, name, ".wal")) return;
    var dir = try std.Io.Dir.cwd().openDir(io, sessions_dir, .{});
    defer dir.close(io);
    // An explicit --resume path can be relative or contain ./ or ../.
    // Compare the actual directories; never save the caller's path.
    if (!std.mem.eql(u8, parent, std.mem.trimEnd(u8, sessions_dir, "/"))) {
        var other = std.Io.Dir.cwd().openDir(io, parent, .{}) catch return;
        defer other.close(io);
        var a: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var b: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (!std.mem.eql(u8, a[0..try dir.realPath(io, &a)], b[0..try other.realPath(io, &b)])) return;
    }
    var file = try dir.createFileAtomic(io, last_tui_session, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, name);
    try file.replace(io);
}

fn lastTuiSession(io: std.Io, sessions_dir: []const u8, items: []const store_mod.SessionSummary) ?usize {
    var dir = std.Io.Dir.cwd().openDir(io, sessions_dir, .{}) catch return null;
    defer dir.close(io);
    const st = dir.statFile(io, last_tui_session, .{ .follow_symlinks = false }) catch return null;
    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (st.kind != .file or st.size == 0 or st.size >= buf.len) return null;
    const name = dir.readFile(io, last_tui_session, &buf) catch return null;
    // Only select from this workspace's resumable roots. Never open a path
    // supplied by the marker, even if it is stale or points to a child.
    for (items, 0..) |item, i| {
        if (std.mem.eql(u8, std.Io.Dir.path.basename(item.path), name)) return i;
    }
    return null;
}

const ContinueMode = enum { none, latest, interactive };

fn resolveWorkspaceResumeTarget(
    gpa: std.mem.Allocator,
    io: std.Io,
    sessions_dir: []const u8,
    resume_id: []const u8,
    continuation: ContinueMode,
) !ResumeResolution {
    if (resume_id.len > 0) {
        if (std.mem.indexOfScalar(u8, resume_id, '/') != null or std.mem.endsWith(u8, resume_id, ".wal")) {
            if (!isResumeFile(io, resume_id)) return .not_found;
            const base = std.fs.path.basename(resume_id);
            const id_slice = if (std.mem.endsWith(u8, base, ".wal")) base[0 .. base.len - ".wal".len] else base;
            const id_dup = try gpa.dupe(u8, id_slice);
            errdefer gpa.free(id_dup);
            const path_dup = try gpa.dupe(u8, resume_id);
            return .{ .matched = .{ .id = id_dup, .path = path_dup } };
        }

        // Exact-ID direct-path fast path (matches serve.zig:1221-1226), skipping full dir scan/index read.
        if (std.mem.indexOf(u8, resume_id, "..") == null) {
            const direct_p = try gpa.print("{s}/{s}.wal", .{ std.mem.trimEnd(u8, sessions_dir, "/"), resume_id });
            if (isResumeFile(io, direct_p)) {
                errdefer gpa.free(direct_p);
                const id_dup = try gpa.dupe(u8, resume_id);
                return .{ .matched = .{ .id = id_dup, .path = direct_p } };
            }
            gpa.free(direct_p);
        }

        const items = try store_mod.listSessionsInDir(io, gpa, sessions_dir);
        defer store_mod.freeSessionSummaries(gpa, items);

        for (items) |it| {
            if (std.mem.eql(u8, it.id, resume_id)) {
                const id_dup = try gpa.dupe(u8, it.id);
                errdefer gpa.free(id_dup);
                const path_dup = try gpa.dupe(u8, it.path);
                return .{ .matched = .{ .id = id_dup, .path = path_dup } };
            }
        }

        const Tiers = enum { id_partial, title_exact, title_substr };
        inline for ([_]Tiers{ .id_partial, .title_exact, .title_substr }) |tier| {
            var match_idx: ?usize = null;
            var match_count: usize = 0;
            for (items, 0..) |it, idx| {
                const hit = switch (tier) {
                    .id_partial => std.mem.endsWith(u8, it.id, resume_id) or std.mem.indexOf(u8, it.id, resume_id) != null,
                    .title_exact => std.mem.eql(u8, it.title, resume_id),
                    .title_substr => std.mem.indexOf(u8, it.title, resume_id) != null,
                };
                if (hit) {
                    match_idx = idx;
                    match_count += 1;
                }
            }
            if (match_count > 1) return .ambiguous;
            if (match_count == 1) {
                const it = items[match_idx.?];
                const id_dup = try gpa.dupe(u8, it.id);
                errdefer gpa.free(id_dup);
                const path_dup = try gpa.dupe(u8, it.path);
                return .{ .matched = .{ .id = id_dup, .path = path_dup } };
            }
        }
        return .not_found;
    }

    if (continuation != .none) {
        const items = try store_mod.listSessionsInDir(io, gpa, sessions_dir);
        defer store_mod.freeSessionSummaries(gpa, items);
        if (items.len == 0) return .no_previous_for_continue;
        const index = if (continuation == .interactive) lastTuiSession(io, sessions_dir, items) orelse 0 else 0;
        const id_dup = try gpa.dupe(u8, items[index].id);
        errdefer gpa.free(id_dup);
        const path_dup = try gpa.dupe(u8, items[index].path);
        return .{ .matched = .{ .id = id_dup, .path = path_dup } };
    }

    return .none;
}

fn printResumeError(io: std.Io, resume_id: []const u8, ambiguous: bool) void {
    var ebuf: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &ebuf);
    writeResumeError(&stderr.interface, resume_id, ambiguous);
}

fn writeResumeError(out: *std.Io.Writer, resume_id: []const u8, ambiguous: bool) void {
    if (ambiguous) {
        out.print("zbit: session '{s}' matches multiple sessions (run `zbit session list` to pick an exact ID)\n", .{resume_id}) catch {};
    } else {
        out.print("zbit: session '{s}' not found in workspace (run `zbit session list`)\n", .{resume_id}) catch {};
    }
    out.flush() catch {};
}

fn toToolProfile(profile: ToolsProfile) tools_mod.ToolProfile {
    return switch (profile) {
        .core => .core,
        .full => .full,
        .minimal => .minimal,
    };
}

fn buildSessionConfig(
    ext: *const ext_mod.ExtManager,
    env_map: *const std.process.Environ.Map,
    canon_cwd: []const u8,
    wal_path: []const u8,
    sessions_dir: []const u8,
    blob_dir: []const u8,
    auto_remove_empty_wal: bool,
    interactive_mode: bool,
    max_steps_per_turn: u32,
    max_budget_tokens: u64,
) agent_mod.Config {
    const active_prof = ext.config.activeModelProfile();
    const max_out: u32 = if (active_prof) |p| p.max_output_tokens else ext_mod.default_max_output_tokens;
    return .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .api_key = ext.config.api_key,
        .model = ext.config.model,
        .wal_path = wal_path,
        .sessions_dir = sessions_dir,
        .auto_remove_empty_wal = auto_remove_empty_wal,
        .blob_dir = blob_dir,
        .cwd = canon_cwd,
        .interactive_mode = interactive_mode,
        .max_steps_per_turn = max_steps_per_turn,
        .max_budget_tokens = max_budget_tokens,
        .max_tokens_output = max_out,
        .max_tokens_output_from_profile = true,
        .compaction_enabled = ext.config.compaction_enabled,
        .reserve_tokens = ext.config.compaction_reserve_tokens,
        .keep_recent_tokens = ext.config.compaction_keep_recent_tokens,
        .host_env = env_map,
    };
}

const provider_setup_hint = "No provider configured. Open zbit to set up a provider, or run `zbit provider add NAME --base-url URL --default`.\n";

fn execHeadlessRun(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: RunOptions,
) !u8 {
    return execHeadlessRunWithTrace(gpa, io, env_map, opts, null);
}

fn execHeadlessRunWithTrace(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: RunOptions,
    trace_rt_opt: ?*TraceRuntime,
) !u8 {
    var owned_stdin: ?[]u8 = null;
    defer if (owned_stdin) |s| gpa.free(s);

    const prompt: []const u8 = if (opts.read_stdin or (opts.print_mode and opts.prompt.len == 0)) blk: {
        owned_stdin = try readStdinAll(gpa, io);
        break :blk std.mem.trimEnd(u8, owned_stdin.?, "\r\n");
    } else opts.prompt;

    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, opts.cwd);
    defer gpa.free(canon_cwd);

    const auto_approve = opts.dangerously_bypass or opts.permission_mode == .full_access;

    const allocs = if (trace_rt_opt) |rt|
        if (rt.telemetry) |tel| mem_mod.Allocators.initWithTelemetry(gpa, tel) else mem_mod.Allocators.init(gpa)
    else
        mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, opts);
    defer ext.deinit();
    var reg = try tools_mod.Registry.initProfile(gpa, toToolProfile(opts.tools_profile), false);
    defer reg.deinit();
    if (allocs.telemetry) |tel| reg.attachTelemetry(tel);

    if (!opts.dump_system_prompt and ext.config.effectiveEndpoint().len == 0) {
        std.Io.File.stderr().writeStreamingAll(io, provider_setup_hint) catch {};
        return serve_mod.ExitCode.cli_error;
    }
    maybeEnableAutoTrace(gpa, io, env_map, trace_rt_opt, ext.config.trace_auto_enabled, opts.no_save or opts.dump_system_prompt);

    const WorkspaceStoragePaths = struct {
        sessions_dir: []u8,
        blob_dir: []u8,
        wal_path: []u8,

        fn deinit(self: @This(), alloc: std.mem.Allocator) void {
            alloc.free(self.sessions_dir);
            alloc.free(self.blob_dir);
            alloc.free(self.wal_path);
        }
    };

    const persist_session = !opts.no_save and !opts.dump_system_prompt;
    const storage_opt: ?WorkspaceStoragePaths = if (persist_session) blk: {
        const sdir = try store_mod.computeWorkspaceSessionsDir(io, gpa, ext.global_dir, canon_cwd);
        errdefer gpa.free(sdir);
        _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, sdir, .fromMode(0o700));
        const trimmed_dir = std.mem.trimEnd(u8, sdir, "/");
        const bdir = try gpa.print("{s}/blobs", .{trimmed_dir});
        errdefer gpa.free(bdir);
        const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
        const usec: u64 = @intCast(@mod(@divFloor(now_ns, 1000), 1_000_000));
        const wpath = try store_mod.formatNewSessionWalPath(io, gpa, sdir, usec);
        break :blk .{
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .wal_path = wpath,
        };
    } else null;
    defer if (storage_opt) |s| s.deinit(gpa);

    var lookup_sdir_owned: ?[]u8 = null;
    defer if (lookup_sdir_owned) |d| gpa.free(d);
    var resume_res: ResumeResolution = .none;
    defer resume_res.deinit(gpa);
    if (!opts.dump_system_prompt and (opts.resume_id.len > 0 or opts.continue_latest)) {
        const sdir = if (storage_opt) |s| s.sessions_dir else blk: {
            const d = try store_mod.computeWorkspaceSessionsDir(io, gpa, ext.global_dir, canon_cwd);
            lookup_sdir_owned = d;
            break :blk d;
        };
        resume_res = try resolveWorkspaceResumeTarget(gpa, io, sdir, opts.resume_id, if (opts.continue_latest) .latest else .none);
        switch (resume_res) {
            .not_found => {
                printResumeError(io, opts.resume_id, false);
                return serve_mod.ExitCode.runtime_error;
            },
            .ambiguous => {
                printResumeError(io, opts.resume_id, true);
                return serve_mod.ExitCode.runtime_error;
            },
            else => {},
        }
    }
    const resume_path_opt: ?[]const u8 = switch (resume_res) {
        .matched => |m| m.path,
        else => null,
    };
    if (resume_path_opt) |path| {
        if (!try canLockResumeWal(gpa, io, path)) return reportCorruptWal(io, null, path);
    }

    var sess_cfg = buildSessionConfig(
        &ext,
        env_map,
        canon_cwd,
        if (storage_opt) |s| s.wal_path else "",
        if (storage_opt) |s| s.sessions_dir else "",
        if (storage_opt) |s| s.blob_dir else "",
        (resume_path_opt != null),
        false,
        opts.max_turns,
        opts.max_budget_tokens,
    );
    if (opts.tools_profile == .core) {
        sess_cfg.subagent_tool_tier = .compact_task_only;
    }
    const session = try agent_mod.Session.create(&allocs, io, sess_cfg, &ext, &reg);
    defer session.deinit();

    if (resume_path_opt) |rpath| {
        session.switchToWal(rpath) catch |err| switch (err) {
            error.SessionLocked => {
                var ebuf: [256]u8 = undefined;
                var stderr = std.Io.File.stderr().writer(io, &ebuf);
                stderr.interface.print("zbit: session '{s}' is locked by another process\n", .{rpath}) catch {};
                stderr.interface.flush() catch {};
                return serve_mod.ExitCode.session_locked;
            },
            error.WalCorrupt, error.ChildSessionCannotResumeAsRoot => return reportCorruptWal(io, null, rpath),
            else => return err,
        };
    }

    if (opts.dump_system_prompt) {
        var buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buf);
        try stdout.interface.writeAll(session.l0_system_prompt);
        try stdout.interface.writeByte('\n');
        try stdout.interface.flush();
        return serve_mod.ExitCode.ok;
    }

    return serve_mod.runHeadless(io, gpa, session, prompt, .{
        .json_mode = opts.json_mode,
        .auto_approve = auto_approve,
    });
}

fn sessionDirAlloc(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir_path: []const u8,
) ![]u8 {
    if (dir_path.len == 0) {
        const gdir = try resolveConfigDir(gpa, env_map);
        defer gpa.free(gdir);
        return store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, ".");
    }
    if (std.mem.eql(u8, dir_path, ".zbit/sessions")) {
        std.Io.Dir.cwd().access(io, dir_path, .{}) catch {
            const gdir = try resolveConfigDir(gpa, env_map);
            defer gpa.free(gdir);
            return store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, ".");
        };
    }
    return gpa.dupe(u8, dir_path);
}

fn execSessionList(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir_path: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    const eff_dir = try sessionDirAlloc(gpa, io, env_map, dir_path);
    defer gpa.free(eff_dir);
    const summaries = try store_mod.listSessionsInDir(io, gpa, eff_dir);
    defer store_mod.freeSessionSummaries(gpa, summaries);

    if (json_mode) {
        try out.writeAll("{\"sessions\":[");
        for (summaries, 0..) |s, idx| {
            if (idx > 0) try out.writeByte(',');
            try out.writeAll("{\"id\":");
            try std.json.Stringify.encodeJsonString(s.id, .{}, out);
            try out.writeAll(",\"path\":");
            try std.json.Stringify.encodeJsonString(s.path, .{}, out);
            try out.writeAll(",\"title\":");
            try std.json.Stringify.encodeJsonString(s.title, .{}, out);
            try out.print(",\"turns\":{d},\"updated_sec\":{d}}}", .{ s.turns, s.updated_sec });
        }
        try out.writeAll("]}\n");
    } else if (summaries.len == 0) {
        try out.print("No sessions found in {s}\n", .{eff_dir});
    } else {
        for (summaries) |s| {
            try out.print("{s} ({d} turns) - {s}\n", .{ s.id, s.turns, s.title });
        }
    }
    try out.flush();
    return serve_mod.ExitCode.ok;
}

fn execSessionInspect(
    gpa: std.mem.Allocator,
    io: std.Io,
    target: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    const reader = store_mod.WalReader.init(target);
    var replay = reader.replayVerified(io, gpa, .{ .require_existing = true }) catch {
        var ebuf: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &ebuf);
        try stderr.interface.print("session inspect failed: cannot read {s}\n", .{target});
        try stderr.interface.flush();
        return serve_mod.ExitCode.runtime_error;
    };
    defer replay.deinit(gpa);
    if (replay.health == .halted_corrupt) {
        if (json_mode) {
            try out.writeAll("{\"health\":\"halted_corrupt\"}\n");
        } else {
            try out.print("{s}: halted_corrupt\n", .{target});
        }
        try out.flush();
        return serve_mod.ExitCode.wal_corrupt;
    }
    const summary = replay.summary;
    if (json_mode) {
        try out.print(
            "{{\"health\":\"{s}\",\"last_seq\":{d},\"branch_generation\":{d},\"last_turn_id\":{d},\"committed_calls\":{d},\"unknown_calls\":{d}}}\n",
            .{ @tagName(replay.health), summary.last_seq, summary.branch_generation, summary.last_turn_id, summary.committed_calls.len, summary.unknown_calls.len },
        );
    } else {
        try out.print(
            "WAL {s}: health={s} last_seq={d} branch_gen={d} committed={d} unknown={d}\n",
            .{ target, @tagName(replay.health), summary.last_seq, summary.branch_generation, summary.committed_calls.len, summary.unknown_calls.len },
        );
    }
    try out.flush();
    return serve_mod.ExitCode.ok;
}

fn execSessionResume(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir_path: []const u8,
    target_id: []const u8,
    json_mode: bool,
    prompt: []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const dir = try sessionDirAlloc(gpa, io, env_map, dir_path);
    defer gpa.free(dir);
    var resolved = try resolveWorkspaceResumeTarget(gpa, io, dir, target_id, .none);
    defer resolved.deinit(gpa);
    // Prefer listed IDs. A legacy WAL may also be a bare filename with no .wal suffix.
    const target = if (resolved == .matched)
        resolved.matched.path
    else if (resolved == .not_found and isResumeFile(io, target_id))
        target_id
    else {
        writeResumeError(err_out, target_id, resolved == .ambiguous);
        return serve_mod.ExitCode.runtime_error;
    };

    // Workspace authority for `session resume` comes strictly from the canonical invocation directory,
    // never from `-d` session directory or WAL path.
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, ".");
    defer gpa.free(canon_cwd);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();
    var reg = try tools_mod.Registry.initProfile(gpa, .core, false);
    defer reg.deinit();

    if (prompt.len > 0 and ext.config.effectiveEndpoint().len == 0) {
        try err_out.writeAll(provider_setup_hint);
        try err_out.flush();
        return serve_mod.ExitCode.cli_error;
    }

    // As in run --resume, load the runtime configuration before switching to the locked WAL.
    // Start without a writer so an invalid target cannot create an extra session.
    const target_dir = std.fs.path.dirname(target) orelse ".";
    const blob_dir = try std.fs.path.join(gpa, &.{ target_dir, "blobs" });
    defer gpa.free(blob_dir);
    var sess_cfg = buildSessionConfig(
        &ext,
        env_map,
        canon_cwd,
        "",
        target_dir,
        blob_dir,
        false,
        false,
        200,
        0,
    );
    sess_cfg.subagent_tool_tier = .compact_task_only;
    const session = try agent_mod.Session.create(&allocs, io, sess_cfg, &ext, &reg);
    defer session.deinit();
    session.switchToWal(target) catch |err| switch (err) {
        error.SessionLocked => {
            err_out.print("zbit: session '{s}' is locked by another process\n", .{target}) catch {};
            err_out.flush() catch {};
            return serve_mod.ExitCode.session_locked;
        },
        error.WalCorrupt, error.ChildSessionCannotResumeAsRoot => return reportCorruptWal(io, err_out, target),
        else => return err,
    };

    if (prompt.len > 0) {
        return serve_mod.runHeadless(io, gpa, session, prompt, .{ .json_mode = json_mode });
    }
    if (json_mode) {
        try std.json.Stringify.value(.{
            .id = if (resolved == .matched) resolved.matched.id else std.fs.path.basename(target),
            .path = target,
            .branch_generation = session.branch_generation,
        }, .{}, out);
        try out.writeByte('\n');
    } else {
        try out.print("Resumed session {s} (branch_gen={d})\n", .{ target, session.branch_generation });
    }
    try out.flush();
    return serve_mod.ExitCode.ok;
}

fn execSessionCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: SessionAction,
    target: []const u8,
    dir_path: []const u8,
    json_mode: bool,
    prompt: []const u8,
) !u8 {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    var err_buf: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &err_buf);
    return switch (action) {
        .list => execSessionList(gpa, io, env_map, dir_path, json_mode, &stdout.interface),
        .inspect => execSessionInspect(gpa, io, target, json_mode, &stdout.interface),
        .resume_cmd => execSessionResume(gpa, io, env_map, dir_path, target, json_mode, prompt, &stdout.interface, &stderr.interface),
    };
}

fn isPolicyLockedConfigKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "wal.fsync_mode") or
        std.mem.eql(u8, key, "policy.deny");
}

fn isApiKeyConfigKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "provider.api_key") or
        std.mem.eql(u8, key, "api_key") or
        std.mem.eql(u8, key, "llm.api_key");
}

fn printHelpTopic(topic: HelpTopic, out: *std.Io.Writer) !void {
    switch (topic) {
        .root => try out.print(
            \\zbit {s} — Zig 0.17.1 Coding Agent Harness
            \\
            \\Usage:
            \\  zbit [PROMPT] [flags]                  Start interactive TUI session
            \\  zbit <command> [subcommand] [flags]    Run CLI command
            \\
            \\Top-Level Shortcuts:
            \\  -v, --version                          Show version (same as `zbit version`)
            \\  -u, --update                           Self-update binary (same as `zbit update`)
            \\  -p, --print                            Headless one-shot run (same as `zbit run -p`)
            \\  -h, --help                             Show help (`zbit <command> --help` for details)
            \\
            \\Commands:
            \\  run [PROMPT|-]                         Headless automation run
            \\  provider <list|add|set|remove|default|test>
            \\                                         Manage multiple OpenAI-compatible providers
            \\  model <list|use|refresh>               List, switch (<provider>/<model>), or refresh models
            \\  session <list|resume|inspect|attach>   WAL session & branch lifecycle
            \\  config <show|get|set|unset|list|explain|path>
            \\                                         Show or modify runtime configuration
            \\  ext <list|inspect|reload>              Skills, commands, and rule hooks
            \\  plugin <list|add|enable|disable|remove|inspect|run>
            \\                                         Install and manage native plugins
            \\  doctor                                 Strictly read-only health check
            \\  rpc                                    Stdio JSON-RPC 2.0 host
            \\  version [--verbose]                    Print version info
            \\  update [TAG] [--check] [--force]       Check or install GitHub Release update
            \\
            \\Runtime Overrides (`zbit` / `zbit run`):
            \\  --provider <ID>  -m, --model <[provider/]model>  --effort <off|low|medium|high|xhigh>
            \\  --base-url <URL>  --api-key <KEY>  --permission-mode <ask|auto|full-access>
            \\  -c, --continue  --resume <ID>  -C, --cwd <DIR>  --json  --no-color
            \\  --no-save is only available for fresh headless turns. --fork is unsupported.
            \\
        , .{ZBIT_VERSION}),
        .run => try out.writeAll(
            \\Usage: zbit run [PROMPT|-] [flags]
            \\
            \\Run a non-interactive headless agent turn (reads prompt from arg or stdin `-`).
            \\
            \\Flags:
            \\  --provider <ID>                        Select configured provider
            \\  -m, --model <[provider/]model>         Override model (or provider/model)
            \\  --effort <off|low|medium|high|xhigh>   Reasoning effort level
            \\  --base-url, --endpoint <URL>           Override endpoint URL
            \\  --api-key <KEY>                        Override API key
            \\  --permission-mode <ask|auto|full-access>
            \\  --dangerously-bypass-approvals         Auto-approve all tool calls
            \\  --sandbox <read-only|workspace-write|full>
            \\  --sandbox-enforcement <auto|strict|off>
            \\  --tools <core|full|minimal>            Tool profile (default: core; alias: coding)
            \\  --max-turns <N>  --max-budget-tokens <N>
            \\  -c, --continue                         Continue the most recent saved session
            \\  --resume <ID|PATH>                     Continue a saved session in place
            \\  --no-save                              Fresh headless turns only
            \\  --json  -p, --print  -C, --cwd <DIR>
            \\
            \\Only use --no-save without --resume or --continue. --fork is unsupported.
            \\
        ),
        .provider => try out.writeAll(
            \\Usage: zbit provider <subcommand> [flags]
            \\
            \\Manage multiple OpenAI-compatible providers (credentials stored 0600 per provider).
            \\
            \\Subcommands:
            \\  list (default)                         List configured providers (`*` = active)
            \\  add <ID> --base-url <URL> [--api-key <KEY>] [--default]
            \\                                         Add a new provider (wizard if --base-url omitted)
            \\  set <ID> [--base-url <URL>] [--api-key <KEY|none>] [--default]
            \\                                         Update provider endpoint, key, or active flag
            \\  remove <ID>                            Remove a configured provider
            \\  default <ID>                           Switch active/default provider
            \\  test [ID]                              Probe GET /models on provider endpoint
            \\
            \\Flags:
            \\  --base-url <URL>  --api-key <KEY>  --default  --json  -C, --cwd <DIR>
            \\
        ),
        .model => try out.writeAll(
            \\Usage: zbit model <subcommand> [flags]
            \\
            \\Manage provider-bound models (`<provider>/<model>`).
            \\
            \\Subcommands:
            \\  list (default)                         Discover & list models grouped by provider
            \\  use <[provider/]model> [--effort LVL]  Switch active model (and its bound provider)
            \\  refresh [PROVIDER]                     Fetch /v1/models for one or all providers
            \\
            \\Flags:
            \\  --provider <ID>                        Target a specific provider
            \\  --effort <off|low|medium|high|xhigh>   Set reasoning effort on `use`
            \\  --json  -C, --cwd <DIR>
            \\
        ),
        .session => try out.writeAll(
            \\Usage: zbit session <list|resume|inspect|attach> [target] [flags]
            \\
            \\Subcommands:
            \\  list (default)                         List WAL sessions in workspace
            \\  resume <PATH|ID> [-p PROMPT]           Resume an existing WAL session
            \\  inspect <PATH>                         Audit WAL health & replay summary
            \\  attach --socket <PATH>                 Join a running gateway session
            \\
            \\Flags:
            \\  --dir <DIR>                            Session directory for list and resume by ID
            \\  --workspace                            List sessions for the current RPC workspace
            \\  -p, --prompt <TEXT>                    Append a turn to the resumed session
            \\  --json                                 JSON result or event stream with a prompt
            \\
        ),
        .config => try out.writeAll(
            \\Usage: zbit config <show|get|set|unset|list|explain|path> [key] [value] [--json]
            \\
            \\Subcommands:
            \\  show (default)                         Show grouped configuration overview
            \\  get <KEY>                              Print resolved config value (secrets redacted)
            \\  set <KEY> <VALUE>                      Update global config key
            \\  unset <KEY>                            Reset key to built-in default
            \\  list                                   Print key=value pairs
            \\  explain [KEY]                          Print value + precedence source
            \\  path                                   Print global and project config paths
            \\
        ),
        .ext => try out.writeAll(
            \\Usage: zbit ext <list|inspect|reload> [NAME] [--json] [-C DIR]
            \\       zbit ext plugin <subcommand> ...
            \\
            \\Subcommands:
            \\  list (default)                         List discovered skills
            \\  inspect <NAME>                         Inspect skill metadata and path
            \\  reload                                 Rescan skills and emit <skills_delta>
            \\  plugin                                 Manage plugins (alias of `zbit plugin`)
            \\
        ),
        .plugin => try out.writeAll(
            \\Usage: zbit plugin <list|add|enable|disable|remove|inspect|run> [NAME] [flags]
            \\
            \\Install, inspect, toggle, and run native `zbit-plugin.json` plugins.
            \\
            \\Subcommands:
            \\  list (default)                         List installed & official plugins
            \\  add <NAME> [--from PATH] [--repo OWNER/REPO] [--version TAG]
            \\                                         Install plugin from official release or local bundle
            \\  enable <NAME>                          Enable an installed plugin
            \\  disable <NAME>                         Disable an installed plugin without deleting it
            \\  remove <NAME>                          Remove an installed plugin
            \\  inspect <NAME>                         Show mounted skills, commands, agents, hooks & MCP
            \\  run <NAME> [--] [ARGS...]              Execute plugin entrypoint with arguments
            \\
            \\Flags:
            \\  --from <PATH>                          Install from local .tar.gz archive or extracted dir
            \\  --repo <OWNER/REPO>                    Override GitHub repository slug
            \\  --version <TAG>                        Specific GitHub Release tag
            \\  --force                                Reinstall over an existing installation
            \\  --json                                 Emit machine-readable JSON output
            \\  -C, --cwd <DIR>                        Workspace directory for inspection
            \\
        ),
        .doctor => try out.writeAll(
            \\Usage: zbit doctor [--provider ID] [--base-url URL] [-C DIR] [--json]
            \\
            \\Strictly read-only health check (0 inference calls, 0 WAL writes).
            \\
        ),
        .rpc => try out.writeAll(
            \\Usage: zbit rpc [-C DIR] [--tools core|full|minimal]
            \\
            \\Start stdio JSON-RPC 2.0 daemon host.
            \\
        ),
        .version => try out.writeAll(
            \\Usage: zbit version [--verbose]   (or `zbit -v` / `zbit --version`)
            \\
            \\Print zbit version information.
            \\
        ),
        .update => try out.writeAll(
            \\Usage: zbit update [TAG] [--check] [--force] [-y|--yes] [--repo OWNER/REPO] [--json]
            \\       (or `zbit -u [TAG] [--check] [--force] [-y|--yes] ...`)
            \\
            \\Check or install a zbit GitHub Release binary with step-by-step progress.
            \\Pass TAG as a positional argument (e.g. `zbit update v0.5.0`).
            \\
            \\Flags:
            \\  --check          Check for updates without downloading or installing
            \\  --force          Reinstall or switch version without confirmation prompt
            \\  -y, --yes        Skip the interactive [Y/n] confirmation prompt
            \\  --repo SLUG      Override GitHub OWNER/REPO (default: lll1412/zbit)
            \\  --json           Emit machine-readable JSON only (suppress progress UI)
            \\
        ),
    }
}

fn readInteractiveLine(io: std.Io, buf: []u8) ?[]const u8 {
    const stdin_file = std.Io.File.stdin();
    var len: usize = 0;
    while (len < buf.len) {
        var one: [1]u8 = undefined;
        var iov = [_][]u8{one[0..]};
        const n = stdin_file.readStreaming(io, &iov) catch break;
        if (n == 0) {
            if (len == 0) return null;
            break;
        }
        if (one[0] == '\n') break;
        if (one[0] != '\r') {
            buf[len] = one[0];
            len += 1;
        }
    }
    return std.mem.trim(u8, buf[0..len], " \t\r\n");
}

fn writeProviderJsonObj(p: ext_mod.ProviderConfig, is_active: bool, out: *std.Io.Writer) !void {
    try out.writeAll("{\"id\":");
    try std.json.Stringify.encodeJsonString(p.id, .{}, out);
    try out.writeAll(",\"base_url\":");
    try std.json.Stringify.encodeJsonString(p.base_url, .{}, out);
    try out.writeAll(",\"auth\":");
    try std.json.Stringify.encodeJsonString(p.auth, .{}, out);
    try out.print(",\"has_api_key\":{},\"is_active\":{}}}", .{ p.api_key.len > 0, is_active });
}

fn failIfPluginDiscoveryDegraded(
    ext: *const ext_mod.ExtManager,
    prefix: []const u8,
    json_mode: bool,
    err_out: *std.Io.Writer,
) ?u8 {
    const derr = ext.plugin_discovery_error orelse return null;
    if (json_mode) {
        printPluginErr(err_out, true, derr);
    } else {
        err_out.print("{s}: {s}\n", .{ prefix, derr }) catch {};
    }
    return serve_mod.ExitCode.runtime_error;
}

fn execProviderCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: ProviderAction,
    id: []const u8,
    base_url_arg: []const u8,
    api_key_arg: []const u8,
    set_default: bool,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
    defer ext.deinit();
    if (failIfPluginDiscoveryDegraded(&ext, "provider", json_mode, err_out)) |code| return code;

    switch (action) {
        .list => {
            const ids = try ext.config.listProviderIdsAlloc(gpa);
            defer gpa.free(ids);
            if (json_mode) {
                try out.writeAll("{\"active_provider\":");
                try std.json.Stringify.encodeJsonString(if (ids.len == 0) "" else ext.config.active_provider, .{}, out);
                try out.writeAll(",\"providers\":[");
                for (ids, 0..) |pid, idx| {
                    if (idx > 0) try out.writeByte(',');
                    const p = ext.config.providers.get(pid).?;
                    try writeProviderJsonObj(p, std.mem.eql(u8, pid, ext.config.active_provider), out);
                }
                try out.writeAll("]}\n");
            } else if (ids.len == 0) {
                try out.writeAll(provider_setup_hint);
            } else {
                try out.print("Providers ({d}, active={s}):\n\n", .{ ids.len, ext.config.active_provider });
                try out.print("  {s:<2} {s:<16} {s:<38} {s:<10} {s}\n", .{ " ", "ID", "BASE_URL", "API_KEY", "AUTH" });
                for (ids) |pid| {
                    const p = ext.config.providers.get(pid).?;
                    const is_act = std.mem.eql(u8, pid, ext.config.active_provider);
                    try out.print("  {s:<2} {s:<16} {s:<38} {s:<10} {s}\n", .{
                        if (is_act) "*" else " ",
                        p.id,
                        p.base_url,
                        if (p.api_key.len > 0) "set" else "unset",
                        p.auth,
                    });
                }
            }
            return serve_mod.ExitCode.ok;
        },
        .add => {
            if (!ext_mod.ConfigStore.isValidProviderId(id)) {
                try err_out.print("invalid provider id '{s}' (use [A-Za-z0-9._-])\n", .{id});
                return serve_mod.ExitCode.cli_error;
            }
            if (ext.config.getProvider(id)) |existing| if (existing.base_url.len != 0) {
                try err_out.print("provider '{s}' already exists; use `zbit provider set {s}`\n", .{ id, id });
                return serve_mod.ExitCode.cli_error;
            };

            var line_url: [512]u8 = undefined;
            var line_key: [512]u8 = undefined;
            var chosen_url = base_url_arg;
            var chosen_key = api_key_arg;
            if (chosen_url.len == 0 and !json_mode) {
                try out.print("Add provider '{s}':\n", .{id});
                try out.writeAll("Base URL (required): ");
                try out.flush();
                if (readInteractiveLine(io, &line_url)) |ln| {
                    chosen_url = ln;
                }
                if (chosen_url.len > 0 and chosen_key.len == 0) {
                    try out.writeAll("API Key (optional, Enter to skip): ");
                    try out.flush();
                    if (readInteractiveLine(io, &line_key)) |ln| {
                        chosen_key = ln;
                    }
                }
            }
            if (chosen_url.len == 0) {
                try err_out.writeAll("missing --base-url for `zbit provider add`\n");
                return serve_mod.ExitCode.cli_error;
            }
            const key_opt: ?[]const u8 = if (chosen_key.len > 0)
                (if (std.mem.eql(u8, chosen_key, "none")) "" else chosen_key)
            else
                null;
            ext.config.upsertProvider(id, chosen_url, key_opt, "api_key", .global) catch {
                try err_out.print("invalid provider configuration for '{s}'\n", .{id});
                return serve_mod.ExitCode.cli_error;
            };
            if (set_default) {
                try ext.config.selectProvider(id, .global);
            }
            try ext.config.saveGlobalConfig(io);

            const saved = ext.config.getProvider(id).?;
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"active_provider\":");
                try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
                try out.writeAll(",\"provider\":");
                try writeProviderJsonObj(saved, std.mem.eql(u8, id, ext.config.active_provider), out);
                try out.writeAll("}\n");
            } else {
                try out.print("Added provider '{s}':\n  base_url = {s}\n  api_key  = {s}\n  active   = {}\n", .{
                    saved.id,
                    saved.base_url,
                    if (saved.api_key.len > 0) ext_mod.redacted_marker else "(unset)",
                    std.mem.eql(u8, saved.id, ext.config.active_provider),
                });
            }
            return serve_mod.ExitCode.ok;
        },
        .set => {
            const existing = ext.config.getProvider(id) orelse {
                try err_out.print("provider '{s}' not found; use `zbit provider add {s}`\n", .{ id, id });
                return serve_mod.ExitCode.cli_error;
            };
            if (base_url_arg.len == 0 and api_key_arg.len == 0 and !set_default) {
                try err_out.writeAll("specify --base-url, --api-key, or --default\n");
                return serve_mod.ExitCode.cli_error;
            }
            const next_url = if (base_url_arg.len > 0) base_url_arg else existing.base_url;
            const key_opt: ?[]const u8 = if (api_key_arg.len > 0)
                (if (std.mem.eql(u8, api_key_arg, "none")) "" else api_key_arg)
            else
                null;
            ext.config.upsertProvider(id, next_url, key_opt, existing.auth, .global) catch {
                try err_out.print("failed to update provider '{s}'\n", .{id});
                return serve_mod.ExitCode.cli_error;
            };
            if (set_default) {
                try ext.config.selectProvider(id, .global);
            }
            try ext.config.saveGlobalConfig(io);

            const updated = ext.config.getProvider(id).?;
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"active_provider\":");
                try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
                try out.writeAll(",\"provider\":");
                try writeProviderJsonObj(updated, std.mem.eql(u8, id, ext.config.active_provider), out);
                try out.writeAll("}\n");
            } else {
                try out.print("Updated provider '{s}':\n  base_url = {s}\n  api_key  = {s}\n  active   = {}\n", .{
                    updated.id,
                    updated.base_url,
                    if (updated.api_key.len > 0) ext_mod.redacted_marker else "(unset)",
                    std.mem.eql(u8, updated.id, ext.config.active_provider),
                });
            }
            return serve_mod.ExitCode.ok;
        },
        .remove => {
            ext.config.removeProvider(id) catch |err| switch (err) {
                error.ProviderNotFound => {
                    try err_out.print("provider '{s}' not found\n", .{id});
                    return serve_mod.ExitCode.cli_error;
                },
                error.CannotRemoveLastProvider => {
                    try err_out.writeAll("cannot remove the last configured provider\n");
                    return serve_mod.ExitCode.cli_error;
                },
                else => return err,
            };
            try ext.config.saveGlobalConfig(io);
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"removed\":");
                try std.json.Stringify.encodeJsonString(id, .{}, out);
                try out.writeAll(",\"active_provider\":");
                try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
                try out.writeAll("}\n");
            } else {
                try out.print("Removed provider '{s}' (active={s})\n", .{ id, ext.config.active_provider });
            }
            return serve_mod.ExitCode.ok;
        },
        .default => {
            ext.config.selectProvider(id, .global) catch {
                try err_out.print("provider '{s}' not found\n", .{id});
                return serve_mod.ExitCode.cli_error;
            };
            try ext.config.saveGlobalConfig(io);
            const act = ext.config.getProvider(id).?;
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"active_provider\":");
                try std.json.Stringify.encodeJsonString(act.id, .{}, out);
                try out.writeAll(",\"provider\":");
                try writeProviderJsonObj(act, true, out);
                try out.writeAll("}\n");
            } else {
                try out.print("Active provider set to '{s}' ({s})\n", .{ act.id, act.base_url });
            }
            return serve_mod.ExitCode.ok;
        },
        .test_conn => {
            const target_id = if (id.len > 0) id else ext.config.active_provider;
            const p = ext.config.getProvider(target_id) orelse {
                try err_out.print("provider '{s}' not found\n", .{target_id});
                return serve_mod.ExitCode.cli_error;
            };
            var pool = try net_mod.ConnPool.init(gpa, io, .{});
            defer pool.deinit();
            const active = std.mem.eql(u8, p.id, ext.config.active_provider);
            const url = if (active) ext.config.effectiveEndpoint() else p.base_url;
            if (url.len == 0) {
                try err_out.writeAll(provider_setup_hint);
                return serve_mod.ExitCode.cli_error;
            }
            const models = llm_mod.fetchModels(io, &pool, gpa, url, if (active) ext.config.api_key else p.api_key) catch |err| {
                if (json_mode) {
                    try out.writeAll("{\"ok\":false,\"provider\":");
                    try std.json.Stringify.encodeJsonString(p.id, .{}, out);
                    try out.writeAll(",\"base_url\":");
                    try std.json.Stringify.encodeJsonString(url, .{}, out);
                    try out.print(",\"error\":\"{s}\"}}\n", .{@errorName(err)});
                } else {
                    try err_out.print("provider '{s}' unreachable ({s}): {s}\n", .{ p.id, @errorName(err), url });
                }
                return serve_mod.ExitCode.runtime_error;
            };
            defer llm_mod.freeDiscoveredModels(gpa, models);

            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"provider\":");
                try std.json.Stringify.encodeJsonString(p.id, .{}, out);
                try out.writeAll(",\"base_url\":");
                try std.json.Stringify.encodeJsonString(url, .{}, out);
                try out.print(",\"models_count\":{d}}}\n", .{models.len});
            } else {
                try out.print("Provider '{s}' OK: {s} ({d} model(s))\n", .{ p.id, url, models.len });
            }
            return serve_mod.ExitCode.ok;
        },
    }
}

fn execModelCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: ModelAction,
    target: []const u8,
    provider_arg: []const u8,
    effort: ?ext_mod.EffortLevel,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);

    if (action == .use) {
        var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
        defer ext.deinit();
        if (failIfPluginDiscoveryDegraded(&ext, "model", json_mode, err_out)) |code| return code;

        const spec = std.mem.trim(u8, target, " \t\r\n");
        if (spec.len == 0) {
            try err_out.print("invalid model '{s}'\n", .{target});
            return serve_mod.ExitCode.cli_error;
        }
        const provider = if (provider_arg.len > 0) provider_arg else null;
        ext.config.setModel(provider, spec, .global) catch |err| {
            switch (err) {
                error.ProviderNotFound => try err_out.print("provider '{s}' not found\n", .{provider_arg}),
                error.ProviderDisabled => try err_out.print("provider '{s}' is disabled\n", .{provider orelse ext.config.resolveProviderModel(spec).provider}),
                else => return err,
            }
            return serve_mod.ExitCode.cli_error;
        };
        if (effort) |eff| {
            ext.config.setKey("effort", @tagName(eff), .global) catch {
                try err_out.print("invalid effort '{s}'\n", .{@tagName(eff)});
                return serve_mod.ExitCode.cli_error;
            };
        }
        try ext.config.saveGlobalConfig(io);

        if (json_mode) {
            try out.writeAll("{\"ok\":true,\"provider\":");
            try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
            try out.writeAll(",\"model\":");
            try std.json.Stringify.encodeJsonString(ext.config.model, .{}, out);
            try out.print(",\"effort\":\"{s}\"}}\n", .{@tagName(ext.config.effort)});
        } else {
            try out.print("Default model updated:\n  provider = {s} ({s})\n  model    = {s}\n  effort   = {s}\n", .{
                ext.config.active_provider,
                ext.config.effectiveEndpoint(),
                ext.config.model,
                @tagName(ext.config.effort),
            });
        }
        return serve_mod.ExitCode.ok;
    }

    // `.list` and `.refresh` discover models only for enabled providers.
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
    defer ext.deinit();
    if (failIfPluginDiscoveryDegraded(&ext, "model", json_mode, err_out)) |code| return code;

    const active_wire = ext.config.resolveConfiguredFirstWireModelOrSpec(ext.config.active_provider, ext.config.model);
    const active_eff_ep = ext.config.effectiveEndpointForModelAndWire(ext.config.model, active_wire);
    const active_base_ep = if (ext.config.endpoint.len > 0)
        ext.config.endpoint
    else if (ext.config.getProvider(ext.config.active_provider)) |ap|
        ap.base_url
    else
        "";

    const explicit_prov = if (provider_arg.len > 0) provider_arg else if (action == .refresh and target.len > 0) target else "";
    const TargetProbe = struct {
        id: []const u8,
        url: []const u8,
        profile_only: bool,
    };
    var targets: std.ArrayList(TargetProbe) = .empty;
    defer targets.deinit(gpa);
    if (explicit_prov.len > 0) {
        const p = ext.config.getProvider(explicit_prov) orelse {
            try err_out.print("provider '{s}' not found\n", .{explicit_prov});
            return serve_mod.ExitCode.cli_error;
        };
        if (!p.enabled) {
            try err_out.print("provider '{s}' is disabled\n", .{explicit_prov});
            return serve_mod.ExitCode.cli_error;
        }
        const is_act = std.mem.eql(u8, p.id, ext.config.active_provider);
        const base_ep = if (is_act) active_base_ep else p.base_url;
        const prof_only = is_act and base_ep.len == 0 and active_eff_ep.len > 0;
        const probe_url = if (prof_only) active_eff_ep else base_ep;
        if (probe_url.len == 0) {
            try err_out.writeAll(provider_setup_hint);
            return serve_mod.ExitCode.cli_error;
        }
        try targets.append(gpa, .{ .id = p.id, .url = probe_url, .profile_only = prof_only });
    } else {
        const all_ids = try ext.config.listProviderIdsAlloc(gpa);
        defer gpa.free(all_ids);
        for (all_ids) |id| {
            const p = ext.config.getProvider(id).?;
            if (!p.enabled) continue;
            const is_act = std.mem.eql(u8, p.id, ext.config.active_provider);
            const base_ep = if (is_act) active_base_ep else p.base_url;
            const prof_only = is_act and base_ep.len == 0 and active_eff_ep.len > 0;
            const probe_url = if (prof_only) active_eff_ep else base_ep;
            if (probe_url.len > 0) {
                try targets.append(gpa, .{ .id = p.id, .url = probe_url, .profile_only = prof_only });
            }
        }
    }

    var pool = try net_mod.ConnPool.init(gpa, io, .{});
    defer pool.deinit();

    if (targets.items.len == 0) {
        try err_out.writeAll(provider_setup_hint);
        return serve_mod.ExitCode.cli_error;
    }
    const ProviderProbe = struct {
        provider_id: []const u8,
        base_url: []const u8,
        profile_only: bool = false,
        models: ?[]llm_mod.DiscoveredModel = null,
        err_name: ?[]const u8 = null,
    };
    var probes = try gpa.alloc(ProviderProbe, targets.items.len);
    @memset(probes, .{ .provider_id = "", .base_url = "" });
    defer {
        for (probes) |pr| {
            if (pr.models) |ms| llm_mod.freeDiscoveredModels(gpa, ms);
        }
        gpa.free(probes);
    }

    var any_ok = false;
    for (targets.items, 0..) |tgt, idx| {
        const p = ext.config.providers.get(tgt.id).?;
        const active = std.mem.eql(u8, p.id, ext.config.active_provider);
        probes[idx] = .{
            .provider_id = p.id,
            .base_url = tgt.url,
            .profile_only = tgt.profile_only,
        };
        if (llm_mod.fetchModels(io, &pool, gpa, tgt.url, if (active) ext.config.api_key else p.api_key)) |ms| {
            probes[idx].models = ms;
            any_ok = true;
            if (!tgt.profile_only) {
                ext.config.clearDiscoveredModelsForProvider(p.id);
                for (ms) |m| {
                    try ext.config.upsertDiscoveredModelForProvider(
                        p.id,
                        m.id,
                        m.context_window,
                        m.max_output_tokens,
                        m.supports_vision,
                        m.supports_reasoning,
                    );
                }
                ext.config.markConfiguredProfilesDiscoveredForProvider(p.id);
            }
        } else |err| {
            probes[idx].err_name = @errorName(err);
        }
    }

    if (!any_ok) {
        const first = probes[0];
        try err_out.print("models discovery failed ({s}) for provider '{s}' ({s})\n", .{
            first.err_name orelse "unknown",
            first.provider_id,
            first.base_url,
        });
        return serve_mod.ExitCode.runtime_error;
    }

    const ProfileRoutableRow = struct {
        alias: []const u8,
        api_model_id: []const u8,
        owned_by: []const u8,
        context_window: u32,
        max_output_tokens: u32,
        supports_vision: bool,
        supports_reasoning: bool,
    };
    const ProfileRowsHelper = struct {
        fn collect(
            alloc: std.mem.Allocator,
            cfg: *const ext_mod.ConfigStore,
            prov_id: []const u8,
            probe_url: []const u8,
            ms: []const llm_mod.DiscoveredModel,
        ) ![]ProfileRoutableRow {
            var rows: std.ArrayList(ProfileRoutableRow) = .empty;
            errdefer rows.deinit(alloc);
            var it = cfg.models.valueIterator();
            while (it.next()) |mp| {
                if (!std.mem.eql(u8, mp.provider_id, prov_id)) continue;
                const ep = mp.endpoint orelse continue;
                if (ep.len == 0 or !ext_mod.ConfigStore.endpointsEquivalent(ep, probe_url)) continue;
                for (ms) |m| {
                    if (!std.mem.eql(u8, m.id, mp.api_model_id)) continue;
                    try rows.append(alloc, .{
                        .alias = mp.alias,
                        .api_model_id = mp.api_model_id,
                        .owned_by = m.owned_by,
                        .context_window = if (mp.has_explicit_context_window) mp.context_window else if (m.context_window > 0) m.context_window else mp.context_window,
                        .max_output_tokens = if (mp.has_explicit_max_output_tokens) mp.max_output_tokens else if (m.max_output_tokens > 0) m.max_output_tokens else mp.max_output_tokens,
                        .supports_vision = if (mp.has_explicit_supports_vision) mp.supports_vision else m.supports_vision,
                        .supports_reasoning = if (mp.has_explicit_supports_reasoning) mp.supports_reasoning_effort else m.supports_reasoning,
                    });
                    break;
                }
            }
            std.mem.sort(ProfileRoutableRow, rows.items, {}, struct {
                fn lt(_: void, a: ProfileRoutableRow, b: ProfileRoutableRow) bool {
                    return std.mem.order(u8, a.alias, b.alias) == .lt;
                }
            }.lt);
            return rows.toOwnedSlice(alloc);
        }
    };

    if (json_mode) {
        try out.writeAll("{\"active_provider\":");
        try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
        try out.writeAll(",\"active_model\":");
        try std.json.Stringify.encodeJsonString(ext.config.model, .{}, out);
        try out.writeAll(",\"providers\":[");
        for (probes, 0..) |pr, pidx| {
            if (pidx > 0) try out.writeByte(',');
            try out.writeAll("{\"id\":");
            try std.json.Stringify.encodeJsonString(pr.provider_id, .{}, out);
            try out.writeAll(",\"base_url\":");
            try std.json.Stringify.encodeJsonString(pr.base_url, .{}, out);
            if (pr.err_name) |en| {
                try out.writeAll(",\"error\":");
                try std.json.Stringify.encodeJsonString(en, .{}, out);
            }
            try out.writeAll(",\"models\":[");
            if (pr.models) |ms| {
                if (pr.profile_only) {
                    const rows = try ProfileRowsHelper.collect(gpa, &ext.config, pr.provider_id, pr.base_url, ms);
                    defer gpa.free(rows);
                    for (rows, 0..) |row, ridx| {
                        if (ridx > 0) try out.writeByte(',');
                        const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, row.alias });
                        defer gpa.free(qual);
                        try out.writeAll("{\"id\":");
                        try std.json.Stringify.encodeJsonString(row.alias, .{}, out);
                        try out.writeAll(",\"api_model_id\":");
                        try std.json.Stringify.encodeJsonString(row.api_model_id, .{}, out);
                        try out.writeAll(",\"provider_id\":");
                        try std.json.Stringify.encodeJsonString(pr.provider_id, .{}, out);
                        try out.writeAll(",\"qualified_id\":");
                        try std.json.Stringify.encodeJsonString(qual, .{}, out);
                        try out.writeAll(",\"owned_by\":");
                        try std.json.Stringify.encodeJsonString(row.owned_by, .{}, out);
                        try out.print(
                            ",\"context_window\":{d},\"max_output_tokens\":{d},\"supports_vision\":{},\"supports_reasoning\":{}}}",
                            .{ row.context_window, row.max_output_tokens, row.supports_vision, row.supports_reasoning },
                        );
                    }
                } else {
                    for (ms, 0..) |m, midx| {
                        if (midx > 0) try out.writeByte(',');
                        const wire_spec = try ext.config.wireSelectionSpecAlloc(gpa, pr.provider_id, m.id);
                        defer gpa.free(wire_spec);
                        const merged_prof = ext.config.getModelProfileForProviderExact(pr.provider_id, wire_spec);
                        const eff_ctx = if (merged_prof) |mp| mp.context_window else m.context_window;
                        const eff_out = if (merged_prof) |mp| mp.max_output_tokens else m.max_output_tokens;
                        const eff_vis = if (merged_prof) |mp| mp.supports_vision else m.supports_vision;
                        const eff_reas = if (merged_prof) |mp| mp.supports_reasoning_effort else m.supports_reasoning;
                        const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, wire_spec });
                        defer gpa.free(qual);
                        try out.writeAll("{\"id\":");
                        try std.json.Stringify.encodeJsonString(wire_spec, .{}, out);
                        try out.writeAll(",\"api_model_id\":");
                        try std.json.Stringify.encodeJsonString(m.id, .{}, out);
                        try out.writeAll(",\"provider_id\":");
                        try std.json.Stringify.encodeJsonString(pr.provider_id, .{}, out);
                        try out.writeAll(",\"qualified_id\":");
                        try std.json.Stringify.encodeJsonString(qual, .{}, out);
                        try out.writeAll(",\"owned_by\":");
                        try std.json.Stringify.encodeJsonString(m.owned_by, .{}, out);
                        try out.print(
                            ",\"context_window\":{d},\"max_output_tokens\":{d},\"supports_vision\":{},\"supports_reasoning\":{}}}",
                            .{ eff_ctx, eff_out, eff_vis, eff_reas },
                        );
                    }
                }
            }
            try out.writeAll("]}");
        }
        try out.writeAll("]}\n");
    } else {
        for (probes, 0..) |pr, pidx| {
            if (pidx > 0) try out.writeByte('\n');
            const is_act_prov = std.mem.eql(u8, pr.provider_id, ext.config.active_provider);
            const active_matches_probe_ep = std.mem.eql(
                u8,
                std.mem.trimEnd(u8, active_eff_ep, "/"),
                std.mem.trimEnd(u8, pr.base_url, "/"),
            );
            if (pr.err_name) |en| {
                try out.print("[{s}] {s}  (unreachable: {s})\n", .{ pr.provider_id, pr.base_url, en });
                continue;
            }
            const ms = pr.models.?;
            if (pr.profile_only) {
                const rows = try ProfileRowsHelper.collect(gpa, &ext.config, pr.provider_id, pr.base_url, ms);
                defer gpa.free(rows);
                try out.print("[{s}] {s}  ({d} model(s){s})\n", .{
                    pr.provider_id,
                    pr.base_url,
                    rows.len,
                    if (is_act_prov) ", active" else "",
                });
                if (rows.len == 0) {
                    try out.writeAll("  (no models returned)\n");
                } else {
                    var active_has_exact_spec = false;
                    if (is_act_prov and active_matches_probe_ep) {
                        for (rows) |row| {
                            if (std.mem.eql(u8, row.alias, ext.config.model)) {
                                active_has_exact_spec = true;
                                break;
                            }
                        }
                    }
                    try out.print("  {s:<2} {s:<38} {s:>6} {s:>6}  {s}\n", .{ " ", "MODEL", "CTX", "OUT", "CAPS" });
                    for (rows) |row| {
                        const is_active = is_act_prov and active_matches_probe_ep and if (active_has_exact_spec)
                            std.mem.eql(u8, row.alias, ext.config.model)
                        else
                            std.mem.eql(u8, row.api_model_id, active_wire);
                        const cap_str: []const u8 = if (row.supports_vision and row.supports_reasoning)
                            "vision, reasoning"
                        else if (row.supports_vision)
                            "vision"
                        else if (row.supports_reasoning)
                            "reasoning"
                        else
                            "-";
                        const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, row.alias });
                        defer gpa.free(qual);
                        try out.print("  {s:<2} {s:<38} {d:>4}k {d:>5}k  {s}\n", .{
                            if (is_active) "*" else " ",
                            qual,
                            row.context_window / 1000,
                            row.max_output_tokens / 1000,
                            cap_str,
                        });
                    }
                }
                continue;
            }
            try out.print("[{s}] {s}  ({d} model(s){s})\n", .{
                pr.provider_id,
                pr.base_url,
                ms.len,
                if (is_act_prov) ", active" else "",
            });
            if (ms.len == 0) {
                try out.writeAll("  (no models returned)\n");
            } else {
                var active_has_exact_spec = false;
                if (is_act_prov and active_matches_probe_ep) {
                    for (ms) |m| {
                        const ws = try ext.config.wireSelectionSpecAlloc(gpa, pr.provider_id, m.id);
                        defer gpa.free(ws);
                        if (std.mem.eql(u8, ws, ext.config.model)) {
                            active_has_exact_spec = true;
                            break;
                        }
                    }
                }
                try out.print("  {s:<2} {s:<38} {s:>6} {s:>6}  {s}\n", .{ " ", "MODEL", "CTX", "OUT", "CAPS" });
                for (ms) |m| {
                    const wire_spec = try ext.config.wireSelectionSpecAlloc(gpa, pr.provider_id, m.id);
                    defer gpa.free(wire_spec);
                    const merged_prof = ext.config.getModelProfileForProviderExact(pr.provider_id, wire_spec);
                    const eff_ctx = if (merged_prof) |mp| mp.context_window else m.context_window;
                    const eff_out = if (merged_prof) |mp| mp.max_output_tokens else m.max_output_tokens;
                    const eff_vis = if (merged_prof) |mp| mp.supports_vision else m.supports_vision;
                    const eff_reas = if (merged_prof) |mp| mp.supports_reasoning_effort else m.supports_reasoning;
                    const is_active = is_act_prov and active_matches_probe_ep and if (active_has_exact_spec)
                        std.mem.eql(u8, wire_spec, ext.config.model)
                    else
                        std.mem.eql(u8, m.id, active_wire);
                    const cap_str: []const u8 = if (eff_vis and eff_reas)
                        "vision, reasoning"
                    else if (eff_vis)
                        "vision"
                    else if (eff_reas)
                        "reasoning"
                    else
                        "-";
                    const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, wire_spec });
                    defer gpa.free(qual);
                    try out.print("  {s:<2} {s:<38} {d:>4}k {d:>5}k  {s}\n", .{
                        if (is_active) "*" else " ",
                        qual,
                        eff_ctx / 1000,
                        eff_out / 1000,
                        cap_str,
                    });
                }
            }
        }
        try out.writeAll("\nHint: run `zbit model use <provider>/<model>` to switch model.\n");
    }
    return serve_mod.ExitCode.ok;
}

fn execConfigShow(
    ext: *const ext_mod.ExtManager,
    cfg_path: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !void {
    const has_key = ext.config.api_key.len > 0;
    const prov_count = ext.config.providers.count();
    if (json_mode) {
        try out.writeAll("{\"config_path\":");
        try std.json.Stringify.encodeJsonString(cfg_path, .{}, out);
        try out.writeAll(",\"provider\":{\"id\":");
        try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
        try out.writeAll(",\"base_url\":");
        try std.json.Stringify.encodeJsonString(ext.config.effectiveEndpoint(), .{}, out);
        try out.print(",\"has_api_key\":{},\"auth\":\"api_key\",\"count\":{d}}},\"model\":{{", .{ has_key, prov_count });
        try out.writeAll("\"id\":");
        try std.json.Stringify.encodeJsonString(ext.config.model, .{}, out);
        try out.print(",\"effort\":\"{s}\"}},\"appearance\":{{", .{@tagName(ext.config.effort)});
        var first_app = true;
        inline for (ext_mod.SCALAR_CONFIG_SPECS) |spec| {
            if (spec.group == .appearance and spec.expose_in_cli_show) {
                if (!first_app) try out.writeByte(',');
                first_app = false;
                const kname = if (std.mem.eql(u8, spec.cli_label, "queue_mode")) "queue_mode" else spec.json_leaf;
                const val = @field(ext.config, spec.field_name);
                switch (@typeInfo(@TypeOf(val))) {
                    .@"enum" => try out.print("\"{s}\":\"{s}\"", .{ kname, @tagName(val) }),
                    .bool => try out.print("\"{s}\":{}", .{ kname, val }),
                    .int => try out.print("\"{s}\":{d}", .{ kname, val }),
                    else => @compileError("unsupported appearance config type"),
                }
            }
        }
        try out.writeAll("},\"safety\":{");
        var first_safe = true;
        inline for (ext_mod.SCALAR_CONFIG_SPECS) |spec| {
            if (spec.group == .safety and spec.expose_in_cli_show) {
                if (!first_safe) try out.writeByte(',');
                first_safe = false;
                const val = @field(ext.config, spec.field_name);
                switch (@typeInfo(@TypeOf(val))) {
                    .@"enum" => try out.print("\"{s}\":\"{s}\"", .{ spec.rpc_key, @tagName(val) }),
                    .bool => try out.print("\"{s}\":{}", .{ spec.rpc_key, val }),
                    .int => try out.print("\"{s}\":{d}", .{ spec.rpc_key, val }),
                    else => @compileError("unsupported safety config type"),
                }
            }
        }
        try out.writeAll("}}\n");
        return;
    }

    try out.print("zbit configuration ({s})\n\n", .{cfg_path});
    try out.writeAll("Provider\n");
    try out.print("  provider        {s} ({d} configured)\n", .{ ext.config.active_provider, prov_count });
    try out.print("  base_url        {s}\n", .{ext.config.effectiveEndpoint()});
    try out.print("  api_key         {s}\n", .{if (has_key) ext_mod.redacted_marker else "(unset)"});
    try out.writeAll("  auth            api_key\n\n");
    try out.writeAll("Model\n");
    try out.print("  model           {s}\n", .{ext.config.model});
    try out.print("  effort          {s}\n\n", .{@tagName(ext.config.effort)});
    try out.writeAll("Appearance\n");
    inline for (ext_mod.SCALAR_CONFIG_SPECS) |spec| {
        if (spec.group == .appearance and spec.expose_in_cli_show) {
            const val = @field(ext.config, spec.field_name);
            switch (@typeInfo(@TypeOf(val))) {
                .@"enum" => try out.print("  {s:<16} {s}\n", .{ spec.cli_label, @tagName(val) }),
                .bool => try out.print("  {s:<16} {s}\n", .{ spec.cli_label, if (val) "true" else "false" }),
                .int => try out.print("  {s:<16} {d}\n", .{ spec.cli_label, val }),
                else => @compileError("unsupported appearance config type"),
            }
        }
    }
    try out.writeAll("\nSafety\n");
    inline for (ext_mod.SCALAR_CONFIG_SPECS) |spec| {
        if (spec.group == .safety and spec.expose_in_cli_show) {
            const suffix = if (spec.permanently_locked) " [locked]" else "";
            const val = @field(ext.config, spec.field_name);
            switch (@typeInfo(@TypeOf(val))) {
                .@"enum" => try out.print("  {s:<15} {s}{s}\n", .{ spec.cli_label, @tagName(val), suffix }),
                .bool => try out.print("  {s:<15} {s}{s}\n", .{ spec.cli_label, if (val) "true" else "false", suffix }),
                .int => try out.print("  {s:<15} {d}{s}\n", .{ spec.cli_label, val, suffix }),
                else => @compileError("unsupported safety config type"),
            }
        }
    }
    try out.writeAll("\nCommands: `zbit provider` | `zbit model use <[provider/]model>` | `zbit config set <key> <val>`\n");
}

fn writeConfigExplainEntry(
    gpa: std.mem.Allocator,
    cfg: *const ext_mod.ConfigStore,
    action: ConfigAction,
    k: []const u8,
    out: *std.Io.Writer,
) !void {
    if (try cfg.explainAlloc(gpa, k)) |ex| {
        defer gpa.free(ex.value);
        const src = if (isPolicyLockedConfigKey(k)) "policy(locked)" else @tagName(ex.source);
        if (action == .explain) {
            try out.print("{s} = {s} [source={s}]\n", .{ k, ex.value, src });
        } else {
            try out.print("{s}={s}\n", .{ k, ex.value });
        }
    }
}

fn execConfigListOrExplain(
    gpa: std.mem.Allocator,
    cfg: *const ext_mod.ConfigStore,
    action: ConfigAction,
    key: []const u8,
    out: *std.Io.Writer,
) !void {
    const fixed_keys = [_][]const u8{ "provider", "model", "llm.endpoint", "llm.api_key" };
    inline for (fixed_keys) |k| {
        if (key.len == 0 or std.mem.eql(u8, key, k)) {
            try writeConfigExplainEntry(gpa, cfg, action, k, out);
        }
    }
    inline for (ext_mod.SCALAR_CONFIG_SPECS) |spec| {
        if (spec.expose_in_cli_show or spec.save_in_global_json) {
            if (key.len == 0 or std.mem.eql(u8, key, spec.key)) {
                try writeConfigExplainEntry(gpa, cfg, action, spec.key, out);
            }
        }
    }
}

fn execConfigCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: ConfigAction,
    key: []const u8,
    value: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);
    const cfg_path = try std.fs.path.join(gpa, &.{ cfg_dir, "config.json" });
    defer gpa.free(cfg_path);

    switch (action) {
        .show => {
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
            defer ext.deinit();
            if (failIfPluginDiscoveryDegraded(&ext, "config", json_mode, err_out)) |code| return code;
            try execConfigShow(&ext, cfg_path, json_mode, out);
            return serve_mod.ExitCode.ok;
        },
        .path => {
            if (json_mode) {
                try out.writeAll("{\"global\":");
                try std.json.Stringify.encodeJsonString(cfg_path, .{}, out);
                try out.writeAll(",\"project\":\".zbit/config.json\"}\n");
            } else {
                try out.print("global: {s}\nproject: .zbit/config.json\n", .{cfg_path});
            }
            return serve_mod.ExitCode.ok;
        },
        .get => {
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
            defer ext.deinit();
            if (failIfPluginDiscoveryDegraded(&ext, "config", json_mode, err_out)) |code| return code;
            if (try ext.config.getAlloc(gpa, key)) |val| {
                defer gpa.free(val);
                try out.print("{s}\n", .{val});
                return serve_mod.ExitCode.ok;
            }
            return serve_mod.ExitCode.runtime_error;
        },
        .set => {
            if (isPolicyLockedConfigKey(key)) {
                try err_out.print("policy_denied: '{s}' is locked by core invariant (exit 77)\n", .{key});
                return serve_mod.ExitCode.policy_denied;
            }
            if (std.mem.eql(u8, key, "provider.auth")) {
                if (!std.mem.eql(u8, value, "api_key")) {
                    try err_out.writeAll("OAuth not implemented yet (provider.auth=api_key only)\n");
                    return serve_mod.ExitCode.cli_error;
                }
                try out.writeAll("provider.auth=api_key\n");
                return serve_mod.ExitCode.ok;
            }
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
            defer ext.deinit();
            if (failIfPluginDiscoveryDegraded(&ext, "config", json_mode, err_out)) |code| return code;
            ext.config.setKey(key, value, .global) catch |err| switch (err) {
                error.PolicyLocked => {
                    try err_out.print("policy_denied: '{s}' is locked by core invariant (exit 77)\n", .{key});
                    return serve_mod.ExitCode.policy_denied;
                },
                error.OAuthNotImplemented => {
                    try err_out.writeAll("OAuth not implemented yet\n");
                    return serve_mod.ExitCode.cli_error;
                },
                error.InvalidConfigValue, error.UnknownConfigKey => {
                    try err_out.print("invalid config key or value: {s}={s}\n", .{ key, value });
                    return serve_mod.ExitCode.cli_error;
                },
                else => return err,
            };
            try ext.config.saveGlobalConfig(io);
            if (isApiKeyConfigKey(key)) {
                try out.print("{s}={s}\n", .{ key, ext_mod.redacted_marker });
            } else {
                try out.print("{s}={s}\n", .{ key, value });
            }
            return serve_mod.ExitCode.ok;
        },
        .unset => {
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
            defer ext.deinit();
            if (failIfPluginDiscoveryDegraded(&ext, "config", json_mode, err_out)) |code| return code;
            ext.config.unsetKey(key) catch |err| switch (err) {
                error.PolicyLocked => return serve_mod.ExitCode.policy_denied,
                error.UnknownConfigKey => {
                    try err_out.print("unknown config key: {s}\n", .{key});
                    return serve_mod.ExitCode.cli_error;
                },
                else => return err,
            };
            try ext.config.saveGlobalConfig(io);
            try out.print("unset {s}\n", .{key});
            return serve_mod.ExitCode.ok;
        },
        .list, .explain => {
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
            defer ext.deinit();
            if (failIfPluginDiscoveryDegraded(&ext, "config", json_mode, err_out)) |code| return code;
            try execConfigListOrExplain(gpa, &ext.config, action, key, out);
            return serve_mod.ExitCode.ok;
        },
    }
}

fn resolveCanonicalDirAlloc(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    if (dir_path.len == 0) return error.InvalidWorkspaceRoot;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return error.InvalidWorkspaceRoot;
    defer dir.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buffer) catch return error.InvalidWorkspaceRoot;
    return gpa.dupe(u8, buffer[0..n]);
}

fn execExtCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: ExtAction,
    target: []const u8,
    cwd: []const u8,
    json_mode: bool,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);

    const start_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
    const reload_budget_ms: u64 = 900;
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{
        .read_only_discovery = true,
        .discovery_lock_timeout_ms = if (action == .reload) 450 else 1_000,
    });
    defer ext.deinit();

    var ebuf: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &ebuf);
    const ext_prefix = switch (action) {
        .list => "ext list",
        .inspect => "ext inspect",
        .reload => "ext reload",
    };
    if (failIfPluginDiscoveryDegraded(&ext, ext_prefix, json_mode, &stderr.interface)) |code| {
        try stderr.interface.flush();
        return code;
    }

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);

    switch (action) {
        .list => {
            if (json_mode) {
                try stdout.interface.print("{{\"skills_count\":{d}}}\n", .{ext.skills.items.len});
            } else {
                try stdout.interface.print("ext list: {d} skill(s) discovered\n", .{ext.skills.items.len});
                for (ext.skills.items) |sk| {
                    try stdout.interface.print("  - {s}: {s} ({s})\n", .{ sk.name, sk.description, sk.path });
                }
            }
            try stdout.interface.flush();
            return serve_mod.ExitCode.ok;
        },
        .inspect => {
            for (ext.skills.items) |sk| {
                if (std.mem.eql(u8, sk.name, target)) {
                    try stdout.interface.print("skill={s}\ndescription={s}\npath={s}\n", .{ sk.name, sk.description, sk.path });
                    try stdout.interface.flush();
                    return serve_mod.ExitCode.ok;
                }
            }
            try stderr.interface.print("ext inspect: '{s}' not found\n", .{target});
            try stderr.interface.flush();
            return serve_mod.ExitCode.runtime_error;
        },
        .reload => {
            const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
            const elapsed: u64 = @intCast(@max(0, now_ms - start_ms));
            const rem_ms: u64 = if (reload_budget_ms > elapsed) reload_budget_ms - elapsed else 0;
            const rep = ext.reloadReportBounded(io, gpa, rem_ms) catch |err| switch (err) {
                error.PluginDiscoveryFailed => {
                    const msg = "plugin discovery failed; verify plugins directory permissions and state.json.";
                    if (json_mode) {
                        printPluginErr(&stderr.interface, true, msg);
                    } else {
                        try stderr.interface.print("ext reload: {s}\n", .{msg});
                    }
                    try stderr.interface.flush();
                    return serve_mod.ExitCode.runtime_error;
                },
                error.PluginLockTimeout => {
                    const msg = "timed out waiting for plugins lock during reload.";
                    if (json_mode) {
                        printPluginErr(&stderr.interface, true, msg);
                    } else {
                        try stderr.interface.print("ext reload: {s}\n", .{msg});
                    }
                    try stderr.interface.flush();
                    return serve_mod.ExitCode.runtime_error;
                },
                else => return err,
            };
            defer gpa.free(rep.skills_delta);
            if (json_mode) {
                try stdout.interface.print("{{\"ok\":true,\"changed\":{},\"delta\":", .{rep.changed});
                try std.json.Stringify.encodeJsonString(rep.skills_delta, .{}, &stdout.interface);
                try stdout.interface.writeAll("}\n");
            } else if (rep.skills_delta.len > 0) {
                try stdout.interface.print("{s}\n", .{rep.skills_delta});
            } else if (rep.changed) {
                try stdout.interface.writeAll("ext reload: extensions reloaded (no skill delta)\n");
            } else {
                try stdout.interface.writeAll("ext reload: no skill delta\n");
            }
            try stdout.interface.flush();
            return serve_mod.ExitCode.ok;
        },
    }
}

/// 严格只读诊断：绝不创建会话、绝不修改 WAL、绝不发送任何推理请求。
fn execDoctor(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    provider_arg: []const u8,
    endpoint_arg: []const u8,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);

    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
    defer ext.deinit();

    const eff_provider = if (provider_arg.len > 0) provider_arg else ext.config.active_provider;
    const eff_endpoint: []const u8 = if (endpoint_arg.len > 0)
        endpoint_arg
    else if (provider_arg.len > 0) blk: {
        const p = ext.config.getProvider(provider_arg) orelse {
            if (json_mode) {
                try out.writeAll("{\"ok\":false,\"error\":\"provider_not_found\"}\n");
            } else {
                try out.print("zbit doctor FAIL: provider '{s}' not found\n", .{provider_arg});
            }
            return serve_mod.ExitCode.cli_error;
        };
        break :blk p.base_url;
    } else ext.config.effectiveEndpoint();

    const endpoint_valid = std.mem.startsWith(u8, eff_endpoint, "http://") or std.mem.startsWith(u8, eff_endpoint, "https://");

    const gdir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(gdir);
    const sessions_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, canon_cwd);
    defer gpa.free(sessions_dir);
    const summaries = try store_mod.listSessionsInDir(io, gpa, sessions_dir);
    defer store_mod.freeSessionSummaries(gpa, summaries);

    var wal_status: []const u8 = "none";
    if (summaries.len > 0) {
        const reader = store_mod.WalReader.init(summaries[0].path);
        const health = reader.auditHealthReadOnly(io, gpa) catch null;
        wal_status = if (health) |h| @tagName(h) else "unreadable";
    }

    const sb_cap = tools_mod.probeSandboxCapability(io);
    const healthy = endpoint_valid and ext.plugin_discovery_error == null;
    if (json_mode) {
        try out.writeAll("{\"ok\":");
        try out.print("{}", .{healthy});
        if (eff_endpoint.len == 0)
            try out.writeAll(",\"error\":\"provider_not_configured\"")
        else if (ext.plugin_discovery_error != null)
            try out.writeAll(",\"error\":\"plugin_discovery_failed\"");
        if (ext.plugin_discovery_error) |derr| {
            try out.writeAll(",\"plugin_discovery_error\":");
            try std.json.Stringify.encodeJsonString(derr, .{}, out);
        }
        try out.writeAll(",\"provider\":");
        try std.json.Stringify.encodeJsonString(eff_provider, .{}, out);
        try out.writeAll(",\"endpoint\":");
        try std.json.Stringify.encodeJsonString(eff_endpoint, .{}, out);
        try out.print(",\"wal_health\":\"{s}\",\"sandbox\":{{\"mode\":\"{s}\",\"enforcement\":\"{s}\",\"backend\":\"{s}\",\"available\":{},\"linux_landlock_abi\":{d},\"reason\":", .{
            wal_status,
            @tagName(ext.config.sandbox),
            @tagName(ext.config.sandbox_enforcement),
            @tagName(sb_cap.backend),
            sb_cap.available,
            sb_cap.linux_landlock_abi,
        });
        try std.json.Stringify.encodeJsonString(sb_cap.reason, .{}, out);
        try out.writeAll("},\"inference_requests_sent\":0}\n");
    } else {
        if (eff_endpoint.len == 0) try out.writeAll(provider_setup_hint);
        try out.print(
            "zbit doctor {s} (0 inference requests sent, provider={s}, endpoint_valid={}, wal={s}, sandbox={s}/{s} backend={s} available={}",
            .{
                if (healthy) "OK: read-only probe passed" else "FAIL",
                eff_provider,
                endpoint_valid,
                wal_status,
                @tagName(ext.config.sandbox),
                @tagName(ext.config.sandbox_enforcement),
                @tagName(sb_cap.backend),
                sb_cap.available,
            },
        );
        if (sb_cap.linux_landlock_abi > 0) {
            try out.print(" abi={d}", .{sb_cap.linux_landlock_abi});
        }
        if (ext.plugin_discovery_error) |derr| {
            try out.print(", plugin_error={s}", .{derr});
        }
        try out.writeAll(")\n");
    }
    return if (!endpoint_valid) serve_mod.ExitCode.cli_error else if (ext.plugin_discovery_error != null) serve_mod.ExitCode.runtime_error else serve_mod.ExitCode.ok;
}

fn execDaemonRpc(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, cwd: []const u8) !void {
    return execDaemonRpcWithTrace(gpa, io, env_map, cwd, .core, null);
}

fn execDaemonRpcWithTrace(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, cwd: []const u8, profile: ToolsProfile, trace_rt_opt: ?*TraceRuntime) !void {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    const allocs = if (trace_rt_opt) |rt|
        if (rt.telemetry) |tel| mem_mod.Allocators.initWithTelemetry(gpa, tel) else mem_mod.Allocators.init(gpa)
    else
        mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();
    var reg = try tools_mod.Registry.initProfile(gpa, toToolProfile(profile), true);
    defer reg.deinit();
    if (allocs.telemetry) |tel| reg.attachTelemetry(tel);
    maybeEnableAutoTrace(gpa, io, env_map, trace_rt_opt, ext.config.trace_auto_enabled, false);

    const gdir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(gdir);
    const sessions_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, canon_cwd);
    defer gpa.free(sessions_dir);
    _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, sessions_dir, .fromMode(0o700));
    const blob_dir = try gpa.print("{s}/blobs", .{std.mem.trimEnd(u8, sessions_dir, "/")});
    defer gpa.free(blob_dir);
    const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const usec: u64 = @intCast(@mod(@divFloor(now_ns, 1000), 1_000_000));
    const eff_wal_path = try store_mod.formatNewSessionWalPath(io, gpa, sessions_dir, usec);
    defer gpa.free(eff_wal_path);

    const session = try agent_mod.Session.create(&allocs, io, buildSessionConfig(
        &ext,
        env_map,
        canon_cwd,
        eff_wal_path,
        sessions_dir,
        blob_dir,
        true,
        true,
        200,
        0,
    ), &ext, &reg);
    defer session.deinit();

    try serve_mod.runRpcStdio(io, gpa, session);
}

fn embeddedServerEntry(io: std.Io, gpa: std.mem.Allocator, session: *agent_mod.Session, server_fd: std.posix.fd_t) void {
    defer {
        if (session.pushCommand(.close)) |_| {} else |_| {
            session.requestStopForTeardown();
        }
    }
    serve_mod.runEmbeddedServer(io, gpa, session, server_fd, .admin) catch {};
}

fn sessionRunEntry(session: *agent_mod.Session) void {
    session.run() catch {};
}

fn execInteractiveTui(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: RunOptions,
) !u8 {
    return execInteractiveTuiWithTrace(gpa, io, env_map, opts, null);
}

fn execInteractiveTuiWithTrace(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: RunOptions,
    trace_rt_opt: ?*TraceRuntime,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, opts.cwd);
    defer gpa.free(canon_cwd);
    const allocs = if (trace_rt_opt) |rt|
        if (rt.telemetry) |tel| mem_mod.Allocators.initWithTelemetry(gpa, tel) else mem_mod.Allocators.init(gpa)
    else
        mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, opts);
    defer ext.deinit();
    var reg = try tools_mod.Registry.initProfile(gpa, toToolProfile(opts.tools_profile), true);
    defer reg.deinit();
    if (allocs.telemetry) |tel| reg.attachTelemetry(tel);
    maybeEnableAutoTrace(gpa, io, env_map, trace_rt_opt, ext.config.trace_auto_enabled, false);

    const sessions_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, ext.global_dir, canon_cwd);
    defer gpa.free(sessions_dir);
    _ = try std.Io.Dir.createDirPathStatus(.cwd(), io, sessions_dir, .fromMode(0o700));

    var resume_res = try resolveWorkspaceResumeTarget(gpa, io, sessions_dir, opts.resume_id, if (opts.continue_latest) .interactive else .none);
    defer resume_res.deinit(gpa);
    var resume_target_opt: ?[]const u8 = null;
    var startup_notice_opt: ?[]const u8 = null;
    switch (resume_res) {
        .none => {},
        .no_previous_for_continue => {
            startup_notice_opt = "no previous session; started new";
        },
        .matched => |m| {
            if (!try canLockResumeWal(gpa, io, m.path)) return reportCorruptWal(io, null, m.path);
            resume_target_opt = m.path;
        },
        .not_found => {
            printResumeError(io, opts.resume_id, false);
            return serve_mod.ExitCode.runtime_error;
        },
        .ambiguous => {
            printResumeError(io, opts.resume_id, true);
            return serve_mod.ExitCode.runtime_error;
        },
    }

    const trimmed_dir = std.mem.trimEnd(u8, sessions_dir, "/");
    const blob_dir = try gpa.print("{s}/blobs", .{trimmed_dir});
    defer gpa.free(blob_dir);

    const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const usec: u64 = @intCast(@mod(@divFloor(now_ns, 1000), 1_000_000));
    const eff_wal_path = try store_mod.formatNewSessionWalPath(io, gpa, sessions_dir, usec);
    defer gpa.free(eff_wal_path);

    const session = try agent_mod.Session.create(&allocs, io, buildSessionConfig(
        &ext,
        env_map,
        canon_cwd,
        eff_wal_path,
        sessions_dir,
        blob_dir,
        true,
        true,
        opts.max_turns,
        opts.max_budget_tokens,
    ), &ext, &reg);
    defer session.deinit();

    const tui_alloc: std.mem.Allocator = if (trace_rt_opt) |rt|
        if (rt.telemetry) |tel|
            if (tel.tui_counter) |tc| tc.allocator() else gpa
        else
            gpa
    else
        gpa;
    const pair = try net_mod.UnixSocketPair.create();
    var client = serve_mod.Client.connectFd(tui_alloc, io, pair.client_fd);
    var client_closed = false;
    var group: std.Io.Group = .init;
    var server_started = false;
    errdefer {
        if (!server_started) {
            const sf: std.Io.File = .{ .handle = pair.server_fd, .flags = .{ .nonblocking = false } };
            sf.close(io);
        }
        if (!client_closed) {
            client.deinit();
            client_closed = true;
        }
        if (session.pushCommand(.close)) |_| {} else |_| {
            session.requestStopForTeardown();
        }
        group.cancel(io);
    }
    try group.concurrent(io, sessionRunEntry, .{session});
    try group.concurrent(io, embeddedServerEntry, .{ io, gpa, session, pair.server_fd });
    server_started = true;

    const initial: ?[]const u8 = if (opts.prompt.len > 0) opts.prompt else null;
    var exit_summary = try tui_mod.runWithOptions(tui_alloc, io, env_map, &client, .{
        .no_color = opts.no_color,
        .initial_prompt = initial,
        .initial_theme = @tagName(ext.config.tui_theme),
        .initial_language = switch (ext.config.tui_language) {
            .zh => .zh,
            .en => .en,
        },
        .needs_provider = ext.config.effectiveEndpoint().len == 0,
        .initial_resume_target = resume_target_opt,
        .startup_notice = startup_notice_opt,
    });
    client.deinit();
    client_closed = true;
    try group.await(io);

    // Populate authoritative persisted session state before `session.deinit()` runs.
    const will_remove_empty = session.auto_remove_empty_wal and
        session.history.items.len == 0 and
        session.next_turn_id == 1 and
        session.active_wal_path.len > 0;
    exit_summary.session_saved = !will_remove_empty and session.active_wal_path.len > 0 and
        (session.last_turn_unclosed or session.last_turn_end_status != null or
            indexedSession(io, gpa, sessions_dir, session.active_wal_path));
    if (exit_summary.session_saved) {
        rememberTuiSession(io, sessions_dir, session.active_wal_path) catch {};
        const wal_base = std.fs.path.basename(session.active_wal_path);
        const sid = if (std.mem.endsWith(u8, wal_base, ".wal"))
            wal_base[0 .. wal_base.len - ".wal".len]
        else
            wal_base;
        exit_summary.setSessionId(sid);
    }

    var turn_count: usize = 0;
    var title_set = false;
    for (session.history.items) |h| {
        if (h.kind != .user) continue;
        const trimmed = std.mem.trim(u8, h.content, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "<skill ") or
            std.mem.startsWith(u8, trimmed, "<branch_fork") or
            std.mem.startsWith(u8, trimmed, "<system-reminder>"))
        {
            continue;
        }
        turn_count += 1;
        if (!title_set) {
            exit_summary.setTitle(trimmed);
            title_set = true;
        }
    }
    exit_summary.turns = turn_count;
    if (exit_summary.version().len == 0) exit_summary.setVersion(ZBIT_VERSION);
    if (exit_summary.total_prompt_tokens == 0 and session.last_prompt_tokens > 0) {
        const eff_cached = @max(session.last_cached_tokens, session.last_cache_n);
        exit_summary.total_prompt_tokens = session.last_prompt_tokens;
        exit_summary.total_cached_tokens = eff_cached;
        exit_summary.kv_hit_pct = @intCast(@min(@as(u64, 100), (eff_cached * 100) / session.last_prompt_tokens));
    }
    exit_summary.enabled = ext.config.tui_exit_summary;

    if (exit_summary.enabled) {
        var exit_buf: [8192]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &exit_buf);
        tui_mod.formatExitSummary(&stdout.interface, &exit_summary) catch {};
        stdout.interface.flush() catch {};
    }
    return serve_mod.ExitCode.ok;
}

test "parseCliArgs covers orthogonal CLI hierarchy, help topics, strict version/update separation, and error code 2 cases" {
    // 1. version vs update separation
    const v1 = try parseCliArgs(&.{ "zbit", "-v" });
    try std.testing.expect(v1 == .version and !v1.version.verbose);
    const v2 = try parseCliArgs(&.{ "zbit", "--version", "--verbose" });
    try std.testing.expect(v2 == .version and v2.version.verbose);
    const v3 = try parseCliArgs(&.{ "zbit", "version", "--verbose" });
    try std.testing.expect(v3 == .version and v3.version.verbose);

    const u1_cmd = try parseCliArgs(&.{ "zbit", "-u", "--check" });
    try std.testing.expect(u1_cmd == .update and u1_cmd.update.check_only);
    const u2_cmd = try parseCliArgs(&.{ "zbit", "--update", "v0.2.0", "--force" });
    try std.testing.expect(u2_cmd == .update and u2_cmd.update.force and std.mem.eql(u8, u2_cmd.update.target_version, "v0.2.0"));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "-v" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--version" }));

    // Per-subcommand help
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "--help" })).help == .root);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "provider", "--help" })).help == .provider);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "model", "-h" })).help == .model);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "update", "--help" })).help == .update);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "help", "provider" })).help == .provider);

    // 2. Interactive with prompt + provider/model flags (defaults to core profile)
    const inter = try parseCliArgs(&.{ "zbit", "--provider", "local", "--model", "qwen-27b", "--effort", "high", "fix tests" });
    try std.testing.expect(inter == .interactive);
    try std.testing.expectEqual(ToolsProfile.core, inter.interactive.tools_profile);
    try std.testing.expect(inter.interactive.provider_explicit);
    try std.testing.expectEqualStrings("local", inter.interactive.provider);
    try std.testing.expectEqualStrings("qwen-27b", inter.interactive.model);
    try std.testing.expectEqual(ext_mod.EffortLevel.high, inter.interactive.effort);
    try std.testing.expectEqualStrings("fix tests", inter.interactive.prompt);

    // 3. Headless run with tool profiles (default core, coding alias, full, minimal), stdin `-`, json, endpoint, --no-save
    const run_def = try parseCliArgs(&.{ "zbit", "run", "hello" });
    try std.testing.expect(run_def == .run);
    try std.testing.expectEqual(ToolsProfile.core, run_def.run.tools_profile);
    const run_core = try parseCliArgs(&.{ "zbit", "run", "--tools", "core", "hello" });
    try std.testing.expectEqual(ToolsProfile.core, run_core.run.tools_profile);
    const run_coding = try parseCliArgs(&.{ "zbit", "run", "--tools", "coding", "hello" });
    try std.testing.expectEqual(ToolsProfile.core, run_coding.run.tools_profile);
    const run_full = try parseCliArgs(&.{ "zbit", "run", "--tools", "full", "hello" });
    try std.testing.expectEqual(ToolsProfile.full, run_full.run.tools_profile);
    const run = try parseCliArgs(&.{
        "zbit",       "run",                      "-",       "--json",  "--tools",   "minimal",
        "--endpoint", "http://127.0.0.1:9999/v1", "--model", "qwen-fn", "--no-save",
    });
    try std.testing.expect(run == .run);
    try std.testing.expect(run.run.read_stdin);
    try std.testing.expect(run.run.json_mode);
    try std.testing.expectEqual(ToolsProfile.minimal, run.run.tools_profile);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/v1", run.run.endpoint);
    try std.testing.expectEqualStrings("qwen-fn", run.run.model);
    try std.testing.expect(run.run.no_save);
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "run", "--wal", "/tmp/a.wal" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "run", "--blobs", "/tmp/blobs" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "doctor", "--wal", "/tmp/a.wal" }));

    // Shorthand `zbit -p "hello"`
    const short_p = try parseCliArgs(&.{ "zbit", "-p", "hello" });
    try std.testing.expect(short_p == .run and short_p.run.print_mode);
    try std.testing.expectEqualStrings("hello", short_p.run.prompt);

    // 4. session (0 args -> .list) | list | inspect | resume
    const s_def = try parseCliArgs(&.{ "zbit", "session" });
    try std.testing.expect(s_def == .session and s_def.session.action == .list);
    const s_list = try parseCliArgs(&.{ "zbit", "session", "list", "--json" });
    try std.testing.expect(s_list == .session and s_list.session.action == .list and s_list.session.json_mode);
    const s_insp = try parseCliArgs(&.{ "zbit", "session", "inspect", "foo.wal" });
    try std.testing.expect(s_insp == .session and s_insp.session.action == .inspect);
    try std.testing.expectEqualStrings("foo.wal", s_insp.session.target);
    const s_res = try parseCliArgs(&.{ "zbit", "session", "resume", "foo.wal" });
    try std.testing.expect(s_res == .session and s_res.session.action == .resume_cmd);
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "run", "--trust" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "session", "resume", "foo.wal", "--trust" }));

    // 5. config show|get|set|unset|list|explain|path
    const c_set = try parseCliArgs(&.{ "zbit", "config", "set", "tui.theme", "light" });
    try std.testing.expect(c_set == .config and c_set.config.action == .set);
    try std.testing.expectEqualStrings("tui.theme", c_set.config.key);
    try std.testing.expectEqualStrings("light", c_set.config.value);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "config", "explain", "model" })) == .config);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "config", "path" })) == .config);

    // 6. ext, rpc, doctor, provider, model
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext" })).ext.action == .list);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext", "inspect", "zig-017-style" })).ext.action == .inspect);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext", "reload" })).ext.action == .reload);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "rpc", "-C", "/tmp" })) == .rpc);
    const doc = try parseCliArgs(&.{ "zbit", "doctor", "--provider", "local", "--json" });
    try std.testing.expect(doc == .doctor and doc.doctor.json_mode and std.mem.eql(u8, doc.doctor.provider, "local"));

    const p_add = try parseCliArgs(&.{ "zbit", "provider", "add", "deepseek", "--base-url", "https://api.deepseek.com/v1", "--api-key", "sk-ds", "--default" });
    try std.testing.expect(p_add == .provider and p_add.provider.action == .add and p_add.provider.set_default);
    try std.testing.expectEqualStrings("deepseek", p_add.provider.id);

    const m_use = try parseCliArgs(&.{ "zbit", "model", "use", "local/openai/gpt-6.2-astra", "--effort", "high" });
    try std.testing.expect(m_use == .model and m_use.model.action == .use);
    try std.testing.expectEqualStrings("local/openai/gpt-6.2-astra", m_use.model.target);
    try std.testing.expectEqual(ext_mod.EffortLevel.high, m_use.model.effort.?);

    // 8. Retired legacy flat aliases removed -> treated as invalid flags/args/prompts as appropriate
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "run", "--tools", "bogus" }));
    try std.testing.expectError(error.UnknownSubcommand, parseCliArgs(&.{ "zbit", "session", "bogus" }));
    try std.testing.expectError(error.UnknownSubcommand, parseCliArgs(&.{ "zbit", "provider", "bogus" }));
    try std.testing.expectError(error.UnknownSubcommand, parseCliArgs(&.{ "zbit", "model", "bogus" }));
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "config", "set", "only_key" }));
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "model", "use" }));
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "provider", "add" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "run", "--not-a-flag" }));
}

test "config policy lock (exit 77) and doctor read-only" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(cfg_dir);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    // Locked key wal.fsync_mode -> exit 77 (policy_denied)
    try std.testing.expectEqual(
        serve_mod.ExitCode.policy_denied,
        try execConfigCmd(gpa, io, &env_map, .set, "wal.fsync_mode", "none", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "policy_denied") != null);

    // Normal key set + get + unset
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .set, "tui.theme", "light", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .unset, "tui.theme", "", false, &out_w.writer, &err_w.writer),
    );

    // Doctor strictly read-only: valid endpoint -> 0, invalid endpoint -> 2
    const demo_repo = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "demo_repo" });
    defer gpa.free(demo_repo);
    try std.Io.Dir.cwd().createDirPath(io, demo_repo);
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execDoctor(gpa, io, &env_map, "", "http://127.0.0.1:8083/v1", demo_repo, true, &out_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"inference_requests_sent\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"wal_health\":\"none\"") != null);
    try std.testing.expectEqual(
        serve_mod.ExitCode.cli_error,
        try execDoctor(gpa, io, &env_map, "", "ftp://invalid", demo_repo, true, &out_w.writer),
    );
}

test "main references all 10 architecture modules cleanly via modules namespace" {
    _ = modules.mem;
    _ = modules.store;
    _ = modules.net;
    _ = modules.llm;
    _ = modules.tools;
    _ = modules.ext;
    _ = modules.agent;
    _ = modules.serve;
    _ = modules.tui;
}

const CliModelsMock = struct {
    io: std.Io,
    server: std.Io.net.Server,
    payload: []const u8,
    saw_auth: bool = false,

    fn serveTask(self: *CliModelsMock) void {
        self.serve() catch {};
    }

    fn serve(self: *CliModelsMock) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        while (try r.interface.takeDelimiter('\n')) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) break;
            if (std.mem.indexOf(u8, line, "Bearer sk-cli-mock") != null) {
                self.saw_auth = true;
            }
        }
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        try w.interface.print(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ self.payload.len, self.payload },
        );
        try w.interface.flush();
    }
};

test "provider CLI flags, provider add/list/set/default/remove, and zbit model refresh/use" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. CLI parsing for --base-url, --api-key, --effort off, `zbit model refresh`, and `zbit provider`
    const inter = try parseCliArgs(&.{ "zbit", "--base-url", "https://api.example.com/v1", "--api-key", "sk-flag", "--effort", "off" });
    try std.testing.expect(inter == .interactive);
    try std.testing.expect(inter.interactive.endpoint_explicit);
    try std.testing.expectEqualStrings("https://api.example.com/v1", inter.interactive.endpoint);
    try std.testing.expectEqualStrings("sk-flag", inter.interactive.api_key);
    try std.testing.expectEqual(ext_mod.EffortLevel.off, inter.interactive.effort);

    const mod_cmd = try parseCliArgs(&.{ "zbit", "model", "refresh", "--provider", "local", "--json" });
    try std.testing.expect(mod_cmd == .model and mod_cmd.model.action == .refresh and mod_cmd.model.json_mode);
    try std.testing.expectEqualStrings("local", mod_cmd.model.provider);

    // 2. Config set/get provider.base_url + provider.api_key with strict redaction
    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "prov_cfg" });
    defer gpa.free(cfg_dir);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const mock_url = try gpa.print("http://127.0.0.1:{d}/v1", .{server.socket.address.getPort()});
    defer gpa.free(mock_url);

    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execProviderCmd(gpa, io, &env_map, .add, "local", mock_url, "sk-cli-mock", true, ".", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "sk-cli-mock") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), ext_mod.redacted_marker) != null);

    // Add a second provider without making it default
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execProviderCmd(gpa, io, &env_map, .add, "backup", "https://backup.example.com/v1", "sk-backup", false, ".", true, &out_w.writer, &err_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"active_provider\":\"local\"") != null);

    // OAuth planned rejection
    try std.testing.expectEqual(
        serve_mod.ExitCode.cli_error,
        try execConfigCmd(gpa, io, &env_map, .set, "provider.auth", "oauth", false, &out_w.writer, &err_w.writer),
    );

    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .get, "provider.api_key", "", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "sk-cli-mock") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), ext_mod.redacted_marker) != null);

    // 3. `zbit model refresh --provider local --json` reads saved provider and hits /v1/models
    const payload = "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-4o\",\"context_length\":128000,\"max_output_tokens\":16384,\"supports_vision\":true,\"supports_reasoning\":false}]}";
    var mock: CliModelsMock = .{ .io = io, .server = server, .payload = payload };
    var group: std.Io.Group = .init;
    try group.concurrent(io, CliModelsMock.serveTask, .{&mock});

    out_w.clearRetainingCapacity();
    const code = try execModelCmd(gpa, io, &env_map, .refresh, "", "local", null, ".", true, &out_w.writer, &err_w.writer);
    try group.await(io);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, code);
    try std.testing.expect(mock.saw_auth);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"id\":\"gpt-4o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"provider_id\":\"local\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"context_window\":128000") != null);

    // 4. `zbit model use backup/openai/gpt-6.2-astra` switches provider to `backup` and keeps slash model ID intact!
    out_w.clearRetainingCapacity();
    const use_code = try execModelCmd(gpa, io, &env_map, .use, "backup/openai/gpt-6.2-astra", "", .high, ".", true, &out_w.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, use_code);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"provider\":\"backup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"model\":\"openai/gpt-6.2-astra\"") != null);

    // 5. `zbit provider default local` & `zbit provider remove backup`
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execProviderCmd(gpa, io, &env_map, .default, "local", "", "", false, ".", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execProviderCmd(gpa, io, &env_map, .remove, "backup", "", "", false, ".", false, &out_w.writer, &err_w.writer),
    );
}

test "zbit config set preserves tui.theme across subsequent provider.base_url writes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "unified_cfg" });
    defer gpa.free(cfg_dir);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .set, "tui.theme", "light", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .set, "provider.base_url", "https://api.example.com/v1", false, &out_w.writer, &err_w.writer),
    );

    var ext = try loadRuntimeExt(gpa, io, &env_map, ".", .{});
    defer ext.deinit();
    try std.testing.expectEqual(ext_mod.TuiTheme.light, ext.config.tui_theme);
    try std.testing.expectEqualStrings("https://api.example.com/v1", ext.config.effectiveEndpoint());
}

test "zbit config default show, zbit model use, and zbit provider set/show integration" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_show = try parseCliArgs(&.{ "zbit", "config" });
    try std.testing.expect(cfg_show == .config and cfg_show.config.action == .show and !cfg_show.config.json_mode);

    const cfg_show_json = try parseCliArgs(&.{ "zbit", "config", "--json" });
    try std.testing.expect(cfg_show_json == .config and cfg_show_json.config.action == .show and cfg_show_json.config.json_mode);

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ux_cfg" });
    defer gpa.free(cfg_dir);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    const add_code = try execProviderCmd(
        gpa,
        io,
        &env_map,
        .add,
        "local",
        "http://127.0.0.1:9/v1",
        "sk-test-secret",
        true,
        ".",
        false,
        &out_w.writer,
        &err_w.writer,
    );
    try std.testing.expectEqual(serve_mod.ExitCode.ok, add_code);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "sk-test-secret") == null);

    out_w.clearRetainingCapacity();
    const use_code = try execModelCmd(gpa, io, &env_map, .use, "model-beta", "local", .high, ".", false, &out_w.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, use_code);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "model-beta") != null);

    out_w.clearRetainingCapacity();
    const show_code = try execConfigCmd(gpa, io, &env_map, .show, "", "", false, &out_w.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, show_code);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "Provider") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "Model") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "Appearance") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "Safety") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "model-beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "http://127.0.0.1:9/v1") != null);

    // Canonical permission modes accepted; retired aliases rejected
    const pm_full = try parseCliArgs(&.{ "zbit", "--permission-mode", "full-access" });
    try std.testing.expectEqual(ext_mod.PermissionMode.full_access, pm_full.interactive.permission_mode);
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "--permission-mode", "accept-edits" }));
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "--permission-mode", "accept_edits" }));
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "--permission-mode", "plan" }));
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "--permission-mode", "full" }));
}

fn parseUpdateArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .update };
    var check_only = false;
    var force = false;
    var yes = false;
    var target_version: []const u8 = "";
    var repo: []const u8 = "";
    var json_mode = false;
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "-y") or std.mem.eql(u8, a, "--yes")) {
            yes = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--repo")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            repo = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target_version.len == 0) {
            target_version = a;
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .update = .{
        .check_only = check_only,
        .force = force,
        .yes = yes,
        .target_version = target_version,
        .repo = repo,
        .json_mode = json_mode,
    } };
}

const SemVer = struct {
    major: u64 = 0,
    minor: u64 = 0,
    patch: u64 = 0,
    has_prerelease: bool = false,
};

fn parseSemver(raw: []const u8) ?SemVer {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) s = s[1..];
    if (s.len == 0) return null;

    var has_pre = false;
    if (std.mem.indexOfScalar(u8, s, '+')) |plus_idx| {
        s = s[0..plus_idx];
    }
    if (std.mem.indexOfScalar(u8, s, '-')) |dash_idx| {
        has_pre = true;
        s = s[0..dash_idx];
    }

    var it = std.mem.splitScalar(u8, s, '.');
    const p0 = it.next() orelse return null;
    if (p0.len == 0) return null;
    const major = std.fmt.parseInt(u64, p0, 10) catch return null;
    const minor = if (it.next()) |p1| (std.fmt.parseInt(u64, p1, 10) catch return null) else 0;
    const patch = if (it.next()) |p2| (std.fmt.parseInt(u64, p2, 10) catch return null) else 0;
    return .{
        .major = major,
        .minor = minor,
        .patch = patch,
        .has_prerelease = has_pre,
    };
}

fn compareSemver(a_raw: []const u8, b_raw: []const u8) std.math.Order {
    const a = parseSemver(a_raw) orelse return .lt;
    const b = parseSemver(b_raw) orelse return .gt;
    if (a.major != b.major) return std.math.order(a.major, b.major);
    if (a.minor != b.minor) return std.math.order(a.minor, b.minor);
    if (a.patch != b.patch) return std.math.order(a.patch, b.patch);
    if (a.has_prerelease == b.has_prerelease) return .eq;
    return if (a.has_prerelease) .lt else .gt;
}

fn hostReleaseTriple() ?[]const u8 {
    return switch (builtin.os.tag) {
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => "linux-x86_64",
            .aarch64 => "linux-aarch64",
            else => null,
        },
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "macos-aarch64",
            .x86_64 => "macos-x86_64",
            else => null,
        },
        else => null,
    };
}

const ReleaseInfo = struct {
    tag_name: []u8,
    asset_api_url: ?[]u8 = null,
    asset_browser_url: ?[]u8 = null,
    asset_size: u64 = 0,
    checksums_api_url: ?[]u8 = null,
    checksums_browser_url: ?[]u8 = null,
    body: ?[]u8 = null,
    available_assets: ?[]u8 = null,

    fn deinit(self: *ReleaseInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.tag_name);
        if (self.asset_api_url) |s| gpa.free(s);
        if (self.asset_browser_url) |s| gpa.free(s);
        if (self.checksums_api_url) |s| gpa.free(s);
        if (self.checksums_browser_url) |s| gpa.free(s);
        if (self.body) |s| gpa.free(s);
        if (self.available_assets) |s| gpa.free(s);
    }
};

fn parseReleaseMetadataJson(gpa: std.mem.Allocator, raw_json: []const u8, expected_asset_name: []const u8) !ReleaseInfo {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReleaseMetadata;

    const root = parsed.value.object;
    const tag_val = root.get("tag_name") orelse return error.MissingTagName;
    if (tag_val != .string or tag_val.string.len == 0) return error.MissingTagName;

    var info: ReleaseInfo = .{
        .tag_name = try gpa.dupe(u8, tag_val.string),
    };
    errdefer info.deinit(gpa);

    if (root.get("body")) |bv| if (bv == .string) {
        const trimmed_body = std.mem.trim(u8, bv.string, " \t\r\n");
        if (trimmed_body.len > 0) {
            const capped = trimmed_body[0..@min(trimmed_body.len, 4096)];
            info.body = try gpa.dupe(u8, capped);
        }
    };

    var names_buf: std.ArrayList(u8) = .empty;
    errdefer names_buf.deinit(gpa);

    if (root.get("assets")) |av| if (av == .array) {
        for (av.array.items) |item| {
            if (item != .object) continue;
            const obj = item.object;
            const name_v = obj.get("name") orelse continue;
            if (name_v != .string) continue;
            if (name_v.string.len > 0) {
                if (names_buf.items.len > 0) try names_buf.appendSlice(gpa, ", ");
                try names_buf.appendSlice(gpa, name_v.string);
            }
            const api_url = if (obj.get("url")) |uv| if (uv == .string and uv.string.len > 0) uv.string else null else null;
            const dl_url = if (obj.get("browser_download_url")) |bv| if (bv == .string and bv.string.len > 0) bv.string else null else null;

            if (expected_asset_name.len > 0 and std.mem.eql(u8, name_v.string, expected_asset_name)) {
                if (api_url) |u| info.asset_api_url = try gpa.dupe(u8, u);
                if (dl_url) |u| info.asset_browser_url = try gpa.dupe(u8, u);
                if (obj.get("size")) |sv| if (sv == .integer and sv.integer >= 0) {
                    info.asset_size = @intCast(sv.integer);
                };
            } else if (std.mem.eql(u8, name_v.string, "SHA256SUMS.txt") or std.mem.eql(u8, name_v.string, "SHA256SUMS")) {
                const prefer_replace = std.mem.eql(u8, name_v.string, "SHA256SUMS.txt") or
                    (info.checksums_api_url == null and info.checksums_browser_url == null);
                if (prefer_replace) {
                    const new_api = if (api_url) |u| try gpa.dupe(u8, u) else null;
                    errdefer if (new_api) |u| gpa.free(u);
                    const new_dl = if (dl_url) |u| try gpa.dupe(u8, u) else null;
                    if (info.checksums_api_url) |old| gpa.free(old);
                    if (info.checksums_browser_url) |old| gpa.free(old);
                    info.checksums_api_url = new_api;
                    info.checksums_browser_url = new_dl;
                }
            }
        }
    };

    if (names_buf.items.len > 0) {
        info.available_assets = try names_buf.toOwnedSlice(gpa);
    } else {
        names_buf.deinit(gpa);
    }

    return info;
}

fn formatBytesHuman(buf: []u8, bytes: u64) []const u8 {
    if (bytes == 0) return "unknown size";
    if (bytes >= 1024 * 1024) {
        const tenths = (bytes * 10 + 524288) / 1048576;
        return std.fmt.bufPrint(buf, "{d}.{d} MiB", .{ tenths / 10, tenths % 10 }) catch "unknown size";
    }
    if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d} KiB", .{(bytes + 512) / 1024}) catch "unknown size";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "unknown size";
}

fn parseConfirmAnswer(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return true;
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

const CurlBodyAndCode = struct {
    body: []const u8,
    http_code: ?u16,
};

fn splitCurlBodyAndHttpCode(raw: []const u8) CurlBodyAndCode {
    const trimmed_end = std.mem.trimEnd(u8, raw, "\r\n");
    if (trimmed_end.len < 3) return .{ .body = raw, .http_code = null };
    const code_slice = trimmed_end[trimmed_end.len - 3 ..];
    for (code_slice) |ch| {
        if (!std.ascii.isDigit(ch)) return .{ .body = raw, .http_code = null };
    }
    const parsed_code = std.fmt.parseInt(u16, code_slice, 10) catch return .{ .body = raw, .http_code = null };
    if (parsed_code < 100 or parsed_code > 599) return .{ .body = raw, .http_code = null };
    if (trimmed_end.len == 3) return .{ .body = "", .http_code = parsed_code };
    const before = trimmed_end[0 .. trimmed_end.len - 3];
    if (before[before.len - 1] == '\n') {
        const body_slice = std.mem.trimEnd(u8, before[0 .. before.len - 1], "\r");
        return .{ .body = body_slice, .http_code = parsed_code };
    }
    return .{ .body = raw, .http_code = null };
}

fn extractExpectedSha256(checksums_raw: []const u8, asset_name: []const u8) ?[64]u8 {
    var lines = std.mem.tokenizeAny(u8, checksums_raw, "\r\n");
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t");
        if (line.len < 66) continue;
        var sp_opt: ?usize = null;
        for (line, 0..) |ch, idx| {
            if (ch == ' ' or ch == '\t') {
                sp_opt = idx;
                break;
            }
        }
        const sp = sp_opt orelse continue;
        if (sp != 64) continue;
        const hash_slice = line[0..64];
        var valid_hex = true;
        for (hash_slice) |ch| {
            if (!std.ascii.isHex(ch)) {
                valid_hex = false;
                break;
            }
        }
        if (!valid_hex) continue;

        var fname = std.mem.trim(u8, line[sp + 1 ..], " \t");
        if (fname.len > 0 and fname[0] == '*') fname = fname[1..];
        if (std.mem.startsWith(u8, fname, "./")) fname = fname[2..];
        if (std.mem.eql(u8, fname, asset_name) or std.mem.eql(u8, std.fs.path.basename(fname), asset_name)) {
            var out: [64]u8 = undefined;
            for (hash_slice, 0..) |ch, i| {
                out[i] = std.ascii.toLower(ch);
            }
            return out;
        }
    }
    return null;
}

fn computeFileSha256Hex(io: std.Io, file_path: []const u8) ![64]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const AuthTokenResult = struct {
    token: ?[]u8,
    source: []const u8,
};

fn resolveGitHubAuthTokenWithSource(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) AuthTokenResult {
    for ([_][]const u8{ "GITHUB_TOKEN", "GH_TOKEN" }) |env_k| {
        if (env_map.get(env_k)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                if (gpa.dupe(u8, trimmed)) |tok| {
                    return .{ .token = tok, .source = env_k };
                } else |_| {}
            }
        }
    }
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "gh", "auth", "token" },
        .environ_map = env_map,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
    }) catch return .{ .token = null, .source = "none" };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len > 0) {
                if (gpa.dupe(u8, trimmed)) |tok| {
                    return .{ .token = tok, .source = "gh auth token" };
                } else |_| {}
            }
        },
        else => {},
    }
    return .{ .token = null, .source = "none" };
}

fn writeCurlAuthConfig(io: std.Io, gpa: std.mem.Allocator, tmp_dir: []const u8, token: []const u8) ![]u8 {
    const cfg_path = try std.fs.path.join(gpa, &.{ tmp_dir, "curl.cfg" });
    errdefer gpa.free(cfg_path);

    var clean_tok: std.ArrayList(u8) = .empty;
    defer clean_tok.deinit(gpa);
    for (token) |b| {
        if (b == '\r' or b == '\n' or b == '"') continue;
        try clean_tok.append(gpa, b);
    }

    const line = try gpa.print("header = \"Authorization: Bearer {s}\"\n", .{clean_tok.items});
    defer {
        @memset(line, 0);
        gpa.free(line);
    }

    const file = try std.Io.Dir.cwd().createFile(io, cfg_path, .{});
    defer file.close(io);
    _ = std.posix.system.fchmod(file.handle, 0o600);
    try file.writeStreamingAll(io, line);
    return cfg_path;
}

const CurlFetchResult = struct {
    stdout_body: []u8,
    http_code: ?u16,
    stderr_text: []u8,
    exit_code: u8,

    fn deinit(self: *CurlFetchResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout_body);
        gpa.free(self.stderr_text);
    }
};

fn curlFetchWithStatus(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    url: []const u8,
    accept_header: []const u8,
    curl_cfg: ?[]const u8,
    timeout_sec: []const u8,
) !CurlFetchResult {
    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(gpa);
    const accept_val = try gpa.print("Accept: {s}", .{accept_header});
    defer gpa.free(accept_val);

    try argv_list.appendSlice(gpa, &.{
        "curl",
        "-sSL",
        "--max-time",
        timeout_sec,
        "-H",
        accept_val,
        "-H",
        "X-GitHub-Api-Version: 2022-11-28",
        "-H",
        "User-Agent: zbit-updater",
        "-w",
        "\n%{http_code}",
    });
    if (curl_cfg) |cfg| {
        try argv_list.appendSlice(gpa, &.{ "-K", cfg });
    }
    try argv_list.append(gpa, url);

    const res = try std.process.run(gpa, io, .{
        .argv = argv_list.items,
        .environ_map = env_map,
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    errdefer gpa.free(res.stdout);
    errdefer gpa.free(res.stderr);

    const exit_code: u8 = switch (res.term) {
        .exited => |code| code,
        else => 255,
    };
    const split = splitCurlBodyAndHttpCode(res.stdout);
    const body_owned = try gpa.dupe(u8, split.body);
    gpa.free(res.stdout);
    return .{
        .stdout_body = body_owned,
        .http_code = split.http_code,
        .stderr_text = res.stderr,
        .exit_code = exit_code,
    };
}

const CurlDownloadResult = struct {
    ok: bool,
    exit_code: u8,
    stderr_text: ?[]u8 = null,

    fn deinit(self: *CurlDownloadResult, gpa: std.mem.Allocator) void {
        if (self.stderr_text) |s| gpa.free(s);
    }
};

fn curlDownloadFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    url: []const u8,
    accept_header: []const u8,
    curl_cfg: ?[]const u8,
    out_path: []const u8,
    show_progress: bool,
    max_bytes_opt: ?u64,
) !CurlDownloadResult {
    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(gpa);
    const accept_val = try gpa.print("Accept: {s}", .{accept_header});
    defer gpa.free(accept_val);
    const max_sz_str_opt: ?[]u8 = if (max_bytes_opt) |mb| try gpa.print("{d}", .{mb}) else null;
    defer if (max_sz_str_opt) |s| gpa.free(s);

    try argv_list.appendSlice(gpa, &.{
        "curl",
        if (show_progress) "-fL" else "-fsSL",
    });
    if (show_progress) {
        try argv_list.append(gpa, "-#");
    }
    try argv_list.appendSlice(gpa, &.{
        "--max-time",
        "180",
    });
    if (max_sz_str_opt) |ms| {
        try argv_list.appendSlice(gpa, &.{ "--max-filesize", ms });
    }
    try argv_list.appendSlice(gpa, &.{
        "-H",
        accept_val,
        "-H",
        "X-GitHub-Api-Version: 2022-11-28",
        "-H",
        "User-Agent: zbit-updater",
    });
    if (curl_cfg) |cfg| {
        try argv_list.appendSlice(gpa, &.{ "-K", cfg });
    }
    try argv_list.appendSlice(gpa, &.{ "-o", out_path, url });

    if (show_progress) {
        var child = try std.process.spawn(io, .{
            .argv = argv_list.items,
            .environ_map = env_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        });
        const term = try child.wait(io);
        var exit_code: u8 = switch (term) {
            .exited => |c| c,
            else => 255,
        };
        if (exit_code == 0) if (max_bytes_opt) |mb| {
            if (statFileSize(io, out_path) > mb) {
                std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
                exit_code = 63;
            }
        };
        return .{ .ok = (exit_code == 0), .exit_code = exit_code, .stderr_text = null };
    }

    const res = try std.process.run(gpa, io, .{
        .argv = argv_list.items,
        .environ_map = env_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    gpa.free(res.stdout);
    var exit_code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    if (exit_code == 0) if (max_bytes_opt) |mb| {
        if (statFileSize(io, out_path) > mb) {
            std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
            exit_code = 63;
        }
    };
    return .{
        .ok = (exit_code == 0),
        .exit_code = exit_code,
        .stderr_text = if (res.stderr.len > 0) res.stderr else blk: {
            gpa.free(res.stderr);
            break :blk null;
        },
    };
}

fn spinnerTask(io: std.Io, stop_flag: *std.atomic.Value(bool), use_color: bool, label: []const u8) void {
    const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const stderr_file = std.Io.File.stderr();
    var idx: usize = 0;
    while (!stop_flag.load(.acquire)) : (idx +%= 1) {
        const elapsed_ms: u64 = @intCast(@max(0, @divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds - start_ns, 1_000_000)));
        const tenths = elapsed_ms / 100;
        var buf: [256]u8 = undefined;
        const line = if (use_color)
            std.fmt.bufPrint(&buf, "\r\x1b[2K      \x1b[36m{s}\x1b[0m {s} \x1b[2m({d}.{d}s)\x1b[0m", .{
                frames[idx % frames.len], label, tenths / 10, tenths % 10,
            }) catch ""
        else
            std.fmt.bufPrint(&buf, "\r\x1b[2K      {s} {s} ({d}.{d}s)", .{
                frames[idx % frames.len], label, tenths / 10, tenths % 10,
            }) catch "";
        if (line.len > 0) stderr_file.writeStreamingAll(io, line) catch {};
        io.sleep(.fromMilliseconds(80), .awake) catch return;
    }
}

const SpinnerGuard = struct {
    io: std.Io,
    is_tty: bool,
    use_color: bool,
    label: []const u8,
    active: bool = false,
    stop_flag: std.atomic.Value(bool) = .init(false),
    group: std.Io.Group = .init,

    fn init(io: std.Io, is_tty: bool, use_color: bool, label: []const u8) SpinnerGuard {
        return .{
            .io = io,
            .is_tty = is_tty,
            .use_color = use_color,
            .label = label,
        };
    }

    fn start(self: *SpinnerGuard) void {
        if (!self.is_tty or self.active) return;
        self.stop_flag.store(false, .release);
        self.group.concurrent(self.io, spinnerTask, .{ self.io, &self.stop_flag, self.use_color, self.label }) catch return;
        self.active = true;
    }

    fn stop(self: *SpinnerGuard) void {
        if (!self.active) return;
        self.stop_flag.store(true, .release);
        self.group.await(self.io) catch {};
        self.active = false;
        std.Io.File.stderr().writeStreamingAll(self.io, "\r\x1b[2K") catch {};
    }
};

const UpdateUi = struct {
    err_out: *std.Io.Writer,
    enabled: bool,
    is_tty: bool,
    use_color: bool,

    fn init(io: std.Io, env_map: *std.process.Environ.Map, err_out: *std.Io.Writer, json_mode: bool) UpdateUi {
        if (json_mode) {
            return .{ .err_out = err_out, .enabled = false, .is_tty = false, .use_color = false };
        }
        const is_tty = std.Io.File.stderr().isTty(io) catch false;
        const no_color = env_map.get("NO_COLOR") != null;
        return .{
            .err_out = err_out,
            .enabled = true,
            .is_tty = is_tty,
            .use_color = is_tty and !no_color,
        };
    }

    fn bold(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[1m" else "";
    }
    fn dim(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[2m" else "";
    }
    fn green(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[32m" else "";
    }
    fn yellow(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[33m" else "";
    }
    fn red(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[31m" else "";
    }
    fn reset(self: UpdateUi) []const u8 {
        return if (self.use_color) "\x1b[0m" else "";
    }

    fn header(self: UpdateUi, repo: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("{s}zbit updater{s} {s}({s}){s}\n", .{
            self.bold(), self.reset(), self.dim(), repo, self.reset(),
        }) catch {};
        self.err_out.flush() catch {};
    }

    fn step(self: UpdateUi, cur: u8, total: u8, title: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("{s}[{d}/{d}]{s} {s}\n", .{
            self.bold(), cur, total, self.reset(), title,
        }) catch {};
        self.err_out.flush() catch {};
    }

    fn info(self: UpdateUi, msg: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("      {s}{s}{s}\n", .{ self.dim(), msg, self.reset() }) catch {};
        self.err_out.flush() catch {};
    }

    fn kvLine(self: UpdateUi, label: []const u8, value: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("      {s}{s}:{s} {s}\n", .{ self.dim(), label, self.reset(), value }) catch {};
        self.err_out.flush() catch {};
    }

    fn ok(self: UpdateUi, msg: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("      {s}✓{s} {s}\n", .{ self.green(), self.reset(), msg }) catch {};
        self.err_out.flush() catch {};
    }

    fn warn(self: UpdateUi, msg: []const u8) void {
        if (!self.enabled) return;
        self.err_out.print("      {s}!{s} {s}\n", .{ self.yellow(), self.reset(), msg }) catch {};
        self.err_out.flush() catch {};
    }

    fn notesPreview(self: UpdateUi, body: []const u8) void {
        if (!self.enabled) return;
        var lines = std.mem.tokenizeAny(u8, body, "\r\n");
        var shown: usize = 0;
        var header_printed = false;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0) continue;
            if (!header_printed) {
                self.err_out.print("      {s}Notes:{s}\n", .{ self.dim(), self.reset() }) catch {};
                header_printed = true;
            }
            if (shown >= 5) {
                self.err_out.print("        {s}...{s}\n", .{ self.dim(), self.reset() }) catch {};
                break;
            }
            const capped = line[0..@min(line.len, 100)];
            const ell: []const u8 = if (line.len > 100) "..." else "";
            self.err_out.print("        {s}{s}{s}{s}\n", .{ self.dim(), capped, ell, self.reset() }) catch {};
            shown += 1;
        }
        self.err_out.flush() catch {};
    }

    fn fail(self: UpdateUi, headline: []const u8, hint: []const u8, detail: []const u8) void {
        if (!self.enabled) {
            self.err_out.print("zbit update: {s}\n", .{headline}) catch {};
            self.err_out.flush() catch {};
            return;
        }
        self.err_out.print("\n{s}✗ {s}{s}\n", .{ self.red(), headline, self.reset() }) catch {};
        const d_trim = std.mem.trim(u8, detail, " \t\r\n");
        if (d_trim.len > 0) {
            self.err_out.print("{s}Details:{s}\n", .{ self.dim(), self.reset() }) catch {};
            var it = std.mem.tokenizeAny(u8, d_trim, "\r\n");
            var count: usize = 0;
            while (it.next()) |raw| {
                const ln = std.mem.trim(u8, raw, " \t");
                if (ln.len == 0) continue;
                const capped = ln[0..@min(ln.len, 160)];
                self.err_out.print("  {s}\n", .{capped}) catch {};
                count += 1;
                if (count >= 4) break;
            }
        }
        if (hint.len > 0) {
            self.err_out.print("{s}Hint:{s} {s}\n", .{ self.yellow(), self.reset(), hint }) catch {};
        }
        self.err_out.flush() catch {};
    }
};

fn statFileSize(io: std.Io, path: []const u8) u64 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer f.close(io);
    const st = f.stat(io) catch return 0;
    return st.size;
}

fn isValidRepoSlug(repo: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, repo, '/') orelse return false;
    if (slash == 0 or slash + 1 >= repo.len) return false;
    if (std.mem.indexOfScalarPos(u8, repo, slash + 1, '/') != null) return false;
    for (repo) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.') continue;
        return false;
    }
    return true;
}

fn installBinaryAtomic(io: std.Io, src_bin_path: []const u8, dst_bin_path: []const u8) !void {
    const parent = std.fs.path.dirname(dst_bin_path) orelse ".";
    const base_name = std.fs.path.basename(dst_bin_path);
    var dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);

    const src_file = try std.Io.Dir.cwd().openFile(io, src_bin_path, .{});
    defer src_file.close(io);

    var atomic = try dir.createFileAtomic(io, base_name, .{
        .make_path = false,
        .replace = true,
    });
    defer atomic.deinit(io);

    _ = std.posix.system.fchmod(atomic.file.handle, 0o755);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = src_file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try atomic.file.writeStreamingAll(io, buf[0..n]);
    }
    try atomic.file.sync(io);
    try atomic.replace(io);
    _ = std.posix.system.fsync(dir.handle);
}

fn execUpdateCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    check_only: bool,
    force: bool,
    yes: bool,
    target_version: []const u8,
    repo_override: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const ui = UpdateUi.init(io, env_map, err_out, json_mode);
    const total_steps: u8 = if (check_only) 2 else 5;

    const triple = hostReleaseTriple() orelse {
        ui.fail(
            "Unsupported OS or architecture for prebuilt binary updates.",
            "Install from source with `zig build -Doptimize=ReleaseFast` or `install.sh --from-source`.",
            "",
        );
        return serve_mod.ExitCode.runtime_error;
    };

    const repo_raw: []const u8 = if (repo_override.len > 0)
        repo_override
    else if (env_map.get("ZBIT_REPO")) |er|
        if (er.len > 0) er else DEFAULT_UPDATE_REPO
    else
        DEFAULT_UPDATE_REPO;
    if (!isValidRepoSlug(repo_raw)) {
        const msg = try gpa.print("invalid repository '{s}' (expected OWNER/REPO)", .{repo_raw});
        defer gpa.free(msg);
        ui.fail(msg, "Pass --repo OWNER/REPO, e.g. --repo lll1412/zbit.", "");
        return serve_mod.ExitCode.cli_error;
    }

    ui.header(repo_raw);
    ui.step(1, total_steps, "Detecting platform & authentication");

    const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const pid = std.posix.system.getpid();
    const tmp_dir = try gpa.print("/tmp/zbit-update-{d}-{d}", .{ pid, @as(u64, @intCast(@max(0, now_ns))) });
    defer gpa.free(tmp_dir);
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    if (std.Io.Dir.cwd().openDir(io, tmp_dir, .{})) |td| {
        _ = std.posix.system.fchmod(td.handle, 0o700);
        td.close(io);
    } else |_| {}
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    const auth = blk: {
        var sp = SpinnerGuard.init(io, ui.is_tty, ui.use_color, "Checking GitHub credentials...");
        sp.start();
        defer sp.stop();
        break :blk resolveGitHubAuthTokenWithSource(gpa, io, env_map);
    };
    defer if (auth.token) |t| {
        @memset(t, 0);
        gpa.free(t);
    };

    {
        const summary = try gpa.print("Target: {s} · Current: v{s} · Auth: {s}", .{ triple, ZBIT_VERSION, auth.source });
        defer gpa.free(summary);
        ui.info(summary);
    }

    var curl_cfg_opt: ?[]u8 = null;
    defer if (curl_cfg_opt) |p| gpa.free(p);
    if (auth.token) |tok| {
        curl_cfg_opt = try writeCurlAuthConfig(io, gpa, tmp_dir, tok);
    }

    const req_label: []const u8 = if (target_version.len > 0) target_version else "latest";
    {
        const s2 = try gpa.print("Fetching release metadata ({s})", .{req_label});
        defer gpa.free(s2);
        ui.step(2, total_steps, s2);
    }

    const api_url = if (target_version.len > 0) blk: {
        const has_v = (target_version[0] == 'v' or target_version[0] == 'V');
        break :blk if (has_v)
            try gpa.print("https://api.github.com/repos/{s}/releases/tags/{s}", .{ repo_raw, target_version })
        else
            try gpa.print("https://api.github.com/repos/{s}/releases/tags/v{s}", .{ repo_raw, target_version });
    } else try gpa.print("https://api.github.com/repos/{s}/releases/latest", .{repo_raw});
    defer gpa.free(api_url);

    var meta_res = blk: {
        var sp = SpinnerGuard.init(io, ui.is_tty, ui.use_color, "Connecting to api.github.com...");
        sp.start();
        defer sp.stop();
        break :blk curlFetchWithStatus(gpa, io, env_map, api_url, "application/vnd.github+json", curl_cfg_opt, "30") catch |err| {
            const msg = try gpa.print("Failed to launch curl for {s} ({s}).", .{ api_url, @errorName(err) });
            defer gpa.free(msg);
            ui.fail(msg, "Ensure `curl` is installed and check network/proxy settings.", "");
            return serve_mod.ExitCode.runtime_error;
        };
    };
    defer meta_res.deinit(gpa);

    if (meta_res.exit_code != 0) {
        const msg = try gpa.print("Could not reach GitHub API ({s}, curl exit {d}).", .{ api_url, meta_res.exit_code });
        defer gpa.free(msg);
        ui.fail(msg, "Check your network connection or proxy settings (HTTPS_PROXY / https_proxy).", meta_res.stderr_text);
        return serve_mod.ExitCode.runtime_error;
    }

    const http_code = meta_res.http_code orelse 0;
    if (http_code != 200) {
        if (http_code == 404) {
            const msg = if (auth.token == null)
                try gpa.print("Release not found or repository '{s}' is private (HTTP 404).", .{repo_raw})
            else
                try gpa.print("Release '{s}' not found in '{s}' (HTTP 404).", .{ req_label, repo_raw });
            defer gpa.free(msg);
            const hint = if (auth.token == null)
                "Verify the tag name, or run `gh auth login` / set GITHUB_TOKEN for private repos."
            else
                "Verify the repository slug and release tag (`zbit update v0.5.0`).";
            ui.fail(msg, hint, meta_res.stdout_body);
        } else if (http_code == 401 or http_code == 403) {
            const msg = try gpa.print("GitHub API access denied (HTTP {d}).", .{http_code});
            defer gpa.free(msg);
            ui.fail(msg, "Refresh your token (`gh auth refresh` / GITHUB_TOKEN) or wait if unauthenticated rate-limited.", meta_res.stdout_body);
        } else {
            const msg = try gpa.print("GitHub API returned unexpected HTTP {d} for {s}.", .{ http_code, api_url });
            defer gpa.free(msg);
            ui.fail(msg, "Retry shortly or check GitHub service status.", meta_res.stdout_body);
        }
        return serve_mod.ExitCode.runtime_error;
    }

    // First pass: extract tag_name, then build exact asset filename `zbit-<tag>-<triple>.tar.gz`
    var tag_probe = parseReleaseMetadataJson(gpa, meta_res.stdout_body, "") catch {
        ui.fail("Invalid release metadata from GitHub API.", "Ensure the repository has a published GitHub Release.", meta_res.stdout_body);
        return serve_mod.ExitCode.runtime_error;
    };
    const tag_owned = try gpa.dupe(u8, tag_probe.tag_name);
    tag_probe.deinit(gpa);
    defer gpa.free(tag_owned);

    const asset_name = try gpa.print("zbit-{s}-{s}.tar.gz", .{ tag_owned, triple });
    defer gpa.free(asset_name);

    var info = parseReleaseMetadataJson(gpa, meta_res.stdout_body, asset_name) catch {
        ui.fail("Failed to parse release assets from GitHub API response.", "Retry shortly or check release packaging.", "");
        return serve_mod.ExitCode.runtime_error;
    };
    defer info.deinit(gpa);

    var size_buf: [32]u8 = undefined;
    const size_str = formatBytesHuman(&size_buf, info.asset_size);
    {
        const resolved = try gpa.print("Resolved {s} ({s}, {s})", .{ info.tag_name, asset_name, size_str });
        defer gpa.free(resolved);
        ui.ok(resolved);
    }

    const ver_cmp = compareSemver(info.tag_name, ZBIT_VERSION);
    const has_newer = (ver_cmp == .gt);

    if (check_only) {
        if (json_mode) {
            try out.writeAll("{\"current\":");
            try std.json.Stringify.encodeJsonString(ZBIT_VERSION, .{}, out);
            try out.writeAll(",\"latest\":");
            try std.json.Stringify.encodeJsonString(info.tag_name, .{}, out);
            try out.print(",\"update_available\":{},\"repo\":", .{has_newer});
            try std.json.Stringify.encodeJsonString(repo_raw, .{}, out);
            try out.writeAll("}\n");
        } else if (has_newer) {
            try out.print("update available: {s} -> {s}\n", .{ ZBIT_VERSION, info.tag_name });
            if (info.body) |body| ui.notesPreview(body);
            ui.info("Run `zbit update` to download and install.");
        } else {
            try out.print("zbit is up to date (current={s}, latest={s})\n", .{ ZBIT_VERSION, info.tag_name });
        }
        return serve_mod.ExitCode.ok;
    }

    if (!force and target_version.len == 0 and !has_newer) {
        if (json_mode) {
            try out.writeAll("{\"updated\":false,\"current\":");
            try std.json.Stringify.encodeJsonString(ZBIT_VERSION, .{}, out);
            try out.writeAll(",\"latest\":");
            try std.json.Stringify.encodeJsonString(info.tag_name, .{}, out);
            try out.writeAll(",\"repo\":");
            try std.json.Stringify.encodeJsonString(repo_raw, .{}, out);
            try out.writeAll("}\n");
        } else {
            const up_msg = try gpa.print("zbit is already up to date ({s})", .{info.tag_name});
            defer gpa.free(up_msg);
            ui.ok(up_msg);
            ui.info("Pass --force to reinstall or specify a tag (e.g. `zbit update v0.5.0`).");
            try out.print("zbit is already up to date ({s})\n", .{info.tag_name});
        }
        return serve_mod.ExitCode.ok;
    }

    const asset_url = info.asset_api_url orelse info.asset_browser_url orelse {
        const msg = try gpa.print("Release {s} has no asset '{s}'.", .{ info.tag_name, asset_name });
        defer gpa.free(msg);
        const hint = if (info.available_assets) |avail|
            try gpa.print("Available assets: {s}. Try building from source.", .{avail})
        else
            try gpa.dupe(u8, "No release assets attached. Try building from source.");
        defer gpa.free(hint);
        ui.fail(msg, hint, "");
        return serve_mod.ExitCode.runtime_error;
    };
    const asset_accept: []const u8 = if (info.asset_api_url != null) "application/octet-stream" else "*/*";

    const self_exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe);

    const stdin_is_tty = std.Io.File.stdin().isTty(io) catch false;
    if (!json_mode and !yes and !force and stdin_is_tty and ui.is_tty) {
        const action_label: []const u8 = switch (ver_cmp) {
            .gt => "upgrade",
            .lt => "downgrade",
            .eq => "reinstall",
        };
        const plan_str = try gpa.print("v{s} -> {s} ({s})", .{ ZBIT_VERSION, info.tag_name, action_label });
        defer gpa.free(plan_str);
        const asset_desc = try gpa.print("{s} ({s})", .{ asset_name, size_str });
        defer gpa.free(asset_desc);
        ui.kvLine("Plan", plan_str);
        ui.kvLine("Asset", asset_desc);
        ui.kvLine("Install", self_exe);
        if (info.body) |body| ui.notesPreview(body);

        err_out.print("      {s}Proceed with update? [Y/n] {s}", .{ ui.bold(), ui.reset() }) catch {};
        err_out.flush() catch {};
        var confirm_buf: [64]u8 = undefined;
        const ans_opt = readInteractiveLine(io, &confirm_buf);
        if (ans_opt == null or !parseConfirmAnswer(ans_opt.?)) {
            ui.warn("Update cancelled.");
            return serve_mod.ExitCode.ok;
        }
    }

    {
        const s3 = try gpa.print("Downloading {s} ({s})", .{ asset_name, size_str });
        defer gpa.free(s3);
        ui.step(3, total_steps, s3);
    }

    const archive_path = try std.fs.path.join(gpa, &.{ tmp_dir, asset_name });
    defer gpa.free(archive_path);
    const show_dl_progress = (!json_mode and ui.is_tty);
    var dl_res = curlDownloadFile(gpa, io, env_map, asset_url, asset_accept, curl_cfg_opt, archive_path, show_dl_progress, null) catch |err| {
        const msg = try gpa.print("Failed to invoke curl downloading '{s}' ({s}).", .{ asset_name, @errorName(err) });
        defer gpa.free(msg);
        ui.fail(msg, "Check your network connection or proxy settings and retry.", "");
        return serve_mod.ExitCode.runtime_error;
    };
    defer dl_res.deinit(gpa);
    if (!dl_res.ok) {
        const msg = try gpa.print("Failed to download '{s}' (curl exit {d}).", .{ asset_name, dl_res.exit_code });
        defer gpa.free(msg);
        ui.fail(msg, "Check your network connection, proxy, or GitHub token permissions and retry.", dl_res.stderr_text orelse "");
        return serve_mod.ExitCode.runtime_error;
    }

    {
        var dl_size_buf: [32]u8 = undefined;
        const actual_sz = statFileSize(io, archive_path);
        const dl_ok = try gpa.print("Downloaded {s}", .{formatBytesHuman(&dl_size_buf, actual_sz)});
        defer gpa.free(dl_ok);
        ui.ok(dl_ok);
    }

    ui.step(4, total_steps, "Verifying SHA-256 checksum");
    const sums_url_opt = info.checksums_api_url orelse info.checksums_browser_url;
    if (sums_url_opt) |sums_url| {
        const sums_accept: []const u8 = if (info.checksums_api_url != null) "application/octet-stream" else "*/*";
        var sums_res = blk: {
            var sp = SpinnerGuard.init(io, ui.is_tty, ui.use_color, "Downloading SHA256SUMS.txt...");
            sp.start();
            defer sp.stop();
            break :blk curlFetchWithStatus(gpa, io, env_map, sums_url, sums_accept, curl_cfg_opt, "30") catch {
                ui.fail("Failed to download SHA256SUMS.txt.", "Retry shortly or check network connectivity.", "");
                return serve_mod.ExitCode.runtime_error;
            };
        };
        defer sums_res.deinit(gpa);
        const sums_http = sums_res.http_code orelse 0;
        if (sums_res.exit_code != 0 or sums_http != 200) {
            const msg = try gpa.print("Failed to download SHA256SUMS.txt (exit {d}, HTTP {d}).", .{ sums_res.exit_code, sums_http });
            defer gpa.free(msg);
            ui.fail(msg, "Retry shortly or check token permissions.", sums_res.stderr_text);
            return serve_mod.ExitCode.runtime_error;
        }

        const expected_sha = extractExpectedSha256(sums_res.stdout_body, asset_name) orelse {
            const msg = try gpa.print("Missing checksum entry for '{s}' in SHA256SUMS.txt.", .{asset_name});
            defer gpa.free(msg);
            ui.fail(msg, "Report this release packaging issue or install with --from-source.", "");
            return serve_mod.ExitCode.runtime_error;
        };
        const actual_sha = try computeFileSha256Hex(io, archive_path);
        if (!std.mem.eql(u8, &expected_sha, &actual_sha)) {
            const msg = try gpa.print("SHA-256 mismatch for '{s}'.", .{asset_name});
            defer gpa.free(msg);
            const detail = try gpa.print("expected: {s}\ngot:      {s}", .{ expected_sha[0..], actual_sha[0..] });
            defer gpa.free(detail);
            ui.fail(msg, "The download may be corrupted or incomplete; aborting without modifying existing binary.", detail);
            return serve_mod.ExitCode.runtime_error;
        }
        const ok_sha = try gpa.print("SHA-256 verified ({s}...)", .{actual_sha[0..12]});
        defer gpa.free(ok_sha);
        ui.ok(ok_sha);
    } else {
        ui.warn("SHA256SUMS.txt not attached; skipping checksum verification");
    }

    ui.step(5, total_steps, "Extracting & installing");
    const extract_res = blk: {
        var sp = SpinnerGuard.init(io, ui.is_tty, ui.use_color, "Extracting archive & replacing binary...");
        sp.start();
        defer sp.stop();
        break :blk try std.process.run(gpa, io, .{
            .argv = &.{ "tar", "-xzf", archive_path, "-C", tmp_dir },
            .environ_map = env_map,
            .stdout_limit = .limited(16 * 1024),
            .stderr_limit = .limited(16 * 1024),
        });
    };
    defer gpa.free(extract_res.stdout);
    defer gpa.free(extract_res.stderr);
    switch (extract_res.term) {
        .exited => |code| if (code != 0) {
            const msg = try gpa.print("Failed to extract archive '{s}'.", .{asset_name});
            defer gpa.free(msg);
            ui.fail(msg, "The downloaded archive may be incomplete; please retry.", extract_res.stderr);
            return serve_mod.ExitCode.runtime_error;
        },
        else => {
            const msg = try gpa.print("tar terminated abnormally on '{s}'.", .{asset_name});
            defer gpa.free(msg);
            ui.fail(msg, "Please retry `zbit update`.", extract_res.stderr);
            return serve_mod.ExitCode.runtime_error;
        },
    }

    const new_bin_path = try std.fs.path.join(gpa, &.{ tmp_dir, "zbit" });
    defer gpa.free(new_bin_path);
    std.Io.Dir.cwd().access(io, new_bin_path, .{}) catch {
        ui.fail("Extracted archive does not contain 'zbit' binary.", "Try another release tag or install from source.", "");
        return serve_mod.ExitCode.runtime_error;
    };

    installBinaryAtomic(io, new_bin_path, self_exe) catch |err| {
        const msg = try gpa.print("Failed to replace '{s}' ({s}).", .{ self_exe, @errorName(err) });
        defer gpa.free(msg);
        ui.fail(msg, "Check write permissions on the installation directory (or use sudo / reinstall to ~/.local/bin).", "");
        return serve_mod.ExitCode.runtime_error;
    };

    if (comptime builtin.os.tag == .macos) {
        if (std.process.run(gpa, io, .{
            .argv = &.{ "xattr", "-d", "com.apple.quarantine", self_exe },
            .environ_map = env_map,
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        })) |xr| {
            gpa.free(xr.stdout);
            gpa.free(xr.stderr);
        } else |_| {}
    }

    if (json_mode) {
        try out.writeAll("{\"updated\":true,\"from\":");
        try std.json.Stringify.encodeJsonString(ZBIT_VERSION, .{}, out);
        try out.writeAll(",\"to\":");
        try std.json.Stringify.encodeJsonString(info.tag_name, .{}, out);
        try out.writeAll(",\"path\":");
        try std.json.Stringify.encodeJsonString(self_exe, .{}, out);
        try out.writeAll(",\"repo\":");
        try std.json.Stringify.encodeJsonString(repo_raw, .{}, out);
        try out.writeAll("}\n");
    } else {
        const done_msg = try gpa.print("Updated zbit: v{s} -> {s} ({s})", .{ ZBIT_VERSION, info.tag_name, self_exe });
        defer gpa.free(done_msg);
        ui.ok(done_msg);
    }
    return serve_mod.ExitCode.ok;
}

const PluginReleaseInfo = struct {
    tag_name: []u8,
    asset_name: ?[]u8 = null,
    asset_api_url: ?[]u8 = null,
    asset_browser_url: ?[]u8 = null,
    asset_size: u64 = 0,
    sha_api_url: ?[]u8 = null,
    sha_browser_url: ?[]u8 = null,
    checksums_api_url: ?[]u8 = null,
    checksums_browser_url: ?[]u8 = null,
    available_assets: ?[]u8 = null,

    fn deinit(self: *PluginReleaseInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.tag_name);
        if (self.asset_name) |s| gpa.free(s);
        if (self.asset_api_url) |s| gpa.free(s);
        if (self.asset_browser_url) |s| gpa.free(s);
        if (self.sha_api_url) |s| gpa.free(s);
        if (self.sha_browser_url) |s| gpa.free(s);
        if (self.checksums_api_url) |s| gpa.free(s);
        if (self.checksums_browser_url) |s| gpa.free(s);
        if (self.available_assets) |s| gpa.free(s);
    }
};

fn matchesNamedPluginBundleAsset(asset_name: []const u8, plugin_name: []const u8) bool {
    if (plugin_name.len == 0) return false;
    const strip_ext = if (std.mem.endsWith(u8, asset_name, ".tar.gz"))
        asset_name[0 .. asset_name.len - ".tar.gz".len]
    else if (std.mem.endsWith(u8, asset_name, ".tgz"))
        asset_name[0 .. asset_name.len - ".tgz".len]
    else
        return false;

    if (std.mem.eql(u8, strip_ext, plugin_name)) return true;
    if (std.mem.startsWith(u8, strip_ext, plugin_name) and strip_ext.len > plugin_name.len and
        (strip_ext[plugin_name.len] == '-' or strip_ext[plugin_name.len] == '_'))
    {
        return true;
    }
    const zbit_prefix = "zbit-plugin-";
    if (std.mem.startsWith(u8, strip_ext, zbit_prefix)) {
        const rest = strip_ext[zbit_prefix.len..];
        if (std.mem.eql(u8, rest, plugin_name)) return true;
        if (std.mem.startsWith(u8, rest, plugin_name) and rest.len > plugin_name.len and
            (rest[plugin_name.len] == '-' or rest[plugin_name.len] == '_'))
        {
            return true;
        }
    }
    return false;
}

fn parsePluginReleaseMetadataJson(
    gpa: std.mem.Allocator,
    raw_json: []const u8,
    asset_prefix: []const u8,
    expected_name: []const u8,
) !PluginReleaseInfo {
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, raw_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReleaseMetadata;

    const root = parsed.value.object;
    const tag_val = root.get("tag_name") orelse return error.MissingTagName;
    if (tag_val != .string or tag_val.string.len == 0) return error.MissingTagName;

    var info: PluginReleaseInfo = .{
        .tag_name = try gpa.dupe(u8, tag_val.string),
    };
    errdefer info.deinit(gpa);

    var names_buf: std.ArrayList(u8) = .empty;
    errdefer names_buf.deinit(gpa);

    if (root.get("assets")) |av| if (av == .array) {
        var prefix_matches: usize = 0;
        var named_matches: usize = 0;
        var total_tarballs: usize = 0;
        var selected_idx: ?usize = null;
        var first_named_idx: ?usize = null;
        var first_tarball_idx: ?usize = null;

        for (av.array.items, 0..) |item, idx| {
            if (item != .object) continue;
            const obj = item.object;
            const name_v = obj.get("name") orelse continue;
            if (name_v != .string or name_v.string.len == 0) continue;

            if (names_buf.items.len > 0) try names_buf.appendSlice(gpa, ", ");
            try names_buf.appendSlice(gpa, name_v.string);

            const api_url = if (obj.get("url")) |uv| if (uv == .string and uv.string.len > 0) uv.string else null else null;
            const dl_url = if (obj.get("browser_download_url")) |bv| if (bv == .string and bv.string.len > 0) bv.string else null else null;

            const is_tarball = std.mem.endsWith(u8, name_v.string, ".tar.gz") or std.mem.endsWith(u8, name_v.string, ".tgz");
            if (is_tarball) {
                total_tarballs += 1;
                if (first_tarball_idx == null) first_tarball_idx = idx;
                if (asset_prefix.len > 0) {
                    if (std.mem.startsWith(u8, name_v.string, asset_prefix)) {
                        prefix_matches += 1;
                        if (selected_idx == null) selected_idx = idx;
                    }
                } else if (matchesNamedPluginBundleAsset(name_v.string, expected_name)) {
                    named_matches += 1;
                    if (first_named_idx == null) first_named_idx = idx;
                }
            } else if (std.mem.eql(u8, name_v.string, "SHA256SUMS.txt") or std.mem.eql(u8, name_v.string, "SHA256SUMS")) {
                const prefer_replace = std.mem.eql(u8, name_v.string, "SHA256SUMS.txt") or
                    (info.checksums_api_url == null and info.checksums_browser_url == null);
                if (prefer_replace) {
                    const new_api = if (api_url) |u| try gpa.dupe(u8, u) else null;
                    errdefer if (new_api) |u| gpa.free(u);
                    const new_dl = if (dl_url) |u| try gpa.dupe(u8, u) else null;
                    if (info.checksums_api_url) |old| gpa.free(old);
                    if (info.checksums_browser_url) |old| gpa.free(old);
                    info.checksums_api_url = new_api;
                    info.checksums_browser_url = new_dl;
                }
            }
        }

        const eff_idx: ?usize = if (asset_prefix.len > 0) blk: {
            if (prefix_matches > 1) return error.AmbiguousReleaseAsset;
            break :blk selected_idx;
        } else blk: {
            if (named_matches > 1) return error.AmbiguousReleaseAsset;
            if (named_matches == 1) break :blk first_named_idx;
            if (total_tarballs > 1) return error.AmbiguousReleaseAsset;
            break :blk first_tarball_idx;
        };

        if (eff_idx) |idx| {
            const obj = av.array.items[idx].object;
            const asset_name = obj.get("name").?.string;
            const api_url = if (obj.get("url")) |uv| if (uv == .string and uv.string.len > 0) uv.string else null else null;
            const dl_url = if (obj.get("browser_download_url")) |bv| if (bv == .string and bv.string.len > 0) bv.string else null else null;
            info.asset_name = try gpa.dupe(u8, asset_name);
            if (api_url) |u| info.asset_api_url = try gpa.dupe(u8, u);
            if (dl_url) |u| info.asset_browser_url = try gpa.dupe(u8, u);
            if (obj.get("size")) |sv| if (sv == .integer and sv.integer >= 0) {
                info.asset_size = @intCast(sv.integer);
            };
        }

        if (info.asset_name) |chosen| {
            const sidecar_name = try gpa.print("{s}.sha256", .{chosen});
            defer gpa.free(sidecar_name);
            for (av.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const name_v = obj.get("name") orelse continue;
                if (name_v != .string) continue;
                if (std.mem.eql(u8, name_v.string, sidecar_name)) {
                    const api_url = if (obj.get("url")) |uv| if (uv == .string and uv.string.len > 0) uv.string else null else null;
                    const dl_url = if (obj.get("browser_download_url")) |bv| if (bv == .string and bv.string.len > 0) bv.string else null else null;
                    if (api_url) |u| info.sha_api_url = try gpa.dupe(u8, u);
                    if (dl_url) |u| info.sha_browser_url = try gpa.dupe(u8, u);
                    break;
                }
            }
        }
    };

    if (names_buf.items.len > 0) {
        info.available_assets = try names_buf.toOwnedSlice(gpa);
    } else {
        names_buf.deinit(gpa);
    }
    return info;
}

fn parseSha256HexForAsset(raw: []const u8, asset_name: []const u8) ?[64]u8 {
    if (extractExpectedSha256(raw, asset_name)) |hex| return hex;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 64) {
        var out: [64]u8 = undefined;
        for (trimmed, 0..) |ch, i| {
            if (!std.ascii.isHex(ch)) return null;
            out[i] = std.ascii.toLower(ch);
        }
        return out;
    }
    return null;
}

fn createPluginTempDirAlloc(gpa: std.mem.Allocator, io: std.Io, env_map: *const std.process.Environ.Map) ![]u8 {
    const tmp_base_raw = blk: {
        if (env_map.get("TMPDIR")) |t| {
            if (t.len > 0) break :blk t;
        }
        break :blk "/tmp";
    };
    const tmp_base_abs: []u8 = blk: {
        const is_abs = std.fs.path.isAbsolute(tmp_base_raw);
        const existing_rz_opt: ?[:0]u8 = (if (is_abs)
            std.Io.Dir.realPathFileAbsoluteAlloc(io, tmp_base_raw, gpa)
        else
            std.Io.Dir.cwd().realPathFileAlloc(io, tmp_base_raw, gpa)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing_rz_opt) |rz| {
            defer gpa.free(rz);
            var existing = try std.Io.Dir.openDirAbsolute(io, rz, .{});
            existing.close(io);
            break :blk try gpa.dupe(u8, rz);
        }
        try std.Io.Dir.cwd().createDirPath(io, tmp_base_raw);
        const rz = if (is_abs)
            try std.Io.Dir.realPathFileAbsoluteAlloc(io, tmp_base_raw, gpa)
        else
            try std.Io.Dir.cwd().realPathFileAlloc(io, tmp_base_raw, gpa);
        defer gpa.free(rz);
        break :blk try gpa.dupe(u8, rz);
    };
    defer gpa.free(tmp_base_abs);

    const now_ns: u64 = @intCast(@max(0, std.Io.Timestamp.now(io, .awake).nanoseconds));
    const pid: i32 = std.posix.system.getpid();
    const base_trimmed = std.mem.trimEnd(u8, tmp_base_abs, "/");
    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        const dir_path = try gpa.print("{s}/zbit-plugin-tmp-{d}-{d}-{d}", .{
            base_trimmed,
            pid,
            now_ns,
            attempt,
        });
        std.Io.Dir.createDirAbsolute(io, dir_path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                gpa.free(dir_path);
                continue;
            },
            else => {
                gpa.free(dir_path);
                return err;
            },
        };
        errdefer {
            std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
            gpa.free(dir_path);
        }
        const st = try std.Io.Dir.cwd().statFile(io, dir_path, .{ .follow_symlinks = false });
        if (st.kind != .directory) return error.NotDir;
        var d = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o700));
        return dir_path;
    }
    return error.PathAlreadyExists;
}

fn writePluginEntryJson(out: *std.Io.Writer, p: ext_mod.PluginEntry) !void {
    try out.writeAll("{\"name\":");
    try std.json.Stringify.encodeJsonString(p.name, .{}, out);
    try out.writeAll(",\"version\":");
    try std.json.Stringify.encodeJsonString(p.version, .{}, out);
    try out.writeAll(",\"description\":");
    try std.json.Stringify.encodeJsonString(p.description, .{}, out);
    try out.print(",\"installed\":true,\"enabled\":{},\"official\":{},\"dir_path\":", .{
        p.enabled,
        p.official,
    });
    try std.json.Stringify.encodeJsonString(p.dir_path, .{}, out);
    try out.writeAll(",\"entrypoint\":");
    try std.json.Stringify.encodeJsonString(p.entrypoint, .{}, out);
    try out.print(",\"components\":{{\"mcp_servers\":{d},\"hooks\":{d},\"skills\":{d},\"commands\":{d},\"agents\":{d}", .{
        p.mcp_servers_count,
        p.hooks_count,
        p.skills_count,
        p.commands_count,
        p.agents_count,
    });
    try out.writeAll("}}");
}

fn printPluginErr(err_out: *std.Io.Writer, json_mode: bool, msg: []const u8) void {
    if (json_mode) {
        err_out.writeAll("{\"ok\":false,\"error\":") catch {};
        std.json.Stringify.encodeJsonString(msg, .{}, err_out) catch {};
        err_out.writeAll("}\n") catch {};
    } else {
        err_out.print("zbit plugin: {s}\n", .{msg}) catch {};
    }
}

const max_plugin_archive_bytes: u64 = 64 * 1024 * 1024;
const max_plugin_uncompressed_bytes: u64 = 128 * 1024 * 1024;
const max_plugin_archive_entries: usize = 2048;

fn isSafeTarEntryPath(name: []const u8) bool {
    if (name.len == 0 or std.fs.path.isAbsolute(name)) return false;
    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return false;
        depth += 1;
        if (depth > 25) return false;
    }
    return true;
}

fn normalizeSafeTarRelPathBuf(name: []const u8, out_buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (!isSafeTarEntryPath(name)) return null;
    var written: usize = 0;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (written > 0) {
            if (written >= out_buf.len) return null;
            out_buf[written] = '/';
            written += 1;
        }
        if (written + seg.len > out_buf.len) return null;
        @memcpy(out_buf[written .. written + seg.len], seg);
        written += seg.len;
    }
    return out_buf[0..written];
}

fn ensureSafeExtractSubdir0700(io: std.Io, root_dir: std.Io.Dir, rel_dir: []const u8) !void {
    if (rel_dir.len == 0) return;
    var idx: usize = 0;
    while (idx <= rel_dir.len) : (idx += 1) {
        if (idx < rel_dir.len and rel_dir[idx] != '/') continue;
        if (idx == 0) continue;
        const sub = rel_dir[0..idx];
        root_dir.createDir(io, sub, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                const st = try root_dir.statFile(io, sub, .{ .follow_symlinks = false });
                if (st.kind != .directory) return error.NotDir;
            },
            else => return err,
        };
        var sub_d = try root_dir.openDir(io, sub, .{ .iterate = true });
        defer sub_d.close(io);
        try sub_d.setPermissions(io, .fromMode(0o700));
    }
}

fn processPluginTarGzWithLimit(
    io: std.Io,
    archive_path: []const u8,
    extract_out_dir_opt: ?std.Io.Dir,
    max_uncompressed_bytes: u64,
    json_mode: bool,
    err_out: *std.Io.Writer,
) !bool {
    const f = std.Io.Dir.cwd().openFile(io, archive_path, .{}) catch {
        printPluginErr(err_out, json_mode, "cannot open plugin archive.");
        return false;
    };
    defer f.close(io);

    const st = try f.stat(io);
    if (st.kind != .file or st.size > max_plugin_archive_bytes) {
        printPluginErr(err_out, json_mode, "plugin archive exceeds maximum compressed size limit.");
        return false;
    }

    var file_buf: [4096]u8 = undefined;
    var file_reader = f.reader(io, &file_buf);
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&file_reader.interface, .gzip, &decomp_buf);
    var hash_buf: [4096]u8 = undefined;
    var hashed_decomp = decomp.reader.hashed(std.compress.flate.Container.Hasher.init(.gzip), &hash_buf);
    var limit_buf: [4096]u8 = undefined;
    var limited_decomp = hashed_decomp.reader.limited(.limited(@intCast(max_uncompressed_bytes +| 1)), &limit_buf);

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var norm_buf: [std.fs.max_path_bytes]u8 = undefined;
    var tar_it = std.tar.Iterator.init(&limited_decomp.interface, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var entries: usize = 0;
    var total_bytes: u64 = 0;
    while (tar_it.next() catch {
        if (limited_decomp.remaining == .nothing) {
            printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
        } else {
            printPluginErr(err_out, json_mode, "malformed or corrupted .tar.gz plugin archive.");
        }
        return false;
    }) |entry| {
        if (limited_decomp.remaining == .nothing) {
            printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
            return false;
        }
        entries += 1;
        if (entries > max_plugin_archive_entries) {
            printPluginErr(err_out, json_mode, "plugin archive exceeds maximum entry count limit (2048).");
            return false;
        }
        if (entry.kind == .sym_link) {
            printPluginErr(err_out, json_mode, "plugin archive contains forbidden symbolic link.");
            return false;
        }
        const norm_rel = normalizeSafeTarRelPathBuf(entry.name, &norm_buf) orelse {
            printPluginErr(err_out, json_mode, "plugin archive contains unsafe or overly deep entry path.");
            return false;
        };
        if (norm_rel.len == 0 and entry.kind != .directory) {
            printPluginErr(err_out, json_mode, "plugin archive contains unsafe or overly deep entry path.");
            return false;
        }
        if (entry.size > max_plugin_archive_bytes) {
            printPluginErr(err_out, json_mode, "plugin archive entry exceeds 64 MiB single-file limit.");
            return false;
        }
        total_bytes +|= entry.size;
        if (total_bytes > max_uncompressed_bytes) {
            printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
            return false;
        }

        if (extract_out_dir_opt) |out_dir| {
            switch (entry.kind) {
                .directory => {
                    if (norm_rel.len > 0) {
                        ensureSafeExtractSubdir0700(io, out_dir, norm_rel) catch {
                            printPluginErr(err_out, json_mode, "failed to create extracted plugin directory.");
                            return false;
                        };
                    }
                },
                .file => {
                    if (std.fs.path.dirname(norm_rel)) |parent_rel| {
                        ensureSafeExtractSubdir0700(io, out_dir, parent_rel) catch {
                            printPluginErr(err_out, json_mode, "failed to create extracted plugin directory.");
                            return false;
                        };
                    }
                    if (out_dir.statFile(io, norm_rel, .{ .follow_symlinks = false })) |existing_st| {
                        if (existing_st.kind != .file) {
                            printPluginErr(err_out, json_mode, "malformed plugin archive path conflict.");
                            return false;
                        }
                    } else |stat_err| switch (stat_err) {
                        error.FileNotFound => {},
                        else => {
                            printPluginErr(err_out, json_mode, "failed to verify extracted plugin file path.");
                            return false;
                        },
                    }
                    const fmode: std.Io.File.Permissions = .fromMode(if ((entry.mode & 0o111) != 0) 0o700 else 0o600);
                    const out_f = out_dir.createFile(io, norm_rel, .{ .truncate = true, .permissions = fmode }) catch {
                        printPluginErr(err_out, json_mode, "failed to create extracted plugin file.");
                        return false;
                    };
                    defer out_f.close(io);
                    out_f.setPermissions(io, fmode) catch {
                        printPluginErr(err_out, json_mode, "failed to set permissions on extracted plugin file.");
                        return false;
                    };
                    var fw_buf: [4096]u8 = undefined;
                    var fw = out_f.writer(io, &fw_buf);
                    tar_it.streamRemaining(entry, &fw.interface) catch {
                        if (limited_decomp.remaining == .nothing) {
                            printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
                        } else {
                            printPluginErr(err_out, json_mode, "malformed or corrupted .tar.gz plugin archive.");
                        }
                        return false;
                    };
                    fw.interface.flush() catch {
                        printPluginErr(err_out, json_mode, "failed to flush extracted plugin file.");
                        return false;
                    };
                },
                .sym_link => unreachable,
            }
        }
    }
    if (limited_decomp.remaining == .nothing) {
        printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
        return false;
    }

    // Consume trailing tar EOF zero-padding blocks inside the same 128 MiB budget and confirm
    // no non-zero data or concatenated gzip members follow the single gzip stream.
    var drain_buf: [4096]u8 = undefined;
    while (true) {
        const dn = limited_decomp.interface.readSliceShort(&drain_buf) catch {
            if (limited_decomp.remaining == .nothing) {
                printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
            } else {
                printPluginErr(err_out, json_mode, "malformed or corrupted .tar.gz plugin archive.");
            }
            return false;
        };
        if (limited_decomp.remaining == .nothing) {
            printPluginErr(err_out, json_mode, "plugin archive exceeds 128 MiB uncompressed size budget.");
            return false;
        }
        if (dn == 0) break;
        for (drain_buf[0..dn]) |zb| {
            if (zb != 0) {
                printPluginErr(err_out, json_mode, "malformed or multi-stream .tar.gz plugin archive.");
                return false;
            }
        }
    }

    var trailing_probe: [1]u8 = undefined;
    const trailing_n = file_reader.interface.readSliceShort(&trailing_probe) catch {
        printPluginErr(err_out, json_mode, "malformed or corrupted .tar.gz plugin archive.");
        return false;
    };
    if (decomp.state != .end or trailing_n != 0) {
        printPluginErr(err_out, json_mode, "malformed or multi-stream .tar.gz plugin archive.");
        return false;
    }

    const expected_crc = decomp.container_metadata.gzip.crc;
    const expected_count = decomp.container_metadata.gzip.count;
    const actual_crc = hashed_decomp.hasher.gzip.crc.final();
    const actual_count = hashed_decomp.hasher.gzip.count;
    if (actual_crc != expected_crc or actual_count != expected_count) {
        printPluginErr(err_out, json_mode, "malformed or corrupted .tar.gz plugin archive (gzip checksum mismatch).");
        return false;
    }

    return true;
}

fn inspectTarArchiveBudget(
    io: std.Io,
    archive_path: []const u8,
    json_mode: bool,
    err_out: *std.Io.Writer,
) !bool {
    return inspectTarArchiveBudgetWithLimit(io, archive_path, max_plugin_uncompressed_bytes, json_mode, err_out);
}

fn inspectTarArchiveBudgetWithLimit(
    io: std.Io,
    archive_path: []const u8,
    max_uncompressed_bytes: u64,
    json_mode: bool,
    err_out: *std.Io.Writer,
) !bool {
    return processPluginTarGzWithLimit(io, archive_path, null, max_uncompressed_bytes, json_mode, err_out);
}

fn extractPluginArchive(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    archive_path: []const u8,
    extract_dir: []const u8,
    json_mode: bool,
    err_out: *std.Io.Writer,
) !bool {
    _ = gpa;
    _ = env_map;
    if (!try inspectTarArchiveBudget(io, archive_path, json_mode, err_out)) {
        return false;
    }

    std.Io.Dir.createDirAbsolute(io, extract_dir, .fromMode(0o700)) catch {
        printPluginErr(err_out, json_mode, "failed to create plugin extraction directory.");
        return false;
    };
    var ok = false;
    defer if (!ok) {
        std.Io.Dir.cwd().deleteTree(io, extract_dir) catch {};
    };

    var d = try std.Io.Dir.openDirAbsolute(io, extract_dir, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o700));

    ok = try processPluginTarGzWithLimit(io, archive_path, d, max_plugin_uncompressed_bytes, json_mode, err_out);
    return ok;
}

fn encodeUrlPathSegmentAlloc(gpa: std.mem.Allocator, segment: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    errdefer w.deinit();
    const hex = "0123456789ABCDEF";
    for (segment) |b| {
        const unreserved = std.ascii.isAlphanumeric(b) or b == '-' or b == '.' or b == '_' or b == '~';
        if (unreserved) {
            try w.writer.writeByte(b);
        } else {
            try w.writer.writeByte('%');
            try w.writer.writeByte(hex[b >> 4]);
            try w.writer.writeByte(hex[b & 0x0F]);
        }
    }
    return w.toOwnedSlice();
}

fn verifyDownloadedPluginChecksumSidecar(
    gpa: std.mem.Allocator,
    io: std.Io,
    orig_path: []const u8,
    verify_target_path: []const u8,
    json_mode: bool,
    err_out: *std.Io.Writer,
) !enum { absent, verified, failed } {
    const sidecar_path = try gpa.print("{s}.sha256", .{orig_path});
    defer gpa.free(sidecar_path);
    const raw_sha = std.Io.Dir.cwd().readFileAlloc(io, sidecar_path, gpa, .limited(8192)) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => {
            const msg = try gpa.print("failed to read local SHA-256 checksum file '{s}' ({s}).", .{ sidecar_path, @errorName(err) });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return .failed;
        },
    };
    defer gpa.free(raw_sha);
    const expected_sha = parseSha256HexForAsset(raw_sha, std.fs.path.basename(orig_path)) orelse {
        printPluginErr(err_out, json_mode, "malformed .sha256 checksum file alongside bundle.");
        return .failed;
    };
    const actual_sha = try computeFileSha256Hex(io, verify_target_path);
    if (!std.mem.eql(u8, &expected_sha, &actual_sha)) {
        printPluginErr(err_out, json_mode, "SHA-256 checksum mismatch for local plugin bundle.");
        return .failed;
    }
    return .verified;
}

fn copyBoundedLocalArchiveAlloc(
    io: std.Io,
    src_path: []const u8,
    dst_path: []const u8,
    max_bytes: u64,
) !void {
    const in_f = try std.Io.Dir.cwd().openFile(io, src_path, .{});
    defer in_f.close(io);
    const in_st = try in_f.stat(io);
    if (in_st.kind != .file or in_st.size > max_bytes) return error.ArchiveTooLarge;

    const out_f = try std.Io.Dir.cwd().createFile(io, dst_path, .{
        .read = false,
        .truncate = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer out_f.close(io);

    var buf: [16 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = in_f.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        total += n;
        if (total > max_bytes) return error.ArchiveTooLarge;
        try out_f.writeStreamingAll(io, buf[0..n]);
    }
}

fn matchesRequestedPluginReleaseTag(requested_version: []const u8, returned_tag: []const u8, used_v_fallback: bool) bool {
    if (requested_version.len == 0) return true;
    if (std.mem.eql(u8, returned_tag, requested_version)) return true;
    if (used_v_fallback and
        requested_version[0] != 'v' and requested_version[0] != 'V' and std.ascii.isDigit(requested_version[0]) and
        returned_tag.len == requested_version.len + 1 and returned_tag[0] == 'v' and
        std.mem.eql(u8, returned_tag[1..], requested_version))
    {
        return true;
    }
    return false;
}

fn prepareIsolatedUvSyncEnv(
    gpa: std.mem.Allocator,
    src_env: *const std.process.Environ.Map,
    install_dir: []const u8,
) !std.process.Environ.Map {
    var isolated: std.process.Environ.Map = .init(gpa);
    errdefer isolated.deinit();

    for (src_env.keys(), src_env.values()) |k, v| {
        if (std.mem.eql(u8, k, "UV_PROJECT_ENVIRONMENT") or
            std.mem.eql(u8, k, "UV_ENVIRONMENT") or
            std.mem.eql(u8, k, "UV_ACTIVE") or
            std.mem.eql(u8, k, "VIRTUAL_ENV") or
            std.mem.eql(u8, k, "CONDA_PREFIX") or
            std.mem.eql(u8, k, "PYTHONHOME") or
            std.mem.eql(u8, k, "PYTHONPATH"))
        {
            continue;
        }
        try isolated.put(k, v);
    }

    const venv_dir = try std.fs.path.join(gpa, &.{ install_dir, ".venv" });
    defer gpa.free(venv_dir);
    try isolated.put("UV_PROJECT_ENVIRONMENT", venv_dir);
    return isolated;
}

fn bootstrapPluginPythonEnv(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    install_dir: []const u8,
    err_out: *std.Io.Writer,
) bool {
    const pyproj = std.fs.path.join(gpa, &.{ install_dir, "pyproject.toml" }) catch return false;
    defer gpa.free(pyproj);
    const uvlock = std.fs.path.join(gpa, &.{ install_dir, "uv.lock" }) catch return false;
    defer gpa.free(uvlock);

    std.Io.Dir.cwd().access(io, pyproj, .{}) catch return false;
    std.Io.Dir.cwd().access(io, uvlock, .{}) catch return false;

    var isolated_env = prepareIsolatedUvSyncEnv(gpa, env_map, install_dir) catch return false;
    defer isolated_env.deinit();

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "uv", "sync", "--locked", "--no-dev", "--project", install_dir, "--quiet" },
        .environ_map = &isolated_env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => {
            err_out.writeAll("zbit plugin: warning: 'uv' not found; plugin launcher will bootstrap Python dependencies on first run.\n") catch {};
            return false;
        },
        else => {
            err_out.print("zbit plugin: warning: failed to run `uv sync` ({s}).\n", .{@errorName(err)}) catch {};
            return false;
        },
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |c| if (c == 0) {
            const venv_dir = std.fs.path.join(gpa, &.{ install_dir, ".venv" }) catch return false;
            defer gpa.free(venv_dir);
            std.Io.Dir.cwd().access(io, venv_dir, .{}) catch return false;
            return true;
        } else {
            const detail = std.mem.trim(u8, res.stderr, " \t\r\n");
            err_out.print("zbit plugin: warning: `uv sync` exited {d} ({s}); launcher will retry on first run.\n", .{ c, detail }) catch {};
            return false;
        },
        else => {
            err_out.writeAll("zbit plugin: warning: `uv sync` terminated abnormally; launcher will retry on first run.\n") catch {};
            return false;
        },
    }
}

fn execPluginAdd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    target: []const u8,
    from_path: []const u8,
    repo_arg: []const u8,
    version_arg: []const u8,
    force: bool,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const has_explicit_source = (from_path.len > 0 or repo_arg.len > 0);
    if (!has_explicit_source and std.mem.eql(u8, target, "zbit-insight")) {
        printPluginErr(err_out, json_mode, "unknown plugin 'zbit-insight'. Did you mean 'insights' (or 'zbit-insights')? Try: zbit plugin add insights");
        return serve_mod.ExitCode.cli_error;
    }

    const official_opt = if (!has_explicit_source) ext_mod.resolveOfficialPlugin(target) else null;
    if (!has_explicit_source and official_opt == null) {
        const msg = try gpa.print("unknown official plugin '{s}'. Official plugins: insights. Or pass --from <tar.gz|dir> / --repo <OWNER/REPO>.", .{target});
        defer gpa.free(msg);
        printPluginErr(err_out, json_mode, msg);
        return serve_mod.ExitCode.cli_error;
    }

    const expected_name = if (official_opt) |sp| sp.name else target;
    if (!ext_mod.isValidPluginName(expected_name)) {
        printPluginErr(err_out, json_mode, "invalid plugin name; must match [a-z0-9_-] (1..64 chars).");
        return serve_mod.ExitCode.cli_error;
    }
    const official_provenance = (official_opt != null);

    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);

    if (!force and from_path.len == 0) {
        const existing_manifest = try std.fs.path.join(gpa, &.{ cfg_dir, "plugins", expected_name, "zbit-plugin.json" });
        defer gpa.free(existing_manifest);
        if (std.Io.Dir.cwd().statFile(io, existing_manifest, .{ .follow_symlinks = false })) |_| {
            const msg = try gpa.print("plugin '{s}' is already installed. Pass --force to replace it.", .{expected_name});
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        } else |_| {}
    }

    const tmp_dir = try createPluginTempDirAlloc(gpa, io, env_map);
    defer {
        std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
        gpa.free(tmp_dir);
    }

    var source_dir_owned: ?[]u8 = null;
    defer if (source_dir_owned) |p| gpa.free(p);
    var source_dir_slice: []const u8 = "";
    var sha_verified = false;

    if (from_path.len > 0) {
        const st = std.Io.Dir.cwd().statFile(io, from_path, .{ .follow_symlinks = true }) catch |err| {
            const msg = try gpa.print("cannot access '{s}' ({s}).", .{ from_path, @errorName(err) });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        };
        if (st.kind == .directory) {
            source_dir_slice = from_path;
        } else if (st.kind == .file) {
            const staged_archive = try std.fs.path.join(gpa, &.{ tmp_dir, "local-bundle.tar.gz" });
            defer gpa.free(staged_archive);
            copyBoundedLocalArchiveAlloc(io, from_path, staged_archive, max_plugin_archive_bytes) catch |err| {
                const msg = if (err == error.ArchiveTooLarge)
                    try gpa.print("plugin archive '{s}' exceeds 64 MiB compressed limit.", .{from_path})
                else
                    try gpa.print("failed to stage local archive '{s}' ({s}).", .{ from_path, @errorName(err) });
                defer gpa.free(msg);
                printPluginErr(err_out, json_mode, msg);
                return serve_mod.ExitCode.runtime_error;
            };

            switch (try verifyDownloadedPluginChecksumSidecar(gpa, io, from_path, staged_archive, json_mode, err_out)) {
                .absent => {},
                .verified => sha_verified = true,
                .failed => return serve_mod.ExitCode.runtime_error,
            }

            const extract_dir = try std.fs.path.join(gpa, &.{ tmp_dir, "extract" });
            errdefer gpa.free(extract_dir);
            if (!try extractPluginArchive(gpa, io, env_map, staged_archive, extract_dir, json_mode, err_out)) {
                gpa.free(extract_dir);
                return serve_mod.ExitCode.runtime_error;
            }
            source_dir_owned = extract_dir;
            source_dir_slice = extract_dir;
        } else {
            printPluginErr(err_out, json_mode, "--from must be a .tar.gz archive or directory.");
            return serve_mod.ExitCode.cli_error;
        }
    } else {
        const repo_slug = if (repo_arg.len > 0) repo_arg else official_opt.?.repo;
        if (!isValidRepoSlug(repo_slug)) {
            printPluginErr(err_out, json_mode, "invalid GitHub repo slug; expected OWNER/REPO.");
            return serve_mod.ExitCode.cli_error;
        }
        const asset_prefix = if (repo_arg.len == 0 and official_opt != null) official_opt.?.asset_prefix else "";

        const auth = resolveGitHubAuthTokenWithSource(gpa, io, env_map);
        defer if (auth.token) |t| gpa.free(t);
        var curl_cfg_opt: ?[]u8 = null;
        defer if (curl_cfg_opt) |p| gpa.free(p);
        if (auth.token) |tok| {
            curl_cfg_opt = try writeCurlAuthConfig(io, gpa, tmp_dir, tok);
        }

        const encoded_ver = if (version_arg.len > 0) try encodeUrlPathSegmentAlloc(gpa, version_arg) else try gpa.dupe(u8, "");
        defer gpa.free(encoded_ver);

        const api_url = if (version_arg.len > 0)
            try gpa.print("https://api.github.com/repos/{s}/releases/tags/{s}", .{ repo_slug, encoded_ver })
        else
            try gpa.print("https://api.github.com/repos/{s}/releases/latest", .{repo_slug});
        defer gpa.free(api_url);

        var meta_res = curlFetchWithStatus(gpa, io, env_map, api_url, "application/vnd.github+json", curl_cfg_opt, "30") catch |err| {
            const msg = try gpa.print("failed to reach GitHub API ({s}).", .{@errorName(err)});
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        };
        var used_v_fallback = false;
        if (version_arg.len > 0 and meta_res.exit_code == 0 and (meta_res.http_code orelse 0) == 404 and
            version_arg[0] != 'v' and version_arg[0] != 'V' and std.ascii.isDigit(version_arg[0]))
        {
            meta_res.deinit(gpa);
            used_v_fallback = true;
            const fallback_url = try gpa.print("https://api.github.com/repos/{s}/releases/tags/v{s}", .{ repo_slug, encoded_ver });
            defer gpa.free(fallback_url);
            meta_res = curlFetchWithStatus(gpa, io, env_map, fallback_url, "application/vnd.github+json", curl_cfg_opt, "30") catch |err| {
                const msg = try gpa.print("failed to reach GitHub API ({s}).", .{@errorName(err)});
                defer gpa.free(msg);
                printPluginErr(err_out, json_mode, msg);
                return serve_mod.ExitCode.runtime_error;
            };
        }
        defer meta_res.deinit(gpa);

        const http_code = meta_res.http_code orelse 0;
        if (meta_res.exit_code != 0 or http_code != 200) {
            const msg = if (http_code == 404)
                try gpa.print("no GitHub Release found for '{s}' (HTTP 404). If installing offline or pre-release, pass `--from <path/to/zbit-plugin-*.tar.gz>`.", .{repo_slug})
            else
                try gpa.print("failed to query GitHub Release for '{s}' (curl exit {d}, HTTP {d}).", .{ repo_slug, meta_res.exit_code, http_code });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        }

        var rinfo = parsePluginReleaseMetadataJson(gpa, meta_res.stdout_body, asset_prefix, expected_name) catch |err| {
            const msg = switch (err) {
                error.AmbiguousReleaseAsset => "release contains multiple matching or ambiguous .tar.gz assets; pass --from with the exact bundle.",
                else => "invalid release metadata JSON from GitHub API.",
            };
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        };
        defer rinfo.deinit(gpa);

        if (!matchesRequestedPluginReleaseTag(version_arg, rinfo.tag_name, used_v_fallback)) {
            const msg = try gpa.print("release tag '{s}' returned by GitHub does not match requested --version '{s}'.", .{ rinfo.tag_name, version_arg });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        }

        const asset_name = rinfo.asset_name orelse {
            const msg = try gpa.print("release {s} in '{s}' has no matching .tar.gz plugin bundle.", .{ rinfo.tag_name, repo_slug });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        };
        const asset_url = rinfo.asset_api_url orelse rinfo.asset_browser_url orelse {
            printPluginErr(err_out, json_mode, "missing download URL for plugin release asset.");
            return serve_mod.ExitCode.runtime_error;
        };
        const asset_accept: []const u8 = if (rinfo.asset_api_url != null) "application/octet-stream" else "*/*";

        if (rinfo.asset_size > max_plugin_archive_bytes) {
            const msg = try gpa.print("plugin archive '{s}' ({d} bytes) exceeds 64 MiB compressed limit.", .{ asset_name, rinfo.asset_size });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        }

        const archive_path = try std.fs.path.join(gpa, &.{ tmp_dir, asset_name });
        defer gpa.free(archive_path);
        var dl_res = try curlDownloadFile(gpa, io, env_map, asset_url, asset_accept, curl_cfg_opt, archive_path, !json_mode, max_plugin_archive_bytes);
        defer dl_res.deinit(gpa);
        if (!dl_res.ok) {
            const msg = try gpa.print("failed to download '{s}' (curl exit {d}).", .{ asset_name, dl_res.exit_code });
            defer gpa.free(msg);
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        }

        const sum_url_opt = rinfo.sha_api_url orelse rinfo.sha_browser_url orelse rinfo.checksums_api_url orelse rinfo.checksums_browser_url;
        if (sum_url_opt) |sum_url| {
            const sum_accept: []const u8 = if (rinfo.sha_api_url != null or rinfo.checksums_api_url != null) "application/octet-stream" else "*/*";
            var sum_res = try curlFetchWithStatus(gpa, io, env_map, sum_url, sum_accept, curl_cfg_opt, "30");
            defer sum_res.deinit(gpa);
            if (sum_res.exit_code != 0 or (sum_res.http_code orelse 0) != 200) {
                printPluginErr(err_out, json_mode, "failed to download release checksum file.");
                return serve_mod.ExitCode.runtime_error;
            }
            const expected_sha = parseSha256HexForAsset(sum_res.stdout_body, asset_name) orelse {
                printPluginErr(err_out, json_mode, "missing checksum entry for downloaded plugin asset.");
                return serve_mod.ExitCode.runtime_error;
            };
            const actual_sha = try computeFileSha256Hex(io, archive_path);
            if (!std.mem.eql(u8, &expected_sha, &actual_sha)) {
                printPluginErr(err_out, json_mode, "SHA-256 checksum mismatch for downloaded plugin archive.");
                return serve_mod.ExitCode.runtime_error;
            }
            sha_verified = true;
        }

        const extract_dir = try std.fs.path.join(gpa, &.{ tmp_dir, "extract" });
        errdefer gpa.free(extract_dir);
        if (!try extractPluginArchive(gpa, io, env_map, archive_path, extract_dir, json_mode, err_out)) {
            gpa.free(extract_dir);
            return serve_mod.ExitCode.runtime_error;
        }
        source_dir_owned = extract_dir;
        source_dir_slice = extract_dir;
    }

    const BootstrapCtx = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        env_map: *std.process.Environ.Map,
        err_out: *std.Io.Writer,
    };
    var boot_ctx: BootstrapCtx = .{
        .gpa = gpa,
        .io = io,
        .env_map = env_map,
        .err_out = err_out,
    };
    const boot_cb = struct {
        fn run(raw_ctx: *anyopaque, install_dir: []const u8) bool {
            const c: *BootstrapCtx = @ptrCast(@alignCast(raw_ctx));
            return bootstrapPluginPythonEnv(c.gpa, c.io, c.env_map, install_dir, c.err_out);
        }
    }.run;

    var install_res = ext_mod.installPluginFromExtractedDir(gpa, io, cfg_dir, expected_name, source_dir_slice, .{
        .allow_replace = force,
        .official_provenance = official_provenance,
        .post_install_hook = boot_cb,
        .post_install_ctx = @ptrCast(&boot_ctx),
    }) catch |err| {
        const msg = switch (err) {
            error.OverlappingPluginSourceDir => try gpa.dupe(u8, "plugin source directory overlaps with ZBIT_CONFIG_DIR/plugins; move bundle outside config directory."),
            else => try gpa.print("failed to install plugin ({s}).", .{@errorName(err)}),
        };
        defer gpa.free(msg);
        printPluginErr(err_out, json_mode, msg);
        return serve_mod.ExitCode.runtime_error;
    };
    defer install_res.deinit(gpa);

    const uv_synced = install_res.post_install_ok;

    if (json_mode) {
        try out.writeAll("{\"ok\":true,\"name\":");
        try std.json.Stringify.encodeJsonString(install_res.name, .{}, out);
        try out.writeAll(",\"version\":");
        try std.json.Stringify.encodeJsonString(install_res.version, .{}, out);
        try out.writeAll(",\"install_dir\":");
        try std.json.Stringify.encodeJsonString(install_res.install_dir, .{}, out);
        try out.writeAll(",\"entrypoint\":");
        try std.json.Stringify.encodeJsonString(install_res.entrypoint, .{}, out);
        try out.print(",\"replaced\":{},\"sha256_verified\":{},\"uv_synced\":{}", .{
            install_res.replaced,
            sha_verified,
            uv_synced,
        });
        try out.writeAll("}\n");
    } else {
        try out.print("Installed plugin '{s}' v{s} -> {s}\n", .{
            install_res.name,
            install_res.version,
            install_res.install_dir,
        });
        if (sha_verified) try out.writeAll("  SHA-256 verified.\n");
        if (uv_synced) try out.writeAll("  Python environment synced (`uv sync --locked`).\n");
    }
    return serve_mod.ExitCode.ok;
}

fn execPluginCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: PluginAction,
    target: []const u8,
    from_path: []const u8,
    repo_arg: []const u8,
    version_arg: []const u8,
    force: bool,
    cwd: []const u8,
    json_mode: bool,
    run_args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    return execPluginCmdInner(
        gpa,
        io,
        env_map,
        action,
        target,
        from_path,
        repo_arg,
        version_arg,
        force,
        cwd,
        json_mode,
        run_args,
        out,
        err_out,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var msg_buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "plugin command failed ({s}).", .{@errorName(err)}) catch "plugin command failed.";
            printPluginErr(err_out, json_mode, msg);
            return serve_mod.ExitCode.runtime_error;
        },
    };
}

fn execPluginCmdInner(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: PluginAction,
    target: []const u8,
    from_path: []const u8,
    repo_arg: []const u8,
    version_arg: []const u8,
    force: bool,
    cwd: []const u8,
    json_mode: bool,
    run_args: []const []const u8,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    switch (action) {
        .add => return execPluginAdd(gpa, io, env_map, target, from_path, repo_arg, version_arg, force, json_mode, out, err_out),
        .enable, .disable => {
            const cfg_dir = try resolveConfigDir(gpa, env_map);
            defer gpa.free(cfg_dir);
            const eff_name = ext_mod.resolveTargetPluginName(gpa, io, cfg_dir, target);
            const want_enabled = (action == .enable);
            ext_mod.setPluginEnabledExact(gpa, io, cfg_dir, eff_name, want_enabled) catch |err| switch (err) {
                error.PluginNotFound => {
                    const msg = try gpa.print("plugin '{s}' is not installed.", .{target});
                    defer gpa.free(msg);
                    printPluginErr(err_out, json_mode, msg);
                    return serve_mod.ExitCode.runtime_error;
                },
                else => {
                    const msg = try gpa.print("failed to update plugin '{s}' ({s}).", .{ target, @errorName(err) });
                    defer gpa.free(msg);
                    printPluginErr(err_out, json_mode, msg);
                    return serve_mod.ExitCode.runtime_error;
                },
            };
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"name\":");
                try std.json.Stringify.encodeJsonString(eff_name, .{}, out);
                try out.print(",\"enabled\":{}", .{want_enabled});
                try out.writeAll("}\n");
            } else {
                try out.print("{s} plugin '{s}'.\n", .{ if (want_enabled) "Enabled" else "Disabled", eff_name });
            }
            return serve_mod.ExitCode.ok;
        },
        .remove => {
            const cfg_dir = try resolveConfigDir(gpa, env_map);
            defer gpa.free(cfg_dir);
            const eff_name = ext_mod.resolveRemovableTargetPluginName(gpa, io, cfg_dir, target);
            const removed = ext_mod.removeInstalledPluginExact(gpa, io, cfg_dir, eff_name) catch |err| {
                const msg = try gpa.print("failed to remove plugin '{s}' ({s}).", .{ target, @errorName(err) });
                defer gpa.free(msg);
                printPluginErr(err_out, json_mode, msg);
                return serve_mod.ExitCode.runtime_error;
            };
            if (!removed) {
                const msg = try gpa.print("plugin '{s}' is not installed.", .{eff_name});
                defer gpa.free(msg);
                printPluginErr(err_out, json_mode, msg);
                return serve_mod.ExitCode.runtime_error;
            }
            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"removed\":true,\"name\":");
                try std.json.Stringify.encodeJsonString(eff_name, .{}, out);
                try out.writeAll("}\n");
            } else {
                try out.print("Removed plugin '{s}'.\n", .{eff_name});
            }
            return serve_mod.ExitCode.ok;
        },
        .list, .inspect => {
            const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
            defer gpa.free(canon_cwd);
            var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{ .read_only_discovery = true, .discovery_lock_timeout_ms = 1_000 });
            defer ext.deinit();

            switch (action) {
                .list => {
                    if (ext.plugin_discovery_error) |derr| {
                        printPluginErr(err_out, json_mode, derr);
                        return serve_mod.ExitCode.runtime_error;
                    }
                    ext.refreshPluginMcpCounts(io);
                    if (json_mode) {
                        try out.writeAll("{\"plugins\":[");
                        var first = true;
                        for (ext.plugins.items) |p| {
                            if (!first) try out.writeByte(',');
                            first = false;
                            try writePluginEntryJson(out, p);
                        }
                        for (ext_mod.OFFICIAL_PLUGINS) |spec| {
                            if (ext.findPlugin(spec.name) != null) continue;
                            if (!first) try out.writeByte(',');
                            first = false;
                            try out.writeAll("{\"name\":");
                            try std.json.Stringify.encodeJsonString(spec.name, .{}, out);
                            try out.writeAll(",\"repo\":");
                            try std.json.Stringify.encodeJsonString(spec.repo, .{}, out);
                            try out.writeAll(",\"description\":");
                            try std.json.Stringify.encodeJsonString(spec.description, .{}, out);
                            try out.writeAll(",\"installed\":false,\"enabled\":false,\"official\":true}");
                        }
                        try out.writeAll("]}\n");
                    } else {
                        try out.print("Installed plugins ({d}):\n", .{ext.plugins.items.len});
                        for (ext.plugins.items) |p| {
                            const status = if (p.enabled) "enabled" else "disabled";
                            const tag = if (p.official) "official" else "local";
                            try out.print("  - {s} v{s} [{s}, {s}] (mcp={d}, hooks={d}, skills={d}, cmds={d}, agents={d})\n    {s}\n", .{
                                p.name,
                                p.version,
                                status,
                                tag,
                                p.mcp_servers_count,
                                p.hooks_count,
                                p.skills_count,
                                p.commands_count,
                                p.agents_count,
                                p.dir_path,
                            });
                        }
                        var any_avail = false;
                        for (ext_mod.OFFICIAL_PLUGINS) |spec| {
                            if (ext.findPlugin(spec.name) != null) continue;
                            if (!any_avail) {
                                try out.writeAll("\nAvailable official plugins (install with `zbit plugin add <name>`):\n");
                                any_avail = true;
                            }
                            try out.print("  - {s} ({s}): {s}\n", .{ spec.name, spec.repo, spec.description });
                        }
                    }
                    return serve_mod.ExitCode.ok;
                },
                .inspect => {
                    if (ext.plugin_discovery_error) |derr| {
                        printPluginErr(err_out, json_mode, derr);
                        return serve_mod.ExitCode.runtime_error;
                    }
                    ext.refreshPluginMcpCounts(io);
                    const cfg_dir = try resolveConfigDir(gpa, env_map);
                    defer gpa.free(cfg_dir);
                    const eff_name = ext_mod.resolveTargetPluginName(gpa, io, cfg_dir, target);
                    var found_pl: ?*const ext_mod.PluginEntry = null;
                    for (ext.plugins.items) |*cand| {
                        if (std.mem.eql(u8, cand.name, eff_name)) {
                            found_pl = cand;
                            break;
                        }
                    }
                    const pl = found_pl orelse {
                        if (ext_mod.hasPendingPluginRecovery(gpa, io, cfg_dir, eff_name)) {
                            const msg = try gpa.print("plugin '{s}' has an interrupted update pending recovery; run 'zbit plugin run {s}' or 'zbit plugin enable {s}' to recover it.", .{ eff_name, eff_name, eff_name });
                            defer gpa.free(msg);
                            printPluginErr(err_out, json_mode, msg);
                        } else if (ext_mod.resolveOfficialPlugin(eff_name)) |spec| {
                            const msg = try gpa.print("official plugin '{s}' is not installed. Install with: zbit plugin add {s}", .{ spec.name, spec.name });
                            defer gpa.free(msg);
                            printPluginErr(err_out, json_mode, msg);
                        } else {
                            const msg = try gpa.print("plugin '{s}' is not installed.", .{eff_name});
                            defer gpa.free(msg);
                            printPluginErr(err_out, json_mode, msg);
                        }
                        return serve_mod.ExitCode.runtime_error;
                    };
                    if (json_mode) {
                        try writePluginEntryJson(out, pl.*);
                        try out.writeByte('\n');
                    } else {
                        try out.print("name:        {s}\n", .{pl.name});
                        try out.print("version:     {s}\n", .{pl.version});
                        try out.print("enabled:     {}\n", .{pl.enabled});
                        try out.print("official:    {}\n", .{pl.official});
                        try out.print("dir_path:    {s}\n", .{pl.dir_path});
                        if (pl.entrypoint.len > 0) try out.print("entrypoint:  {s}\n", .{pl.entrypoint});
                        if (pl.description.len > 0) try out.print("description: {s}\n", .{pl.description});
                        try out.print("components:  mcp={d}, hooks={d}, skills={d}, commands={d}, agents={d}\n", .{
                            pl.mcp_servers_count,
                            pl.hooks_count,
                            pl.skills_count,
                            pl.commands_count,
                            pl.agents_count,
                        });
                    }
                    return serve_mod.ExitCode.ok;
                },
                else => unreachable,
            }
        },
        .run => {
            const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
            defer gpa.free(canon_cwd);
            const cfg_dir = try resolveConfigDir(gpa, env_map);
            defer gpa.free(cfg_dir);
            var prep = ext_mod.preparePluginRunAlloc(gpa, io, cfg_dir, target) catch |err| {
                const msg = switch (err) {
                    error.PluginNotFound => try gpa.print("plugin '{s}' is not installed.", .{target}),
                    error.PluginDisabled => try gpa.print("plugin '{s}' is disabled. Enable it with: zbit plugin enable {s}", .{ target, target }),
                    error.InvalidPluginEntrypoint => try gpa.print("plugin '{s}' does not declare a valid executable 'entrypoint' in zbit-plugin.json.", .{target}),
                    else => try gpa.print("plugin '{s}' cannot run safely ({s}).", .{ target, @errorName(err) }),
                };
                defer gpa.free(msg);
                printPluginErr(err_out, false, msg);
                return serve_mod.ExitCode.runtime_error;
            };
            defer prep.deinit(gpa);

            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.append(gpa, prep.entrypoint);
            try argv.appendSlice(gpa, run_args);

            var child = std.process.spawn(io, .{
                .argv = argv.items,
                .cwd = .{ .path = canon_cwd },
                .environ_map = env_map,
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
            }) catch |err| {
                prep.releaseLock();
                const msg = try gpa.print("failed to launch '{s}' ({s}).", .{ prep.entrypoint, @errorName(err) });
                defer gpa.free(msg);
                printPluginErr(err_out, false, msg);
                return serve_mod.ExitCode.runtime_error;
            };
            prep.releaseLock();
            const term = try child.wait(io);
            return switch (term) {
                .exited => |c| c,
                else => serve_mod.ExitCode.runtime_error,
            };
        },
    }
}

test "parseCliArgs update flags, compareSemver, release JSON parsing, and SHA256SUMS extraction" {
    const gpa = std.testing.allocator;

    const up1 = try parseCliArgs(&.{ "zbit", "update" });
    try std.testing.expect(up1 == .update and !up1.update.check_only and !up1.update.force and !up1.update.yes and !up1.update.json_mode);

    const up2 = try parseCliArgs(&.{ "zbit", "-u", "--check", "--force", "-y", "v0.2.0", "--repo", "foo/bar", "--json" });
    try std.testing.expect(up2 == .update);
    try std.testing.expect(up2.update.check_only);
    try std.testing.expect(up2.update.force);
    try std.testing.expect(up2.update.yes);
    try std.testing.expect(up2.update.json_mode);
    try std.testing.expectEqualStrings("v0.2.0", up2.update.target_version);
    try std.testing.expectEqualStrings("foo/bar", up2.update.repo);
    const up3 = try parseCliArgs(&.{ "zbit", "update", "--yes" });
    try std.testing.expect(up3 == .update and up3.update.yes);
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--bogus" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--version" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "-v" }));

    try std.testing.expectEqual(std.math.Order.eq, compareSemver("v0.1.0", "0.1.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("v0.2.0", "0.1.9"));
    try std.testing.expectEqual(std.math.Order.lt, compareSemver("0.1.0-rc1", "v0.1.0"));

    const sample_json =
        \\{
        \\  "tag_name": "v0.2.0",
        \\  "body": "  Highlights:\n- Added updater UX\n- Fixed bug  ",
        \\  "assets": [
        \\    {"name": "zbit-v0.2.0-linux-x86_64.tar.gz", "size": 5033165, "url": "https://api.github.com/repos/lll1412/zbit/releases/assets/101", "browser_download_url": "https://github.com/lll1412/zbit/releases/download/v0.2.0/zbit-v0.2.0-linux-x86_64.tar.gz"},
        \\    {"name": "SHA256SUMS.txt", "size": 256, "url": "https://api.github.com/repos/lll1412/zbit/releases/assets/102", "browser_download_url": "https://github.com/lll1412/zbit/releases/download/v0.2.0/SHA256SUMS.txt"}
        \\  ]
        \\}
    ;
    var rinfo = try parseReleaseMetadataJson(gpa, sample_json, "zbit-v0.2.0-linux-x86_64.tar.gz");
    defer rinfo.deinit(gpa);
    try std.testing.expectEqualStrings("v0.2.0", rinfo.tag_name);
    try std.testing.expectEqual(@as(u64, 5033165), rinfo.asset_size);
    try std.testing.expectEqualStrings("Highlights:\n- Added updater UX\n- Fixed bug", rinfo.body.?);
    try std.testing.expectEqualStrings("zbit-v0.2.0-linux-x86_64.tar.gz, SHA256SUMS.txt", rinfo.available_assets.?);
    try std.testing.expectEqualStrings("https://api.github.com/repos/lll1412/zbit/releases/assets/101", rinfo.asset_api_url.?);
    try std.testing.expectEqualStrings("https://api.github.com/repos/lll1412/zbit/releases/assets/102", rinfo.checksums_api_url.?);

    var sz_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("unknown size", formatBytesHuman(&sz_buf, 0));
    try std.testing.expectEqualStrings("512 B", formatBytesHuman(&sz_buf, 512));
    try std.testing.expectEqualStrings("2 KiB", formatBytesHuman(&sz_buf, 2048));
    try std.testing.expectEqualStrings("4.8 MiB", formatBytesHuman(&sz_buf, 5033165));

    try std.testing.expect(parseConfirmAnswer(""));
    try std.testing.expect(parseConfirmAnswer("  y\n"));
    try std.testing.expect(parseConfirmAnswer("YES"));
    try std.testing.expect(!parseConfirmAnswer("n"));
    try std.testing.expect(!parseConfirmAnswer("no"));

    const sp1 = splitCurlBodyAndHttpCode("{\"tag_name\":\"v0.3.0\"}\n200\n");
    try std.testing.expectEqualStrings("{\"tag_name\":\"v0.3.0\"}", sp1.body);
    try std.testing.expectEqual(@as(?u16, 200), sp1.http_code);
    const sp2 = splitCurlBodyAndHttpCode("404\n");
    try std.testing.expectEqualStrings("", sp2.body);
    try std.testing.expectEqual(@as(?u16, 404), sp2.http_code);
    const sp3 = splitCurlBodyAndHttpCode("corrupt-body");
    try std.testing.expectEqual(@as(?u16, null), sp3.http_code);

    const sums = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  zbit-v0.2.0-linux-x86_64.tar.gz\n";
    const parsed_sha = extractExpectedSha256(sums, "zbit-v0.2.0-linux-x86_64.tar.gz").?;
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", &parsed_sha);
    try std.testing.expectEqual(@as(?[64]u8, null), extractExpectedSha256(sums, "other.tar.gz"));

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src_p = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "src.bin" });
    defer gpa.free(src_p);
    const dst_p = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "dst.bin" });
    defer gpa.free(dst_p);
    try tmp.dir.writeFile(io, .{ .sub_path = "src.bin", .data = "abc" });
    const sha_abc = try computeFileSha256Hex(io, src_p);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &sha_abc);
    try installBinaryAtomic(io, src_p, dst_p);
    const copied_bytes = try std.Io.Dir.cwd().readFileAlloc(io, dst_p, gpa, .limited(1024));
    defer gpa.free(copied_bytes);
    try std.testing.expectEqualStrings("abc", copied_bytes);
}

test "ZBIT_VERSION literal stays in sync with ext.ZBIT_VERSION exposed over config/get" {
    try std.testing.expectEqualStrings(ZBIT_VERSION, ext_mod.ZBIT_VERSION);
}

test "resolveWorkspaceResumeTarget resolves continue_latest, exact ID, partial ID, title, missing, and ambiguous" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sessions" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    // 1. Empty workspace -> -c reports no_previous_for_continue; --resume reports not_found
    {
        var r_empty = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .interactive);
        defer r_empty.deinit(gpa);
        try std.testing.expect(r_empty == .no_previous_for_continue);

        var r_miss = try resolveWorkspaceResumeTarget(gpa, io, sdir, "s_missing", .none);
        defer r_miss.deinit(gpa);
        try std.testing.expect(r_miss == .not_found);
    }

    // 2. Two sessions -> -c picks newest; exact, suffix, title, ambiguous all behave cleanly
    const p1 = try std.fs.path.join(gpa, &.{ sdir, "s_1700000100_1_111.wal" });
    defer gpa.free(p1);
    {
        var w1 = try store_mod.WalWriter.open(io, p1);
        defer w1.deinit(io);
        _ = try w1.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"alpha task\"}" });
    }
    const p2 = try std.fs.path.join(gpa, &.{ sdir, "s_1700000200_1_222.wal" });
    defer gpa.free(p2);
    {
        var w2 = try store_mod.WalWriter.open(io, p2);
        defer w2.deinit(io);
        _ = try w2.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"beta task\"}" });
    }

    {
        var r_cont = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .interactive);
        defer r_cont.deinit(gpa);
        try std.testing.expectEqualStrings("s_1700000200_1_222", r_cont.matched.id);

        // Reading an old conversation and closing it must not affect headless runs.
        try rememberTuiSession(io, sdir, p2);
        const dotted = try gpa.print("{s}/./{s}", .{ sdir, std.Io.Dir.path.basename(p1) });
        defer gpa.free(dotted);
        var explicit = try resolveWorkspaceResumeTarget(gpa, io, sdir, dotted, .none);
        defer explicit.deinit(gpa);
        try rememberTuiSession(io, sdir, explicit.matched.path);
        try std.testing.expect(indexedSession(io, gpa, sdir, explicit.matched.path));
        const failed = try std.fs.path.join(gpa, &.{ sdir, "s_1700000300_1_333.wal" });
        defer gpa.free(failed);
        var empty = try store_mod.WalWriter.open(io, failed);
        defer empty.deinit(io);
        try std.testing.expect(!indexedSession(io, gpa, sdir, failed));
        _ = try empty.appendFsync(io, gpa, .{ .seq = 1, .kind = .session_meta, .payload_json = "{}" });
        try std.testing.expect(!indexedSession(io, gpa, sdir, failed));
        var r_visited = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .interactive);
        defer r_visited.deinit(gpa);
        try std.testing.expectEqualStrings(p1, r_visited.matched.path);
        var r_script = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .latest);
        defer r_script.deinit(gpa);
        try std.testing.expectEqualStrings(p2, r_script.matched.path);
        var r_explicit = try resolveWorkspaceResumeTarget(gpa, io, sdir, "s_1700000200_1_222", .interactive);
        defer r_explicit.deinit(gpa);
        try std.testing.expectEqualStrings(p2, r_explicit.matched.path);

        try rememberTuiSession(io, sdir, "unrelated/session.wal");
        const outside = try gpa.print("{s}/../{s}", .{ sdir, std.Io.Dir.path.basename(p2) });
        defer gpa.free(outside);
        try rememberTuiSession(io, sdir, outside);
        var r_local = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .interactive);
        defer r_local.deinit(gpa);
        try std.testing.expectEqualStrings(p1, r_local.matched.path);
        try tmp.dir.writeFile(io, .{ .sub_path = "sessions/" ++ last_tui_session, .data = "../s_1700000100_1_111.wal" });
        var r_invalid = try resolveWorkspaceResumeTarget(gpa, io, sdir, "", .interactive);
        defer r_invalid.deinit(gpa);
        try std.testing.expectEqualStrings(p2, r_invalid.matched.path);

        var r_exact = try resolveWorkspaceResumeTarget(gpa, io, sdir, "s_1700000100_1_111", .none);
        defer r_exact.deinit(gpa);
        try std.testing.expectEqualStrings(p1, r_exact.matched.path);

        var r_suffix = try resolveWorkspaceResumeTarget(gpa, io, sdir, "111", .none);
        defer r_suffix.deinit(gpa);
        try std.testing.expectEqualStrings("s_1700000100_1_111", r_suffix.matched.id);

        var r_title = try resolveWorkspaceResumeTarget(gpa, io, sdir, "beta", .none);
        defer r_title.deinit(gpa);
        try std.testing.expectEqualStrings("s_1700000200_1_222", r_title.matched.id);

        var r_ambig = try resolveWorkspaceResumeTarget(gpa, io, sdir, "1700000", .none);
        defer r_ambig.deinit(gpa);
        try std.testing.expect(r_ambig == .ambiguous);

        var r_wal = try resolveWorkspaceResumeTarget(gpa, io, sdir, p1, .none);
        defer r_wal.deinit(gpa);
        try std.testing.expectEqualStrings("s_1700000100_1_111", r_wal.matched.id);
    }
}

test "execSessionInspect and execDoctor are read-only on torn-tail WAL" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(cfg_dir);
    const work_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    defer gpa.free(work_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, work_dir);

    const sdir = try store_mod.computeWorkspaceSessionsDir(io, gpa, cfg_dir, work_dir);
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const wal_path = try std.fs.path.join(gpa, &.{ sdir, "s_1700000900_1_torn.wal" });
    defer gpa.free(wal_path);
    {
        var w = try store_mod.WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{
            .seq = 1,
            .kind = .turn_accepted,
            .turn_id = 1,
            .payload_json = "{\"prompt\":\"active writer\"}",
        });
    }
    {
        var f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
        defer f.close(io);
        const len = try f.length(io);
        try f.writePositionalAll(io, "deadbeef|{\"in_progress\":", len);
    }
    const before_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(1024 * 1024));
    defer gpa.free(before_bytes);

    // 1. execSessionInspect reports torn_tail without modifying the WAL file
    var inspect_out: std.Io.Writer.Allocating = .init(gpa);
    defer inspect_out.deinit();
    const inspect_rc = try execSessionInspect(gpa, io, wal_path, true, &inspect_out.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, inspect_rc);
    try std.testing.expect(std.mem.indexOf(u8, inspect_out.written(), "\"health\":\"torn_tail\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, inspect_out.written(), "\"last_seq\":1") != null);

    const after_inspect = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(1024 * 1024));
    defer gpa.free(after_inspect);
    try std.testing.expectEqualSlices(u8, before_bytes, after_inspect);

    // 2. execDoctor reports torn_tail without modifying the WAL file
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var doc_out: std.Io.Writer.Allocating = .init(gpa);
    defer doc_out.deinit();
    const doc_rc = try execDoctor(gpa, io, &env_map, "", "http://127.0.0.1:8083/v1", work_dir, true, &doc_out.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, doc_rc);
    try std.testing.expect(std.mem.indexOf(u8, doc_out.written(), "\"wal_health\":\"torn_tail\"") != null);

    const after_doctor = try std.Io.Dir.cwd().readFileAlloc(io, wal_path, gpa, .limited(1024 * 1024));
    defer gpa.free(after_doctor);
    try std.testing.expectEqualSlices(u8, before_bytes, after_doctor);
}

test "execSessionResume does not create a missing target or leave locks on invalid imports" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "missing.wal" });
    defer gpa.free(missing);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();

    const rc = try execSessionResume(gpa, io, &env_map, ".", missing, false, "", &out.writer, &err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, rc);
    try std.testing.expect(std.mem.indexOf(u8, err.written(), "not found") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing.wal", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing.wal.lock", .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "missing.wal", .data = "not a WAL" });
    const bad_rc = try execSessionResume(gpa, io, &env_map, ".", missing, false, "", &out.writer, &err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.wal_corrupt, bad_rc);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing.wal.lock", .{}));
}

test "execSessionResume acquires single lock without self-deadlock and maps contention to session_locked" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_resume" });
    defer gpa.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);

    const wal_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "s_resume.wal" });
    defer gpa.free(wal_path);
    {
        var w = try store_mod.WalWriter.openExclusive(io, wal_path);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{
            .seq = 1,
            .kind = .turn_accepted,
            .turn_id = 1,
            .payload_json = "{\"prompt\":\"resume me\"}",
        });
    }
    // Append torn tail to also verify locked resume repairs it cleanly
    {
        var f = try std.Io.Dir.cwd().openFile(io, wal_path, .{ .mode = .read_write });
        defer f.close(io);
        const len = try f.length(io);
        try f.writePositionalAll(io, "deadbeef|{\"torn\":", len);
    }

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    // 1. Resolve a listed ID under --dir and repair its torn tail without double-locking.
    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();
    const rc = try execSessionResume(gpa, io, &env_map, std.fs.path.dirname(wal_path).?, "s_resume", false, "", &out_w.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, rc);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), wal_path) != null);
    try std.testing.expectEqual(@as(usize, 0), err_w.written().len);
    try std.testing.expectEqual(store_mod.WalHealth.healthy, try store_mod.WalReader.init(wal_path).auditHealthReadOnly(io, gpa));

    var json_out: std.Io.Writer.Allocating = .init(gpa);
    defer json_out.deinit();
    const reads = store_mod.walReadCount();
    const json_rc = try execSessionResume(gpa, io, &env_map, ".", wal_path, true, "", &json_out.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, json_rc);
    try std.testing.expectEqual(@as(usize, 1), store_mod.walReadCount() - reads);
    const result = try std.json.parseFromSlice(std.json.Value, gpa, json_out.written(), .{});
    defer result.deinit();
    try std.testing.expectEqualStrings("s_resume", result.value.object.get("id").?.string);
    try std.testing.expectEqualStrings(wal_path, result.value.object.get("path").?.string);
    try std.testing.expectEqual(0, result.value.object.get("branch_generation").?.integer);

    // 2. Externally locked WAL -> execSessionResume returns ExitCode.session_locked with lock message
    const lock_path = try gpa.print("{s}.lock", .{wal_path});
    defer gpa.free(lock_path);
    var holder = try store_mod.FlockGuard.acquire(io, lock_path);
    defer holder.release();

    var out_locked: std.Io.Writer.Allocating = .init(gpa);
    defer out_locked.deinit();
    var err_locked: std.Io.Writer.Allocating = .init(gpa);
    defer err_locked.deinit();
    const locked_rc = try execSessionResume(gpa, io, &env_map, ".", wal_path, false, "", &out_locked.writer, &err_locked.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.session_locked, locked_rc);
    try std.testing.expect(std.mem.indexOf(u8, err_locked.written(), "is locked by another process") != null);
}

test "resolveWorkspaceResumeTarget exact-ID fast path skips directory WAL scan" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "fast_resume" });
    defer gpa.free(sdir);
    try std.Io.Dir.cwd().createDirPath(io, sdir);

    const p1 = try std.fs.path.join(gpa, &.{ sdir, "s_1700001000_exact.wal" });
    defer gpa.free(p1);
    {
        var w = try store_mod.WalWriter.openExclusive(io, p1);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"fast path\"}" });
    }
    const p2 = try std.fs.path.join(gpa, &.{ sdir, "s_1700002000_other.wal" });
    defer gpa.free(p2);
    {
        var w = try store_mod.WalWriter.openExclusive(io, p2);
        defer w.deinit(io);
        _ = try w.appendFsync(io, gpa, .{ .seq = 1, .kind = .turn_accepted, .turn_id = 1, .payload_json = "{\"prompt\":\"other\"}" });
    }

    // Exact session_id match with cold dir (no sessions_index.json yet) must perform 0 WAL reads
    const r0 = store_mod.walReadCount();
    var res = try resolveWorkspaceResumeTarget(gpa, io, sdir, "s_1700001000_exact", .none);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), store_mod.walReadCount() - r0);
    try std.testing.expectEqualStrings("s_1700001000_exact", res.matched.id);
    try std.testing.expectEqualStrings(p1, res.matched.path);
}

test "CLI parses --sandbox and --sandbox-enforcement with explicit overrides and doctor reports sandbox status" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. CLI parsing for --sandbox and --sandbox-enforcement
    const parsed = try parseCliArgs(&.{
        "zbit", "run", "hello", "--sandbox", "read-only", "--sandbox-enforcement", "strict",
    });
    try std.testing.expect(parsed == .run);
    try std.testing.expect(parsed.run.sandbox_explicit);
    try std.testing.expectEqual(ext_mod.SandboxMode.read_only, parsed.run.sandbox);
    try std.testing.expect(parsed.run.sandbox_enforcement_explicit);
    try std.testing.expectEqual(ext_mod.SandboxEnforcement.strict, parsed.run.sandbox_enforcement);
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "run", "hi", "--sandbox-enforcement", "bogus" }));

    // 2. loadRuntimeExt preserves global config when flags are omitted and overrides when explicit
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_dir" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    const gcfg = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = gcfg,
        .data = "{\"sandbox\":{\"enforcement\":\"strict\"}}\n",
    });

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", gdir);

    var ext_keep = try loadRuntimeExt(gpa, io, &env_map, ".", .{});
    defer ext_keep.deinit();
    try std.testing.expectEqual(ext_mod.SandboxEnforcement.strict, ext_keep.config.sandbox_enforcement);

    var ext_cli = try loadRuntimeExt(gpa, io, &env_map, ".", parsed.run);
    defer ext_cli.deinit();
    try std.testing.expectEqual(ext_mod.SandboxMode.read_only, ext_cli.config.sandbox);
    try std.testing.expectEqual(ext_mod.SandboxEnforcement.strict, ext_cli.config.sandbox_enforcement);

    // 3. doctor reports sandbox status in both JSON and text modes without inference requests
    var json_w: std.Io.Writer.Allocating = .init(gpa);
    defer json_w.deinit();
    const rc_j = try execDoctor(gpa, io, &env_map, "", "", ".", true, &json_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.cli_error, rc_j);
    try std.testing.expect(std.mem.indexOf(u8, json_w.written(), "\"error\":\"provider_not_configured\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_w.written(), "\"sandbox\":{\"mode\":\"workspace_write\",\"enforcement\":\"strict\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_w.written(), "\"inference_requests_sent\":0") != null);

    var text_w: std.Io.Writer.Allocating = .init(gpa);
    defer text_w.deinit();
    const rc_t = try execDoctor(gpa, io, &env_map, "", "", ".", false, &text_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.cli_error, rc_t);
    try std.testing.expect(std.mem.indexOf(u8, text_w.written(), "No provider configured") != null);
    try std.testing.expect(std.mem.indexOf(u8, text_w.written(), "sandbox=workspace_write/strict") != null);
}

test "BUG-01: resolveCanonicalDirAlloc fails closed on invalid roots and preserves process cwd" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var proc_cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const proc_cwd_len = try std.Io.Dir.cwd().realPath(io, &proc_cwd_buf);
    const proc_cwd_before = proc_cwd_buf[0..proc_cwd_len];

    // 1. Missing directory, empty string, and regular file all fail closed with error.InvalidWorkspaceRoot
    try std.testing.expectError(error.InvalidWorkspaceRoot, resolveCanonicalDirAlloc(gpa, io, ""));
    const missing = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "does_not_exist" });
    defer gpa.free(missing);
    try std.testing.expectError(error.InvalidWorkspaceRoot, resolveCanonicalDirAlloc(gpa, io, missing));

    try tmp.dir.writeFile(io, .{ .sub_path = "not_a_dir.txt", .data = "hi" });
    const file_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "not_a_dir.txt" });
    defer gpa.free(file_path);
    try std.testing.expectError(error.InvalidWorkspaceRoot, resolveCanonicalDirAlloc(gpa, io, file_path));

    // 2. Entry points fail closed when `-C` / cwd canonicalization fails
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    try std.testing.expectError(error.InvalidWorkspaceRoot, execDoctor(gpa, io, &env_map, "", "", missing, true, &out_w.writer));
    try std.testing.expectError(error.InvalidWorkspaceRoot, execHeadlessRun(gpa, io, &env_map, .{ .cwd = missing, .prompt = "hi" }));
    try std.testing.expectError(error.InvalidWorkspaceRoot, execDaemonRpc(gpa, io, &env_map, missing));

    // 3. Symlinked directory resolves to canonical realpath while process-global cwd remains immutable
    try tmp.dir.createDirPath(io, "real_ws");
    try tmp.dir.symLink(io, "real_ws", "link_ws", .{ .is_directory = true });
    const real_ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "real_ws" });
    defer gpa.free(real_ws_rel);
    const link_ws_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "link_ws" });
    defer gpa.free(link_ws_rel);

    const canon_real = try resolveCanonicalDirAlloc(gpa, io, real_ws_rel);
    defer gpa.free(canon_real);
    const canon_link = try resolveCanonicalDirAlloc(gpa, io, link_ws_rel);
    defer gpa.free(canon_link);
    try std.testing.expectEqualStrings(canon_real, canon_link);

    var proc_cwd_after_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const proc_cwd_after_len = try std.Io.Dir.cwd().realPath(io, &proc_cwd_after_buf);
    try std.testing.expectEqualStrings(proc_cwd_before, proc_cwd_after_buf[0..proc_cwd_after_len]);
}

test "BUG-01: mismatched -C config construction propagates canonical workspace cwd into Session.create" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_ws" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    try tmp.dir.createDirPath(io, "target_b");
    try tmp.dir.symLink(io, "target_b", "link_b", .{ .is_directory = true });
    const target_b_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "target_b" });
    defer gpa.free(target_b_rel);
    const link_b_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "link_b" });
    defer gpa.free(link_b_rel);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", gdir);

    const parsed = try parseCliArgs(&.{ "zbit", "run", "inspect", "-C", link_b_rel });
    try std.testing.expect(parsed == .run);

    const canon_b = try resolveCanonicalDirAlloc(gpa, io, parsed.run.cwd);
    defer gpa.free(canon_b);
    const expected_b = try resolveCanonicalDirAlloc(gpa, io, target_b_rel);
    defer gpa.free(expected_b);
    try std.testing.expectEqualStrings(expected_b, canon_b);

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, &env_map, canon_b, parsed.run);
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, false);
    defer reg.deinit();

    const sess_cfg = buildSessionConfig(&ext, &env_map, canon_b, "", "", "", false, false, parsed.run.max_turns, parsed.run.max_budget_tokens);
    try std.testing.expect(sess_cfg.cwd != null);
    try std.testing.expectEqualStrings(expected_b, sess_cfg.cwd.?);

    const session = try agent_mod.Session.create(&allocs, io, sess_cfg, &ext, &reg);
    defer session.deinit();
    try std.testing.expectEqualStrings(expected_b, session.effectiveCwd());
    try std.testing.expectEqualStrings(expected_b, ext.cwd);

    // Process-global cwd must NOT equal target_b
    var proc_cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const proc_cwd_len = try std.Io.Dir.cwd().realPath(io, &proc_cwd_buf);
    try std.testing.expect(!std.mem.eql(u8, expected_b, proc_cwd_buf[0..proc_cwd_len]));
}

test "auto trace dir resolution prefers owned writable insights dir else 0700 home fallback and TraceRuntime flushes process_exit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "insights_ok");
    const insights_abs = try tmp.dir.realPathFileAlloc(io, "insights_ok", gpa);
    defer gpa.free(insights_abs);

    try tmp.dir.createDirPath(io, "home");
    const home_abs = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home_abs);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", home_abs);

    // 1. Existing owned/writable dir wins
    const chosen1 = try resolveAutoTraceDirAlloc(gpa, io, &env_map, insights_abs);
    defer gpa.free(chosen1);
    try std.testing.expectEqualStrings(insights_abs, chosen1);

    // 2. Missing dir falls back to <home>/.local/share/zbit/traces with 0700
    const missing_abs = try std.fs.path.join(gpa, &.{ home_abs, "does_not_exist" });
    defer gpa.free(missing_abs);
    const chosen2 = try resolveAutoTraceDirAlloc(gpa, io, &env_map, missing_abs);
    defer gpa.free(chosen2);
    const expected_fb = try std.fs.path.join(gpa, &.{ home_abs, ".local", "share", "zbit", "traces" });
    defer gpa.free(expected_fb);
    try std.testing.expectEqualStrings(expected_fb, chosen2);

    var fb_dir = try std.Io.Dir.openDirAbsolute(io, chosen2, .{});
    defer fb_dir.close(io);
    const fb_st = try fb_dir.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), fb_st.permissions.toMode() & 0o777);

    // 3. Async TraceRuntime writes queued lines, emits process_exit, and flushes cleanly
    const trace_path = try std.fs.path.join(gpa, &.{ chosen2, "trace-test.jsonl" });
    defer gpa.free(trace_path);
    try std.testing.expect(mem_mod.initTraceFile(io, trace_path, .fromMode(0o600)));
    var rt: TraceRuntime = .{};
    defer rt.shutdown(io);
    try rt.ensureStarted(io);
    mem_mod.tryEmitTraceJsonLine(io, .ui, "{\"type\":\"ui_action\",\"action\":\"panel_open\"}");
    rt.shutdown(io);

    const file_st = try std.Io.Dir.cwd().statFile(io, trace_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_st.permissions.toMode() & 0o777);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(64 * 1024));
    defer gpa.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"type\":\"ui_action\"") != null);
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        try std.testing.expect(std.mem.indexOf(u8, got, "\"type\":\"memory_sample\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "\"rss_kb\":") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, got, "\"type\":\"process_exit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"dropped_events\":0") != null);
}

test "parseCliArgs plugin subcommands, ext plugin delegation, and release JSON matching" {
    const gpa = std.testing.allocator;

    const p_list = try parseCliArgs(&.{ "zbit", "plugin", "list", "--json" });
    try std.testing.expect(p_list == .plugin);
    try std.testing.expectEqual(PluginAction.list, p_list.plugin.action);
    try std.testing.expect(p_list.plugin.json_mode);

    const p_ext = try parseCliArgs(&.{ "zbit", "ext", "plugin", "list", "--json" });
    try std.testing.expect(p_ext == .plugin);
    try std.testing.expectEqual(PluginAction.list, p_ext.plugin.action);
    try std.testing.expect(p_ext.plugin.json_mode);

    const p_add = try parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--from", "/tmp/pkg.tar.gz", "--force", "--json" });
    try std.testing.expect(p_add == .plugin);
    try std.testing.expectEqual(PluginAction.add, p_add.plugin.action);
    try std.testing.expectEqualStrings("insights", p_add.plugin.target);
    try std.testing.expectEqualStrings("/tmp/pkg.tar.gz", p_add.plugin.from_path);
    try std.testing.expect(p_add.plugin.force);
    try std.testing.expect(p_add.plugin.json_mode);

    const p_add_ver = try parseCliArgs(&.{ "zbit", "plugin", "add", "zbit-insights", "--version", "v0.1.0" });
    try std.testing.expect(p_add_ver == .plugin);
    try std.testing.expectEqualStrings("zbit-insights", p_add_ver.plugin.target);
    try std.testing.expectEqualStrings("v0.1.0", p_add_ver.plugin.version);

    const p_en = try parseCliArgs(&.{ "zbit", "plugin", "enable", "insights" });
    try std.testing.expect(p_en == .plugin and p_en.plugin.action == .enable);
    const p_dis = try parseCliArgs(&.{ "zbit", "plugin", "disable", "insights" });
    try std.testing.expect(p_dis == .plugin and p_dis.plugin.action == .disable);
    const p_rm = try parseCliArgs(&.{ "zbit", "plugin", "remove", "insights" });
    try std.testing.expect(p_rm == .plugin and p_rm.plugin.action == .remove);
    const p_insp = try parseCliArgs(&.{ "zbit", "plugin", "inspect", "insights", "--json" });
    try std.testing.expect(p_insp == .plugin and p_insp.plugin.action == .inspect and p_insp.plugin.json_mode);

    const p_run = try parseCliArgs(&.{ "zbit", "plugin", "run", "insights", "plugin", "status", "--json" });
    try std.testing.expect(p_run == .plugin and p_run.plugin.action == .run);
    try std.testing.expectEqualStrings("insights", p_run.plugin.target);
    try std.testing.expectEqual(@as(usize, 3), p_run.plugin.run_args.len);
    try std.testing.expectEqualStrings("plugin", p_run.plugin.run_args[0]);
    try std.testing.expectEqualStrings("status", p_run.plugin.run_args[1]);
    try std.testing.expectEqualStrings("--json", p_run.plugin.run_args[2]);

    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "plugin", "add" }));
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "plugin", "run" }));

    const rel_json =
        \\{
        \\  "tag_name": "v0.1.0",
        \\  "assets": [
        \\    {"name": "zbit-plugin-insights-v0.1.0.tar.gz", "size": 464580, "url": "https://api.github.com/repos/lll1412/zbit-insights/releases/assets/1", "browser_download_url": "https://github.com/lll1412/zbit-insights/releases/download/v0.1.0/zbit-plugin-insights-v0.1.0.tar.gz"},
        \\    {"name": "zbit-plugin-insights-v0.1.0.tar.gz.sha256", "size": 100, "url": "https://api.github.com/repos/lll1412/zbit-insights/releases/assets/2", "browser_download_url": "https://github.com/lll1412/zbit-insights/releases/download/v0.1.0/zbit-plugin-insights-v0.1.0.tar.gz.sha256"}
        \\  ]
        \\}
    ;
    var rinfo = try parsePluginReleaseMetadataJson(gpa, rel_json, "zbit-plugin-insights-", "insights");
    defer rinfo.deinit(gpa);
    try std.testing.expectEqualStrings("v0.1.0", rinfo.tag_name);
    try std.testing.expectEqualStrings("zbit-plugin-insights-v0.1.0.tar.gz", rinfo.asset_name.?);
    try std.testing.expectEqualStrings("https://api.github.com/repos/lll1412/zbit-insights/releases/assets/2", rinfo.sha_api_url.?);

    // Test execPluginAdd requires --force to replace existing installation
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "cfg");
        const cfg_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "cfg", gpa);
        defer gpa.free(cfg_abs);
        {
            var cfg_d = try std.Io.Dir.openDirAbsolute(std.testing.io, cfg_abs, .{ .iterate = true });
            defer cfg_d.close(std.testing.io);
            try cfg_d.setPermissions(std.testing.io, .fromMode(0o700));
        }
        try tmp.dir.createDirPath(std.testing.io, "bundle/bin");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bundle/bin/cli", .data = "#!/bin/sh\npwd > ran_cwd.txt\n" });
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "bundle/zbit-plugin.json",
            .data = "{\"name\":\"myplug\",\"version\":\"1.0.0\",\"entrypoint\":\"bin/cli\"}\n",
        });
        const bundle_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "bundle", gpa);
        defer gpa.free(bundle_abs);

        var env_map: std.process.Environ.Map = .init(gpa);
        defer env_map.deinit();
        try env_map.put("ZBIT_CONFIG_DIR", cfg_abs);
        try env_map.put("HOME", cfg_abs);
        try env_map.put("TMPDIR", "/tmp");

        var out_w: std.Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var err_w: std.Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();

        const code1 = try execPluginAdd(gpa, std.testing.io, &env_map, "myplug", bundle_abs, "", "", false, true, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.ok, code1);

        // Without --force, replacing existing fails
        const code_no_force = try execPluginAdd(gpa, std.testing.io, &env_map, "myplug", bundle_abs, "", "", false, true, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, code_no_force);

        // With --force, replacement succeeds
        const code_force = try execPluginAdd(gpa, std.testing.io, &env_map, "myplug", bundle_abs, "", "", true, true, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.ok, code_force);

        // execPluginCmd .run honors requested workspace cwd
        try tmp.dir.createDirPath(std.testing.io, "ws_run");
        const ws_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "ws_run", gpa);
        defer gpa.free(ws_abs);
        const code_run = try execPluginCmd(gpa, std.testing.io, &env_map, .run, "myplug", "", "", "", false, ws_abs, false, &.{}, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.ok, code_run);
        const ran_cwd_raw = try tmp.dir.readFileAlloc(std.testing.io, "ws_run/ran_cwd.txt", gpa, .limited(4096));
        defer gpa.free(ran_cwd_raw);
        try std.testing.expectEqualStrings(ws_abs, std.mem.trim(u8, ran_cwd_raw, " \t\r\n"));

        // help plugin topic parses cleanly
        const p_help = try parseCliArgs(&.{ "zbit", "help", "plugin" });
        try std.testing.expect(p_help == .help and p_help.help == .plugin);

        // invalid plugin target name rejected with cli_error without disturbing existing install
        const code_bad_name = try execPluginAdd(gpa, std.testing.io, &env_map, "Insights", bundle_abs, "", "", false, true, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.cli_error, code_bad_name);

        // createPluginTempDirAlloc handles relative TMPDIR cleanly and returns absolute path
        try tmp.dir.createDirPath(std.testing.io, "rel_tmp_dir");
        const rel_tmp_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "rel_tmp_dir", gpa);
        defer gpa.free(rel_tmp_abs);
        const orig_cwd = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", gpa);
        defer gpa.free(orig_cwd);
        const rel_sub = try std.fs.path.relative(gpa, orig_cwd, &env_map, orig_cwd, rel_tmp_abs);
        defer gpa.free(rel_sub);
        try env_map.put("TMPDIR", rel_sub);
        const created_tmp = try createPluginTempDirAlloc(gpa, std.testing.io, &env_map);
        defer {
            std.Io.Dir.cwd().deleteTree(std.testing.io, created_tmp) catch {};
            gpa.free(created_tmp);
        }
        try std.testing.expect(std.fs.path.isAbsolute(created_tmp));

        // extractPluginArchive emits valid JSON error in json_mode on invalid archive
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "corrupt.tar.gz", .data = "not a tar archive\n" });
        const corrupt_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "corrupt.tar.gz", gpa);
        defer gpa.free(corrupt_abs);
        const extract_dst = try std.fs.path.join(gpa, &.{ created_tmp, "extract" });
        defer gpa.free(extract_dst);
        var tar_err_w: std.Io.Writer.Allocating = .init(gpa);
        defer tar_err_w.deinit();
        const extracted_ok = try extractPluginArchive(gpa, std.testing.io, &env_map, corrupt_abs, extract_dst, true, &tar_err_w.writer);
        try std.testing.expect(!extracted_ok);
        const err_line = std.mem.trim(u8, tar_err_w.written(), " \t\r\n");
        try std.testing.expect(std.mem.indexOfScalar(u8, err_line, '\n') == null);
        const parsed_err = try std.json.parseFromSlice(std.json.Value, gpa, err_line, .{});
        defer parsed_err.deinit();
        try std.testing.expect(parsed_err.value == .object);
        try std.testing.expect(parsed_err.value.object.get("ok").?.bool == false);

        // extractPluginArchive emits JSON error even when `tar` cannot be spawned (missing PATH)
        var empty_path_env: std.process.Environ.Map = .init(gpa);
        defer empty_path_env.deinit();
        try empty_path_env.put("PATH", "");
        var spawn_err_w: std.Io.Writer.Allocating = .init(gpa);
        defer spawn_err_w.deinit();
        const spawn_ok = try extractPluginArchive(gpa, std.testing.io, &empty_path_env, corrupt_abs, extract_dst, true, &spawn_err_w.writer);
        try std.testing.expect(!spawn_ok);
        const spawn_err_line = std.mem.trim(u8, spawn_err_w.written(), " \t\r\n");
        const parsed_spawn_err = try std.json.parseFromSlice(std.json.Value, gpa, spawn_err_line, .{});
        defer parsed_spawn_err.deinit();
        try std.testing.expect(parsed_spawn_err.value.object.get("ok").?.bool == false);

        // encodeUrlPathSegmentAlloc and release tag verification
        const enc_tag = try encodeUrlPathSegmentAlloc(gpa, "v0.1.0#frag/1");
        defer gpa.free(enc_tag);
        try std.testing.expectEqualStrings("v0.1.0%23frag%2F1", enc_tag);
        try std.testing.expect(!matchesRequestedPluginReleaseTag("v0.1.0#frag", "v0.1.0", false));
        try std.testing.expect(matchesRequestedPluginReleaseTag("0.1.0", "v0.1.0", true));
        try std.testing.expect(!matchesRequestedPluginReleaseTag("0.1.0", "v0.2.0", true));

        // Oversized local .sha256 sidecar aborts execPluginAdd instead of silently skipping verification
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sidecar.tar.gz", .data = "dummy\n" });
        const big_sha = try gpa.alloc(u8, 9000);
        defer gpa.free(big_sha);
        @memset(big_sha, 'a');
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sidecar.tar.gz.sha256", .data = big_sha });
        const sidecar_tar_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "sidecar.tar.gz", gpa);
        defer gpa.free(sidecar_tar_abs);
        const code_bad_sha = try execPluginAdd(gpa, std.testing.io, &env_map, "sideplug", sidecar_tar_abs, "", "", false, true, &out_w.writer, &err_w.writer);
        try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, code_bad_sha);

        // resolveTrustedPluginEntrypointForRunAlloc rejects escaped symlink entrypoint before spawn
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside_bin", .data = "#!/bin/sh\nexit 0\n" });
        const out_bin_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "outside_bin", gpa);
        defer gpa.free(out_bin_abs);
        {
            const out_f = try std.Io.Dir.openFileAbsolute(std.testing.io, out_bin_abs, .{});
            defer out_f.close(std.testing.io);
            try out_f.setPermissions(std.testing.io, .fromMode(0o755));
        }
        const plug_bin_dir = try std.fs.path.join(gpa, &.{ cfg_abs, "plugins", "myplug", "bin" });
        defer gpa.free(plug_bin_dir);
        {
            var pbd = try std.Io.Dir.openDirAbsolute(std.testing.io, plug_bin_dir, .{});
            defer pbd.close(std.testing.io);
            pbd.deleteFile(std.testing.io, "cli") catch {};
            try pbd.symLink(std.testing.io, out_bin_abs, "cli", .{});
        }
        try std.testing.expectError(
            error.UnsafeSymlinkEscape,
            ext_mod.resolveTrustedPluginEntrypointForRunAlloc(gpa, std.testing.io, cfg_abs, "myplug", "bin/cli"),
        );

        // prepareIsolatedUvSyncEnv isolates plugin venv from host UV_PROJECT_ENVIRONMENT / VIRTUAL_ENV / PYTHONPATH
        var uv_host_env: std.process.Environ.Map = .init(gpa);
        defer uv_host_env.deinit();
        try uv_host_env.put("PATH", "/usr/bin:/bin");
        try uv_host_env.put("UV_PROJECT_ENVIRONMENT", "/tmp/unrelated-user-venv");
        try uv_host_env.put("VIRTUAL_ENV", "/tmp/unrelated-user-venv");
        try uv_host_env.put("PYTHONPATH", "/tmp/evil-py");
        var uv_iso = try prepareIsolatedUvSyncEnv(gpa, &uv_host_env, "/opt/zbit/plugins/insights");
        defer uv_iso.deinit();
        try std.testing.expectEqualStrings("/opt/zbit/plugins/insights/.venv", uv_iso.get("UV_PROJECT_ENVIRONMENT").?);
        try std.testing.expect(uv_iso.get("VIRTUAL_ENV") == null);
        try std.testing.expect(uv_iso.get("PYTHONPATH") == null);
        try std.testing.expectEqualStrings("/usr/bin:/bin", uv_iso.get("PATH").?);

        // parsePluginReleaseMetadataJson selects requested plugin asset in multi-bundle releases & rejects ambiguity
        const multi_rel_json =
            \\{
            \\  "tag_name": "v1.0.0",
            \\  "assets": [
            \\    {"name": "alpha-v1.0.0.tar.gz", "browser_download_url": "https://example.com/a.tar.gz"},
            \\    {"name": "zbit-plugin-beta-v1.0.0.tar.gz", "browser_download_url": "https://example.com/b.tar.gz"}
            \\  ]
            \\}
        ;
        var beta_info = try parsePluginReleaseMetadataJson(gpa, multi_rel_json, "", "beta");
        defer beta_info.deinit(gpa);
        try std.testing.expectEqualStrings("zbit-plugin-beta-v1.0.0.tar.gz", beta_info.asset_name.?);
        try std.testing.expectError(error.AmbiguousReleaseAsset, parsePluginReleaseMetadataJson(gpa, multi_rel_json, "", "gamma"));

        // inspectTarArchiveBudget rejects non-gzip inputs cleanly and accepts valid bounded tar.gz
        var ok_tar_env: std.process.Environ.Map = .init(gpa);
        defer ok_tar_env.deinit();
        try ok_tar_env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        const valid_tgz_abs = try std.fs.path.join(gpa, &.{ created_tmp, "valid.tar.gz" });
        defer gpa.free(valid_tgz_abs);
        const mk_res = try std.process.run(gpa, std.testing.io, .{
            .argv = &.{ "tar", "-czf", valid_tgz_abs, "-C", bundle_abs, "." },
            .environ_map = &ok_tar_env,
        });
        defer gpa.free(mk_res.stdout);
        defer gpa.free(mk_res.stderr);
        if (mk_res.term == .exited and mk_res.term.exited == 0) {
            var bud_err_w: std.Io.Writer.Allocating = .init(gpa);
            defer bud_err_w.deinit();
            try std.testing.expect(try inspectTarArchiveBudget(std.testing.io, valid_tgz_abs, true, &bud_err_w.writer));

            var spawn2_err_w: std.Io.Writer.Allocating = .init(gpa);
            defer spawn2_err_w.deinit();
            const spawn2_ok = try extractPluginArchive(gpa, std.testing.io, &empty_path_env, valid_tgz_abs, extract_dst, true, &spawn2_err_w.writer);
            try std.testing.expect(spawn2_ok);
            const extracted_manifest = try std.fs.path.join(gpa, &.{ extract_dst, "zbit-plugin.json" });
            defer gpa.free(extracted_manifest);
            const ex_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, extracted_manifest, gpa, .limited(4096));
            defer gpa.free(ex_raw);
            try std.testing.expect(std.mem.indexOf(u8, ex_raw, "\"myplug\"") != null);
        }
    }
}

test "native plugin pass 3: release asset dedupe and bounded local archive copy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const dup_sum_json =
        \\{
        \\  "tag_name": "v0.3.0",
        \\  "assets": [
        \\    { "name": "SHA256SUMS", "size": 64, "url": "https://api.github.com/s1", "browser_download_url": "https://dl/s1" },
        \\    { "name": "SHA256SUMS.txt", "size": 64, "url": "https://api.github.com/s2", "browser_download_url": "https://dl/s2" },
        \\    { "name": "zbit-plugin-alpha-v0.3.0.tar.gz", "size": 128, "url": "https://api.github.com/a", "browser_download_url": "https://dl/a" }
        \\  ]
        \\}
    ;
    var info = try parsePluginReleaseMetadataJson(gpa, dup_sum_json, "", "alpha");
    defer info.deinit(gpa);
    try std.testing.expectEqualStrings("https://api.github.com/s2", info.checksums_api_url.?);
    try std.testing.expectEqualStrings("https://dl/s2", info.checksums_browser_url.?);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "small.tar.gz", .data = "hello-archive" });
    try tmp.dir.writeFile(io, .{ .sub_path = "big.tar.gz", .data = "0123456789abcdef" });
    const small_src = try std.fs.path.join(gpa, &.{ tmp_abs, "small.tar.gz" });
    defer gpa.free(small_src);
    const big_src = try std.fs.path.join(gpa, &.{ tmp_abs, "big.tar.gz" });
    defer gpa.free(big_src);
    const dst = try std.fs.path.join(gpa, &.{ tmp_abs, "copied.tar.gz" });
    defer gpa.free(dst);

    try copyBoundedLocalArchiveAlloc(io, small_src, dst, 15);
    const copied = try tmp.dir.readFileAlloc(io, "copied.tar.gz", gpa, .limited(64));
    defer gpa.free(copied);
    try std.testing.expectEqualStrings("hello-archive", copied);

    try std.testing.expectError(error.ArchiveTooLarge, copyBoundedLocalArchiveAlloc(io, big_src, dst, 15));
}

test "native plugin pass 4: bounded decompressed tar stream and CLI discovery failure reporting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // 1. Decompressed tar stream limit catches archives exceeding total uncompressed bytes including headers/metadata
    try tmp.dir.createDirPath(io, "tiny_bundle");
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny_bundle/zbit-plugin.json", .data = "{\"name\":\"tiny\"}\n" });
    const tiny_src = try std.fs.path.join(gpa, &.{ tmp_abs, "tiny_bundle" });
    defer gpa.free(tiny_src);
    const tiny_tgz = try std.fs.path.join(gpa, &.{ tmp_abs, "tiny.tar.gz" });
    defer gpa.free(tiny_tgz);

    var tar_env: std.process.Environ.Map = .init(gpa);
    defer tar_env.deinit();
    try tar_env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    const mk_res = try std.process.run(gpa, io, .{
        .argv = &.{ "tar", "-czf", tiny_tgz, "-C", tiny_src, "." },
        .environ_map = &tar_env,
    });
    defer gpa.free(mk_res.stdout);
    defer gpa.free(mk_res.stderr);
    if (mk_res.term == .exited and mk_res.term.exited == 0) {
        var stream_err_w: std.Io.Writer.Allocating = .init(gpa);
        defer stream_err_w.deinit();
        // Even though entry.size is ~16 bytes, tar headers+EOF padding exceed 512 bytes total stream
        try std.testing.expect(!try inspectTarArchiveBudgetWithLimit(io, tiny_tgz, 512, true, &stream_err_w.writer));
        try std.testing.expect(std.mem.indexOf(u8, stream_err_w.written(), "uncompressed size budget") != null);
    }

    // 2. Corrupt plugins/state.json makes `plugin list --json` and `plugin inspect --json` fail with runtime_error
    try tmp.dir.createDirPath(io, "cfg/plugins");
    const cfg_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "cfg" });
    defer gpa.free(cfg_dir);
    const plugins_dir = try std.fs.path.join(gpa, &.{ cfg_dir, "plugins" });
    defer gpa.free(plugins_dir);
    for ([_][]const u8{ tmp_abs, cfg_dir, plugins_dir }) |dpath| {
        var dh = try std.Io.Dir.openDirAbsolute(io, dpath, .{ .iterate = true });
        defer dh.close(io);
        try dh.setPermissions(io, .fromMode(0o700));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/plugins/state.json", .data = "{bad-json" });
    const state_abs = try std.fs.path.join(gpa, &.{ plugins_dir, "state.json" });
    defer gpa.free(state_abs);
    {
        const sf = try std.Io.Dir.openFileAbsolute(io, state_abs, .{});
        defer sf.close(io);
        try sf.setPermissions(io, .fromMode(0o600));
    }

    var cli_env: std.process.Environ.Map = .init(gpa);
    defer cli_env.deinit();
    try cli_env.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();
    const list_rc = try execPluginCmd(gpa, io, &cli_env, .list, "", "", "", "", false, tmp_abs, true, &.{}, &out_w.writer, &err_w.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, list_rc);
    try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "state.json") != null);

    var err_w2: std.Io.Writer.Allocating = .init(gpa);
    defer err_w2.deinit();
    const insp_rc = try execPluginCmd(gpa, io, &cli_env, .inspect, "insights", "", "", "", false, tmp_abs, true, &.{}, &out_w.writer, &err_w2.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, insp_rc);
    try std.testing.expect(std.mem.indexOf(u8, err_w2.written(), "state.json") != null);

    // 3. CLI rejects --from combined with --repo or --version
    try std.testing.expectError(
        error.InvalidFlag,
        parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--from", "/tmp/a.tar.gz", "--repo", "o/r" }),
    );
    try std.testing.expectError(
        error.InvalidFlag,
        parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--from", "/tmp/a.tar.gz", "--version", "v1.0.0" }),
    );

    // 4. `plugin add zbit-insights --from <dir>` respects exact plugin name rather than alias 'insights'
    try tmp.dir.createDirPath(io, "exact_cfg");
    const exact_cfg_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "exact_cfg" });
    defer gpa.free(exact_cfg_abs);
    {
        var dcfg = try std.Io.Dir.openDirAbsolute(io, exact_cfg_abs, .{ .iterate = true });
        defer dcfg.close(io);
        try dcfg.setPermissions(io, .fromMode(0o700));
    }
    try tmp.dir.createDirPath(io, "exact_src");
    try tmp.dir.writeFile(io, .{ .sub_path = "exact_src/zbit-plugin.json", .data = "{\"name\":\"zbit-insights\",\"version\":\"0.9.0\"}\n" });
    const exact_src_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "exact_src" });
    defer gpa.free(exact_src_abs);

    var exact_env: std.process.Environ.Map = .init(gpa);
    defer exact_env.deinit();
    try exact_env.put("ZBIT_CONFIG_DIR", exact_cfg_abs);
    var add_out: std.Io.Writer.Allocating = .init(gpa);
    defer add_out.deinit();
    var add_err: std.Io.Writer.Allocating = .init(gpa);
    defer add_err.deinit();
    const add_rc = try execPluginCmd(gpa, io, &exact_env, .add, "zbit-insights", exact_src_abs, "", "", false, tmp_abs, true, &.{}, &add_out.writer, &add_err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, add_rc);
    const add_parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, add_out.written(), " \t\r\n"), .{});
    defer add_parsed.deinit();
    try std.testing.expectEqualStrings("zbit-insights", add_parsed.value.object.get("name").?.string);
}

test "native plugin pass 5: reject multi-stream tar.gz, exclusive 0700 tmpdir creation, and trash-isolated disable target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // 1. Concatenated multi-member .tar.gz archive is rejected by both inspectTarArchiveBudget and extractPluginArchive
    try tmp.dir.createDirPath(io, "m1");
    try tmp.dir.writeFile(io, .{ .sub_path = "m1/zbit-plugin.json", .data = "{\"name\":\"m1\"}\n" });
    try tmp.dir.createDirPath(io, "m2");
    try tmp.dir.writeFile(io, .{ .sub_path = "m2/extra.txt", .data = "hidden-member\n" });

    const m1_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "m1" });
    defer gpa.free(m1_dir);
    const m2_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "m2" });
    defer gpa.free(m2_dir);
    const m1_tgz = try std.fs.path.join(gpa, &.{ tmp_abs, "m1.tar.gz" });
    defer gpa.free(m1_tgz);
    const m2_tgz = try std.fs.path.join(gpa, &.{ tmp_abs, "m2.tar.gz" });
    defer gpa.free(m2_tgz);
    const concat_tgz = try std.fs.path.join(gpa, &.{ tmp_abs, "concat.tar.gz" });
    defer gpa.free(concat_tgz);

    var tar_env: std.process.Environ.Map = .init(gpa);
    defer tar_env.deinit();
    try tar_env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    const r1 = try std.process.run(gpa, io, .{ .argv = &.{ "tar", "-czf", m1_tgz, "-C", m1_dir, "." }, .environ_map = &tar_env });
    defer gpa.free(r1.stdout);
    defer gpa.free(r1.stderr);
    const r2 = try std.process.run(gpa, io, .{ .argv = &.{ "tar", "-czf", m2_tgz, "-C", m2_dir, "." }, .environ_map = &tar_env });
    defer gpa.free(r2.stdout);
    defer gpa.free(r2.stderr);

    if (r1.term == .exited and r1.term.exited == 0 and r2.term == .exited and r2.term.exited == 0) {
        const b1 = try tmp.dir.readFileAlloc(io, "m1.tar.gz", gpa, .limited(1024 * 1024));
        defer gpa.free(b1);
        const b2 = try tmp.dir.readFileAlloc(io, "m2.tar.gz", gpa, .limited(1024 * 1024));
        defer gpa.free(b2);
        const combined = try gpa.alloc(u8, b1.len + b2.len);
        defer gpa.free(combined);
        @memcpy(combined[0..b1.len], b1);
        @memcpy(combined[b1.len..], b2);
        try tmp.dir.writeFile(io, .{ .sub_path = "concat.tar.gz", .data = combined });

        var bud_err: std.Io.Writer.Allocating = .init(gpa);
        defer bud_err.deinit();
        try std.testing.expect(!try inspectTarArchiveBudget(io, concat_tgz, true, &bud_err.writer));
        try std.testing.expect(std.mem.indexOf(u8, bud_err.written(), "multi-stream") != null);

        const ext_dst = try std.fs.path.join(gpa, &.{ tmp_abs, "concat_extract" });
        defer gpa.free(ext_dst);
        var ext_err: std.Io.Writer.Allocating = .init(gpa);
        defer ext_err.deinit();
        try std.testing.expect(!try extractPluginArchive(gpa, io, &tar_env, concat_tgz, ext_dst, true, &ext_err.writer));
        try std.testing.expect(std.mem.indexOf(u8, ext_err.written(), "multi-stream") != null);
    }

    // 2. createPluginTempDirAlloc creates a fresh exclusive 0700 directory
    var tmp_env: std.process.Environ.Map = .init(gpa);
    defer tmp_env.deinit();
    try tmp_env.put("TMPDIR", tmp_abs);
    const created_a = try createPluginTempDirAlloc(gpa, io, &tmp_env);
    defer {
        std.Io.Dir.cwd().deleteTree(io, created_a) catch {};
        gpa.free(created_a);
    }
    const created_b = try createPluginTempDirAlloc(gpa, io, &tmp_env);
    defer {
        std.Io.Dir.cwd().deleteTree(io, created_b) catch {};
        gpa.free(created_b);
    }
    try std.testing.expect(!std.mem.eql(u8, created_a, created_b));
    const st_a = try std.Io.Dir.cwd().statFile(io, created_a, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o700), st_a.permissions.toMode() & 0o777);

    // 2b. Symlinked TMPDIR (like macOS `/tmp -> private/tmp`) resolves cleanly without createDirPath failure
    if (builtin.os.tag != .windows) {
        try tmp.dir.createDirPath(io, "real_tmp_sub");
        try tmp.dir.symLink(io, "real_tmp_sub", "tmp_symlink", .{ .is_directory = true });
        const tmp_link_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "tmp_symlink" });
        defer gpa.free(tmp_link_abs);
        var link_env: std.process.Environ.Map = .init(gpa);
        defer link_env.deinit();
        try link_env.put("TMPDIR", tmp_link_abs);
        const created_link = try createPluginTempDirAlloc(gpa, io, &link_env);
        defer {
            std.Io.Dir.cwd().deleteTree(io, created_link) catch {};
            gpa.free(created_link);
        }
        const st_link = try std.Io.Dir.cwd().statFile(io, created_link, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o700), st_link.permissions.toMode() & 0o777);
    }

    // 3. `plugin disable zbit-insights --json` with leftover `.trash-zbit-insights-*` resolves to active `insights`
    try tmp.dir.createDirPath(io, "cfg5");
    const cfg5_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "cfg5" });
    defer gpa.free(cfg5_abs);
    {
        var dc = try std.Io.Dir.openDirAbsolute(io, cfg5_abs, .{ .iterate = true });
        defer dc.close(io);
        try dc.setPermissions(io, .fromMode(0o700));
    }
    try tmp.dir.createDirPath(io, "ins5_src");
    try tmp.dir.writeFile(io, .{ .sub_path = "ins5_src/zbit-plugin.json", .data = "{\"name\":\"insights\",\"version\":\"1.0.0\"}\n" });
    const ins5_src_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "ins5_src" });
    defer gpa.free(ins5_src_abs);

    var env5: std.process.Environ.Map = .init(gpa);
    defer env5.deinit();
    try env5.put("ZBIT_CONFIG_DIR", cfg5_abs);
    var out5: std.Io.Writer.Allocating = .init(gpa);
    defer out5.deinit();
    var err5: std.Io.Writer.Allocating = .init(gpa);
    defer err5.deinit();
    const rc_add5 = try execPluginCmd(gpa, io, &env5, .add, "insights", ins5_src_abs, "", "", false, tmp_abs, true, &.{}, &out5.writer, &err5.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, rc_add5);

    try tmp.dir.createDirPath(io, "cfg5/plugins/.trash-zbit-insights-123-0");
    const trash5_abs = try std.fs.path.join(gpa, &.{ cfg5_abs, "plugins", ".trash-zbit-insights-123-0" });
    defer gpa.free(trash5_abs);
    {
        var td = try std.Io.Dir.openDirAbsolute(io, trash5_abs, .{ .iterate = true });
        defer td.close(io);
        try td.setPermissions(io, .fromMode(0o700));
    }

    var dis_out: std.Io.Writer.Allocating = .init(gpa);
    defer dis_out.deinit();
    var dis_err: std.Io.Writer.Allocating = .init(gpa);
    defer dis_err.deinit();
    const rc_dis = try execPluginCmd(gpa, io, &env5, .disable, "zbit-insights", "", "", "", false, tmp_abs, true, &.{}, &dis_out.writer, &dis_err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, rc_dis);
    const dis_parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, dis_out.written(), " \t\r\n"), .{});
    defer dis_parsed.deinit();
    try std.testing.expectEqualStrings("insights", dis_parsed.value.object.get("name").?.string);

    const state5_raw = try tmp.dir.readFileAlloc(io, "cfg5/plugins/state.json", gpa, .limited(4096));
    defer gpa.free(state5_raw);
    const state5_parsed = try std.json.parseFromSlice(std.json.Value, gpa, state5_raw, .{});
    defer state5_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), state5_parsed.value.object.get("disabled").?.array.items.len);
    try std.testing.expectEqualStrings("insights", state5_parsed.value.object.get("disabled").?.array.items[0].string);

    // 4. Corrupt gzip CRC32 trailer is rejected before installation
    if (r1.term == .exited and r1.term.exited == 0) {
        const b1_orig = try tmp.dir.readFileAlloc(io, "m1.tar.gz", gpa, .limited(1024 * 1024));
        defer gpa.free(b1_orig);
        if (b1_orig.len > 8) {
            const bad_crc = try gpa.dupe(u8, b1_orig);
            defer gpa.free(bad_crc);
            bad_crc[bad_crc.len - 8] ^= 0xFF;
            try tmp.dir.writeFile(io, .{ .sub_path = "badcrc.tar.gz", .data = bad_crc });
            const badcrc_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "badcrc.tar.gz" });
            defer gpa.free(badcrc_abs);

            var crc_err: std.Io.Writer.Allocating = .init(gpa);
            defer crc_err.deinit();
            try std.testing.expect(!try inspectTarArchiveBudget(io, badcrc_abs, true, &crc_err.writer));
            try std.testing.expect(std.mem.indexOf(u8, crc_err.written(), "checksum mismatch") != null);

            const badcrc_dst = try std.fs.path.join(gpa, &.{ tmp_abs, "badcrc_extract" });
            defer gpa.free(badcrc_dst);
            var crc_err2: std.Io.Writer.Allocating = .init(gpa);
            defer crc_err2.deinit();
            try std.testing.expect(!try extractPluginArchive(gpa, io, &tar_env, badcrc_abs, badcrc_dst, true, &crc_err2.writer));
            try std.testing.expect(std.mem.indexOf(u8, crc_err2.written(), "checksum mismatch") != null);
        }
    }

    // 5. Explicit --from allows installing custom plugin literally named `zbit-insight`
    try tmp.dir.createDirPath(io, "custom_zi_src");
    try tmp.dir.writeFile(io, .{ .sub_path = "custom_zi_src/zbit-plugin.json", .data = "{\"name\":\"zbit-insight\",\"version\":\"0.1.0\"}\n" });
    const custom_zi_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "custom_zi_src" });
    defer gpa.free(custom_zi_abs);
    var zi_out: std.Io.Writer.Allocating = .init(gpa);
    defer zi_out.deinit();
    var zi_err: std.Io.Writer.Allocating = .init(gpa);
    defer zi_err.deinit();
    const rc_zi = try execPluginAdd(gpa, io, &env5, "zbit-insight", custom_zi_abs, "", "", false, true, &zi_out.writer, &zi_err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, rc_zi);
    const zi_parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, zi_out.written(), " \t\r\n"), .{});
    defer zi_parsed.deinit();
    try std.testing.expectEqualStrings("zbit-insight", zi_parsed.value.object.get("name").?.string);

    // 6. `plugin inspect zbit-insights --json` reports pending recovery rather than falling back to installed `insights`
    try tmp.dir.createDirPath(io, "cfg5/plugins/.bak-zbit-insights-123");
    const pend_bak_abs = try std.fs.path.join(gpa, &.{ cfg5_abs, "plugins", ".bak-zbit-insights-123" });
    defer gpa.free(pend_bak_abs);
    {
        var pb = try std.Io.Dir.openDirAbsolute(io, pend_bak_abs, .{ .iterate = true });
        defer pb.close(io);
        try pb.setPermissions(io, .fromMode(0o700));
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "cfg5/plugins/.bak-zbit-insights-123/zbit-plugin.json",
        .data = "{\"name\":\"zbit-insights\",\"version\":\"0.2.0\"}\n",
    });
    const pend_man_abs = try std.fs.path.join(gpa, &.{ pend_bak_abs, "zbit-plugin.json" });
    defer gpa.free(pend_man_abs);
    {
        const pmf = try std.Io.Dir.openFileAbsolute(io, pend_man_abs, .{});
        defer pmf.close(io);
        try pmf.setPermissions(io, .fromMode(0o600));
    }
    var ins_out: std.Io.Writer.Allocating = .init(gpa);
    defer ins_out.deinit();
    var ins_err: std.Io.Writer.Allocating = .init(gpa);
    defer ins_err.deinit();
    const rc_insp = try execPluginCmd(gpa, io, &env5, .inspect, "zbit-insights", "", "", "", false, tmp_abs, true, &.{}, &ins_out.writer, &ins_err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, rc_insp);
    try std.testing.expectEqual(@as(usize, 0), ins_out.written().len);
    try std.testing.expect(std.mem.indexOf(u8, ins_err.written(), "pending recovery") != null);

    // 7. Reject explicitly empty --from / --repo / --version values cleanly
    try std.testing.expectError(error.MissingValue, parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--from", "" }));
    try std.testing.expectError(error.MissingValue, parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--repo", "" }));
    try std.testing.expectError(error.MissingValue, parseCliArgs(&.{ "zbit", "plugin", "add", "insights", "--version", "" }));

    // 8. Operational FS errors (e.g. TMPDIR pointing to regular file) emit JSON error instead of stack trace
    try tmp.dir.writeFile(io, .{ .sub_path = "not_a_dir.txt", .data = "file\n" });
    const not_dir_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "not_a_dir.txt" });
    defer gpa.free(not_dir_abs);
    var bad_tmp_env: std.process.Environ.Map = .init(gpa);
    defer bad_tmp_env.deinit();
    try bad_tmp_env.put("ZBIT_CONFIG_DIR", cfg5_abs);
    try bad_tmp_env.put("TMPDIR", not_dir_abs);
    var nd_out: std.Io.Writer.Allocating = .init(gpa);
    defer nd_out.deinit();
    var nd_err: std.Io.Writer.Allocating = .init(gpa);
    defer nd_err.deinit();
    const rc_nd = try execPluginCmd(gpa, io, &bad_tmp_env, .add, "sample", custom_zi_abs, "", "", false, tmp_abs, true, &.{}, &nd_out.writer, &nd_err.writer);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, rc_nd);
    const nd_parsed = try std.json.parseFromSlice(std.json.Value, gpa, std.mem.trim(u8, nd_err.written(), " \t\r\n"), .{});
    defer nd_parsed.deinit();
    try std.testing.expect(nd_parsed.value.object.get("ok").?.bool == false);

    // 9. `isPluginJsonCliError` handles both top-level `plugin`/`plugins` and `ext plugin`/`ext plugins` aliases
    try std.testing.expect(isPluginJsonCliError(&.{ "zbit", "plugin", "add", "--json" }));
    try std.testing.expect(isPluginJsonCliError(&.{ "zbit", "ext", "plugin", "add", "--json" }));
    try std.testing.expect(isPluginJsonCliError(&.{ "zbit", "ext", "plugins", "inspect", "--json" }));
    try std.testing.expect(!isPluginJsonCliError(&.{ "zbit", "ext", "plugin", "run", "insights", "--json" }));
    try std.testing.expect(!isPluginJsonCliError(&.{ "zbit", "ext", "inspect", "--json" }));

    // 10. `execExtCmd` .reload handles corrupt plugins/state.json cleanly without unhandled error
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg5/plugins/state.json", .data = "{corrupt json" });
    const rc_bad_rl = try execExtCmd(gpa, io, &env5, .reload, "", tmp_abs, false);
    try std.testing.expectEqual(serve_mod.ExitCode.runtime_error, rc_bad_rl);

    // 11. `plugin` subcommands accept leading-dash plugin names after `--` (and treat `-h` before `--` only as help)
    const dis_dash = try parseCliArgs(&.{ "zbit", "plugin", "disable", "--", "-demo" });
    try std.testing.expect(dis_dash.plugin.action == .disable);
    try std.testing.expectEqualStrings("-demo", dis_dash.plugin.target);

    const run_dash = try parseCliArgs(&.{ "zbit", "plugin", "run", "-C", tmp_abs, "--", "-demo", "--", "--flag" });
    try std.testing.expect(run_dash.plugin.action == .run);
    try std.testing.expectEqualStrings("-demo", run_dash.plugin.target);
    try std.testing.expectEqualStrings(tmp_abs, run_dash.plugin.cwd);
    try std.testing.expectEqual(@as(usize, 1), run_dash.plugin.run_args.len);
    try std.testing.expectEqualStrings("--flag", run_dash.plugin.run_args[0]);
}

test "sustained trace traffic does not starve periodic memory sampling and SafeAllocator backing counter reconciles" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var backing_counter = mem_mod.TrackingAllocator.init(std.heap.page_allocator);
    var safe_heap = std.heap.SafeAllocator.init(backing_counter.allocator(), .{});
    defer _ = safe_heap.deinit();
    var root_counter = mem_mod.TrackingAllocator.init(safe_heap.allocator());

    var tel = mem_mod.MemoryTelemetry.init(io, .safe_page, &root_counter, &backing_counter, null);

    // Allocate via SafeAllocator and verify backing >= live
    const payload = try root_counter.allocator().alloc(u8, 64 * 1024);
    defer root_counter.allocator().free(payload);
    const view = tel.captureSnapshot(mem_mod.traceNowMs(io));
    try std.testing.expectEqual(mem_mod.AllocatorKind.safe_page, view.allocator_kind);
    try std.testing.expect(view.zig_live_bytes.? >= 64 * 1024);
    try std.testing.expect(view.zig_backing_bytes.? >= view.zig_live_bytes.?);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const trace_path = try std.fs.path.join(gpa, &.{ tmp_abs, "periodic-starve.jsonl" });
    defer gpa.free(trace_path);

    try std.testing.expect(mem_mod.initTraceFile(io, trace_path, .fromMode(0o600)));
    defer mem_mod.deinitTrace(io);

    var stop_flag: std.atomic.Value(bool) = .init(false);
    var grp: std.Io.Group = .init;
    try grp.concurrent(io, traceWriterLoop, .{ io, &stop_flag, &tel, @as(i96, 25 * std.time.ns_per_ms) });

    // Continuously push flood events without sleeping to saturate the 256-slot trace queue
    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var seq: usize = 0;
    while (std.Io.Timestamp.now(io, .awake).nanoseconds - start_ns < 90 * std.time.ns_per_ms) {
        var burst: usize = 0;
        while (burst < 320) : (burst += 1) {
            var line_buf: [64]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "{{\"type\":\"flood\",\"i\":{d}}}", .{seq}) catch unreachable;
            mem_mod.tryEmitTraceJsonLine(io, .critical, line);
            seq += 1;
        }
    }

    stop_flag.store(true, .release);
    mem_mod.wakeTraceWriter(io);
    grp.await(io) catch {};
    try std.testing.expect(mem_mod.traceDroppedCount() > 0);
    mem_mod.deinitTrace(io);

    const got = try std.Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(32 * 1024 * 1024));
    defer gpa.free(got);

    var startup_count: usize = 0;
    var periodic_count: usize = 0;
    var it = std.mem.splitScalar(u8, got, '\n');
    while (it.next()) |ln| {
        if (ln.len == 0) continue;
        if (std.mem.indexOf(u8, ln, "\"type\":\"memory_sample\"") != null) {
            try std.testing.expect(std.mem.indexOf(u8, ln, "\"v\":2") != null);
            try std.testing.expect(std.mem.indexOf(u8, ln, "\"allocator\":\"safe_page\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, ln, "\"zig_backing_bytes\":") != null);
            if (std.mem.indexOf(u8, ln, "\"phase\":\"startup\"") != null) startup_count += 1;
            if (std.mem.indexOf(u8, ln, "\"phase\":\"periodic\"") != null) periodic_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), startup_count);
    try std.testing.expect(periodic_count >= 2);
}
