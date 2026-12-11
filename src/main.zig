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

pub const ZBIT_VERSION: []const u8 = "0.1.0";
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

pub const ToolsProfile = enum {
    full,
    minimal,
};

pub const ModelsAction = enum {
    list,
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

pub const AuthAction = enum {
    trust,
    revoke,
    status,
};

pub const ExtAction = enum {
    list,
    inspect,
    reload,
};

pub const DaemonAction = enum {
    rpc,
};

pub const RunOptions = struct {
    prompt: []const u8 = "",
    read_stdin: bool = false,
    print_mode: bool = false,
    json_mode: bool = false,
    tools_profile: ToolsProfile = .full,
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
    explicit_trust: bool = false,
    cwd: []const u8 = ".",
    resume_id: []const u8 = "",
    continue_latest: bool = false,
    fork: bool = false,
    no_color: bool = false,
    dump_system_prompt: bool = false,
};

pub const ParsedCommand = union(enum) {
    version: struct { verbose: bool = false },
    help,
    interactive: RunOptions,
    run: RunOptions,
    session: struct {
        action: SessionAction,
        target: []const u8 = "",
        dir: []const u8 = ".zbit/sessions",
        json_mode: bool = false,
        explicit_trust: bool = false,
        prompt: []const u8 = "",
    },
    config: struct {
        action: ConfigAction,
        key: []const u8 = "",
        value: []const u8 = "",
        json_mode: bool = false,
    },
    auth: struct {
        action: AuthAction,
        sub_op: []const u8 = "add",
        target_path: []const u8 = ".",
        json_mode: bool = false,
    },
    ext: struct {
        action: ExtAction,
        target: []const u8 = "",
        json_mode: bool = false,
        cwd: []const u8 = ".",
    },
    daemon: struct {
        action: DaemonAction,
        cwd: []const u8 = ".",
    },
    doctor: struct {
        json_mode: bool = false,
        endpoint: []const u8 = ext_mod.default_endpoint_url,
        cwd: []const u8 = ".",
    },
    models: struct {
        action: ModelsAction = .list,
        json_mode: bool = false,
        base_url: []const u8 = "",
        api_key: []const u8 = "",
        cwd: []const u8 = ".",
    },
    setup: struct {
        base_url: []const u8 = "",
        api_key: []const u8 = "",
        model: []const u8 = "",
        effort: ?ext_mod.EffortLevel = null,
        json_mode: bool = false,
        cwd: []const u8 = ".",
    },
    use: struct {
        model: []const u8 = "",
        effort: ?ext_mod.EffortLevel = null,
        json_mode: bool = false,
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

/// 纯函数解析 Tier 0 & Tier 1 正交命令行树（args[0] 为 argv0，与 std.process.Init 一致）。
pub fn parseCliArgs(args: []const []const u8) CliParseError!ParsedCommand {
    if (args.len <= 1) {
        return .{ .interactive = .{} };
    }

    const first = args[1];
    if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        var verbose = false;
        for (args[2..]) |a| {
            if (std.mem.eql(u8, a, "--verbose")) verbose = true;
        }
        return .{ .version = .{ .verbose = verbose } };
    }
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        return .help;
    }

    // Tier 0 headless: `zbit run ...` or alias `zbit exec ...`
    if (std.mem.eql(u8, first, "run") or std.mem.eql(u8, first, "exec")) {
        const opts = try parseRunOptions(args[2..], true);
        return .{ .run = opts };
    }

    // Tier 1 Domain 1: `zbit session <list|inspect|resume>` (+ aliases `sessions`, `resume`)
    if (std.mem.eql(u8, first, "session") or std.mem.eql(u8, first, "sessions")) {
        return parseSessionArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "resume")) {
        var sub_buf: [16][]const u8 = undefined;
        sub_buf[0] = "resume";
        const n = @min(args.len - 2, sub_buf.len - 1);
        for (0..n) |i| sub_buf[1 + i] = args[2 + i];
        return parseSessionArgs(sub_buf[0 .. 1 + n]);
    }

    // Tier 1 Domain 2: `zbit config <get|set|unset|list|explain|path>`
    if (std.mem.eql(u8, first, "config")) {
        return parseConfigArgs(args[2..]);
    }

    // Tier 1 Domain 3: `zbit auth <trust|revoke|status>` (+ alias `trust`)
    if (std.mem.eql(u8, first, "auth")) {
        return parseAuthArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "trust")) {
        var sub_buf: [16][]const u8 = undefined;
        sub_buf[0] = "trust";
        const n = @min(args.len - 2, sub_buf.len - 1);
        for (0..n) |i| sub_buf[1 + i] = args[2 + i];
        return parseAuthArgs(sub_buf[0 .. 1 + n]);
    }

    // Tier 1 Domain 4: `zbit ext <list|inspect|reload>`
    if (std.mem.eql(u8, first, "ext")) {
        return parseExtArgs(args[2..]);
    }

    // Tier 1 Domain 5: `zbit daemon rpc` (+ alias `rpc`)
    if (std.mem.eql(u8, first, "daemon")) {
        return parseDaemonArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "rpc")) {
        return .{ .daemon = .{ .action = .rpc } };
    }

    // Cross-layer read-only probe: `zbit doctor [--json] [--endpoint ...] [-C PATH]`
    if (std.mem.eql(u8, first, "doctor")) {
        return parseDoctorArgs(args[2..]);
    }

    // Tier 1 Domain 6: `zbit models [list|refresh] [--json] [--base-url ...] [--api-key ...]`
    if (std.mem.eql(u8, first, "models") or std.mem.eql(u8, first, "model")) {
        return parseModelsArgs(args[2..]);
    }

    // Tier 1 Everyday Setup & Model Switch: `zbit setup ...` / `zbit use <model>`
    if (std.mem.eql(u8, first, "setup") or std.mem.eql(u8, first, "init")) {
        return parseSetupArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "use")) {
        return parseUseArgs(args[2..]);
    }
    if (std.mem.eql(u8, first, "update") or std.mem.eql(u8, first, "self-update")) {
        return parseUpdateArgs(args[2..]);
    }

    // Top-level shorthand `zbit -p "..."` -> headless run; otherwise Tier 0 interactive `zbit [PROMPT]`
    var is_headless_shorthand = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) {
            is_headless_shorthand = true;
            break;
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

fn parseRunOptions(sub_args: []const []const u8, is_run: bool) CliParseError!RunOptions {
    var opts: RunOptions = .{};
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) {
            opts.print_mode = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json_mode = true;
        } else if (std.mem.eql(u8, a, "--trust")) {
            opts.explicit_trust = true;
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
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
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

fn parseModelsArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    var action: ModelsAction = .list;
    var action_set = false;
    var json_mode = false;
    var base_url: []const u8 = "";
    var api_key: []const u8 = "";
    var cwd: []const u8 = ".";

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--base-url") or std.mem.eql(u8, a, "--endpoint")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            base_url = sub_args[i];
        } else if (std.mem.eql(u8, a, "--api-key")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            api_key = sub_args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (!action_set) {
            if (std.mem.eql(u8, a, "list")) {
                action = .list;
            } else if (std.mem.eql(u8, a, "refresh")) {
                action = .refresh;
            } else {
                return error.UnknownSubcommand;
            }
            action_set = true;
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .models = .{
        .action = action,
        .json_mode = json_mode,
        .base_url = base_url,
        .api_key = api_key,
        .cwd = cwd,
    } };
}

fn parseSessionArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (sub_args.len == 0) return error.MissingArgument;
    const act_str = sub_args[0];
    const action: SessionAction = if (std.mem.eql(u8, act_str, "list"))
        .list
    else if (std.mem.eql(u8, act_str, "inspect"))
        .inspect
    else if (std.mem.eql(u8, act_str, "resume"))
        .resume_cmd
    else
        return error.UnknownSubcommand;

    var target: []const u8 = "";
    var dir: []const u8 = ".zbit/sessions";
    var json_mode = false;
    var explicit_trust = false;
    var prompt: []const u8 = "";

    var i: usize = 1;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--trust")) {
            explicit_trust = true;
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
        .explicit_trust = explicit_trust,
        .prompt = prompt,
    } };
}

