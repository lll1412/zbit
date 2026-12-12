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

pub const ZBIT_VERSION: []const u8 = "0.2.2";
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
    doctor,
    rpc,
    version,
    update,
};

pub const ToolsProfile = enum {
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

pub const RunOptions = struct {
    prompt: []const u8 = "",
    read_stdin: bool = false,
    print_mode: bool = false,
    json_mode: bool = false,
    tools_profile: ToolsProfile = .full,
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
    max_turns: u32 = 200,
    max_budget_tokens: u64 = 0,
    no_save: bool = false,
    cwd: []const u8 = ".",
    resume_id: []const u8 = "",
    continue_latest: bool = false,
    fork: bool = false,
    no_color: bool = false,
    dump_system_prompt: bool = false,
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
    rpc: struct {
        cwd: []const u8 = ".",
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
        target_version: []const u8 = "",
        repo: []const u8 = "",
        json_mode: bool = false,
    },
};

pub const CliParseError = error{
    InvalidFlag,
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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const cmd = parseCliArgs(args) catch |err| {
        var ebuf: [512]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &ebuf);
        try stderr.interface.print("zbit: invalid CLI arguments ({s}). Run `zbit --help` for usage.\n", .{@errorName(err)});
        try stderr.interface.flush();
        std.process.exit(serve_mod.ExitCode.cli_error);
    };

    const code = try dispatchCommand(gpa, io, init.environ_map, cmd);
    if (code != serve_mod.ExitCode.ok) {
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
            opts.fork = true;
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
        } else if (std.mem.eql(u8, a, "--tools")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            if (std.mem.eql(u8, sub_args[i], "minimal")) {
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
            if (i + 1 >= sub_args.len) return error.MissingValue;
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

fn parseRpcArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (hasHelpFlag(sub_args)) return .{ .help = .rpc };
    var cwd: []const u8 = ".";
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .rpc = .{ .cwd = cwd } };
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

fn dispatchCommand(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    cmd: ParsedCommand,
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
        .run => |opts| return execHeadlessRun(gpa, io, env_map, opts),
        .interactive => |opts| {
            try execInteractiveTui(gpa, io, env_map, opts);
            return serve_mod.ExitCode.ok;
        },
        .session => |s| return execSessionCmd(gpa, io, env_map, s.action, s.target, s.dir, s.json_mode, s.prompt),
        .ext => |e| return execExtCmd(gpa, io, env_map, e.action, e.target, e.cwd, e.json_mode),
        .rpc => |r| {
            try execDaemonRpc(gpa, io, env_map, r.cwd);
            return serve_mod.ExitCode.ok;
        },
        .config, .doctor, .provider, .model, .update => {
            var out_buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &out_buf);
            var err_buf: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &err_buf);
            const code = switch (cmd) {
                .config => |c| try execConfigCmd(gpa, io, env_map, c.action, c.key, c.value, c.json_mode, &stdout.interface, &stderr.interface),
                .doctor => |doc| try execDoctor(gpa, io, env_map, doc.provider, doc.endpoint, doc.cwd, doc.json_mode, &stdout.interface),
                .provider => |p| try execProviderCmd(gpa, io, env_map, p.action, p.id, p.base_url, p.api_key, p.set_default, p.cwd, p.json_mode, &stdout.interface, &stderr.interface),
                .model => |m| try execModelCmd(gpa, io, env_map, m.action, m.target, m.provider, m.effort, m.cwd, m.json_mode, &stdout.interface, &stderr.interface),
                .update => |up| try execUpdateCmd(gpa, io, env_map, up.check_only, up.force, up.target_version, up.repo, up.json_mode, &stdout.interface, &stderr.interface),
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

    const env_keys = [_][]const u8{
        "OPENAI_BASE_URL",
        "OPENAI_API_KEY",
        "ZBIT_PROVIDER",
        "ZBIT_BASE_URL",
        "ZBIT_API_KEY",
        "ZBIT_ENDPOINT",
        "ZBIT_MODEL",
        "ZBIT_EFFORT",
        "ZBIT_PROXY",
        "ZBIT_PERMISSION_MODE",
        "ZBIT_SANDBOX",
        "ZBIT_THEME",
    };
    var env_buf: [env_keys.len]ext_mod.EnvPair = undefined;
    var env_n: usize = 0;
    for (env_keys) |k| {
        if (env_map.get(k)) |v| {
            if (v.len > 0) {
                env_buf[env_n] = .{ .key = k, .value = v };
                env_n += 1;
            }
        }
    }

    return ext_mod.ExtManager.load(gpa, io, cwd, .{
        .global_dir = cfg_dir,
        .home_dir = env_map.get("HOME"),
        .env_pairs = env_buf[0..env_n],
        .provider = if (opts.provider_explicit) opts.provider else null,
        .endpoint_override = if (opts.endpoint_explicit) opts.endpoint else null,
        .api_key = if (opts.api_key.len > 0) opts.api_key else null,
        .model = if (opts.model_explicit) opts.model else null,
        .effort = if (opts.effort_explicit) opts.effort else null,
        .permission_mode = if (opts.dangerously_bypass) .full_access else if (opts.permission_mode_explicit) opts.permission_mode else null,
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

fn execHeadlessRun(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    opts: RunOptions,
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

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, opts);
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, opts.tools_profile == .minimal);
    defer reg.deinit();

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
        try std.Io.Dir.cwd().createDirPath(io, sdir);
        const trimmed_dir = std.mem.trimEnd(u8, sdir, "/");
        const bdir = try gpa.print("{s}/blobs", .{trimmed_dir});
        errdefer gpa.free(bdir);
        const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
        const now_sec: i64 = @intCast(@divFloor(now_ns, std.time.ns_per_s));
        const usec: u64 = @intCast(@mod(@divFloor(now_ns, 1000), 1_000_000));
        const pid: i32 = std.posix.system.getpid();
        const wpath = try gpa.print("{s}/s_{d}_{d}_{d}.wal", .{ trimmed_dir, now_sec, pid, usec });
        break :blk .{
            .sessions_dir = sdir,
            .blob_dir = bdir,
            .wal_path = wpath,
        };
    } else null;
    defer if (storage_opt) |s| s.deinit(gpa);

    const max_out: u32 = if (ext.config.activeModelProfile()) |p| p.max_output_tokens else ext_mod.default_max_output_tokens;
    const session = try agent_mod.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .api_key = ext.config.api_key,
        .model = ext.config.model,
        .wal_path = if (storage_opt) |s| s.wal_path else "",
        .sessions_dir = if (storage_opt) |s| s.sessions_dir else "",
        .auto_remove_empty_wal = false,
        .blob_dir = if (storage_opt) |s| s.blob_dir else "",
        .interactive_mode = false,
        .max_steps_per_turn = opts.max_turns,
        .max_budget_tokens = opts.max_budget_tokens,
        .max_tokens_output = max_out,
        .compaction_enabled = ext.config.compaction_enabled,
        .reserve_tokens = ext.config.compaction_reserve_tokens,
        .keep_recent_tokens = ext.config.compaction_keep_recent_tokens,
    }, &ext, &reg);
    defer session.deinit();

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

fn execSessionList(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir_path: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    var resolved_dir_owned: ?[]u8 = null;
    defer if (resolved_dir_owned) |d| gpa.free(d);
    const eff_dir: []const u8 = if (std.mem.eql(u8, dir_path, ".zbit/sessions")) blk: {
        const has_local = if (std.Io.Dir.cwd().access(io, dir_path, .{})) true else |_| false;
        if (has_local) break :blk dir_path;
        const gdir = try resolveConfigDir(gpa, env_map);
        defer gpa.free(gdir);
        const ws_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, ".");
        resolved_dir_owned = ws_dir;
        break :blk ws_dir;
    } else dir_path;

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
    const health = reader.auditHealth(io, gpa) catch {
        var ebuf: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &ebuf);
        try stderr.interface.print("session inspect failed: cannot read {s}\n", .{target});
        try stderr.interface.flush();
        return serve_mod.ExitCode.runtime_error;
    };
    if (health == .halted_corrupt) {
        if (json_mode) {
            try out.writeAll("{\"health\":\"halted_corrupt\"}\n");
        } else {
            try out.print("{s}: halted_corrupt\n", .{target});
        }
        try out.flush();
        return serve_mod.ExitCode.wal_corrupt;
    }
    var summary = try reader.summarizeReplay(io, gpa);
    defer summary.deinit(gpa);
    if (json_mode) {
        try out.print(
            "{{\"health\":\"{s}\",\"last_seq\":{d},\"branch_generation\":{d},\"last_turn_id\":{d},\"committed_calls\":{d},\"unknown_calls\":{d}}}\n",
            .{ @tagName(health), summary.last_seq, summary.branch_generation, summary.last_turn_id, summary.committed_calls.len, summary.unknown_calls.len },
        );
    } else {
        try out.print(
            "WAL {s}: health={s} last_seq={d} branch_gen={d} committed={d} unknown={d}\n",
            .{ target, @tagName(health), summary.last_seq, summary.branch_generation, summary.committed_calls.len, summary.unknown_calls.len },
        );
    }
    try out.flush();
    return serve_mod.ExitCode.ok;
}