fn parseSetupArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    var base_url: []const u8 = "";
    var api_key: []const u8 = "";
    var model: []const u8 = "";
    var effort: ?ext_mod.EffortLevel = null;
    var json_mode = false;
    var cwd: []const u8 = ".";

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--base-url") or std.mem.eql(u8, a, "--endpoint")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            base_url = sub_args[i];
        } else if (std.mem.eql(u8, a, "--api-key")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            api_key = sub_args[i];
        } else if (std.mem.eql(u8, a, "--model") or std.mem.eql(u8, a, "-m")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            model = sub_args[i];
        } else if (std.mem.eql(u8, a, "--effort")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            effort = ext_mod.parseEnumValue(ext_mod.EffortLevel, sub_args[i]) orelse return error.InvalidEnumValue;
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else {
            return error.InvalidFlag;
        }
    }

    return .{ .setup = .{
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
        .effort = effort,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parseUseArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    var model: []const u8 = "";
    var effort: ?ext_mod.EffortLevel = null;
    var json_mode = false;
    var cwd: []const u8 = ".";

    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--effort")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            effort = ext_mod.parseEnumValue(ext_mod.EffortLevel, sub_args[i]) orelse return error.InvalidEnumValue;
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (model.len == 0) {
            model = a;
        } else {
            return error.InvalidFlag;
        }
    }
    if (model.len == 0) return error.MissingArgument;

    return .{ .use = .{
        .model = model,
        .effort = effort,
        .json_mode = json_mode,
        .cwd = cwd,
    } };
}

fn parseConfigArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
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
            if (pos == 0) key = a else if (pos == 1) val = a;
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

fn parseAuthArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (sub_args.len == 0) return error.MissingArgument;
    const act_str = sub_args[0];
    const action: AuthAction = if (std.mem.eql(u8, act_str, "trust"))
        .trust
    else if (std.mem.eql(u8, act_str, "revoke"))
        .revoke
    else if (std.mem.eql(u8, act_str, "status"))
        .status
    else
        return error.UnknownSubcommand;

    var sub_op: []const u8 = "add";
    var target_path: []const u8 = ".";
    var json_mode = false;
    var got_path = false;

    for (sub_args[1..]) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (action == .trust and !got_path and (std.mem.eql(u8, a, "add") or std.mem.eql(u8, a, "list") or std.mem.eql(u8, a, "rm"))) {
            sub_op = a;
        } else if (!got_path) {
            target_path = a;
            got_path = true;
        }
    }

    return .{ .auth = .{
        .action = action,
        .sub_op = sub_op,
        .target_path = target_path,
        .json_mode = json_mode,
    } };
}

fn parseExtArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (sub_args.len == 0) return error.MissingArgument;
    const act_str = sub_args[0];
    const action: ExtAction = if (std.mem.eql(u8, act_str, "list"))
        .list
    else if (std.mem.eql(u8, act_str, "inspect"))
        .inspect
    else if (std.mem.eql(u8, act_str, "reload"))
        .reload
    else
        return error.UnknownSubcommand;

    var target: []const u8 = "";
    var json_mode = false;
    var cwd: []const u8 = ".";
    var i: usize = 1;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidFlag;
        } else if (target.len == 0) {
            target = a;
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

fn parseDaemonArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    if (sub_args.len == 0) return error.MissingArgument;
    if (!std.mem.eql(u8, sub_args[0], "rpc")) return error.UnknownSubcommand;
    return .{ .daemon = .{ .action = .rpc } };
}