fn execSessionResume(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    target: []const u8,
    json_mode: bool,
    prompt: []const u8,
    out: *std.Io.Writer,
) !u8 {
    const lock_path = try gpa.print("{s}.lock", .{target});
    defer gpa.free(lock_path);
    var guard = store_mod.FlockGuard.acquire(io, lock_path) catch |err| switch (err) {
        error.SessionLocked => return serve_mod.ExitCode.session_locked,
        else => return err,
    };
    defer guard.release();

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, false);
    defer reg.deinit();

    const session = agent_mod.Session.resumeFromLog(&allocs, io, target, &ext, &reg) catch |err| switch (err) {
        error.WalCorrupt => return serve_mod.ExitCode.wal_corrupt,
        else => return err,
    };
    defer session.deinit();

    if (prompt.len > 0) {
        return serve_mod.runHeadless(io, gpa, session, prompt, .{ .json_mode = json_mode });
    }
    try out.print("Resumed session {s} (branch_gen={d})\n", .{
        target,
        session.branch_generation,
    });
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
    return switch (action) {
        .list => execSessionList(gpa, io, env_map, dir_path, json_mode, &stdout.interface),
        .inspect => execSessionInspect(gpa, io, target, json_mode, &stdout.interface),
        .resume_cmd => execSessionResume(gpa, io, env_map, target, json_mode, prompt, &stdout.interface),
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
            \\  session <list|resume|inspect>          WAL session & branch lifecycle
            \\  config <show|get|set|unset|list|explain|path>
            \\                                         Show or modify runtime configuration
            \\  ext <list|inspect|reload>              Skills, commands, and rule hooks
            \\  doctor                                 Strictly read-only health check
            \\  rpc                                    Stdio JSON-RPC 2.0 host
            \\  version [--verbose]                    Print version info
            \\  update [TAG] [--check] [--force]       Check or install GitHub Release update
            \\
            \\Runtime Overrides (`zbit` / `zbit run`):
            \\  --provider <ID>  -m, --model <[provider/]model>  --effort <off|low|medium|high|xhigh>
            \\  --base-url <URL>  --api-key <KEY>  --permission-mode <ask|auto|full-access>
            \\  -c, --continue  --resume <ID>  -C, --cwd <DIR>  --json  --no-color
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
            \\  --tools <full|minimal>                 Tool profile
            \\  --max-turns <N>  --max-budget-tokens <N>
            \\  --no-save  --json  -p, --print  -C, --cwd <DIR>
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
            \\Usage: zbit session <list|resume|inspect> [target] [flags]
            \\
            \\Subcommands:
            \\  list (default)                         List WAL sessions in workspace
            \\  resume <PATH|ID> [-p PROMPT]           Resume an existing WAL session
            \\  inspect <PATH>                         Audit WAL health & replay summary
            \\
            \\Flags:
            \\  --dir <DIR>  -p, --prompt <TEXT>  --json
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
            \\
            \\Subcommands:
            \\  list (default)                         List discovered skills
            \\  inspect <NAME>                         Inspect skill metadata and path
            \\  reload                                 Rescan skills and emit <skills_delta>
            \\
        ),
        .doctor => try out.writeAll(
            \\Usage: zbit doctor [--provider ID] [--base-url URL] [-C DIR] [--json]
            \\
            \\Strictly read-only health check (0 inference calls, 0 WAL writes).
            \\
        ),
        .rpc => try out.writeAll(
            \\Usage: zbit rpc [-C DIR]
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
            \\Usage: zbit update [TAG] [--check] [--force] [--repo OWNER/REPO] [--json]
            \\       (or `zbit -u [TAG] [--check] [--force] ...`)
            \\
            \\Check or install a zbit GitHub Release binary.
            \\Pass TAG as a positional argument (e.g. `zbit update v0.2.0`).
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
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();

    switch (action) {
        .list => {
            const ids = try ext.config.listProviderIdsAlloc(gpa);
            defer gpa.free(ids);
            if (json_mode) {
                try out.writeAll("{\"active_provider\":");
                try std.json.Stringify.encodeJsonString(ext.config.active_provider, .{}, out);
                try out.writeAll(",\"providers\":[");
                for (ids, 0..) |pid, idx| {
                    if (idx > 0) try out.writeByte(',');
                    const p = ext.config.providers.get(pid).?;
                    try writeProviderJsonObj(p, std.mem.eql(u8, pid, ext.config.active_provider), out);
                }
                try out.writeAll("]}\n");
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
            if (ext.config.getProvider(id) != null) {
                try err_out.print("provider '{s}' already exists; use `zbit provider set {s}`\n", .{ id, id });
                return serve_mod.ExitCode.cli_error;
            }

            var line_url: [512]u8 = undefined;
            var line_key: [512]u8 = undefined;
            var chosen_url = base_url_arg;
            var chosen_key = api_key_arg;
            if (chosen_url.len == 0 and !json_mode) {
                try out.print("Add provider '{s}':\n", .{id});
                try out.print("Base URL [{s}]: ", .{ext_mod.default_endpoint_url});
                try out.flush();
                if (readInteractiveLine(io, &line_url)) |ln| {
                    chosen_url = if (ln.len > 0) ln else ext_mod.default_endpoint_url;
                }
                if (chosen_key.len == 0) {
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
            const models = llm_mod.fetchModels(io, &pool, gpa, p.base_url, p.api_key) catch |err| {
                if (json_mode) {
                    try out.writeAll("{\"ok\":false,\"provider\":");
                    try std.json.Stringify.encodeJsonString(p.id, .{}, out);
                    try out.writeAll(",\"base_url\":");
                    try std.json.Stringify.encodeJsonString(p.base_url, .{}, out);
                    try out.print(",\"error\":\"{s}\"}}\n", .{@errorName(err)});
                } else {
                    try err_out.print("provider '{s}' unreachable ({s}): {s}\n", .{ p.id, @errorName(err), p.base_url });
                }
                return serve_mod.ExitCode.runtime_error;
            };
            defer llm_mod.freeDiscoveredModels(gpa, models);

            if (json_mode) {
                try out.writeAll("{\"ok\":true,\"provider\":");
                try std.json.Stringify.encodeJsonString(p.id, .{}, out);
                try out.writeAll(",\"base_url\":");
                try std.json.Stringify.encodeJsonString(p.base_url, .{}, out);
                try out.print(",\"models_count\":{d}}}\n", .{models.len});
            } else {
                try out.print("Provider '{s}' OK: {s} ({d} model(s))\n", .{ p.id, p.base_url, models.len });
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
        var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
        defer ext.deinit();

        const resolved = ext.config.resolveProviderModel(target);
        const eff_prov = if (provider_arg.len > 0) provider_arg else resolved.provider;
        const eff_model = if (provider_arg.len > 0) blk: {
            if (resolved.provider_explicit and std.mem.eql(u8, resolved.provider, provider_arg)) {
                break :blk resolved.model;
            }
            break :blk target;
        } else resolved.model;

        if (eff_model.len == 0) {
            try err_out.print("invalid model '{s}'\n", .{target});
            return serve_mod.ExitCode.cli_error;
        }
        if (!std.mem.eql(u8, eff_prov, ext.config.active_provider)) {
            ext.config.selectProvider(eff_prov, .global) catch {
                try err_out.print("provider '{s}' not found\n", .{eff_prov});
                return serve_mod.ExitCode.cli_error;
            };
        }
        ext.config.setKey("model", eff_model, .global) catch {
            try err_out.print("invalid model '{s}'\n", .{eff_model});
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

    // `.list` or `.refresh`: probe requested provider (or all configured providers)
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();

    const explicit_prov = if (provider_arg.len > 0) provider_arg else if (action == .refresh and target.len > 0) target else "";
    var target_ids: std.ArrayList([]const u8) = .empty;
    defer target_ids.deinit(gpa);
    if (explicit_prov.len > 0) {
        const p = ext.config.getProvider(explicit_prov) orelse {
            try err_out.print("provider '{s}' not found\n", .{explicit_prov});
            return serve_mod.ExitCode.cli_error;
        };
        try target_ids.append(gpa, p.id);
    } else {
        const all_ids = try ext.config.listProviderIdsAlloc(gpa);
        defer gpa.free(all_ids);
        try target_ids.appendSlice(gpa, all_ids);
    }

    var pool = try net_mod.ConnPool.init(gpa, io, .{});
    defer pool.deinit();

    const ProviderProbe = struct {
        provider_id: []const u8,
        base_url: []const u8,
        models: ?[]llm_mod.DiscoveredModel = null,
        err_name: ?[]const u8 = null,
    };
    var probes = try gpa.alloc(ProviderProbe, target_ids.items.len);
    defer {
        for (probes) |pr| {
            if (pr.models) |ms| llm_mod.freeDiscoveredModels(gpa, ms);
        }
        gpa.free(probes);
    }

    var any_ok = false;
    for (target_ids.items, 0..) |pid, idx| {
        const p = ext.config.providers.get(pid).?;
        probes[idx] = .{
            .provider_id = p.id,
            .base_url = p.base_url,
        };
        if (llm_mod.fetchModels(io, &pool, gpa, p.base_url, p.api_key)) |ms| {
            probes[idx].models = ms;
            any_ok = true;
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
                for (ms, 0..) |m, midx| {
                    if (midx > 0) try out.writeByte(',');
                    const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, m.id });
                    defer gpa.free(qual);
                    try out.writeAll("{\"id\":");
                    try std.json.Stringify.encodeJsonString(m.id, .{}, out);
                    try out.writeAll(",\"provider_id\":");
                    try std.json.Stringify.encodeJsonString(pr.provider_id, .{}, out);
                    try out.writeAll(",\"qualified_id\":");
                    try std.json.Stringify.encodeJsonString(qual, .{}, out);
                    try out.writeAll(",\"owned_by\":");
                    try std.json.Stringify.encodeJsonString(m.owned_by, .{}, out);
                    try out.print(
                        ",\"context_window\":{d},\"max_output_tokens\":{d},\"supports_vision\":{},\"supports_reasoning\":{}}}",
                        .{ m.context_window, m.max_output_tokens, m.supports_vision, m.supports_reasoning },
                    );
                }
            }
            try out.writeAll("]}");
        }
        try out.writeAll("]}\n");
    } else {
        for (probes, 0..) |pr, pidx| {
            if (pidx > 0) try out.writeByte('\n');
            const is_act_prov = std.mem.eql(u8, pr.provider_id, ext.config.active_provider);
            if (pr.err_name) |en| {
                try out.print("[{s}] {s}  (unreachable: {s})\n", .{ pr.provider_id, pr.base_url, en });
                continue;
            }
            const ms = pr.models.?;
            try out.print("[{s}] {s}  ({d} model(s){s})\n", .{
                pr.provider_id,
                pr.base_url,
                ms.len,
                if (is_act_prov) ", active" else "",
            });
            if (ms.len == 0) {
                try out.writeAll("  (no models returned)\n");
            } else {
                try out.print("  {s:<2} {s:<38} {s:>6} {s:>6}  {s}\n", .{ " ", "MODEL", "CTX", "OUT", "CAPS" });
                for (ms) |m| {
                    const is_active = is_act_prov and std.mem.eql(u8, m.id, ext.config.model);
                    const cap_str: []const u8 = if (m.supports_vision and m.supports_reasoning)
                        "vision, reasoning"
                    else if (m.supports_vision)
                        "vision"
                    else if (m.supports_reasoning)
                        "reasoning"
                    else
                        "-";
                    const qual = try gpa.print("{s}/{s}", .{ pr.provider_id, m.id });
                    defer gpa.free(qual);
                    try out.print("  {s:<2} {s:<38} {d:>4}k {d:>5}k  {s}\n", .{
                        if (is_active) "*" else " ",
                        qual,
                        m.context_window / 1000,
                        m.max_output_tokens / 1000,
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
                try out.print("\"{s}\":\"{s}\"", .{ spec.rpc_key, @tagName(@field(ext.config, spec.field_name)) });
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
            try out.print("  {s:<15} {s}{s}\n", .{ spec.cli_label, @tagName(@field(ext.config, spec.field_name)), suffix });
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
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
            defer ext.deinit();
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
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
            defer ext.deinit();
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
            var ext = try loadRuntimeExt(gpa, io, env_map, ".", .{});
            defer ext.deinit();
            try execConfigListOrExplain(gpa, &ext.config, action, key, out);
            return serve_mod.ExitCode.ok;
        },
    }
}

fn resolveCanonicalDirAlloc(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    const raw = if (dir_path.len > 0) dir_path else ".";
    if (std.Io.Dir.cwd().realPathFileAlloc(io, raw, gpa)) |rp| {
        defer gpa.free(rp);
        return gpa.dupe(u8, rp);
    } else |_| {}
    return gpa.dupe(u8, raw);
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
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();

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
            var ebuf: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &ebuf);
            try stderr.interface.print("ext inspect: '{s}' not found\n", .{target});
            try stderr.interface.flush();
            return serve_mod.ExitCode.runtime_error;
        },
        .reload => {
            const delta = try ext.reloadSkillsDelta(io, gpa);
            defer gpa.free(delta);
            if (delta.len > 0) {
                try stdout.interface.print("{s}\n", .{delta});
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

    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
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
        const health = reader.auditHealth(io, gpa) catch null;
        wal_status = if (health) |h| @tagName(h) else "unreadable";
    }

    if (json_mode) {
        try out.writeAll("{\"ok\":");
        try out.print("{},\"provider\":", .{endpoint_valid});
        try std.json.Stringify.encodeJsonString(eff_provider, .{}, out);
        try out.writeAll(",\"endpoint\":");
        try std.json.Stringify.encodeJsonString(eff_endpoint, .{}, out);
        try out.print(",\"wal_health\":\"{s}\",\"inference_requests_sent\":0}}\n", .{wal_status});
    } else {
        try out.print(
            "zbit doctor OK: read-only probe passed (0 inference requests sent, provider={s}, endpoint_valid={}, wal={s})\n",
            .{ eff_provider, endpoint_valid, wal_status },
        );
    }
    return if (endpoint_valid) serve_mod.ExitCode.ok else serve_mod.ExitCode.cli_error;
}

fn execDaemonRpc(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, cwd: []const u8) !void {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, .{});
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, false);
    defer reg.deinit();

    const gdir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(gdir);
    const sessions_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, gdir, canon_cwd);
    defer gpa.free(sessions_dir);
    const blob_dir = try gpa.print("{s}/blobs", .{std.mem.trimEnd(u8, sessions_dir, "/")});
    defer gpa.free(blob_dir);

    const max_out: u32 = if (ext.config.activeModelProfile()) |p| p.max_output_tokens else ext_mod.default_max_output_tokens;
    const session = try agent_mod.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .api_key = ext.config.api_key,
        .model = ext.config.model,
        .sessions_dir = sessions_dir,
        .blob_dir = blob_dir,
        .interactive_mode = true,
        .max_tokens_output = max_out,
        .compaction_enabled = ext.config.compaction_enabled,
        .reserve_tokens = ext.config.compaction_reserve_tokens,
        .keep_recent_tokens = ext.config.compaction_keep_recent_tokens,
    }, &ext, &reg);
    defer session.deinit();

    try serve_mod.runRpcStdio(io, gpa, session);
}

fn embeddedServerEntry(io: std.Io, gpa: std.mem.Allocator, session: *agent_mod.Session, server_fd: std.posix.fd_t) void {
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
) !void {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, opts.cwd);
    defer gpa.free(canon_cwd);
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, opts);
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, opts.tools_profile == .minimal);
    defer reg.deinit();

    const sessions_dir = try store_mod.computeWorkspaceSessionsDir(io, gpa, ext.global_dir, canon_cwd);
    defer gpa.free(sessions_dir);
    try std.Io.Dir.cwd().createDirPath(io, sessions_dir);

    const trimmed_dir = std.mem.trimEnd(u8, sessions_dir, "/");
    const blob_dir = try gpa.print("{s}/blobs", .{trimmed_dir});
    defer gpa.free(blob_dir);

    const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const now_sec: i64 = @intCast(@divFloor(now_ns, std.time.ns_per_s));
    const usec: u64 = @intCast(@mod(@divFloor(now_ns, 1000), 1_000_000));
    const pid: i32 = std.posix.system.getpid();
    const eff_wal_path = try gpa.print("{s}/s_{d}_{d}_{d}.wal", .{ trimmed_dir, now_sec, pid, usec });
    defer gpa.free(eff_wal_path);

    const max_out: u32 = if (ext.config.activeModelProfile()) |p| p.max_output_tokens else ext_mod.default_max_output_tokens;
    const session = try agent_mod.Session.create(&allocs, io, .{
        .endpoint_url = ext.config.effectiveEndpoint(),
        .api_key = ext.config.api_key,
        .model = ext.config.model,
        .wal_path = eff_wal_path,
        .sessions_dir = sessions_dir,
        .auto_remove_empty_wal = true,
        .blob_dir = blob_dir,
        .interactive_mode = true,
        .max_steps_per_turn = opts.max_turns,
        .max_budget_tokens = opts.max_budget_tokens,
        .max_tokens_output = max_out,
        .compaction_enabled = ext.config.compaction_enabled,
        .reserve_tokens = ext.config.compaction_reserve_tokens,
        .keep_recent_tokens = ext.config.compaction_keep_recent_tokens,
    }, &ext, &reg);
    defer session.deinit();

    const pair = try net_mod.UnixSocketPair.create();
    var client = serve_mod.Client.connectFd(gpa, io, pair.client_fd);
    var group: std.Io.Group = .init;
    var server_started = false;
    errdefer {
        if (!server_started) {
            const sf: std.Io.File = .{ .handle = pair.server_fd, .flags = .{ .nonblocking = false } };
            sf.close(io);
        }
        client.deinit();
        session.pushCommand(.close) catch {};
        group.await(io) catch {};
    }
    try group.concurrent(io, sessionRunEntry, .{session});
    try group.concurrent(io, embeddedServerEntry, .{ io, gpa, session, pair.server_fd });
    server_started = true;

    const initial: ?[]const u8 = if (opts.prompt.len > 0) opts.prompt else null;
    try tui_mod.runWithPrompt(gpa, io, env_map, &client, initial);
    client.deinit();
    try group.await(io);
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

    // 2. Interactive with prompt + provider/model flags
    const inter = try parseCliArgs(&.{ "zbit", "--provider", "local", "--model", "qwen-27b", "--effort", "high", "fix tests" });
    try std.testing.expect(inter == .interactive);
    try std.testing.expect(inter.interactive.provider_explicit);
    try std.testing.expectEqualStrings("local", inter.interactive.provider);
    try std.testing.expectEqualStrings("qwen-27b", inter.interactive.model);
    try std.testing.expectEqual(ext_mod.EffortLevel.high, inter.interactive.effort);
    try std.testing.expectEqualStrings("fix tests", inter.interactive.prompt);

    // 3. Headless run with minimal tools, stdin `-`, json, endpoint, --no-save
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
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execDoctor(gpa, io, &env_map, "", "http://127.0.0.1:8083/v1", "/tmp/demo_repo", true, &out_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"inference_requests_sent\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"wal_health\":\"none\"") != null);
    try std.testing.expectEqual(
        serve_mod.ExitCode.cli_error,
        try execDoctor(gpa, io, &env_map, "", "ftp://invalid", "/tmp/demo_repo", true, &out_w.writer),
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
    checksums_api_url: ?[]u8 = null,
    checksums_browser_url: ?[]u8 = null,

    fn deinit(self: *ReleaseInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.tag_name);
        if (self.asset_api_url) |s| gpa.free(s);
        if (self.asset_browser_url) |s| gpa.free(s);
        if (self.checksums_api_url) |s| gpa.free(s);
        if (self.checksums_browser_url) |s| gpa.free(s);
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

    if (root.get("assets")) |av| if (av == .array) {
        for (av.array.items) |item| {
            if (item != .object) continue;
            const obj = item.object;
            const name_v = obj.get("name") orelse continue;
            if (name_v != .string) continue;
            const api_url = if (obj.get("url")) |uv| if (uv == .string and uv.string.len > 0) uv.string else null else null;
            const dl_url = if (obj.get("browser_download_url")) |bv| if (bv == .string and bv.string.len > 0) bv.string else null else null;

            if (std.mem.eql(u8, name_v.string, expected_asset_name)) {
                if (api_url) |u| info.asset_api_url = try gpa.dupe(u8, u);
                if (dl_url) |u| info.asset_browser_url = try gpa.dupe(u8, u);
            } else if (std.mem.eql(u8, name_v.string, "SHA256SUMS.txt") or std.mem.eql(u8, name_v.string, "SHA256SUMS")) {
                if (api_url) |u| info.checksums_api_url = try gpa.dupe(u8, u);
                if (dl_url) |u| info.checksums_browser_url = try gpa.dupe(u8, u);
            }
        }
    };

    return info;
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

fn resolveGitHubAuthToken(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map) ?[]u8 {
    for ([_][]const u8{ "GITHUB_TOKEN", "GH_TOKEN" }) |env_k| {
        if (env_map.get(env_k)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) return gpa.dupe(u8, trimmed) catch null;
        }
    }
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "gh", "auth", "token" },
        .environ_map = env_map,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) {
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len > 0) return gpa.dupe(u8, trimmed) catch null;
        },
        else => {},
    }
    return null;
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