fn parseDoctorArgs(sub_args: []const []const u8) CliParseError!ParsedCommand {
    var json_mode = false;
    var endpoint: []const u8 = ext_mod.default_endpoint_url;
    var cwd: []const u8 = ".";
    var i: usize = 0;
    while (i < sub_args.len) : (i += 1) {
        const a = sub_args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--endpoint") or std.mem.eql(u8, a, "--base-url")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            endpoint = sub_args[i];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--cd")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            cwd = sub_args[i];
        } else {
            return error.InvalidFlag;
        }
    }
    return .{ .doctor = .{
        .json_mode = json_mode,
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
        .help => {
            var buf: [2048]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &buf);
            try stdout.interface.print(
                \\zbit {s} — Zig 0.17.1 Coding Agent Harness
                \\
                \\Everyday Commands:
                \\  zbit [PROMPT]                          Start interactive TUI session
                \\  zbit setup [--base-url URL] [--api-key KEY] [--model ID] [--effort LVL]
                \\                                         Configure OpenAI-compatible provider & default model
                \\  zbit use <MODEL> [--effort LVL]        Switch default model & reasoning effort
                \\  zbit models [list|refresh] [--json]    Discover /v1/models & capabilities
                \\  zbit config [show|get|set|unset|list|explain|path]
                \\                                         Show grouped settings or edit config keys
                \\  zbit update [--check] [--force] [--version TAG] [--json]
                \\                                         Check and install the latest GitHub Release
                \\
                \\Automation & Advanced Domains:
                \\  zbit run [PROMPT|-] [-p] [--json]      Headless automation (stdout JSONL / exit 77 on ask)
                \\  zbit session list|inspect|resume       WAL session & branch lifecycle
                \\  zbit auth trust|revoke|status          Workspace trust & RBAC boundaries
                \\  zbit ext list|inspect|reload           Skills, commands, and rule hooks
                \\  zbit daemon rpc                        Stdio JSON-RPC 2.0 host
                \\  zbit doctor [--json]                   Strictly read-only health check (0 inference calls)
                \\
                \\Common Flags:
                \\  -m, --model <NAME>  --effort <off|low|medium|high|xhigh>
                \\  --base-url, --endpoint <URL>  --api-key <KEY>
                \\  --permission-mode <ask|auto|full-access>  --dangerously-bypass-approvals
                \\  --sandbox <read-only|workspace-write|full>  --tools <full|minimal>
                \\  --no-save  --trust  --json  --no-color  -V, --version
                \\
            ,
                .{ZBIT_VERSION},
            );
            try stdout.interface.flush();
            return serve_mod.ExitCode.ok;
        },
        .run => |opts| return execHeadlessRun(gpa, io, env_map, opts),
        .interactive => |opts| {
            try execInteractiveTui(gpa, io, env_map, opts);
            return serve_mod.ExitCode.ok;
        },
        .session => |s| return execSessionCmd(gpa, io, env_map, s.action, s.target, s.dir, s.json_mode, s.explicit_trust, s.prompt),
        .ext => |e| return execExtCmd(gpa, io, env_map, e.action, e.target, e.cwd, e.json_mode),
        .daemon => |d| {
            try execDaemonRpc(gpa, io, env_map, d.cwd);
            return serve_mod.ExitCode.ok;
        },
        .config, .auth, .doctor, .models, .setup, .use, .update => {
            var out_buf: [4096]u8 = undefined;
            var stdout = std.Io.File.stdout().writer(io, &out_buf);
            var err_buf: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &err_buf);
            const code = switch (cmd) {
                .config => |c| try execConfigCmd(gpa, io, env_map, c.action, c.key, c.value, c.json_mode, &stdout.interface, &stderr.interface),
                .auth => |a| try execAuthCmd(gpa, io, env_map, a.action, a.sub_op, a.target_path, a.json_mode, &stdout.interface),
                .doctor => |doc| try execDoctor(gpa, io, env_map, doc.endpoint, doc.cwd, doc.json_mode, &stdout.interface),
                .models => |m| try execModelsCmd(gpa, io, env_map, m.action, m.base_url, m.api_key, m.cwd, m.json_mode, &stdout.interface, &stderr.interface),
                .setup => |s| try execSetupCmd(gpa, io, env_map, s.base_url, s.api_key, s.model, s.effort, s.cwd, s.json_mode, &stdout.interface, &stderr.interface),
                .use => |u| try execUseCmd(gpa, io, env_map, u.model, u.effort, u.cwd, u.json_mode, &stdout.interface, &stderr.interface),
                .update => |up| try execUpdateCmd(gpa, io, env_map, up.check_only, up.force, up.target_version, up.repo, up.json_mode, &stdout.interface, &stderr.interface),
                else => unreachable,
            };
            try stdout.interface.flush();
            try stderr.interface.flush();
            return code;
        },
    }
}

fn loadTrustedExt(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir: []const u8,
) !ext_mod.ExtManager {
    return loadRuntimeExt(gpa, io, env_map, dir, try lookupPersistedTrust(gpa, io, env_map, dir), .{});
}

fn loadRuntimeExt(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    cwd: []const u8,
    trusted: bool,
    opts: RunOptions,
) !ext_mod.ExtManager {
    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);

    const env_keys = [_][]const u8{
        "OPENAI_BASE_URL",
        "OPENAI_API_KEY",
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

    return ext_mod.ExtManager.load(gpa, io, cwd, trusted, .{
        .explicit_trust = trusted,
        .global_dir = cfg_dir,
        .home_dir = env_map.get("HOME"),
        .env_pairs = env_buf[0..env_n],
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

    const trusted = opts.explicit_trust or (try lookupPersistedTrust(gpa, io, env_map, canon_cwd));
    const auto_approve = opts.dangerously_bypass or opts.permission_mode == .full_access;

    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, trusted, opts);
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
        const pid: i32 = std.os.linux.getpid();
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
    explicit_trust: bool,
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

    // 恢复时强制按实时信任策略裁决（已撤销信任绝不复活）
    const live_trusted = explicit_trust or (try lookupPersistedTrust(gpa, io, env_map, "."));
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, ".", live_trusted, .{});
    defer ext.deinit();
    var reg = try tools_mod.Registry.init(gpa, false);
    defer reg.deinit();

    const session = agent_mod.Session.resumeFromLog(&allocs, io, .{ .trusted = live_trusted }, target, &ext, &reg) catch |err| switch (err) {
        error.WalCorrupt => return serve_mod.ExitCode.wal_corrupt,
        else => return err,
    };
    defer session.deinit();

    if (prompt.len > 0) {
        return serve_mod.runHeadless(io, gpa, session, prompt, .{ .json_mode = json_mode });
    }
    try out.print("Resumed session {s} (trusted={}, branch_gen={d})\n", .{
        target,
        live_trusted,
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
    explicit_trust: bool,
    prompt: []const u8,
) !u8 {
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    return switch (action) {
        .list => execSessionList(gpa, io, env_map, dir_path, json_mode, &stdout.interface),
        .inspect => execSessionInspect(gpa, io, target, json_mode, &stdout.interface),
        .resume_cmd => execSessionResume(gpa, io, env_map, target, json_mode, explicit_trust, prompt, &stdout.interface),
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

fn execModelsCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: ModelsAction,
    base_url_override: []const u8,
    api_key_override: []const u8,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    _ = action;
    var ext = try loadRuntimeExt(gpa, io, env_map, cwd, false, .{
        .endpoint = if (base_url_override.len > 0) base_url_override else ext_mod.default_endpoint_url,
        .endpoint_explicit = base_url_override.len > 0,
        .api_key = api_key_override,
    });
    defer ext.deinit();

    const base_url = ext.config.effectiveEndpoint();
    var pool = try net_mod.ConnPool.init(gpa, io, .{});
    defer pool.deinit();

    const models = llm_mod.fetchModels(io, &pool, gpa, base_url, ext.config.api_key) catch |err| {
        try err_out.print("models discovery failed ({s}) for {s}\n", .{ @errorName(err), base_url });
        return serve_mod.ExitCode.runtime_error;
    };
    defer llm_mod.freeDiscoveredModels(gpa, models);

    if (json_mode) {
        try out.writeAll("{\"base_url\":");
        try std.json.Stringify.encodeJsonString(base_url, .{}, out);
        try out.writeAll(",\"models\":[");
        for (models, 0..) |m, idx| {
            if (idx > 0) try out.writeByte(',');
            try out.writeAll("{\"id\":");
            try std.json.Stringify.encodeJsonString(m.id, .{}, out);
            try out.writeAll(",\"owned_by\":");
            try std.json.Stringify.encodeJsonString(m.owned_by, .{}, out);
            try out.print(
                ",\"context_window\":{d},\"max_output_tokens\":{d},\"supports_vision\":{},\"supports_reasoning\":{}}}",
                .{ m.context_window, m.max_output_tokens, m.supports_vision, m.supports_reasoning },
            );
        }
        try out.writeAll("]}\n");
    } else {
        const active_model = ext.config.model;
        try out.print("Endpoint: {s}  ({d} model(s))\n\n", .{ base_url, models.len });
        if (models.len == 0) {
            try out.writeAll("  No models returned by endpoint. Run `zbit setup` to configure provider.\n");
        } else {
            try out.print("  {s:<2} {s:<32} {s:>6} {s:>6}  {s}\n", .{ " ", "MODEL", "CTX", "OUT", "CAPS" });
            for (models) |m| {
                const is_active = std.mem.eql(u8, m.id, active_model);
                const cap_str: []const u8 = if (m.supports_vision and m.supports_reasoning)
                    "vision, reasoning"
                else if (m.supports_vision)
                    "vision"
                else if (m.supports_reasoning)
                    "reasoning"
                else
                    "-";
                try out.print("  {s:<2} {s:<32} {d:>4}k {d:>5}k  {s}\n", .{
                    if (is_active) "*" else " ",
                    m.id,
                    m.context_window / 1000,
                    m.max_output_tokens / 1000,
                    cap_str,
                });
            }
            try out.writeAll("\nHint: run `zbit use <model>` to switch default model.\n");
        }
    }
    return serve_mod.ExitCode.ok;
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

fn execUseCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    model: []const u8,
    effort: ?ext_mod.EffortLevel,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    var ext = try loadTrustedExt(gpa, io, env_map, canon_cwd);
    defer ext.deinit();

    ext.config.setKey("model", model, .global) catch {
        try err_out.print("invalid model value: '{s}'\n", .{model});
        return serve_mod.ExitCode.cli_error;
    };
    if (effort) |eff| {
        ext.config.setKey("effort", @tagName(eff), .global) catch {
            try err_out.print("invalid effort value: '{s}'\n", .{@tagName(eff)});
            return serve_mod.ExitCode.cli_error;
        };
    }
    try ext.config.saveGlobalConfig(io);

    if (json_mode) {
        try out.writeAll("{\"ok\":true,\"model\":");
        try std.json.Stringify.encodeJsonString(ext.config.model, .{}, out);
        try out.print(",\"effort\":\"{s}\"}}\n", .{@tagName(ext.config.effort)});
    } else {
        try out.print("Default model updated:\n  model  = {s}\n  effort = {s}\n", .{
            ext.config.model,
            @tagName(ext.config.effort),
        });
    }
    return serve_mod.ExitCode.ok;
}

fn promptInteractiveSetupProvider(
    io: std.Io,
    ext: *const ext_mod.ExtManager,
    out: *std.Io.Writer,
    line_buf_url: *[512]u8,
    line_buf_key: *[512]u8,
    chosen_url: *[]const u8,
    chosen_key: *[]const u8,
) !void {
    const cur_url = ext.config.effectiveEndpoint();
    try out.print("zbit setup — OpenAI-Compatible Provider Wizard\n", .{});
    try out.print("Base URL [{s}]: ", .{cur_url});
    try out.flush();
    if (readInteractiveLine(io, line_buf_url)) |ln| {
        if (ln.len > 0) chosen_url.* = ln;
    }

    const key_hint: []const u8 = if (ext.config.api_key.len > 0) ext_mod.redacted_marker else "unset";
    try out.print("API Key [{s}] (Enter to keep, 'none' to clear): ", .{key_hint});
    try out.flush();
    if (readInteractiveLine(io, line_buf_key)) |ln| {
        if (ln.len > 0) chosen_key.* = ln;
    }
}

fn promptInteractiveSetupModel(
    io: std.Io,
    ext: *const ext_mod.ExtManager,
    active_url: []const u8,
    discovered: ?[]const llm_mod.DiscoveredModel,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
    line_buf_model: *[256]u8,
    line_buf_eff: *[64]u8,
    chosen_model: *[]const u8,
    chosen_effort: *?ext_mod.EffortLevel,
) !void {
    if (discovered) |ms| {
        if (ms.len > 0) {
            try out.print("Discovered {d} model(s) from {s}:\n", .{ ms.len, active_url });
            const max_show: usize = @min(ms.len, 10);
            for (ms[0..max_show], 0..) |m, idx| {
                try out.print("  [{d}] {s} (ctx={d}k, out={d}k)\n", .{ idx + 1, m.id, m.context_window / 1000, m.max_output_tokens / 1000 });
            }
        }
    } else {
        try out.print("(Endpoint {s} unreachable right now; keeping manual model config)\n", .{active_url});
    }

    try out.print("Default model [{s}]: ", .{ext.config.model});
    try out.flush();
    if (readInteractiveLine(io, line_buf_model)) |ln| {
        if (ln.len > 0) {
            const pick = std.fmt.parseInt(usize, ln, 10) catch null;
            if (pick != null and discovered != null and pick.? >= 1 and pick.? <= discovered.?.len) {
                chosen_model.* = discovered.?[pick.? - 1].id;
            } else {
                chosen_model.* = ln;
            }
        }
    }

    try out.print("Reasoning effort (off|low|medium|high|xhigh) [{s}]: ", .{@tagName(ext.config.effort)});
    try out.flush();
    if (readInteractiveLine(io, line_buf_eff)) |ln| {
        if (ln.len > 0) {
            if (ext_mod.parseEnumValue(ext_mod.EffortLevel, ln)) |eff| {
                chosen_effort.* = eff;
            } else {
                try err_out.print("invalid effort '{s}', keeping {s}\n", .{ ln, @tagName(ext.config.effort) });
            }
        }
    }
}

fn writeSetupSummary(
    ext: *const ext_mod.ExtManager,
    cfg_path: []const u8,
    discovered: ?[]const llm_mod.DiscoveredModel,
    json_mode: bool,
    out: *std.Io.Writer,
) !void {
    const has_key = ext.config.api_key.len > 0;
    const disc_count: usize = if (discovered) |ms| ms.len else 0;
    if (json_mode) {
        try out.writeAll("{\"ok\":true,\"base_url\":");
        try std.json.Stringify.encodeJsonString(ext.config.effectiveEndpoint(), .{}, out);
        try out.print(",\"has_api_key\":{},\"model\":", .{has_key});
        try std.json.Stringify.encodeJsonString(ext.config.model, .{}, out);
        try out.print(",\"effort\":\"{s}\",\"discovered_models\":{d},\"config_path\":", .{ @tagName(ext.config.effort), disc_count });
        try std.json.Stringify.encodeJsonString(cfg_path, .{}, out);
        try out.writeAll("}\n");
    } else {
        try out.print("\nSaved configuration to {s}:\n", .{cfg_path});
        try out.print("  provider.base_url = {s}\n", .{ext.config.effectiveEndpoint()});
        try out.print("  provider.api_key  = {s}\n", .{if (has_key) ext_mod.redacted_marker else "(unset)"});
        try out.print("  model             = {s}\n", .{ext.config.model});
        try out.print("  effort            = {s}\n", .{@tagName(ext.config.effort)});
        if (discovered != null) {
            try out.print("  discovered_models = {d}\n", .{disc_count});
        }
    }
}

fn execSetupCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    base_url_arg: []const u8,
    api_key_arg: []const u8,
    model_arg: []const u8,
    effort_arg: ?ext_mod.EffortLevel,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !u8 {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    var ext = try loadTrustedExt(gpa, io, env_map, canon_cwd);
    defer ext.deinit();

    const interactive_wizard = !json_mode and
        base_url_arg.len == 0 and
        api_key_arg.len == 0 and
        model_arg.len == 0 and
        effort_arg == null;

    var line_buf_url: [512]u8 = undefined;
    var line_buf_key: [512]u8 = undefined;
    var line_buf_model: [256]u8 = undefined;
    var line_buf_eff: [64]u8 = undefined;

    var chosen_url: []const u8 = base_url_arg;
    var chosen_key: []const u8 = api_key_arg;
    var chosen_model: []const u8 = model_arg;
    var chosen_effort: ?ext_mod.EffortLevel = effort_arg;

    if (interactive_wizard) {
        try promptInteractiveSetupProvider(io, &ext, out, &line_buf_url, &line_buf_key, &chosen_url, &chosen_key);
    }

    if (chosen_url.len > 0) {
        ext.config.setKey("provider.base_url", chosen_url, .global) catch {
            try err_out.print("invalid provider.base_url: '{s}'\n", .{chosen_url});
            return serve_mod.ExitCode.cli_error;
        };
    }
    if (chosen_key.len > 0) {
        if (std.mem.eql(u8, chosen_key, "none")) {
            _ = ext.config.unsetKey("provider.api_key") catch {};
        } else {
            ext.config.setKey("provider.api_key", chosen_key, .global) catch {
                try err_out.writeAll("invalid provider.api_key\n");
                return serve_mod.ExitCode.cli_error;
            };
        }
    }

    // Probe /v1/models best-effort to inform user / interactive selection
    const active_url = ext.config.effectiveEndpoint();
    var pool = try net_mod.ConnPool.init(gpa, io, .{});
    defer pool.deinit();
    const discovered = llm_mod.fetchModels(io, &pool, gpa, active_url, ext.config.api_key) catch null;
    defer if (discovered) |ms| llm_mod.freeDiscoveredModels(gpa, ms);

    if (interactive_wizard) {
        try promptInteractiveSetupModel(io, &ext, active_url, discovered, out, err_out, &line_buf_model, &line_buf_eff, &chosen_model, &chosen_effort);
    }

    if (chosen_model.len > 0) {
        ext.config.setKey("model", chosen_model, .global) catch {
            try err_out.print("invalid model: '{s}'\n", .{chosen_model});
            return serve_mod.ExitCode.cli_error;
        };
    }
    if (chosen_effort) |eff| {
        ext.config.setKey("effort", @tagName(eff), .global) catch {};
    }

    try ext.config.saveGlobalConfig(io);

    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);
    const cfg_path = try std.fs.path.join(gpa, &.{ cfg_dir, "config.json" });
    defer gpa.free(cfg_path);

    try writeSetupSummary(&ext, cfg_path, discovered, json_mode, out);
    return serve_mod.ExitCode.ok;
}

fn execConfigShow(
    ext: *const ext_mod.ExtManager,
    cfg_path: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !void {
    const has_key = ext.config.api_key.len > 0;
    if (json_mode) {
        try out.writeAll("{\"config_path\":");
        try std.json.Stringify.encodeJsonString(cfg_path, .{}, out);
        try out.writeAll(",\"provider\":{\"base_url\":");
        try std.json.Stringify.encodeJsonString(ext.config.effectiveEndpoint(), .{}, out);
        try out.print(",\"has_api_key\":{},\"auth\":\"api_key\"}},\"model\":{{", .{has_key});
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
    try out.writeAll("\nCommands: `zbit setup` | `zbit use <model>` | `zbit config set <key> <val>`\n");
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
    const fixed_keys = [_][]const u8{ "model", "llm.endpoint", "llm.api_key" };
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
            var ext = try loadTrustedExt(gpa, io, env_map, ".");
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
            var ext = try loadTrustedExt(gpa, io, env_map, ".");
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
            var ext = try loadTrustedExt(gpa, io, env_map, ".");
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
            var ext = try loadTrustedExt(gpa, io, env_map, ".");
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
            var ext = try loadTrustedExt(gpa, io, env_map, ".");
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

fn lookupPersistedTrust(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    dir_path: []const u8,
) !bool {
    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);
    const trust_path = try std.fs.path.join(gpa, &.{ cfg_dir, "trust.json" });
    defer gpa.free(trust_path);

    var ts = ext_mod.TrustStore.load(gpa, io, trust_path) catch return false;
    defer ts.deinit();

    const canon = try resolveCanonicalDirAlloc(gpa, io, dir_path);
    defer gpa.free(canon);
    const dir_hash = try ext_mod.TrustStore.computeDirHash(io, gpa, canon);
    return ts.isTrusted(canon, &dir_hash);
}

fn execAuthCmd(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    action: AuthAction,
    sub_op: []const u8,
    target_path: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    const cfg_dir = try resolveConfigDir(gpa, env_map);
    defer gpa.free(cfg_dir);
    const trust_path = try std.fs.path.join(gpa, &.{ cfg_dir, "trust.json" });
    defer gpa.free(trust_path);

    var ts = ext_mod.TrustStore.load(gpa, io, trust_path) catch |err| switch (err) {
        error.InvalidTrustStore => ext_mod.TrustStore{
            .l0 = gpa,
            .path = try gpa.dupe(u8, trust_path),
        },
        else => return err,
    };
    defer ts.deinit();

    const canon_target = try resolveCanonicalDirAlloc(gpa, io, target_path);
    defer gpa.free(canon_target);

    switch (action) {
        .trust => {
            if (std.mem.eql(u8, sub_op, "list")) {
                for (ts.records.items) |rec| {
                    const st = if (rec.revoked or !rec.trusted) "revoked" else "trusted";
                    try out.print("{s}: {s}\n", .{ rec.canonical_path, st });
                }
                return serve_mod.ExitCode.ok;
            }
            if (std.mem.eql(u8, sub_op, "rm")) {
                try ts.revoke(io, canon_target);
                try out.print("auth trust {s}: revoked\n", .{canon_target});
                return serve_mod.ExitCode.ok;
            }
            const dir_hash = try ext_mod.TrustStore.computeDirHash(io, gpa, canon_target);
            try ts.trust(io, canon_target, &dir_hash);
            try out.print("auth trust {s}: trusted\n", .{canon_target});
            return serve_mod.ExitCode.ok;
        },
        .revoke => {
            try ts.revoke(io, canon_target);
            try out.print("auth revoked: {s}\n", .{canon_target});
            return serve_mod.ExitCode.ok;
        },
        .status => {
            const dir_hash = try ext_mod.TrustStore.computeDirHash(io, gpa, canon_target);
            const st: []const u8 = if (ts.isTrusted(canon_target, &dir_hash))
                "trusted"
            else blk: {
                var found_revoked = false;
                var found_trusted = false;
                for (ts.records.items) |rec| {
                    if (std.mem.eql(u8, rec.canonical_path, canon_target)) {
                        found_revoked = rec.revoked;
                        found_trusted = rec.trusted;
                        break;
                    }
                }
                break :blk if (found_revoked) "revoked" else if (found_trusted) "untrusted (tampered)" else "untrusted";
            };
            if (json_mode) {
                try out.writeAll("{\"path\":");
                try std.json.Stringify.encodeJsonString(canon_target, .{}, out);
                try out.print(",\"status\":\"{s}\"}}\n", .{st});
            } else {
                try out.print("{s}: {s}\n", .{ canon_target, st });
            }
            return serve_mod.ExitCode.ok;
        },
    }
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
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, try lookupPersistedTrust(gpa, io, env_map, canon_cwd), .{});
    defer ext.deinit();

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);

    switch (action) {
        .list => {
            if (json_mode) {
                try stdout.interface.print("{{\"trusted\":{},\"skills_count\":{d}}}\n", .{ ext.trusted, ext.skills.items.len });
            } else {
                try stdout.interface.print("ext list: {d} skill(s) discovered (trusted={})\n", .{ ext.skills.items.len, ext.trusted });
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
    endpoint: []const u8,
    cwd: []const u8,
    json_mode: bool,
    out: *std.Io.Writer,
) !u8 {
    const endpoint_valid = std.mem.startsWith(u8, endpoint, "http://") or std.mem.startsWith(u8, endpoint, "https://");
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    const trusted = try lookupPersistedTrust(gpa, io, env_map, canon_cwd);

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
        try out.print("{},\"endpoint\":", .{endpoint_valid});
        try std.json.Stringify.encodeJsonString(endpoint, .{}, out);
        try out.print(",\"trusted\":{},\"wal_health\":\"{s}\",\"inference_requests_sent\":0}}\n", .{
            trusted,
            wal_status,
        });
    } else {
        try out.print(
            "zbit doctor OK: read-only probe passed (0 inference requests sent, endpoint_valid={}, trusted={}, wal={s})\n",
            .{ endpoint_valid, trusted, wal_status },
        );
    }
    return if (endpoint_valid) serve_mod.ExitCode.ok else serve_mod.ExitCode.cli_error;
}

fn execDaemonRpc(gpa: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, cwd: []const u8) !void {
    const canon_cwd = try resolveCanonicalDirAlloc(gpa, io, cwd);
    defer gpa.free(canon_cwd);
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, false, .{});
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
    const trusted = opts.explicit_trust or (try lookupPersistedTrust(gpa, io, env_map, canon_cwd));
    const allocs = mem_mod.Allocators.init(gpa);
    var ext = try loadRuntimeExt(gpa, io, env_map, canon_cwd, trusted, opts);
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
    const pid: i32 = std.os.linux.getpid();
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
    var group: std.Io.Group = .init;
    try group.concurrent(io, sessionRunEntry, .{session});
    try group.concurrent(io, embeddedServerEntry, .{ io, gpa, session, pair.server_fd });

    var client = serve_mod.Client.connectFd(gpa, io, pair.client_fd);
    defer client.deinit();

    const initial: ?[]const u8 = if (opts.prompt.len > 0) opts.prompt else null;
    try tui_mod.runWithPrompt(gpa, io, env_map, &client, initial);
    try group.await(io);
}

test "parseCliArgs covers Tier 0, Tier 1 domains, orthogonal flags, and error code 2 cases" {
    // 1. --version
    const v = try parseCliArgs(&.{ "zbit", "--version", "--verbose" });
    try std.testing.expect(v == .version and v.version.verbose);

    // 2. Tier 0 interactive with prompt + orthogonal flags
    const inter = try parseCliArgs(&.{ "zbit", "--model", "qwen-27b", "--effort", "high", "fix tests" });
    try std.testing.expect(inter == .interactive);
    try std.testing.expectEqualStrings("qwen-27b", inter.interactive.model);
    try std.testing.expectEqual(ext_mod.EffortLevel.high, inter.interactive.effort);
    try std.testing.expectEqualStrings("fix tests", inter.interactive.prompt);

    // 3. Tier 0 headless run with minimal tools, stdin `-`, json, endpoint, --no-save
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

    // 4. Tier 1 session list / inspect / resume
    const s_list = try parseCliArgs(&.{ "zbit", "session", "list", "--json" });
    try std.testing.expect(s_list == .session and s_list.session.action == .list and s_list.session.json_mode);
    const s_insp = try parseCliArgs(&.{ "zbit", "session", "inspect", "foo.wal" });
    try std.testing.expect(s_insp == .session and s_insp.session.action == .inspect);
    try std.testing.expectEqualStrings("foo.wal", s_insp.session.target);
    const s_res = try parseCliArgs(&.{ "zbit", "session", "resume", "foo.wal", "--trust" });
    try std.testing.expect(s_res == .session and s_res.session.action == .resume_cmd and s_res.session.explicit_trust);

    // 5. Tier 1 config get|set|unset|list|explain|path
    const c_set = try parseCliArgs(&.{ "zbit", "config", "set", "tui.theme", "light" });
    try std.testing.expect(c_set == .config and c_set.config.action == .set);
    try std.testing.expectEqualStrings("tui.theme", c_set.config.key);
    try std.testing.expectEqualStrings("light", c_set.config.value);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "config", "explain", "model" })) == .config);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "config", "path" })) == .config);

    // 6. Tier 1 auth trust|revoke|status
    const a_trust = try parseCliArgs(&.{ "zbit", "auth", "trust", "add", "/repo" });
    try std.testing.expect(a_trust == .auth and a_trust.auth.action == .trust);
    try std.testing.expectEqualStrings("/repo", a_trust.auth.target_path);
    const a_rev = try parseCliArgs(&.{ "zbit", "auth", "revoke", "/repo" });
    try std.testing.expect(a_rev == .auth and a_rev.auth.action == .revoke);
    const a_st = try parseCliArgs(&.{ "zbit", "auth", "status", "/repo" });
    try std.testing.expect(a_st == .auth and a_st.auth.action == .status);

    // 7. Tier 1 ext list|inspect|reload + daemon rpc + doctor
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext", "list" })) == .ext);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext", "inspect", "zig-017-style" })) == .ext);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "ext", "reload" })) == .ext);
    try std.testing.expect((try parseCliArgs(&.{ "zbit", "daemon", "rpc" })) == .daemon);
    const doc = try parseCliArgs(&.{ "zbit", "doctor", "--json" });
    try std.testing.expect(doc == .doctor and doc.doctor.json_mode);

    // 8. Invalid flags/enums/missing args -> CliParseError (mapped to exit code 2)
    try std.testing.expectError(error.InvalidEnumValue, parseCliArgs(&.{ "zbit", "run", "--tools", "bogus" }));
    try std.testing.expectError(error.UnknownSubcommand, parseCliArgs(&.{ "zbit", "session", "bogus" }));
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "config", "set", "only_key" }));
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "run", "--not-a-flag" }));
}