fn curlFetchBytes(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    url: []const u8,
    accept_header: []const u8,
    curl_cfg: ?[]const u8,
    timeout_sec: []const u8,
) ![]u8 {
    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(gpa);
    const accept_val = try gpa.print("Accept: {s}", .{accept_header});
    defer gpa.free(accept_val);

    try argv_list.appendSlice(gpa, &.{
        "curl",
        "-fsSL",
        "--max-time",
        timeout_sec,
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
    try argv_list.append(gpa, url);

    const res = try std.process.run(gpa, io, .{
        .argv = argv_list.items,
        .environ_map = env_map,
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return res.stdout,
        else => {},
    }
    gpa.free(res.stdout);
    return error.HttpRequestFailed;
}

fn curlDownloadFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    url: []const u8,
    accept_header: []const u8,
    curl_cfg: ?[]const u8,
    out_path: []const u8,
) !void {
    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(gpa);
    const accept_val = try gpa.print("Accept: {s}", .{accept_header});
    defer gpa.free(accept_val);

    try argv_list.appendSlice(gpa, &.{
        "curl",
        "-fsSL",
        "--max-time",
        "180",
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

    const res = try std.process.run(gpa, io, .{
        .argv = argv_list.items,
        .environ_map = env_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(32 * 1024),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    return error.DownloadFailed;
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
    target_version: []const u8,
    repo_override: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const triple = hostReleaseTriple() orelse {
        try err_out.writeAll("zbit update: unsupported OS/architecture\n");
        return serve_mod.ExitCode.runtime_error;
    };

    const repo_raw: []const u8 = if (repo_override.len > 0)
        repo_override
    else if (env_map.get("ZBIT_REPO")) |er|
        if (er.len > 0) er else DEFAULT_UPDATE_REPO
    else
        DEFAULT_UPDATE_REPO;
    if (!isValidRepoSlug(repo_raw)) {
        try err_out.print("zbit update: invalid repository '{s}' (expected owner/repo)\n", .{repo_raw});
        return serve_mod.ExitCode.cli_error;
    }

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

    const token_opt = resolveGitHubAuthToken(gpa, io, env_map);
    defer if (token_opt) |t| {
        @memset(t, 0);
        gpa.free(t);
    };

    var curl_cfg_opt: ?[]u8 = null;
    defer if (curl_cfg_opt) |p| gpa.free(p);
    if (token_opt) |tok| {
        curl_cfg_opt = try writeCurlAuthConfig(io, gpa, tmp_dir, tok);
    }

    const api_url = if (target_version.len > 0) blk: {
        const has_v = (target_version[0] == 'v' or target_version[0] == 'V');
        break :blk if (has_v)
            try gpa.print("https://api.github.com/repos/{s}/releases/tags/{s}", .{ repo_raw, target_version })
        else
            try gpa.print("https://api.github.com/repos/{s}/releases/tags/v{s}", .{ repo_raw, target_version });
    } else try gpa.print("https://api.github.com/repos/{s}/releases/latest", .{repo_raw});
    defer gpa.free(api_url);

    const meta_raw = curlFetchBytes(gpa, io, env_map, api_url, "application/vnd.github+json", curl_cfg_opt, "30") catch {
        try err_out.print(
            "zbit update: failed to fetch release metadata from {s} (for private repos set GITHUB_TOKEN or run `gh auth login`)\n",
            .{api_url},
        );
        return serve_mod.ExitCode.runtime_error;
    };
    defer gpa.free(meta_raw);

    // First pass: extract tag_name, then build exact asset filename `zbit-<tag>-<triple>.tar.gz`
    var tag_probe = parseReleaseMetadataJson(gpa, meta_raw, "") catch {
        try err_out.writeAll("zbit update: invalid release metadata from GitHub API\n");
        return serve_mod.ExitCode.runtime_error;
    };
    const tag_owned = try gpa.dupe(u8, tag_probe.tag_name);
    tag_probe.deinit(gpa);
    defer gpa.free(tag_owned);

    const asset_name = try gpa.print("zbit-{s}-{s}.tar.gz", .{ tag_owned, triple });
    defer gpa.free(asset_name);

    var info = parseReleaseMetadataJson(gpa, meta_raw, asset_name) catch {
        try err_out.writeAll("zbit update: failed to parse release assets\n");
        return serve_mod.ExitCode.runtime_error;
    };
    defer info.deinit(gpa);

    const has_newer = compareSemver(info.tag_name, ZBIT_VERSION) == .gt;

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
            try out.print("update available: {s} -> {s} (run `zbit update`)\n", .{ ZBIT_VERSION, info.tag_name });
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
            try out.print("zbit is already up to date ({s})\n", .{info.tag_name});
        }
        return serve_mod.ExitCode.ok;
    }

    const asset_url = info.asset_api_url orelse info.asset_browser_url orelse {
        try err_out.print("zbit update: release {s} has no asset '{s}'\n", .{ info.tag_name, asset_name });
        return serve_mod.ExitCode.runtime_error;
    };
    const asset_accept: []const u8 = if (info.asset_api_url != null) "application/octet-stream" else "*/*";

    const archive_path = try std.fs.path.join(gpa, &.{ tmp_dir, asset_name });
    defer gpa.free(archive_path);
    curlDownloadFile(gpa, io, env_map, asset_url, asset_accept, curl_cfg_opt, archive_path) catch {
        try err_out.print("zbit update: failed to download '{s}'\n", .{asset_name});
        return serve_mod.ExitCode.runtime_error;
    };

    const sums_url_opt = info.checksums_api_url orelse info.checksums_browser_url;
    if (sums_url_opt) |sums_url| {
        const sums_accept: []const u8 = if (info.checksums_api_url != null) "application/octet-stream" else "*/*";
        const sums_raw = curlFetchBytes(gpa, io, env_map, sums_url, sums_accept, curl_cfg_opt, "30") catch {
            try err_out.writeAll("zbit update: failed to download SHA256SUMS.txt\n");
            return serve_mod.ExitCode.runtime_error;
        };
        defer gpa.free(sums_raw);

        const expected_sha = extractExpectedSha256(sums_raw, asset_name) orelse {
            try err_out.print("zbit update: missing checksum entry for '{s}' in SHA256SUMS.txt\n", .{asset_name});
            return serve_mod.ExitCode.runtime_error;
        };
        const actual_sha = try computeFileSha256Hex(io, archive_path);
        if (!std.mem.eql(u8, &expected_sha, &actual_sha)) {
            try err_out.print(
                "zbit update: SHA-256 mismatch for '{s}' (expected {s}, got {s})\n",
                .{ asset_name, expected_sha[0..], actual_sha[0..] },
            );
            return serve_mod.ExitCode.runtime_error;
        }
    }

    const extract_res = try std.process.run(gpa, io, .{
        .argv = &.{ "tar", "-xzf", archive_path, "-C", tmp_dir },
        .environ_map = env_map,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer gpa.free(extract_res.stdout);
    defer gpa.free(extract_res.stderr);
    switch (extract_res.term) {
        .exited => |code| if (code != 0) {
            try err_out.print("zbit update: failed to extract archive '{s}'\n", .{asset_name});
            return serve_mod.ExitCode.runtime_error;
        },
        else => {
            try err_out.print("zbit update: tar terminated abnormally on '{s}'\n", .{asset_name});
            return serve_mod.ExitCode.runtime_error;
        },
    }

    const new_bin_path = try std.fs.path.join(gpa, &.{ tmp_dir, "zbit" });
    defer gpa.free(new_bin_path);
    std.Io.Dir.cwd().access(io, new_bin_path, .{}) catch {
        try err_out.writeAll("zbit update: extracted archive does not contain 'zbit' binary\n");
        return serve_mod.ExitCode.runtime_error;
    };

    const self_exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe);

    installBinaryAtomic(io, new_bin_path, self_exe) catch |err| {
        try err_out.print("zbit update: failed to replace '{s}' ({s})\n", .{ self_exe, @errorName(err) });
        return serve_mod.ExitCode.runtime_error;
    };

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
        try out.print("updated zbit: {s} -> {s} ({s})\n", .{ ZBIT_VERSION, info.tag_name, self_exe });
    }
    return serve_mod.ExitCode.ok;
}

test "parseCliArgs update flags, compareSemver, release JSON parsing, and SHA256SUMS extraction" {
    const gpa = std.testing.allocator;

    const up1 = try parseCliArgs(&.{ "zbit", "update" });
    try std.testing.expect(up1 == .update and !up1.update.check_only and !up1.update.force and !up1.update.json_mode);

    const up2 = try parseCliArgs(&.{ "zbit", "-u", "--check", "--force", "v0.2.0", "--repo", "foo/bar", "--json" });
    try std.testing.expect(up2 == .update);
    try std.testing.expect(up2.update.check_only);
    try std.testing.expect(up2.update.force);
    try std.testing.expect(up2.update.json_mode);
    try std.testing.expectEqualStrings("v0.2.0", up2.update.target_version);
    try std.testing.expectEqualStrings("foo/bar", up2.update.repo);
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--bogus" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--version" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "-v" }));

    try std.testing.expectEqual(std.math.Order.eq, compareSemver("v0.1.0", "0.1.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareSemver("v0.2.0", "0.1.9"));
    try std.testing.expectEqual(std.math.Order.lt, compareSemver("0.1.0-rc1", "v0.1.0"));

    const sample_json =
        \\{
        \\  "tag_name": "v0.2.0",
        \\  "assets": [
        \\    {"name": "zbit-v0.2.0-linux-x86_64.tar.gz", "url": "https://api.github.com/repos/lll1412/zbit/releases/assets/101", "browser_download_url": "https://github.com/lll1412/zbit/releases/download/v0.2.0/zbit-v0.2.0-linux-x86_64.tar.gz"},
        \\    {"name": "SHA256SUMS.txt", "url": "https://api.github.com/repos/lll1412/zbit/releases/assets/102", "browser_download_url": "https://github.com/lll1412/zbit/releases/download/v0.2.0/SHA256SUMS.txt"}
        \\  ]
        \\}
    ;
    var rinfo = try parseReleaseMetadataJson(gpa, sample_json, "zbit-v0.2.0-linux-x86_64.tar.gz");
    defer rinfo.deinit(gpa);
    try std.testing.expectEqualStrings("v0.2.0", rinfo.tag_name);
    try std.testing.expectEqualStrings("https://api.github.com/repos/lll1412/zbit/releases/assets/101", rinfo.asset_api_url.?);
    try std.testing.expectEqualStrings("https://api.github.com/repos/lll1412/zbit/releases/assets/102", rinfo.checksums_api_url.?);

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