test "config policy lock (exit 77), auth trust/revoke persistence, and doctor read-only" {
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

    // Trust add -> true; revoke -> false (must not resurrect)
    try std.testing.expect(!(try lookupPersistedTrust(gpa, io, &env_map, "/tmp/demo_repo")));
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execAuthCmd(gpa, io, &env_map, .trust, "add", "/tmp/demo_repo", false, &out_w.writer),
    );
    try std.testing.expect(try lookupPersistedTrust(gpa, io, &env_map, "/tmp/demo_repo"));
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execAuthCmd(gpa, io, &env_map, .revoke, "add", "/tmp/demo_repo", false, &out_w.writer),
    );
    try std.testing.expect(!(try lookupPersistedTrust(gpa, io, &env_map, "/tmp/demo_repo")));

    // Doctor strictly read-only: valid endpoint -> 0, invalid endpoint -> 2
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execDoctor(gpa, io, &env_map, "http://127.0.0.1:8083/v1", "/tmp/demo_repo", true, &out_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"inference_requests_sent\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"wal_health\":\"none\"") != null);
    try std.testing.expectEqual(
        serve_mod.ExitCode.cli_error,
        try execDoctor(gpa, io, &env_map, "ftp://invalid", "/tmp/demo_repo", true, &out_w.writer),
    );

    // Tamper detection: auth trust binds .zbit/hooks.json SHA-256; modifying hooks.json invalidates trust
    const repo_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "tamper_repo" });
    defer gpa.free(repo_dir);
    try tmp.dir.createDirPath(io, "tamper_repo/.zbit");
    try tmp.dir.writeFile(io, .{ .sub_path = "tamper_repo/.zbit/hooks.json", .data = "{\"hooks\":[]}\n" });

    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execAuthCmd(gpa, io, &env_map, .trust, "add", repo_dir, false, &out_w.writer),
    );
    try std.testing.expect(try lookupPersistedTrust(gpa, io, &env_map, repo_dir));

    try tmp.dir.writeFile(io, .{ .sub_path = "tamper_repo/.zbit/hooks.json", .data = "{\"hooks\":[{\"event\":\"pre_tool\",\"action\":\"allow\"}]}\n" });
    try std.testing.expect(!(try lookupPersistedTrust(gpa, io, &env_map, repo_dir)));
    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execAuthCmd(gpa, io, &env_map, .status, "", repo_dir, true, &out_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "tampered") != null);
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

test "provider CLI flags (--base-url, --api-key, --effort off), provider config redaction, and zbit models refresh" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. CLI parsing for --base-url, --api-key, --effort off, and `zbit models refresh`
    const inter = try parseCliArgs(&.{ "zbit", "--base-url", "https://api.example.com/v1", "--api-key", "sk-flag", "--effort", "off" });
    try std.testing.expect(inter == .interactive);
    try std.testing.expect(inter.interactive.endpoint_explicit);
    try std.testing.expectEqualStrings("https://api.example.com/v1", inter.interactive.endpoint);
    try std.testing.expectEqualStrings("sk-flag", inter.interactive.api_key);
    try std.testing.expectEqual(ext_mod.EffortLevel.off, inter.interactive.effort);

    const mod_cmd = try parseCliArgs(&.{ "zbit", "models", "refresh", "--base-url", "http://127.0.0.1:9999/v1", "--api-key", "sk-m", "--json" });
    try std.testing.expect(mod_cmd == .models and mod_cmd.models.action == .refresh and mod_cmd.models.json_mode);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/v1", mod_cmd.models.base_url);
    try std.testing.expectEqualStrings("sk-m", mod_cmd.models.api_key);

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
        try execConfigCmd(gpa, io, &env_map, .set, "provider.base_url", mock_url, false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expectEqual(
        serve_mod.ExitCode.ok,
        try execConfigCmd(gpa, io, &env_map, .set, "provider.api_key", "sk-cli-mock", false, &out_w.writer, &err_w.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "sk-cli-mock") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), ext_mod.redacted_marker) != null);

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

    // 3. `zbit models refresh --json` reads saved provider.base_url + provider.api_key and hits /v1/models
    const payload = "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-4o\",\"context_length\":128000,\"max_output_tokens\":16384,\"supports_vision\":true,\"supports_reasoning\":false}]}";
    var mock: CliModelsMock = .{ .io = io, .server = server, .payload = payload };
    var group: std.Io.Group = .init;
    try group.concurrent(io, CliModelsMock.serveTask, .{&mock});

    out_w.clearRetainingCapacity();
    const code = try execModelsCmd(gpa, io, &env_map, .refresh, "", "", ".", true, &out_w.writer, &err_w.writer);
    try group.await(io);
    try std.testing.expectEqual(serve_mod.ExitCode.ok, code);
    try std.testing.expect(mock.saw_auth);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"id\":\"gpt-4o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "\"context_window\":128000") != null);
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

    var ext = try loadRuntimeExt(gpa, io, &env_map, ".", false, .{});
    defer ext.deinit();
    try std.testing.expectEqual(ext_mod.TuiTheme.light, ext.config.tui_theme);
    try std.testing.expectEqualStrings("https://api.example.com/v1", ext.config.effectiveEndpoint());
}

test "zbit config default show, zbit use, and zbit setup flags" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. CLI parsing for config (0 args -> .show), use, and setup
    const cfg_show = try parseCliArgs(&.{ "zbit", "config" });
    try std.testing.expect(cfg_show == .config and cfg_show.config.action == .show and !cfg_show.config.json_mode);

    const cfg_show_json = try parseCliArgs(&.{ "zbit", "config", "--json" });
    try std.testing.expect(cfg_show_json == .config and cfg_show_json.config.action == .show and cfg_show_json.config.json_mode);

    const use_cmd = try parseCliArgs(&.{ "zbit", "use", "qwen-35b", "--effort", "high", "--json" });
    try std.testing.expect(use_cmd == .use);
    try std.testing.expectEqualStrings("qwen-35b", use_cmd.use.model);
    try std.testing.expectEqual(ext_mod.EffortLevel.high, use_cmd.use.effort.?);
    try std.testing.expect(use_cmd.use.json_mode);
    try std.testing.expectError(error.MissingArgument, parseCliArgs(&.{ "zbit", "use" }));

    const setup_cmd = try parseCliArgs(&.{
        "zbit",
        "setup",
        "--base-url",
        "http://127.0.0.1:8083/v1",
        "--api-key",
        "sk-setup",
        "--model",
        "qwen3.5",
        "--effort",
        "medium",
    });
    try std.testing.expect(setup_cmd == .setup);
    try std.testing.expectEqualStrings("http://127.0.0.1:8083/v1", setup_cmd.setup.base_url);
    try std.testing.expectEqualStrings("sk-setup", setup_cmd.setup.api_key);
    try std.testing.expectEqualStrings("qwen3.5", setup_cmd.setup.model);
    try std.testing.expectEqual(ext_mod.EffortLevel.medium, setup_cmd.setup.effort.?);

    // 2. Execution of setup, use, and grouped config show in isolated config dir
    const cfg_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ux_cfg" });
    defer gpa.free(cfg_dir);
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("ZBIT_CONFIG_DIR", cfg_dir);

    var out_w: std.Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    // Closed-port endpoint: setup still succeeds offline when flags are provided
    const setup_code = try execSetupCmd(
        gpa,
        io,
        &env_map,
        "http://127.0.0.1:9/v1",
        "sk-test-secret",
        "model-alpha",
        .low,
        ".",
        false,
        &out_w.writer,
        &err_w.writer,
    );
    try std.testing.expectEqual(serve_mod.ExitCode.ok, setup_code);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "model-alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "sk-test-secret") == null);

    out_w.clearRetainingCapacity();
    const use_code = try execUseCmd(gpa, io, &env_map, "model-beta", .high, ".", false, &out_w.writer, &err_w.writer);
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
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            target_version = sub_args[i];
        } else if (std.mem.eql(u8, a, "--repo")) {
            if (i + 1 >= sub_args.len) return error.MissingValue;
            i += 1;
            repo = sub_args[i];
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
    _ = std.os.linux.fchmod(file.handle, 0o600);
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

    _ = std.os.linux.fchmod(atomic.file.handle, 0o755);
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
    _ = std.os.linux.fsync(dir.handle);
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
    const pid = std.os.linux.getpid();
    const tmp_dir = try gpa.print("/tmp/zbit-update-{d}-{d}", .{ pid, @as(u64, @intCast(@max(0, now_ns))) });
    defer gpa.free(tmp_dir);
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    if (std.Io.Dir.cwd().openDir(io, tmp_dir, .{})) |td| {
        _ = std.os.linux.fchmod(td.handle, 0o700);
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

    const up2 = try parseCliArgs(&.{ "zbit", "self-update", "--check", "--force", "--version", "v0.2.0", "--repo", "foo/bar", "--json" });
    try std.testing.expect(up2 == .update);
    try std.testing.expect(up2.update.check_only);
    try std.testing.expect(up2.update.force);
    try std.testing.expect(up2.update.json_mode);
    try std.testing.expectEqualStrings("v0.2.0", up2.update.target_version);
    try std.testing.expectEqualStrings("foo/bar", up2.update.repo);
    try std.testing.expectError(error.InvalidFlag, parseCliArgs(&.{ "zbit", "update", "--bogus" }));
    try std.testing.expectError(error.MissingValue, parseCliArgs(&.{ "zbit", "update", "--version" }));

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
