//! ext.zig — §2 全局横切 Policy 门控基线 + §3-5 扩展钩子/SKILL.md/commands/配置宿主。
//! 边界：只依赖 mem.zig 与 net.zig；绝不依赖 agent.zig 或 tools.zig。
//! 内存：已冻结策略、配置与扩展索引在 L0；按需加载的 SKILL.md 正文注入 L1 尾部。

const std = @import("std");
const builtin = @import("builtin");
const mem_mod = @import("mem.zig");
const net = @import("net.zig");

// ════════════════ § 1 公共 API ════════════════

pub const max_memory_index_lines: usize = 150;
pub const max_memory_index_bytes: usize = 16 * 1024;
pub const max_skill_body_bytes: usize = 256 * 1024;
pub const max_context_file_bytes: usize = 256 * 1024;
pub const max_agent_def_bytes: usize = 64 * 1024;
pub const redacted_marker: []const u8 = "sk-***REDACTED***";
pub const default_endpoint_url: []const u8 = "";
pub const default_provider_id: []const u8 = "default";
pub const default_model_alias: []const u8 = "qwen-35b";
pub const default_context_window: u32 = 262_144;
pub const default_max_output_tokens: u32 = 32_768;
pub const default_reserve_tokens: u32 = 16_384;
pub const default_keep_recent_tokens: u32 = 20_000;

pub const ConfigSource = enum(u8) {
    builtin = 0,
    plugin = 1,
    global = 2,
    project = 3,
    env = 4,
    cli = 5,
};

pub const EffortLevel = enum { off, low, medium, high, xhigh };
pub const PermissionMode = enum { ask, auto, full_access };
pub const SandboxMode = enum { read_only, workspace_write, full };
pub const SandboxEnforcement = enum { auto, off, strict };
pub const RunningQueueMode = enum { follow_up, steer };
pub const ZBIT_VERSION: []const u8 = "0.4.0";
pub const TuiLanguage = enum {
    zh,
    en,

    // A locale is a fallback, never an override of an explicit tui.language.
    fn fromEnvironment(pairs: []const EnvPair) TuiLanguage {
        for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANGUAGE", "LANG" }) |key| {
            for (pairs) |pair| {
                if (!std.mem.eql(u8, key, pair.key)) continue;
                var locales = std.mem.tokenizeScalar(u8, pair.value, ':');
                while (locales.next()) |locale| {
                    const tag = std.mem.trim(u8, locale, " \t");
                    if (tag.len == 0) continue;
                    const code = tag[0 .. std.mem.indexOfAny(u8, tag, "_-.@") orelse tag.len];
                    if (std.ascii.eqlIgnoreCase(code, "zh")) return .zh;
                    if (std.ascii.eqlIgnoreCase(code, "en") or !std.mem.eql(u8, key, "LANGUAGE")) return .en;
                }
            }
        }
        return .en;
    }
};
pub const TuiCursorShape = enum { beam, block, underline };
pub const TuiTheme = enum { system, dark, light, tokyonight, catppuccin, gruvbox, nord };
pub const TuiNotify = enum { auto, osc9, bell, off };
pub const TuiViewMode = enum { compact, normal, verbose };
pub const TuiScreenMode = enum { alt, inline_mode };
pub const WalFsyncMode = enum { full_barrier };

pub const EnvPair = struct {
    key: []const u8,
    value: []const u8,
};

pub const ProviderConfig = struct {
    enabled: bool = true,
    display_name: []const u8 = "",
    manual_model: []const u8 = "",
    id: []const u8,
    base_url: []const u8,
    api_key: []const u8 = "",
    auth: []const u8 = "api_key",
    source: ConfigSource = .builtin,
};

pub const ResolvedProviderModel = struct {
    provider: []const u8,
    model: []const u8,
    provider_explicit: bool = false,
};

pub const ModelProfile = struct {
    alias: []const u8,
    api_model_id: []const u8,
    context_window: u32 = default_context_window,
    max_output_tokens: u32 = default_max_output_tokens,
    supports_vision: bool = true,
    supports_reasoning_effort: bool = true,
    endpoint: ?[]const u8 = null, // locked: never overridable from project layer
    source: ConfigSource = .builtin,
    provider_id: []const u8 = default_provider_id,
    default_effort: EffortLevel = .high,
    discovered: bool = false,
};

pub const FieldProvenance = struct {
    source: ConfigSource = .builtin,
    locked: bool = false,
    rejected_project_override: bool = false,
};

pub const PolicyRejection = struct {
    key: []const u8,
    attempted_source: ConfigSource,
    reason: []const u8,
};

pub const ConfigExplain = struct {
    key: []const u8,
    value: []const u8, // owned_transfer when returned from explainAlloc
    source: ConfigSource,
    locked: bool,
    rejected_project_override: bool,
};

pub const ConfigFieldGroup = enum { provider, model, appearance, safety, internal };

pub const ConfigScalarSpec = struct {
    field_name: []const u8,
    key: []const u8,
    rpc_key: []const u8 = "",
    cli_label: []const u8 = "",
    panel_label: []const u8 = "",
    json_section: ?[]const u8 = null,
    json_leaf: []const u8,
    group: ConfigFieldGroup,
    always_project_locked: bool = false,
    permanently_locked: bool = false,
    bool_on_off: bool = false,
    save_in_global_json: bool = false,
    expose_in_cli_show: bool = false,
    expose_in_rpc_flat: bool = false,
    expose_in_panel: bool = false,
    include_in_format_json: bool = false,
    unset_supported: bool = true,
};

/// 编译期单一配置事实来源（所有标量配置字段的键名、分组、JSON路径、安全策略、TUI/CLI展示均由此表在 comptime 展开）。
pub const SCALAR_CONFIG_SPECS = [_]ConfigScalarSpec{
    .{
        .field_name = "effort",
        .key = "effort",
        .rpc_key = "effort",
        .cli_label = "effort",
        .panel_label = "reasoning effort",
        .json_leaf = "effort",
        .group = .model,
        .save_in_global_json = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "permission_mode",
        .key = "permission_mode",
        .rpc_key = "permission_mode",
        .cli_label = "permission_mode",
        .panel_label = "permissions",
        .json_leaf = "permission_mode",
        .group = .safety,
        .always_project_locked = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "sandbox",
        .key = "sandbox",
        .rpc_key = "sandbox",
        .cli_label = "sandbox",
        .panel_label = "sandbox",
        .json_section = "sandbox",
        .json_leaf = "mode",
        .group = .internal,
        .always_project_locked = true,
        .save_in_global_json = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "sandbox_enforcement",
        .key = "sandbox.enforcement",
        .rpc_key = "sandbox_enforcement",
        .cli_label = "sandbox.enforcement",
        .panel_label = "sandbox enforcement",
        .json_section = "sandbox",
        .json_leaf = "enforcement",
        .group = .safety,
        .always_project_locked = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "compaction_enabled",
        .key = "compaction.enabled",
        .rpc_key = "compaction_enabled",
        .cli_label = "compaction.enabled",
        .panel_label = "auto compact",
        .json_section = "compaction",
        .json_leaf = "enabled",
        .group = .model,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .unset_supported = false,
    },
    .{
        .field_name = "compaction_reserve_tokens",
        .key = "compaction.reserve_tokens",
        .json_section = "compaction",
        .json_leaf = "reserve_tokens",
        .group = .internal,
        .unset_supported = false,
    },
    .{
        .field_name = "compaction_keep_recent_tokens",
        .key = "compaction.keep_recent_tokens",
        .json_section = "compaction",
        .json_leaf = "keep_recent_tokens",
        .group = .internal,
        .unset_supported = false,
    },
    .{
        .field_name = "running_queue_mode",
        .key = "input.running_queue_mode",
        .rpc_key = "running_queue_mode",
        .cli_label = "queue_mode",
        .panel_label = "queue mode",
        .json_section = "input",
        .json_leaf = "running_queue_mode",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_language",
        .key = "tui.language",
        .rpc_key = "tui_language",
        .cli_label = "tui.language",
        .panel_label = "language",
        .json_section = "tui",
        .json_leaf = "language",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "tui_cursor_shape",
        .key = "tui.cursor_shape",
        .rpc_key = "tui_cursor_shape",
        .cli_label = "tui.cursor_shape",
        .panel_label = "cursor_shape",
        .json_section = "tui",
        .json_leaf = "cursor_shape",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "tui_theme",
        .key = "tui.theme",
        .rpc_key = "tui_theme",
        .cli_label = "tui.theme",
        .panel_label = "theme",
        .json_section = "tui",
        .json_leaf = "theme",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "tui_notify",
        .key = "tui.notify",
        .rpc_key = "tui_notify",
        .cli_label = "tui.notify",
        .panel_label = "notify",
        .json_section = "tui",
        .json_leaf = "notify",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_view",
        .key = "tui.view",
        .rpc_key = "tui_view",
        .cli_label = "tui.view",
        .panel_label = "view",
        .json_section = "tui",
        .json_leaf = "view",
        .group = .appearance,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_smooth_timeline",
        .key = "tui.smooth_timeline",
        .rpc_key = "tui_smooth_timeline",
        .cli_label = "tui.smooth_timeline",
        .panel_label = "smooth_timeline",
        .json_section = "tui",
        .json_leaf = "smooth_timeline",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_code_line_numbers",
        .key = "tui.code_line_numbers",
        .rpc_key = "tui_code_line_numbers",
        .cli_label = "tui.code_line_numbers",
        .panel_label = "code_line_numbers",
        .json_section = "tui",
        .json_leaf = "code_line_numbers",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_cursor_blink",
        .key = "tui.cursor_blink",
        .rpc_key = "tui_cursor_blink",
        .cli_label = "tui.cursor_blink",
        .panel_label = "cursor_blink",
        .json_section = "tui",
        .json_leaf = "cursor_blink",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_shimmer",
        .key = "tui.shimmer",
        .rpc_key = "tui_shimmer",
        .cli_label = "tui.shimmer",
        .panel_label = "shimmer",
        .json_section = "tui",
        .json_leaf = "shimmer",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_screen_mode",
        .key = "tui.screen_mode",
        .rpc_key = "tui_screen_mode",
        .json_section = "tui",
        .json_leaf = "screen_mode",
        .group = .internal,
        .save_in_global_json = true,
        .expose_in_rpc_flat = true,
    },
    .{
        .field_name = "tui_mouse",
        .key = "tui.mouse",
        .rpc_key = "tui_mouse",
        .cli_label = "tui.mouse",
        .panel_label = "mouse",
        .json_section = "tui",
        .json_leaf = "mouse",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "tui_exit_summary",
        .key = "tui.exit_summary",
        .rpc_key = "tui_exit_summary",
        .cli_label = "tui.exit_summary",
        .panel_label = "exit summary",
        .json_section = "tui",
        .json_leaf = "exit_summary",
        .group = .appearance,
        .bool_on_off = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
    },
    .{
        .field_name = "wal_fsync_mode",
        .key = "wal.fsync_mode",
        .rpc_key = "wal_fsync_mode",
        .cli_label = "wal.fsync_mode",
        .panel_label = "wal fsync",
        .json_section = "wal",
        .json_leaf = "fsync_mode",
        .group = .safety,
        .always_project_locked = true,
        .permanently_locked = true,
        .expose_in_cli_show = true,
        .include_in_format_json = true,
    },
    .{
        .field_name = "speculative_enabled",
        .key = "speculative_enabled",
        .json_leaf = "speculative_enabled",
        .group = .internal,
    },
    .{
        .field_name = "hooks_enabled",
        .key = "hooks.enabled",
        .rpc_key = "hooks_enabled",
        .json_section = "hooks",
        .json_leaf = "enabled",
        .group = .internal,
        .always_project_locked = true,
        .include_in_format_json = true,
        .unset_supported = false,
    },
    .{
        .field_name = "mcp_enabled",
        .key = "mcp.enabled",
        .rpc_key = "mcp_enabled",
        .cli_label = "mcp.enabled",
        .panel_label = "mcp enabled",
        .json_section = "mcp",
        .json_leaf = "enabled",
        .group = .safety,
        .always_project_locked = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
        .unset_supported = false,
    },
    .{
        .field_name = "trace_auto_enabled",
        .key = "trace.auto_enabled",
        .rpc_key = "trace_auto_enabled",
        .cli_label = "trace.auto_enabled",
        .panel_label = "auto trace",
        .json_section = "trace",
        .json_leaf = "auto_enabled",
        .group = .safety,
        .always_project_locked = true,
        .save_in_global_json = true,
        .expose_in_cli_show = true,
        .expose_in_rpc_flat = true,
        .expose_in_panel = true,
        .include_in_format_json = true,
        .unset_supported = false,
    },
};

pub fn formatEnumStorage(val: anytype) []const u8 {
    if (@TypeOf(val) == TuiScreenMode) {
        return if (val == .alt) "alt" else "inline";
    }
    return @tagName(val);
}

pub fn formatEnumRpc(val: anytype) []const u8 {
    if (@TypeOf(val) == TuiScreenMode) {
        return if (val == .alt) "alt" else "inline";
    }
    if (@TypeOf(val) == PermissionMode and val == .full_access) {
        return "full-access";
    }
    return @tagName(val);
}

pub fn enumRpcOptions(comptime E: type) []const []const u8 {
    const info = @typeInfo(E).@"enum";
    comptime var opts: [info.field_names.len][]const u8 = undefined;
    inline for (info.field_names, 0..) |fname, i| {
        const v: E = @field(E, fname);
        opts[i] = formatEnumRpc(v);
    }
    const final = opts;
    return &final;
}

pub fn parseEnumValue(comptime E: type, raw: []const u8) ?E {
    if (E == EffortLevel and std.mem.eql(u8, raw, "none")) return .off;
    if (E == TuiScreenMode and std.mem.eql(u8, raw, "inline")) return .inline_mode;
    if (E == PermissionMode) {
        if (std.mem.eql(u8, raw, "full-access") or std.mem.eql(u8, raw, "full_access")) return .full_access;
    }
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names) |fname| {
        if (std.mem.eql(u8, raw, fname)) return @field(E, fname);
        if (comptime std.mem.indexOfScalar(u8, fname, '_') != null) {
            if (eqlNormalizedHyphen(raw, fname)) return @field(E, fname);
        }
    }
    return null;
}

pub const ConfigStore = struct {
    l0: std.mem.Allocator,
    global_config_path: []const u8 = "",
    project_config_path: []const u8 = "",
    // Additive, session-owned patterns for workspace references. Projects
    // may exclude more files but cannot undo global exclusions.
    reference_excludes: std.ArrayList([]const u8) = .empty,

    active_provider: []const u8 = "",
    model: []const u8 = "",
    endpoint: []const u8 = "",
    api_key: []const u8 = "",
    proxy: ?[]const u8 = null,
    allow_hosts: std.ArrayList([]const u8) = .empty,
    global_deny_tools: std.ArrayList([]const u8) = .empty,
    providers: std.StringHashMapUnmanaged(ProviderConfig) = .empty,
    models: std.StringHashMapUnmanaged(ModelProfile) = .empty,

    effort: EffortLevel = .xhigh,
    permission_mode: PermissionMode = .ask,
    sandbox: SandboxMode = .workspace_write,
    sandbox_enforcement: SandboxEnforcement = .auto,
    compaction_enabled: bool = true,
    compaction_reserve_tokens: u32 = default_reserve_tokens,
    compaction_keep_recent_tokens: u32 = default_keep_recent_tokens,
    running_queue_mode: RunningQueueMode = .follow_up,
    tui_theme: TuiTheme = .system,
    system_language: TuiLanguage = .en,
    tui_language: TuiLanguage = .en,
    tui_cursor_shape: TuiCursorShape = .beam,
    tui_cursor_blink: bool = true,
    tui_smooth_timeline: bool = true,
    tui_code_line_numbers: bool = true,
    tui_notify: TuiNotify = .auto,
    tui_view: TuiViewMode = .compact,
    tui_shimmer: bool = true,
    tui_screen_mode: TuiScreenMode = .alt,
    tui_mouse: bool = true,
    tui_exit_summary: bool = true,
    wal_fsync_mode: WalFsyncMode = .full_barrier,
    speculative_enabled: bool = false,
    hooks_enabled: bool = true,
    mcp_enabled: bool = false,
    trace_auto_enabled: bool = false,

    provenance: std.StringHashMapUnmanaged(FieldProvenance) = .empty,
    rejections: std.ArrayList(PolicyRejection) = .empty,

    pub fn initDefaults(l0: std.mem.Allocator) !ConfigStore {
        var store: ConfigStore = .{
            .l0 = l0,
            .active_provider = try l0.dupe(u8, default_provider_id),
            .model = try l0.dupe(u8, default_model_alias),
            .endpoint = try l0.dupe(u8, default_endpoint_url),
            .api_key = try l0.dupe(u8, ""),
            .sandbox = .workspace_write,
            .sandbox_enforcement = .auto,
            .hooks_enabled = true,
            .mcp_enabled = false,
            .trace_auto_enabled = false,
        };
        errdefer store.deinit();

        try store.allow_hosts.append(l0, try l0.dupe(u8, "127.0.0.1"));
        try putProviderOwned(&store, .{
            .id = default_provider_id,
            .base_url = default_endpoint_url,
            .api_key = "",
            .auth = "api_key",
            .source = .builtin,
        });

        const builtin_profiles = [_]ModelProfile{
            .{ .alias = "qwen-35b", .api_model_id = "qwen-35b", .provider_id = default_provider_id, .source = .builtin },
            .{ .alias = "qwen-fn", .api_model_id = "qwen-flash", .provider_id = default_provider_id, .source = .builtin },
            .{ .alias = "qwen-flash", .api_model_id = "qwen-flash", .provider_id = default_provider_id, .source = .builtin },
            .{ .alias = "qwen-27b", .api_model_id = "qwen-27b", .provider_id = default_provider_id, .source = .builtin },
            .{ .alias = "inkling", .api_model_id = "inkling", .provider_id = default_provider_id, .source = .builtin },
        };
        for (builtin_profiles) |p| {
            try putModelProfileOwned(&store, p);
        }

        try setProvenance(&store, "provider", .builtin, true);
        try setProvenance(&store, "model", .builtin, false);
        try setProvenance(&store, "llm.endpoint", .builtin, true);
        try setProvenance(&store, "llm.api_key", .builtin, true);
        try setProvenance(&store, "llm.proxy", .builtin, true);
        try setProvenance(&store, "net.allow_hosts", .builtin, true);
        try setProvenance(&store, "deny", .builtin, true);
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            try setProvenance(&store, spec.key, .builtin, spec.permanently_locked);
        }

        return store;
    }

    pub fn deinit(self: *ConfigStore) void {
        if (self.global_config_path.len > 0) self.l0.free(self.global_config_path);
        if (self.project_config_path.len > 0) self.l0.free(self.project_config_path);
        for (self.reference_excludes.items) |pattern| self.l0.free(pattern);
        self.reference_excludes.deinit(self.l0);
        if (self.active_provider.len > 0) self.l0.free(self.active_provider);
        if (self.model.len > 0) self.l0.free(self.model);
        if (self.endpoint.len > 0) self.l0.free(self.endpoint);
        self.l0.free(self.api_key);
        if (self.proxy) |p| self.l0.free(p);

        for (self.allow_hosts.items) |h| self.l0.free(h);
        self.allow_hosts.deinit(self.l0);

        for (self.global_deny_tools.items) |d| self.l0.free(d);
        self.global_deny_tools.deinit(self.l0);

        var prov_it = self.providers.iterator();
        while (prov_it.next()) |e| {
            freeProviderConfig(self.l0, e.value_ptr.*);
        }
        self.providers.deinit(self.l0);

        var mit = self.models.iterator();
        while (mit.next()) |e| {
            self.l0.free(e.key_ptr.*);
            freeModelProfile(self.l0, e.value_ptr.*);
        }
        self.models.deinit(self.l0);

        var pit = self.provenance.iterator();
        while (pit.next()) |e| {
            self.l0.free(e.key_ptr.*);
        }
        self.provenance.deinit(self.l0);

        for (self.rejections.items) |r| {
            self.l0.free(r.key);
            self.l0.free(r.reason);
        }
        self.rejections.deinit(self.l0);
    }

    pub fn isValidProviderId(id: []const u8) bool {
        if (id.len == 0 or id.len > 64) return false;
        for (id) |ch| {
            if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') continue;
            return false;
        }
        return true;
    }

    pub fn upsertProvider(
        self: *ConfigStore,
        raw_id: []const u8,
        raw_base_url: []const u8,
        api_key_opt: ?[]const u8,
        auth_opt: ?[]const u8,
        source: ConfigSource,
    ) !void {
        const id = std.mem.trim(u8, raw_id, " \t\r\n");
        const base_url = std.mem.trim(u8, raw_base_url, " \t\r\n");
        if (!isValidProviderId(id) or base_url.len == 0) return error.InvalidConfigValue;

        const existing = self.providers.get(id);
        if (existing != null and @backingInt(source) < @backingInt(existing.?.source)) {
            return;
        }

        const auth = if (auth_opt) |a| blk: {
            const ta = std.mem.trim(u8, a, " \t\r\n");
            break :blk if (ta.len > 0) ta else "api_key";
        } else if (existing) |e| e.auth else "api_key";

        const key_to_use: []const u8 = if (api_key_opt) |ak| blk: {
            const tk = std.mem.trim(u8, ak, " \t\r\n");
            if (std.mem.eql(u8, tk, redacted_marker)) {
                break :blk if (existing) |e| e.api_key else "";
            }
            break :blk tk;
        } else if (existing) |e| e.api_key else "";

        const replacing_builtin_default = source != .builtin and
            !std.mem.eql(u8, id, default_provider_id) and
            self.providers.count() == 1 and
            blk: {
                if (self.providers.get(default_provider_id)) |dp| {
                    break :blk dp.source == .builtin and std.mem.eql(u8, self.active_provider, default_provider_id);
                }
                break :blk false;
            };

        const id_tmp = try self.l0.dupe(u8, id);
        defer self.l0.free(id_tmp);
        const url_tmp = try self.l0.dupe(u8, base_url);
        defer self.l0.free(url_tmp);
        const key_tmp = try self.l0.dupe(u8, key_to_use);
        defer self.l0.free(key_tmp);
        const auth_tmp = try self.l0.dupe(u8, auth);
        defer self.l0.free(auth_tmp);

        try putProviderOwned(self, .{
            .id = id_tmp,
            .base_url = url_tmp,
            .api_key = key_tmp,
            .auth = auth_tmp,
            .enabled = if (existing) |e| e.enabled else true,
            .display_name = if (existing) |e| e.display_name else "",
            .manual_model = if (existing) |e| (if (std.mem.eql(u8, base_url, e.base_url)) e.manual_model else "") else "",
            .source = source,
        });

        if (replacing_builtin_default) {
            if (self.providers.fetchRemove(default_provider_id)) |old_def| {
                freeProviderConfig(self.l0, old_def.value);
            }
            try migrateBuiltinModelsToProvider(self, id_tmp);
            const ap_dup = try self.l0.dupe(u8, id_tmp);
            if (self.active_provider.len > 0) self.l0.free(self.active_provider);
            self.active_provider = ap_dup;
            try setProvenance(self, "provider", source, true);
        }

        if (std.mem.eql(u8, self.active_provider, id_tmp)) {
            try syncActiveEndpointAndKeyFromProvider(self, id_tmp, source);
        }
    }

    /// id/name borrowed_in_cb. The stable provider ID also identifies its credentials.
    pub fn setProviderOptions(self: *ConfigStore, id: []const u8, enabled: ?bool, name: ?[]const u8) !void {
        const p = self.providers.getPtr(id) orelse return error.ProviderNotFound;
        if (name) |raw| {
            const label = std.mem.trim(u8, raw, " \t\r\n");
            if (label.len > 96 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidConfigValue;
            for (label) |ch| if (ch < 32 or ch == 127) return error.InvalidConfigValue;
            const owned = try self.l0.dupe(u8, label);
            self.l0.free(p.display_name);
            p.display_name = owned;
        }
        if (enabled) |value| p.enabled = value;
    }

    /// id/model borrowed_in_cb. Keep an explicit fallback only for services without discovery.
    pub fn setManualModel(self: *ConfigStore, id: []const u8, model: []const u8) !void {
        const provider = self.providers.getPtr(id) orelse return error.ProviderNotFound;
        const owned = try self.l0.dupe(u8, model);
        self.l0.free(provider.manual_model);
        provider.manual_model = owned;
    }

    pub fn selectProvider(self: *ConfigStore, raw_id: []const u8, source: ConfigSource) !void {
        const id = std.mem.trim(u8, raw_id, " \t\r\n");
        const provider = self.providers.get(id) orelse return error.ProviderNotFound;
        if (!provider.enabled) return error.ProviderDisabled;
        if (source == .project) {
            try recordRejection(self, "provider", source, "Locked by V3-Model 5: project layer cannot switch provider");
            return error.PolicyLocked;
        }
        if (self.provenance.get("provider")) |prov| {
            if (@backingInt(source) < @backingInt(prov.source)) return;
        }
        const ap_dup = try self.l0.dupe(u8, id);
        if (self.active_provider.len > 0) self.l0.free(self.active_provider);
        self.active_provider = ap_dup;
        try setProvenance(self, "provider", source, true);
        try syncActiveEndpointAndKeyFromProvider(self, id, source);
    }

    pub fn removeProvider(self: *ConfigStore, raw_id: []const u8) !void {
        const id = std.mem.trim(u8, raw_id, " \t\r\n");
        if (!self.providers.contains(id)) return error.ProviderNotFound;
        if (self.providers.count() <= 1) return error.CannotRemoveLastProvider;
        if (std.mem.eql(u8, self.active_provider, id)) {
            var providers = self.providers.valueIterator();
            while (providers.next()) |p| {
                if (p.enabled and !std.mem.eql(u8, p.id, id)) break;
            } else return error.CannotRemoveLastProvider;
        }

        self.clearDiscoveredModelsForProvider(id);
        // Remove any configured models bound strictly to this provider
        var mkeys: std.ArrayList([]const u8) = .empty;
        defer mkeys.deinit(self.l0);
        var mit = self.models.iterator();
        while (mit.next()) |e| {
            if (std.mem.eql(u8, e.value_ptr.provider_id, id)) {
                mkeys.append(self.l0, e.key_ptr.*) catch {};
            }
        }
        for (mkeys.items) |mk| {
            if (self.models.fetchRemove(mk)) |old| {
                self.l0.free(old.key);
                freeModelProfile(self.l0, old.value);
            }
        }

        const was_active = std.mem.eql(u8, self.active_provider, id);
        if (self.providers.fetchRemove(id)) |old_p| {
            freeProviderConfig(self.l0, old_p.value);
        }

        if (was_active) {
            const ids = try self.listProviderIdsAlloc(self.l0);
            defer self.l0.free(ids);
            if (ids.len > 0) {
                for (ids) |candidate| {
                    if (!self.providers.get(candidate).?.enabled) continue;
                    try self.selectProvider(candidate, .cli);
                    break;
                }
            }
        }
    }

    pub fn getProvider(self: *const ConfigStore, id: []const u8) ?ProviderConfig {
        return self.providers.get(id);
    }

    pub fn activeProviderConfig(self: *const ConfigStore) ?ProviderConfig {
        return self.providers.get(self.active_provider);
    }

    /// Returned outer slice is owned_transfer; elements point into `self.providers`.
    pub fn listProviderIdsAlloc(self: *const ConfigStore, alloc: std.mem.Allocator) ![][]const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(alloc);
        var it = self.providers.iterator();
        while (it.next()) |e| {
            // Keep the internal default slot available for legacy keys and the first provider/set.
            if (e.value_ptr.base_url.len == 0 and e.value_ptr.api_key.len == 0 and self.effectiveEndpoint().len == 0) continue;
            try list.append(alloc, e.key_ptr.*);
        }
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        return list.toOwnedSlice(alloc);
    }

    /// Slash-safe parser: splits `provider/model` ONLY when the first `/` prefix is a registered provider id.
    /// Thus model IDs like `openai/gpt-6.2-astra` remain intact under the active provider.
    pub fn resolveProviderModel(self: *const ConfigStore, raw_spec: []const u8) ResolvedProviderModel {
        const trimmed = std.mem.trim(u8, raw_spec, " \t\r\n");
        if (std.mem.indexOfScalar(u8, trimmed, '/')) |slash_idx| {
            if (slash_idx > 0 and slash_idx + 1 < trimmed.len) {
                const candidate_prov = trimmed[0..slash_idx];
                if (self.providers.getKey(candidate_prov)) |stored_id| {
                    return .{
                        .provider = stored_id,
                        .model = trimmed[slash_idx + 1 ..],
                        .provider_explicit = true,
                    };
                }
            }
        }
        return .{
            .provider = self.active_provider,
            .model = trimmed,
            .provider_explicit = false,
        };
    }

    /// provider and spec are copied_by_callee. Only strip a matching provider prefix once.
    pub fn setModel(self: *ConfigStore, provider: ?[]const u8, spec: []const u8, source: ConfigSource) !void {
        if (self.provenance.get("model")) |prov| {
            if (@backingInt(source) < @backingInt(prov.source)) return;
        }
        const resolved = self.resolveProviderModel(spec);
        const target = if (provider) |id| std.mem.trim(u8, id, " \t\r\n") else resolved.provider;
        const qualified = source != .project and resolved.provider_explicit and std.mem.eql(u8, target, resolved.provider);
        const model_id = if (qualified) resolved.model else spec;
        if (provider != null or (qualified and !std.mem.eql(u8, target, self.active_provider))) {
            try self.selectProvider(target, source);
        }
        const dup = try self.l0.dupe(u8, model_id);
        if (self.model.len > 0) self.l0.free(self.model);
        self.model = dup;
        try setProvenance(self, "model", source, false);
    }

    /// Apply a single key/value at a given ConfigSource layer enforcing V3-Model 5 always-locked project protections.
    pub fn setKey(self: *ConfigStore, raw_key: []const u8, value: []const u8, source: ConfigSource) !void {
        const key = canonicalConfigKey(raw_key);

        if (std.mem.eql(u8, key, "provider.auth")) {
            if (std.mem.eql(u8, value, "api_key")) return;
            return error.OAuthNotImplemented;
        }
        if (std.mem.eql(u8, key, "wal.fsync_mode")) {
            if (!std.mem.eql(u8, value, "full_barrier")) {
                try recordRejection(self, key, source, "wal.fsync_mode is permanently locked to full_barrier");
                return error.PolicyLocked;
            }
            return;
        }

        if (source == .project) {
            if (isAlwaysProjectLocked(key)) {
                try recordRejection(self, key, source, "Locked by V3-Model 5: project layer cannot override security-critical key");
                return error.PolicyLocked;
            }
        }

        if (std.mem.eql(u8, key, "model")) return self.setModel(null, value, source);

        // Enforce layer precedence (lower precedence never overwrites higher precedence)
        if (self.provenance.get(key)) |prov| {
            if (@backingInt(source) < @backingInt(prov.source)) {
                return;
            }
        }

        if (std.mem.eql(u8, key, "provider")) {
            try self.selectProvider(value, source);
            return;
        } else if (std.mem.eql(u8, key, "llm.endpoint")) {
            const dup = try self.l0.dupe(u8, value);
            if (self.endpoint.len > 0) self.l0.free(self.endpoint);
            self.endpoint = dup;
            try setProvenance(self, key, source, true);
            if (source == .global or source == .builtin) {
                if (self.providers.getPtr(self.active_provider)) |p| {
                    self.l0.free(p.base_url);
                    p.base_url = try self.l0.dupe(u8, value);
                    if (@backingInt(source) > @backingInt(p.source)) p.source = source;
                }
            }
            return;
        } else if (std.mem.eql(u8, key, "llm.api_key")) {
            const dup = try self.l0.dupe(u8, value);
            self.l0.free(self.api_key);
            self.api_key = dup;
            try setProvenance(self, key, source, true);
            if (source == .global or source == .builtin) {
                if (self.providers.getPtr(self.active_provider)) |p| {
                    self.l0.free(p.api_key);
                    p.api_key = try self.l0.dupe(u8, value);
                    if (@backingInt(source) > @backingInt(p.source)) p.source = source;
                }
            }
            return;
        } else if (std.mem.eql(u8, key, "llm.proxy")) {
            if (self.proxy) |old| self.l0.free(old);
            self.proxy = if (value.len == 0 or std.mem.eql(u8, value, "null"))
                null
            else
                try self.l0.dupe(u8, value);
            try setProvenance(self, key, source, true);
            return;
        } else if (std.mem.eql(u8, key, "deny")) {
            if (value.len > 0) {
                try appendUniqueString(&self.global_deny_tools, self.l0, value);
                try setProvenance(self, key, source, true);
            }
            return;
        } else if (std.mem.eql(u8, key, "net.allow_hosts")) {
            if (value.len > 0) {
                try appendUniqueString(&self.allow_hosts, self.l0, value);
                try setProvenance(self, key, source, true);
            }
            return;
        }

        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (std.mem.eql(u8, key, spec.key)) {
                const FieldT = @TypeOf(@field(self, spec.field_name));
                switch (@typeInfo(FieldT)) {
                    .@"enum" => {
                        const parsed = parseEnumValue(FieldT, value) orelse return error.InvalidConfigValue;
                        @field(self, spec.field_name) = parsed;
                    },
                    .bool => {
                        @field(self, spec.field_name) = parseBool(value) orelse return error.InvalidConfigValue;
                    },
                    .int => {
                        @field(self, spec.field_name) = std.fmt.parseInt(FieldT, value, 10) catch return error.InvalidConfigValue;
                    },
                    else => @compileError("unsupported scalar config field type"),
                }
                try setProvenance(self, spec.key, source, spec.permanently_locked);
                return;
            }
        }
        return error.UnknownConfigKey;
    }

    pub fn unsetKey(self: *ConfigStore, raw_key: []const u8) !void {
        const key = canonicalConfigKey(raw_key);
        if (std.mem.eql(u8, key, "model")) {
            if (self.model.len > 0) self.l0.free(self.model);
            self.model = try self.l0.dupe(u8, default_model_alias);
            try setProvenance(self, key, .builtin, false);
            return;
        } else if (std.mem.eql(u8, key, "llm.endpoint")) {
            if (self.endpoint.len > 0) self.l0.free(self.endpoint);
            self.endpoint = try self.l0.dupe(u8, default_endpoint_url);
            if (self.providers.getPtr(self.active_provider)) |p| {
                self.l0.free(p.base_url);
                p.base_url = try self.l0.dupe(u8, default_endpoint_url);
            }
            try setProvenance(self, key, .builtin, true);
            return;
        } else if (std.mem.eql(u8, key, "llm.api_key")) {
            self.l0.free(self.api_key);
            self.api_key = try self.l0.dupe(u8, "");
            if (self.providers.getPtr(self.active_provider)) |p| {
                self.l0.free(p.api_key);
                p.api_key = try self.l0.dupe(u8, "");
            }
            try setProvenance(self, key, .builtin, true);
            return;
        } else if (std.mem.eql(u8, key, "llm.proxy")) {
            if (self.proxy) |p| self.l0.free(p);
            self.proxy = null;
            try setProvenance(self, key, .builtin, true);
            return;
        }

        const defaults: ConfigStore = .{ .l0 = undefined };
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (std.mem.eql(u8, key, spec.key)) {
                if (spec.permanently_locked) return error.PolicyLocked;
                if (!spec.unset_supported) return error.UnknownConfigKey;
                if (comptime std.mem.eql(u8, spec.field_name, "sandbox")) {
                    self.sandbox = .workspace_write;
                } else if (comptime std.mem.eql(u8, spec.field_name, "tui_language")) {
                    self.tui_language = self.system_language;
                } else {
                    @field(self, spec.field_name) = @field(defaults, spec.field_name);
                }
                try setProvenance(self, spec.key, .builtin, spec.permanently_locked);
                return;
            }
        }
        return error.UnknownConfigKey;
    }

    /// Merge JSON config object at given ConfigSource layer (e.g. plugin, global, project).
    /// Policy-blocked keys are rejected & logged into `self.rejections` without aborting valid whitelisted fields.
    pub fn mergeJsonLayer(self: *ConfigStore, json_bytes: []const u8, source: ConfigSource) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.l0, json_bytes, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidConfigJson;
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidConfigJson;
        try mergeJsonObject(self, parsed.value.object, source);
    }

    /// Apply environment variable overrides (`ZBIT_*`, `OPENAI_BASE_URL`, `OPENAI_API_KEY`).
    pub fn applyEnvPairs(self: *ConfigStore, pairs: []const EnvPair) !void {
        var saw_zbit_key = false;
        var saw_zbit_ep = false;
        for (pairs) |pair| {
            if (pair.value.len == 0) continue;
            if (std.mem.eql(u8, pair.key, "ZBIT_PROVIDER")) {
                self.selectProvider(pair.value, .env) catch {};
            }
        }
        for (pairs) |pair| {
            if (pair.value.len == 0) continue;
            if (std.mem.eql(u8, pair.key, "ZBIT_API_KEY")) {
                saw_zbit_key = true;
                try self.setKey("llm.api_key", pair.value, .env);
            } else if (std.mem.eql(u8, pair.key, "ZBIT_ENDPOINT") or std.mem.eql(u8, pair.key, "ZBIT_BASE_URL")) {
                saw_zbit_ep = true;
                try self.setKey("llm.endpoint", pair.value, .env);
            }
        }
        for (pairs) |pair| {
            if (pair.value.len == 0) continue;
            if (std.mem.eql(u8, pair.key, "OPENAI_API_KEY") and !saw_zbit_key) {
                try self.setKey("llm.api_key", pair.value, .env);
            } else if (std.mem.eql(u8, pair.key, "OPENAI_BASE_URL") and !saw_zbit_ep) {
                try self.setKey("llm.endpoint", pair.value, .env);
            } else if (std.mem.eql(u8, pair.key, "ZBIT_MODEL")) {
                try self.setKey("model", pair.value, .env);
            } else if (std.mem.eql(u8, pair.key, "ZBIT_PROXY")) {
                try self.setKey("llm.proxy", pair.value, .env);
            } else if (std.mem.eql(u8, pair.key, "ZBIT_EFFORT")) {
                self.setKey("effort", pair.value, .env) catch {};
            } else if (std.mem.eql(u8, pair.key, "ZBIT_PERMISSION_MODE")) {
                self.setKey("permission_mode", pair.value, .env) catch {};
            } else if (std.mem.eql(u8, pair.key, "ZBIT_SANDBOX")) {
                self.setKey("sandbox", pair.value, .env) catch {};
            } else if (std.mem.eql(u8, pair.key, "ZBIT_SANDBOX_ENFORCEMENT")) {
                self.setKey("sandbox.enforcement", pair.value, .env) catch {};
            } else if (std.mem.eql(u8, pair.key, "ZBIT_THEME")) {
                self.setKey("tui.theme", pair.value, .env) catch {};
            }
        }
    }

    pub fn clearDiscoveredModelsForProvider(self: *ConfigStore, provider_id: []const u8) void {
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.l0);
        var it = self.models.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.discovered and std.mem.eql(u8, e.value_ptr.provider_id, provider_id)) {
                to_remove.append(self.l0, e.key_ptr.*) catch {};
            }
        }
        for (to_remove.items) |k| {
            if (self.models.fetchRemove(k)) |old| {
                self.l0.free(old.key);
                freeModelProfile(self.l0, old.value);
            }
        }
    }

    pub fn clearDiscoveredModels(self: *ConfigStore) void {
        self.clearDiscoveredModelsForProvider(self.active_provider);
    }

    pub fn upsertDiscoveredModelForProvider(
        self: *ConfigStore,
        provider_id: []const u8,
        id: []const u8,
        context_window: u32,
        max_output_tokens: u32,
        supports_vision: bool,
        supports_reasoning: bool,
    ) !void {
        const default_eff: EffortLevel = if (supports_reasoning) .high else .off;
        try putModelProfileOwned(self, .{
            .alias = id,
            .api_model_id = id,
            .context_window = context_window,
            .max_output_tokens = max_output_tokens,
            .supports_vision = supports_vision,
            .supports_reasoning_effort = supports_reasoning,
            .source = .global,
            .provider_id = provider_id,
            .default_effort = default_eff,
            .discovered = true,
        });
    }

    pub fn upsertDiscoveredModel(
        self: *ConfigStore,
        id: []const u8,
        context_window: u32,
        max_output_tokens: u32,
        supports_vision: bool,
        supports_reasoning: bool,
    ) !void {
        try self.upsertDiscoveredModelForProvider(
            self.active_provider,
            id,
            context_window,
            max_output_tokens,
            supports_vision,
            supports_reasoning,
        );
    }

    fn shouldPersistScalar(self: *const ConfigStore, existing_root: ?std.json.ObjectMap, comptime spec: ConfigScalarSpec) bool {
        if (self.provenance.get(spec.key)) |prov| {
            if (prov.source != .builtin and prov.source != .plugin) return true;
            // Unsetting language restores locale detection on every launch.
            if (comptime std.mem.eql(u8, spec.field_name, "tui_language")) return false;
        }
        const er = existing_root orelse return false;
        if (er.get(spec.key)) |v| {
            if (spec.json_section == null or v != .object) return true;
        }
        if (spec.json_section) |sec| {
            if (er.get(sec)) |sv| if (sv == .object) {
                return sv.object.get(spec.json_leaf) != null;
            };
            return false;
        }
        return er.get(spec.json_leaf) != null;
    }

    pub fn saveGlobalConfig(self: *const ConfigStore, io: std.Io) !void {
        return self.saveConfig(io, true);
    }

    /// Selection changes never edit credentials. Only replace config.json.
    pub fn saveSelection(self: *const ConfigStore, io: std.Io) !void {
        return self.saveConfig(io, false);
    }

    fn saveConfig(self: *const ConfigStore, io: std.Io, credentials: bool) !void {
        if (self.global_config_path.len == 0) return;

        var existing_raw: ?[]u8 = null;
        defer if (existing_raw) |buf| self.l0.free(buf);
        var existing_parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (existing_parsed) |*p| p.deinit();

        if (std.Io.Dir.cwd().readFileAlloc(io, self.global_config_path, self.l0, .limited(1024 * 1024 +| 1))) |raw| {
            existing_raw = raw;
            existing_parsed = std.json.parseFromSlice(std.json.Value, self.l0, raw, .{ .ignore_unknown_fields = true }) catch null;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.StreamTooLong => return error.ConfigFileTooLarge,
            else => return err,
        }

        const existing_root: ?std.json.ObjectMap = if (existing_parsed) |ep|
            if (ep.value == .object) ep.value.object else null
        else
            null;

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();

        // Migrate inline legacy keys even on a selection-only save.
        var migrate_inline = false;
        // 1. Multi-provider active pointer + providers map (preserve extra non-secret fields per provider)
        const prov_ids = try self.listProviderIdsAlloc(self.l0);
        defer self.l0.free(prov_ids);
        try w.writer.writeByte('{');
        if (prov_ids.len != 0) {
            try w.writer.writeAll("\"provider\":");
            try std.json.Stringify.encodeJsonString(self.active_provider, .{}, &w.writer);
            try w.writer.writeByte(',');
        }
        if (self.provenance.get("model")) |pr| {
            if (pr.source != .builtin) {
                try w.writer.writeAll("\"model\":");
                // Retain an unambiguous provider for IDs such as local/vendor/model.
                if (self.resolveProviderModel(self.model).provider_explicit) {
                    const pair = try self.l0.print("{s}/{s}", .{ self.active_provider, self.model });
                    defer self.l0.free(pair);
                    try std.json.Stringify.encodeJsonString(pair, .{}, &w.writer);
                } else try std.json.Stringify.encodeJsonString(self.model, .{}, &w.writer);
                try w.writer.writeByte(',');
            }
        }
        try w.writer.writeAll("\"providers\":{");
        for (prov_ids, 0..) |pid, pi| {
            if (pi > 0) try w.writer.writeByte(',');
            const p = self.providers.get(pid).?;
            try std.json.Stringify.encodeJsonString(pid, .{}, &w.writer);
            try w.writer.writeAll(":{\"auth\":");
            try std.json.Stringify.encodeJsonString(p.auth, .{}, &w.writer);
            try w.writer.writeAll(",\"base_url\":");
            try std.json.Stringify.encodeJsonString(p.base_url, .{}, &w.writer);
            if (!p.enabled) try w.writer.writeAll(",\"enabled\":false");
            if (p.manual_model.len != 0) {
                try w.writer.writeAll(",\"manual_model\":");
                try std.json.Stringify.encodeJsonString(p.manual_model, .{}, &w.writer);
            }
            if (p.display_name.len != 0) {
                try w.writer.writeAll(",\"display_name\":");
                try std.json.Stringify.encodeJsonString(p.display_name, .{}, &w.writer);
            }
            if (existing_root) |er| {
                const extra_obj: ?std.json.ObjectMap = blk: {
                    if (er.get("providers")) |psv| if (psv == .object) {
                        if (psv.object.get(pid)) |pv| if (pv == .object) break :blk pv.object;
                    };
                    if (std.mem.eql(u8, pid, self.active_provider)) {
                        if (er.get("provider")) |pv| if (pv == .object) break :blk pv.object;
                    }
                    break :blk null;
                };
                if (extra_obj) |pobj| {
                    if (pobj.contains("api_key")) migrate_inline = true;
                    var pit = pobj.iterator();
                    while (pit.next()) |pe| {
                        const k = pe.key_ptr.*;
                        if (std.mem.eql(u8, k, "manual_model") or std.mem.eql(u8, k, "enabled") or std.mem.eql(u8, k, "display_name") or std.mem.eql(u8, k, "auth") or std.mem.eql(u8, k, "base_url") or std.mem.eql(u8, k, "api_key")) continue;
                        try w.writer.writeByte(',');
                        try std.json.Stringify.encodeJsonString(k, .{}, &w.writer);
                        try w.writer.writeByte(':');
                        const enc = try std.json.Stringify.valueAlloc(self.l0, pe.value_ptr.*, .{});
                        defer self.l0.free(enc);
                        try w.writer.writeAll(enc);
                    }
                }
            }
            try w.writer.writeByte('}');
        }
        try w.writer.writeByte('}');

        // 2. Top-level managed scalar keys (only non-builtin or already present in config.json)
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (spec.save_in_global_json and spec.json_section == null and self.shouldPersistScalar(existing_root, spec)) {
                try w.writer.print(",\"{s}\":", .{spec.json_leaf});
                try writeScalarJsonValue(self, spec, &w.writer);
            }
        }

        // 3. Managed sections (`tui`, `input`, `compaction`, `sandbox`, `mcp`, `trace`), preserving unknown keys inside each section without snapshotting untouched defaults
        const MANAGED_SECTIONS = [_][]const u8{ "tui", "input", "compaction", "sandbox", "mcp", "trace" };
        var emitted_sections: [MANAGED_SECTIONS.len]bool = @splat(false);
        inline for (MANAGED_SECTIONS, 0..) |sec, sec_idx| {
            var sec_w: std.Io.Writer.Allocating = .init(self.l0);
            defer sec_w.deinit();
            var first = true;
            inline for (SCALAR_CONFIG_SPECS) |spec| {
                if (spec.save_in_global_json and spec.json_section != null and std.mem.eql(u8, spec.json_section.?, sec) and self.shouldPersistScalar(existing_root, spec)) {
                    if (!first) try sec_w.writer.writeByte(',');
                    first = false;
                    try sec_w.writer.print("\"{s}\":", .{spec.json_leaf});
                    try writeScalarJsonValue(self, spec, &sec_w.writer);
                }
            }
            if (existing_root) |er| {
                if (er.get(sec)) |sv| if (sv == .object) {
                    var sit = sv.object.iterator();
                    while (sit.next()) |se| {
                        const k = se.key_ptr.*;
                        var is_managed = false;
                        inline for (SCALAR_CONFIG_SPECS) |spec| {
                            if (spec.save_in_global_json and spec.json_section != null and std.mem.eql(u8, spec.json_section.?, sec) and std.mem.eql(u8, spec.json_leaf, k)) {
                                is_managed = true;
                            }
                        }
                        if (is_managed) continue;
                        if (!first) try sec_w.writer.writeByte(',');
                        first = false;
                        try std.json.Stringify.encodeJsonString(k, .{}, &sec_w.writer);
                        try sec_w.writer.writeByte(':');
                        const enc = try std.json.Stringify.valueAlloc(self.l0, se.value_ptr.*, .{});
                        defer self.l0.free(enc);
                        try sec_w.writer.writeAll(enc);
                    }
                };
            }
            if (sec_w.written().len > 0) {
                emitted_sections[sec_idx] = true;
                try w.writer.print(",\"{s}\":{{{s}}}", .{ sec, sec_w.written() });
            }
        }

        // 3b. Global deny tool list (`deny`), persisted whenever populated
        var emitted_deny = false;
        if (self.global_deny_tools.items.len > 0) {
            emitted_deny = true;
            try w.writer.writeAll(",\"deny\":[");
            for (self.global_deny_tools.items, 0..) |tool, idx| {
                if (idx > 0) try w.writer.writeByte(',');
                try std.json.Stringify.encodeJsonString(tool, .{}, &w.writer);
            }
            try w.writer.writeByte(']');
        }

        // 4. Preserve all non-TUI top-level sections/keys (models, hooks, mcp, net, etc.)
        if (existing_root) |er| {
            var rit = er.iterator();
            while (rit.next()) |re| {
                const k = re.key_ptr.*;
                if (std.mem.eql(u8, k, "provider") or
                    std.mem.eql(u8, k, "providers") or
                    std.mem.eql(u8, k, "model") or
                    (emitted_deny and std.mem.eql(u8, k, "deny")))
                {
                    continue;
                }
                var skip_managed = false;
                inline for (MANAGED_SECTIONS, 0..) |sec, sec_idx| {
                    const always_drop = comptime (std.mem.eql(u8, sec, "tui") or std.mem.eql(u8, sec, "input") or std.mem.eql(u8, sec, "compaction"));
                    if ((always_drop or emitted_sections[sec_idx]) and std.mem.eql(u8, k, sec)) {
                        skip_managed = true;
                    }
                }
                if (!skip_managed) {
                    inline for (SCALAR_CONFIG_SPECS) |spec| {
                        if (spec.save_in_global_json) {
                            if (spec.json_section == null) {
                                if (std.mem.eql(u8, spec.json_leaf, k)) skip_managed = true;
                            } else {
                                inline for (MANAGED_SECTIONS, 0..) |sec, sec_idx| {
                                    if (comptime std.mem.eql(u8, spec.json_section.?, sec)) {
                                        const always_drop_dotted = comptime std.mem.eql(u8, spec.key, "tui.language");
                                        if ((always_drop_dotted or emitted_sections[sec_idx]) and std.mem.eql(u8, spec.key, k)) {
                                            skip_managed = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if (skip_managed) continue;
                try w.writer.writeByte(',');
                try std.json.Stringify.encodeJsonString(k, .{}, &w.writer);
                try w.writer.writeByte(':');
                const enc = try std.json.Stringify.valueAlloc(self.l0, re.value_ptr.*, .{});
                defer self.l0.free(enc);
                try w.writer.writeAll(enc);
            }
        }
        try w.writer.writeAll("}\n");
        try writeAtomicTextFile(io, self.global_config_path, w.written(), false);
        if (!credentials and !migrate_inline) return;

        if (std.fs.path.dirname(self.global_config_path)) |dir_path| {
            const cred_path = try std.fs.path.join(self.l0, &.{ dir_path, "credentials.json" });
            defer self.l0.free(cred_path);
            var any_key = false;
            var cw: std.Io.Writer.Allocating = .init(self.l0);
            defer cw.deinit();
            try cw.writer.writeAll("{\"providers\":{");
            var first_cred = true;
            for (prov_ids) |pid| {
                const p = self.providers.get(pid).?;
                if (p.api_key.len == 0) continue;
                any_key = true;
                if (!first_cred) try cw.writer.writeByte(',');
                first_cred = false;
                try std.json.Stringify.encodeJsonString(pid, .{}, &cw.writer);
                try cw.writer.writeAll(":{\"api_key\":");
                try std.json.Stringify.encodeJsonString(p.api_key, .{}, &cw.writer);
                try cw.writer.writeByte('}');
            }
            try cw.writer.writeAll("}}\n");
            const cred_exists = if (std.Io.Dir.cwd().access(io, cred_path, .{})) |_| true else |_| false;
            if (any_key or cred_exists) {
                try writeAtomicTextFile(io, cred_path, cw.written(), true);
            }
        }
    }

    pub fn getModelProfileForProvider(self: *const ConfigStore, provider_id: []const u8, alias_or_id: []const u8) ?ModelProfile {
        var key_buf: [256]u8 = undefined;
        if (provider_id.len + 1 + alias_or_id.len <= key_buf.len) {
            const ckey = std.fmt.bufPrint(&key_buf, "{s}/{s}", .{ provider_id, alias_or_id }) catch "";
            if (ckey.len > 0) {
                if (self.models.get(ckey)) |p| return p;
            }
        } else {
            const ckey = self.l0.print("{s}/{s}", .{ provider_id, alias_or_id }) catch null;
            if (ckey) |k| {
                defer self.l0.free(k);
                if (self.models.get(k)) |p| return p;
            }
        }
        var it = self.models.iterator();
        while (it.next()) |e| {
            const p = e.value_ptr.*;
            if (std.mem.eql(u8, p.provider_id, provider_id) and
                (std.mem.eql(u8, p.alias, alias_or_id) or std.mem.eql(u8, p.api_model_id, alias_or_id)))
            {
                return p;
            }
        }
        return null;
    }

    /// Lookup active ModelProfile (immutable_shared until ConfigStore.deinit).
    pub fn activeModelProfile(self: *const ConfigStore) ?ModelProfile {
        return self.getModelProfileForProvider(self.active_provider, self.model);
    }

    pub fn getModelProfile(self: *const ConfigStore, alias: []const u8) ?ModelProfile {
        const res = self.resolveProviderModel(alias);
        return self.getModelProfileForProvider(res.provider, res.model);
    }

    /// Effective endpoint (model profile endpoint if set by trusted non-project layer, else llm.endpoint).
    pub fn effectiveEndpoint(self: *const ConfigStore) []const u8 {
        if (self.activeModelProfile()) |prof| {
            if (prof.endpoint) |ep| {
                if (ep.len > 0) return ep;
            }
        }
        return self.endpoint;
    }

    /// Read single config key as string (owned_transfer; automatically redacts api_key).
    pub fn getAlloc(self: *const ConfigStore, alloc: std.mem.Allocator, raw_key: []const u8) !?[]u8 {
        const key = canonicalConfigKey(raw_key);
        if (std.mem.eql(u8, key, "provider")) return try alloc.dupe(u8, self.active_provider);
        if (std.mem.eql(u8, key, "model")) return try alloc.dupe(u8, self.model);
        if (std.mem.eql(u8, key, "llm.endpoint")) return try alloc.dupe(u8, self.effectiveEndpoint());
        if (std.mem.eql(u8, key, "llm.api_key")) {
            return if (self.api_key.len > 0) try alloc.dupe(u8, redacted_marker) else try alloc.dupe(u8, "");
        }
        if (std.mem.eql(u8, key, "llm.proxy")) return try alloc.dupe(u8, self.proxy orelse "");
        if (std.mem.eql(u8, key, "deny")) {
            var w: std.Io.Writer.Allocating = .init(alloc);
            errdefer w.deinit();
            for (self.global_deny_tools.items, 0..) |t, i| {
                if (i > 0) try w.writer.writeByte(',');
                try w.writer.writeAll(t);
            }
            return try w.toOwnedSlice();
        }
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (std.mem.eql(u8, key, spec.key)) {
                const val = @field(self, spec.field_name);
                return switch (@typeInfo(@TypeOf(val))) {
                    .@"enum" => try alloc.dupe(u8, formatEnumStorage(val)),
                    .bool => try alloc.dupe(u8, if (spec.bool_on_off) (if (val) "on" else "off") else (if (val) "true" else "false")),
                    .int => try alloc.print("{d}", .{val}),
                    else => @compileError("unsupported scalar config field type"),
                };
            }
        }
        return null;
    }

    /// Explain key value + provenance + policy lock state (owned_transfer; caller frees `value`).
    pub fn explainAlloc(self: *const ConfigStore, alloc: std.mem.Allocator, raw_key: []const u8) !?ConfigExplain {
        const key = canonicalConfigKey(raw_key);
        const val = (try self.getAlloc(alloc, key)) orelse return null;
        const prov = self.provenance.get(key) orelse FieldProvenance{};
        return .{
            .key = key,
            .value = val,
            .source = prov.source,
            .locked = prov.locked,
            .rejected_project_override = prov.rejected_project_override,
        };
    }

    /// Human-readable table for `zbit config list` (owned_transfer).
    pub fn formatSummaryAlloc(self: *const ConfigStore, alloc: std.mem.Allocator) ![]u8 {
        const prefix_keys = [_][]const u8{ "provider", "model", "llm.endpoint", "llm.api_key" };
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        inline for (prefix_keys) |k| {
            if (try self.explainAlloc(alloc, k)) |ex| {
                defer alloc.free(ex.value);
                try w.writer.print("{s} = {s} [source={s}{s}{s}]\n", .{
                    ex.key,
                    ex.value,
                    @tagName(ex.source),
                    if (ex.locked) ", locked" else "",
                    if (ex.rejected_project_override) ", project_override_rejected" else "",
                });
            }
        }
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (try self.explainAlloc(alloc, spec.key)) |ex| {
                defer alloc.free(ex.value);
                try w.writer.print("{s} = {s} [source={s}{s}{s}]\n", .{
                    ex.key,
                    ex.value,
                    @tagName(ex.source),
                    if (ex.locked) ", locked" else "",
                    if (ex.rejected_project_override) ", project_override_rejected" else "",
                });
            }
        }
        if (try self.explainAlloc(alloc, "deny")) |ex| {
            defer alloc.free(ex.value);
            try w.writer.print("{s} = {s} [source={s}{s}{s}]\n", .{
                ex.key,
                ex.value,
                @tagName(ex.source),
                if (ex.locked) ", locked" else "",
                if (ex.rejected_project_override) ", project_override_rejected" else "",
            });
        }
        return w.toOwnedSlice();
    }

    /// Sanitized JSON snapshot for `zbit config list --json` (owned_transfer).
    pub fn formatJsonAlloc(self: *const ConfigStore, alloc: std.mem.Allocator) ![]u8 {
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll("{\"provider\":");
        try std.json.Stringify.encodeJsonString(self.active_provider, .{}, &w.writer);
        try w.writer.writeAll(",\"model\":");
        try std.json.Stringify.encodeJsonString(self.model, .{}, &w.writer);
        try w.writer.writeAll(",\"endpoint\":");
        try std.json.Stringify.encodeJsonString(self.effectiveEndpoint(), .{}, &w.writer);
        try w.writer.writeAll(",\"api_key\":");
        try std.json.Stringify.encodeJsonString(if (self.api_key.len > 0) redacted_marker else "", .{}, &w.writer);
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (spec.include_in_format_json) {
                try w.writer.print(",\"{s}\":", .{spec.rpc_key});
                try writeScalarJsonValue(self, spec, &w.writer);
            }
        }
        try w.writer.print(",\"rejections\":{d}}}", .{self.rejections.items.len});
        return w.toOwnedSlice();
    }

    /// Build version string exposed to the TUI via config/get `version` (serve.zig may not import ext.zig).
    pub fn zbitVersion(_: *const ConfigStore) []const u8 {
        return ZBIT_VERSION;
    }

    /// Writes `,key:val,...` for flat RPC `config/get` scalar fields (comptime derived from SCALAR_CONFIG_SPECS).
    pub fn writeRpcScalarFieldsJson(self: *const ConfigStore, w: *std.Io.Writer, active_effort: EffortLevel) !void {
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (spec.expose_in_rpc_flat) {
                try w.print(",\"{s}\":", .{spec.rpc_key});
                if (comptime std.mem.eql(u8, spec.field_name, "effort")) {
                    try w.print("\"{s}\"", .{formatEnumRpc(active_effort)});
                } else {
                    const val = @field(self, spec.field_name);
                    switch (@typeInfo(@TypeOf(val))) {
                        .@"enum" => try w.print("\"{s}\"", .{formatEnumRpc(val)}),
                        .bool => try w.print("{}", .{val}),
                        .int => try w.print("{d}", .{val}),
                        else => @compileError("unsupported scalar config field type"),
                    }
                }
            }
        }
    }

    /// Writes JSON array of self-describing config field descriptors `{key,group,label,value,options,source,locked}`.
    pub fn writeConfigDescriptorFieldsJson(self: *const ConfigStore, w: *std.Io.Writer) !void {
        try w.writeByte('[');
        var first = true;
        inline for (SCALAR_CONFIG_SPECS) |spec| {
            if (spec.expose_in_panel) {
                if (!first) try w.writeByte(',');
                first = false;
                const val = @field(self, spec.field_name);
                const prov = self.provenance.get(spec.key) orelse FieldProvenance{};
                try w.print("{{\"key\":\"{s}\",\"group\":\"{s}\",\"label\":\"{s}\",\"value\":", .{
                    spec.key,
                    @tagName(spec.group),
                    spec.panel_label,
                });
                switch (@typeInfo(@TypeOf(val))) {
                    .@"enum" => try w.print("\"{s}\"", .{formatEnumRpc(val)}),
                    .bool => try w.print("\"{s}\"", .{if (val) "true" else "false"}),
                    .int => try w.print("\"{d}\"", .{val}),
                    else => @compileError("unsupported scalar config field type"),
                }
                try w.writeAll(",\"options\":[");
                switch (@typeInfo(@TypeOf(val))) {
                    .@"enum" => {
                        const opts = comptime enumRpcOptions(@TypeOf(val));
                        for (opts, 0..) |opt, oi| {
                            if (oi > 0) try w.writeByte(',');
                            try w.print("\"{s}\"", .{opt});
                        }
                    },
                    .bool => try w.writeAll("\"true\",\"false\""),
                    .int => {},
                    else => @compileError("unsupported scalar config field type"),
                }
                try w.print("],\"source\":\"{s}\",\"locked\":{}}}", .{ @tagName(prov.source), prov.locked });
            }
        }
        try w.writeByte(']');
    }

    pub fn isGloballyDenied(self: *const ConfigStore, tool_name: []const u8) bool {
        for (self.global_deny_tools.items) |denied| {
            if (matchGlob(denied, tool_name)) return true;
        }
        return false;
    }
};

/// Fast zero-allocation pre-check before calling `redactSecrets`.
pub fn containsPotentialSecret(input: []const u8, extra_secrets: []const []const u8) bool {
    for (extra_secrets) |sec| {
        if (sec.len > 0 and std.mem.indexOf(u8, input, sec) != null) return true;
    }
    if (std.mem.indexOf(u8, input, "sk-") != null) return true;
    if (std.mem.indexOf(u8, input, "ghp_") != null) return true;
    if (std.mem.indexOf(u8, input, "gho_") != null) return true;
    if (std.mem.indexOf(u8, input, "github_pat_") != null) return true;
    if (std.mem.indexOf(u8, input, "AIza") != null) return true;
    if (indexOfIgnoreCase(input, "bearer ") != null) return true;
    if (std.mem.indexOf(u8, input, "api_key") != null) return true;
    if (std.mem.indexOf(u8, input, "apiKey") != null) return true;
    if (std.mem.indexOf(u8, input, "access_token") != null) return true;
    return false;
}

/// Cross-layer secret redaction (owned_transfer): replaces known keys, Bearer tokens, sk-*, ghp_*, etc. with `sk-***REDACTED***`.
pub fn redactSecrets(alloc: std.mem.Allocator, input: []const u8, extra_secrets: []const []const u8) ![]u8 {
    if (!containsPotentialSecret(input, extra_secrets)) {
        return alloc.dupe(u8, input);
    }

    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();

    var i: usize = 0;
    while (i < input.len) {
        // 1. Exact match against caller-supplied extra secrets (longest match first)
        var best_secret_len: usize = 0;
        for (extra_secrets) |sec| {
            if (sec.len > best_secret_len and i + sec.len <= input.len and std.mem.eql(u8, input[i .. i + sec.len], sec)) {
                best_secret_len = sec.len;
            }
        }
        if (best_secret_len > 0) {
            try w.writer.writeAll(redacted_marker);
            i += best_secret_len;
            continue;
        }

        // 2. Skip already-redacted marker verbatim for idempotency
        if (std.mem.startsWith(u8, input[i..], redacted_marker)) {
            try w.writer.writeAll(redacted_marker);
            i += redacted_marker.len;
            continue;
        }

        // 3. Bearer <token>
        if (i + 7 <= input.len and std.ascii.eqlIgnoreCase(input[i .. i + 7], "bearer ")) {
            try w.writer.writeAll(input[i .. i + 7]);
            i += 7;
            while (i < input.len and input[i] == ' ') : (i += 1) {
                try w.writer.writeByte(' ');
            }
            if (std.mem.startsWith(u8, input[i..], redacted_marker)) {
                try w.writer.writeAll(redacted_marker);
                i += redacted_marker.len;
                continue;
            }
            const start = i;
            while (i < input.len and isTokenChar(input[i])) : (i += 1) {}
            if (i > start) {
                try w.writer.writeAll(redacted_marker);
            }
            continue;
        }

        // 4. Prefixed secret tokens (sk-, ghp_, gho_, github_pat_, AIza)
        if (matchPrefixedSecret(input[i..])) |tok_len| {
            try w.writer.writeAll(redacted_marker);
            i += tok_len;
            continue;
        }

        // 5. JSON secret fields: "api_key": "...", "apiKey": "...", "access_token": "..."
        if (matchJsonSecretField(input, i)) |field| {
            try w.writer.writeAll(input[i..field.value_start]);
            if (std.mem.startsWith(u8, input[field.value_start..field.value_end], redacted_marker)) {
                try w.writer.writeAll(redacted_marker);
            } else if (field.value_end > field.value_start) {
                try w.writer.writeAll(redacted_marker);
            }
            i = field.value_end;
            continue;
        }

        try w.writer.writeByte(input[i]);
        i += 1;
    }

    return w.toOwnedSlice();
}

/// Deterministic parent -> child AGENTS.md / ZBIT.md loader (owned_transfer; empty string if none).
pub fn loadProjectContext(
    l0: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    global_dir: ?[]const u8,
) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(l0);
    errdefer w.deinit();

    var loaded_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (loaded_paths.items) |p| l0.free(p);
        loaded_paths.deinit(l0);
    }

    // 1. Global context first
    if (global_dir) |gd| {
        if (gd.len > 0) {
            try appendContextFileIfExists(l0, io, &w.writer, &loaded_paths, gd, "AGENTS.md");
            try appendContextFileIfExists(l0, io, &w.writer, &loaded_paths, gd, "ZBIT.md");
        }
    }

    // 2. Repo parent -> child chain down to cwd
    if (cwd.len > 0) {
        var chain: std.ArrayList([]const u8) = .empty;
        defer {
            for (chain.items) |d| l0.free(d);
            chain.deinit(l0);
        }
        try collectParentToChildChain(l0, io, cwd, &chain);
        for (chain.items) |dir_path| {
            try appendContextFileIfExists(l0, io, &w.writer, &loaded_paths, dir_path, "AGENTS.md");
            try appendContextFileIfExists(l0, io, &w.writer, &loaded_paths, dir_path, "ZBIT.md");
        }
    }

    return w.toOwnedSlice();
}

/// Thin read-only L0-B.7 <memory_index> loader (owned_transfer; empty string when absent/empty).
/// Hard-capped at `max_memory_index_lines` (150) lines AND `max_memory_index_bytes` (16 * 1024) bytes.
pub fn loadMemoryIndex(
    l0: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    global_dir: ?[]const u8,
) ![]u8 {
    var raw_combined: std.Io.Writer.Allocating = .init(l0);
    defer raw_combined.deinit();

    // 1. Global ~/.config/zbit/memory/MEMORY.md
    if (global_dir) |gd| {
        if (gd.len > 0) {
            const gpath = try std.fs.path.join(l0, &.{ gd, "memory", "MEMORY.md" });
            defer l0.free(gpath);
            if (readOptionalTextFile(io, l0, gpath, max_context_file_bytes)) |content| {
                defer l0.free(content);
                const trimmed = std.mem.trim(u8, content, " \t\r\n");
                if (trimmed.len > 0) {
                    try raw_combined.writer.writeAll(trimmed);
                    try raw_combined.writer.writeByte('\n');
                }
            }
        }
    }

    // 2. Project .zbit/MEMORY.md (and repo root .zbit/MEMORY.md if different)
    if (cwd.len > 0) {
        const repo_root = try findRepoRootAlloc(l0, io, cwd);
        defer l0.free(repo_root);

        const rpath = try std.fs.path.join(l0, &.{ repo_root, ".zbit", "MEMORY.md" });
        defer l0.free(rpath);
        if (readOptionalTextFile(io, l0, rpath, max_context_file_bytes)) |content| {
            defer l0.free(content);
            const trimmed = std.mem.trim(u8, content, " \t\r\n");
            if (trimmed.len > 0) {
                if (raw_combined.written().len > 0) try raw_combined.writer.writeByte('\n');
                try raw_combined.writer.writeAll(trimmed);
                try raw_combined.writer.writeByte('\n');
            }
        }

        const norm_cwd = try normalizePathAlloc(l0, cwd);
        defer l0.free(norm_cwd);
        if (!std.mem.eql(u8, norm_cwd, repo_root)) {
            const cpath = try std.fs.path.join(l0, &.{ norm_cwd, ".zbit", "MEMORY.md" });
            defer l0.free(cpath);
            if (readOptionalTextFile(io, l0, cpath, max_context_file_bytes)) |content| {
                defer l0.free(content);
                const trimmed = std.mem.trim(u8, content, " \t\r\n");
                if (trimmed.len > 0) {
                    if (raw_combined.written().len > 0) try raw_combined.writer.writeByte('\n');
                    try raw_combined.writer.writeAll(trimmed);
                    try raw_combined.writer.writeByte('\n');
                }
            }
        }
    }

    const full = raw_combined.written();
    if (full.len == 0) return l0.dupe(u8, "");
    return capMemoryIndex(l0, full, max_memory_index_lines, max_memory_index_bytes);
}

pub const HookPoint = enum(u8) {
    session_start,
    user_prompt,
    pre_tool,
    post_tool,
    pre_subagent,
    post_subagent,
    turn_end,
    pre_compact,
    rewind,
    session_end,
};

pub const HookMask = std.EnumSet(HookPoint);

pub const HookDecision = union(enum) {
    allow,
    ask: []const u8,
    deny: []const u8,
    modify: []const u8,
    inject_context: []const u8,
};

pub const HookPayload = struct {
    tool_name: []const u8 = "",
    args_json: []const u8 = "",
    output_text: []const u8 = "",
    path: []const u8 = "",
    branch_generation: u32 = 0,
};

pub const RuleAction = enum {
    allow,
    ask,
    deny,
    modify,
    inject_context,
};

pub const RuleHook = struct {
    id: []const u8,
    point: HookPoint,
    tool_pattern: []const u8 = "*",
    args_contains: []const u8 = "",
    path_prefix: []const u8 = "",
    action: RuleAction,
    value: []const u8 = "",
    source: ConfigSource = .global,
};

pub const CliOverrides = struct {
    provider: ?[]const u8 = null,
    endpoint_override: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?EffortLevel = null,
    permission_mode: ?PermissionMode = null,
    sandbox: ?SandboxMode = null,
    sandbox_enforcement: ?SandboxEnforcement = null,
    api_key: ?[]const u8 = null,
    global_dir: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    speculative_enabled: ?bool = null,
    running_queue_mode: ?RunningQueueMode = null,
    tui_theme: ?TuiTheme = null,
    env_pairs: []const EnvPair = &.{},
};

pub const SkillEntry = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    source: ConfigSource = .project,
};

pub const CommandEntry = struct {
    name: []const u8,
    description: []const u8,
    template: []const u8,
    path: []const u8,
    source: ConfigSource = .project,
};

pub const AgentIsolation = enum { shared_readonly, worktree };

/// Declarative subagent role definition loaded from built-in defaults or `agents/*.md`.
/// All string slices and string-slice lists inside `AgentDef` are owned by `ExtManager.l0`
/// and remain `immutable_shared` until `ExtManager.reload()` or `ExtManager.deinit()`.
pub const AgentDef = struct {
    name: []const u8,
    description: []const u8,
    system_prompt: []const u8,
    tools: []const []const u8 = &.{},
    disallowed_tools: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    max_steps: ?u32 = null,
    max_budget_tokens: ?u64 = null,
    permission_mode: ?PermissionMode = null,
    isolation: AgentIsolation = .shared_readonly,
    source: ConfigSource = .project,
    source_path: []const u8 = "",
    builtin: bool = false,
};

/// Non-fatal structured warning recorded while scanning or validating `agents/*.md` files.
/// Slices (`path`, `reason`) are owned by `ExtManager.l0` and remain `immutable_shared`
/// until `ExtManager.reload()` or `ExtManager.deinit()`.
pub const AgentWarning = struct {
    path: []const u8,
    source: ConfigSource,
    reason: []const u8,
};

/// Strict agent role identifier validation (`[a-z0-9_-]`, 1..64 bytes).
/// `name` is `borrowed_in_cb` (read only during validation, never retained).
pub fn isValidAgentName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-') continue;
        return false;
    }
    return true;
}

/// Metadata describing a first-party curated plugin entry in `OFFICIAL_PLUGINS`.
/// All string slices are static comptime literals (`immutable_shared`).
pub const OfficialPluginSpec = struct {
    name: []const u8,
    repo: []const u8,
    asset_prefix: []const u8,
    description: []const u8,
};

pub const OFFICIAL_PLUGINS = [_]OfficialPluginSpec{
    .{
        .name = "insights",
        .repo = "lll1412/zbit-insights",
        .asset_prefix = "zbit-plugin-insights-",
        .description = "Forensic session diagnostics, KV cache & context analyzer, regressions, and local replay workbench",
    },
};

/// Resolves an official plugin short name or alias (e.g., `"insights"`, `"zbit-insights"`).
/// `raw` is `borrowed_in_cb`; returned struct contains static literals (`immutable_shared`).
pub fn resolveOfficialPlugin(raw: []const u8) ?OfficialPluginSpec {
    if (std.mem.eql(u8, raw, "insights") or std.mem.eql(u8, raw, "zbit-insights")) {
        return OFFICIAL_PLUGINS[0];
    }
    return null;
}

/// Validates a plugin identifier (`[a-z0-9_-]`, 1..64 bytes).
/// `name` is `borrowed_in_cb` (read only during validation, never retained).
pub fn isValidPluginName(name: []const u8) bool {
    return isValidAgentName(name);
}

/// Discovered native plugin entry mounted from `<global_dir>/plugins/<name>/zbit-plugin.json`.
/// All owned slices (`name`, `version`, `description`, `dir_path`, `entrypoint`, `*_rel`) are
/// owned by `ExtManager.l0` and remain `immutable_shared` until `ExtManager.deinit()`.
pub const PluginEntry = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    dir_path: []u8,
    entrypoint: []u8,
    skills_rel: []u8,
    commands_rel: []u8,
    agents_rel: []u8,
    hooks_rel: []u8,
    enabled: bool = true,
    official: bool = false,
    hooks_count: usize = 0,
    mcp_servers_count: usize = 0,
    skills_count: usize = 0,
    commands_count: usize = 0,
    agents_count: usize = 0,
};

/// Result returned by `installPluginFromExtractedDir` (`owned_transfer`).
/// All string slices (`name`, `version`, `install_dir`, `entrypoint`) are allocated with the
/// caller's `alloc`; caller owns them and must release via `deinit(alloc)`.
pub const PluginInstallResult = struct {
    name: []u8,
    version: []u8,
    install_dir: []u8,
    entrypoint: []u8,
    replaced: bool = false,

    pub fn deinit(self: *PluginInstallResult, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.version);
        alloc.free(self.install_dir);
        alloc.free(self.entrypoint);
    }
};

/// Stages, validates, and atomically installs a plugin bundle from `extracted_dir` into
/// `<global_dir>/plugins/<name>`.
/// `global_dir`, `expected_name_opt`, and `extracted_dir` are `borrowed_in_cb`.
/// Returns `PluginInstallResult` as `owned_transfer` (caller must call `.deinit(alloc)`).
pub fn installPluginFromExtractedDir(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    expected_name_opt: ?[]const u8,
    extracted_dir: []const u8,
) !PluginInstallResult {
    return installPluginFromExtractedDirImpl(alloc, io, global_dir, expected_name_opt, extracted_dir);
}

/// Enables or disables an installed plugin by updating `<global_dir>/plugins/state.json`.
/// `global_dir` and `name` are `borrowed_in_cb` (never retained after return).
pub fn setPluginEnabled(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    name: []const u8,
    enabled: bool,
) !void {
    return setPluginEnabledImpl(alloc, io, global_dir, name, enabled);
}

/// Removes an installed plugin directory from `<global_dir>/plugins/<name>`.
/// `global_dir` and `name` are `borrowed_in_cb` (never retained after return).
pub fn removeInstalledPlugin(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    name: []const u8,
) !bool {
    return removeInstalledPluginImpl(alloc, io, global_dir, name);
}

pub const ExtManager = struct {
    l0: std.mem.Allocator,
    cwd: []const u8,
    global_dir: []const u8 = "",
    home_dir: []const u8 = "",
    config: ConfigStore,
    hooks: HookMask = .{},
    rule_hooks: std.ArrayList(RuleHook) = .empty,
    skills: std.ArrayList(SkillEntry) = .empty,
    commands: std.ArrayList(CommandEntry) = .empty,
    agent_defs: std.ArrayList(AgentDef) = .empty,
    agent_warnings: std.ArrayList(AgentWarning) = .empty,
    plugins: std.ArrayList(PluginEntry) = .empty,
    host_env: std.ArrayList(EnvPair) = .empty,

    /// 加载分层配置、策略基线与扩展索引。
    pub fn load(l0: std.mem.Allocator, io: std.Io, cwd: []const u8, cli_cfg: CliOverrides) !ExtManager {
        const owned_cwd = try normalizePathAlloc(l0, cwd);
        errdefer l0.free(owned_cwd);

        const eff_home = resolveHomeDir(cli_cfg);
        const owned_home = try l0.dupe(u8, eff_home);
        errdefer l0.free(owned_home);

        const owned_global: []u8 = if (cli_cfg.global_dir) |gd|
            try normalizePathAlloc(l0, gd)
        else if (eff_home.len > 0)
            try std.fs.path.join(l0, &.{ eff_home, ".config", "zbit" })
        else
            try l0.dupe(u8, "");
        errdefer l0.free(owned_global);

        var cfg = try ConfigStore.initDefaults(l0);
        errdefer cfg.deinit();

        cfg.system_language = TuiLanguage.fromEnvironment(cli_cfg.env_pairs);
        cfg.tui_language = cfg.system_language;

        // Discover trusted installed plugins & apply enabled plugin defaults at Layer 5 (ConfigSource.plugin < Global)
        var discovered_plugins: std.ArrayList(PluginEntry) = .empty;
        errdefer freePluginList(l0, &discovered_plugins);
        if (owned_global.len > 0) {
            discoverAndApplyPluginSettings(l0, io, owned_global, &discovered_plugins, &cfg) catch {};
        }

        // Layer 4 -> Global config.json (and credentials.json)
        if (owned_global.len > 0) {
            const gcfg_path = try std.fs.path.join(l0, &.{ owned_global, "config.json" });
            cfg.global_config_path = gcfg_path;
            if (readOptionalTextFile(io, l0, gcfg_path, max_context_file_bytes)) |raw| {
                defer l0.free(raw);
                cfg.mergeJsonLayer(raw, .global) catch {};
            }
            const cred_path = try std.fs.path.join(l0, &.{ owned_global, "credentials.json" });
            defer l0.free(cred_path);
            if (readOptionalTextFile(io, l0, cred_path, 64 * 1024)) |raw_cred| {
                defer l0.free(raw_cred);
                applyCredentialsJson(&cfg, raw_cred) catch {};
            }
        }

        // Layer 3 -> Project .zbit/config.json (always filtered by V3-Model 5 always_project_locked keys)
        if (owned_cwd.len > 0) {
            const pcfg_path = try std.fs.path.join(l0, &.{ owned_cwd, ".zbit", "config.json" });
            cfg.project_config_path = pcfg_path;
            if (readOptionalTextFile(io, l0, pcfg_path, max_context_file_bytes)) |raw| {
                defer l0.free(raw);
                cfg.mergeJsonLayer(raw, .project) catch {};
            }
        }

        // Layer 2 -> Environment overrides
        if (cli_cfg.env_pairs.len > 0) {
            try cfg.applyEnvPairs(cli_cfg.env_pairs);
        }

        // Layer 1 -> CLI overrides (highest priority)
        if (cli_cfg.model) |m| {
            try cfg.setModel(cli_cfg.provider, m, .cli);
        } else if (cli_cfg.provider) |prov| {
            try cfg.selectProvider(prov, .cli);
        }
        if (cli_cfg.endpoint_override) |ep| try cfg.setKey("llm.endpoint", ep, .cli);
        if (cli_cfg.effort) |ef| try cfg.setKey("effort", @tagName(ef), .cli);
        if (cli_cfg.permission_mode) |pm| try cfg.setKey("permission_mode", @tagName(pm), .cli);
        if (cli_cfg.sandbox) |sb| try cfg.setKey("sandbox", @tagName(sb), .cli);
        if (cli_cfg.sandbox_enforcement) |se| try cfg.setKey("sandbox.enforcement", @tagName(se), .cli);
        if (cli_cfg.api_key) |ak| try cfg.setKey("llm.api_key", ak, .cli);
        if (cli_cfg.speculative_enabled) |sp| try cfg.setKey("speculative_enabled", if (sp) "true" else "false", .cli);
        if (cli_cfg.running_queue_mode) |rq| try cfg.setKey("input.running_queue_mode", @tagName(rq), .cli);
        if (cli_cfg.tui_theme) |th| try cfg.setKey("tui.theme", @tagName(th), .cli);

        var mgr: ExtManager = .{
            .l0 = l0,
            .cwd = owned_cwd,
            .global_dir = owned_global,
            .home_dir = owned_home,
            .config = cfg,
            .plugins = discovered_plugins,
        };
        discovered_plugins = .empty;
        errdefer mgr.deinit();

        if (cli_cfg.env_pairs.len > 0) {
            try mgr.host_env.ensureTotalCapacity(l0, cli_cfg.env_pairs.len);
            for (cli_cfg.env_pairs) |pair| {
                const k = try l0.dupe(u8, pair.key);
                errdefer l0.free(k);
                const v = try l0.dupe(u8, pair.value);
                errdefer l0.free(v);
                mgr.host_env.appendAssumeCapacity(.{ .key = k, .value = v });
            }
        }

        if (mgr.config.global_deny_tools.items.len > 0) {
            mgr.hooks.insert(.pre_tool);
        }

        // Load global, plugin fallback, and project hooks.json when hooks are enabled
        if (mgr.config.hooks_enabled) {
            if (mgr.global_dir.len > 0) {
                const ghooks = try std.fs.path.join(l0, &.{ mgr.global_dir, "hooks.json" });
                defer l0.free(ghooks);
                if (readOptionalTextFile(io, l0, ghooks, max_context_file_bytes)) |raw| {
                    defer l0.free(raw);
                    loadHooksJsonInto(&mgr, raw, .global) catch {};
                }
            }
            loadPluginHooksInto(&mgr, io);
            if (mgr.cwd.len > 0) {
                const phooks = try std.fs.path.join(l0, &.{ mgr.cwd, ".zbit", "hooks.json" });
                defer l0.free(phooks);
                if (readOptionalTextFile(io, l0, phooks, max_context_file_bytes)) |raw| {
                    defer l0.free(raw);
                    loadHooksJsonInto(&mgr, raw, .project) catch {};
                }
            }
        }

        // Scan skills (name + description + path index only; never pre-inline bodies)
        try scanSkillsInto(&mgr, io, &mgr.skills);

        // Scan commands/*.md prompt templates
        try scanCommandsInto(&mgr, io, &mgr.commands);

        // Scan agents/*.md role definitions and register built-in defaults
        try scanAgentDefsInto(&mgr, io, &mgr.agent_defs, &mgr.agent_warnings);

        updatePluginComponentCounts(&mgr);

        return mgr;
    }

    pub fn deinit(self: *ExtManager) void {
        self.config.deinit();
        self.l0.free(self.cwd);
        self.l0.free(self.global_dir);
        self.l0.free(self.home_dir);

        for (self.rule_hooks.items) |r| freeRuleHook(self.l0, r);
        self.rule_hooks.deinit(self.l0);

        freeSkillList(self.l0, &self.skills);
        freeCommandList(self.l0, &self.commands);
        freeAgentDefList(self.l0, &self.agent_defs);
        freeAgentWarningList(self.l0, &self.agent_warnings);
        freePluginList(self.l0, &self.plugins);
        for (self.host_env.items) |p| {
            self.l0.free(p.key);
            self.l0.free(p.value);
        }
        self.host_env.deinit(self.l0);
    }

    /// Finds an installed plugin entry by name or official alias.
    /// `self` and `name` are `borrowed_in_cb`; returned pointer is `immutable_shared`
    /// until `ExtManager.deinit()`.
    pub fn findPlugin(self: *const ExtManager, name: []const u8) ?*const PluginEntry {
        for (self.plugins.items) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        if (resolveOfficialPlugin(name)) |spec| {
            for (self.plugins.items) |*p| {
                if (std.mem.eql(u8, p.name, spec.name)) return p;
            }
        }
        return null;
    }

    /// Host environment pairs captured at load time (`immutable_shared` until `ExtManager.deinit`).
    pub fn hostEnv(self: *const ExtManager) []const EnvPair {
        return self.host_env.items;
    }

    /// Returns true if an explicit trusted (non-project) `.allow` rule hook matches `payload`.
    pub fn hasTrustedAllowRule(self: *const ExtManager, point: HookPoint, payload: HookPayload) bool {
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.action != .allow or rule.source == .project) continue;
            if (ruleMatchesPayload(rule, payload)) return true;
        }
        return false;
    }

    pub fn hookMask(self: *const ExtManager) HookMask {
        return self.hooks;
    }

    /// copied_by_callee: register an in-process declarative rule hook and update HookMask.
    pub fn addRuleHook(self: *ExtManager, rule: RuleHook) !void {
        const owned = try cloneRuleHook(self.l0, rule);
        errdefer freeRuleHook(self.l0, owned);
        try self.rule_hooks.append(self.l0, owned);
        self.hooks.insert(rule.point);
    }

    /// § 2 全局横切安全门控（先于普通扩展）：
    /// 1) 全局 deny 规则恒压过项目 allow；
    /// 2) 依次匹配声明式 rule 钩子（allow / deny / modify / inject_context）。
    pub fn evalRuleHook(self: *const ExtManager, point: HookPoint, payload: HookPayload) HookDecision {
        // 1. Global deny list (locked across all layers)
        if (point == .pre_tool and self.config.isGloballyDenied(payload.tool_name)) {
            return .{ .deny = "Tool blocked by global deny policy." };
        }

        // 2. Global/builtin/env/cli deny rules ALWAYS beat project allow rules (V3-Model 5)
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.action != .deny) continue;
            if (rule.source == .project) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return .{ .deny = if (rule.value.len > 0) rule.value else "Blocked by global rule hook." };
            }
        }

        // 2b. Global/builtin/env/cli ask rules also beat project allow rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.action != .ask) continue;
            if (rule.source == .project) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return .{ .ask = if (rule.value.len > 0) rule.value else "Approval required by global rule hook." };
            }
        }

        // 3. Project rules take precedence over global non-deny/ask rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.source != .project) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return ruleToDecision(point, rule);
            }
        }

        // 4. Global / builtin non-deny/ask rules take precedence over plugin fallback rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.source == .project or rule.source == .plugin or rule.action == .deny or rule.action == .ask) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return ruleToDecision(point, rule);
            }
        }

        // 5. Plugin fallback non-deny/ask rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.source != .plugin or rule.action == .deny or rule.action == .ask) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return ruleToDecision(point, rule);
            }
        }

        return .allow;
    }

    pub fn findSkill(self: *const ExtManager, name: []const u8) ?*const SkillEntry {
        for (self.skills.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    /// Format sorted `<skills>` index for L0-B.5 without pre-inlining bodies (owned_transfer; empty if none).
    pub fn formatSkillsIndex(self: *const ExtManager, alloc: std.mem.Allocator) ![]u8 {
        if (self.skills.items.len == 0) return alloc.dupe(u8, "");
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        for (self.skills.items) |s| {
            try w.writer.print("- {s}: {s} ({s})\n", .{ s.name, s.description, s.path });
        }
        return w.toOwnedSlice();
    }

    /// 按需读取技能全文写入 L1（owned_transfer）
    pub fn readSkill(self: *const ExtManager, io: std.Io, l1: std.mem.Allocator, name: []const u8) ![]const u8 {
        for (self.skills.items) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                return std.Io.Dir.cwd().readFileAlloc(io, s.path, l1, .limited(max_skill_body_bytes +| 1));
            }
        }
        return error.SkillNotFound;
    }

    /// Format on-demand skill body for L1 tail injection (`<skill name="..." path="...">...</skill>`, owned_transfer).
    pub fn formatSkillTag(self: *const ExtManager, io: std.Io, l1: std.mem.Allocator, name: []const u8) ![]u8 {
        const entry = self.findSkill(name) orelse return error.SkillNotFound;
        const body = try std.Io.Dir.cwd().readFileAlloc(io, entry.path, l1, .limited(max_skill_body_bytes +| 1));
        defer l1.free(body);

        var w: std.Io.Writer.Allocating = .init(l1);
        errdefer w.deinit();
        try w.writer.writeAll("<skill name=\"");
        try writeXmlAttrEscaped(&w.writer, entry.name);
        try w.writer.writeAll("\" path=\"");
        try writeXmlAttrEscaped(&w.writer, entry.path);
        try w.writer.writeAll("\">\n");
        try w.writer.writeAll(body);
        if (body.len == 0 or body[body.len - 1] != '\n') try w.writer.writeByte('\n');
        try w.writer.writeAll("</skill>");
        return w.toOwnedSlice();
    }

    /// Rescan skill search paths and emit `<skills_delta added="..." removed="..."/>` for L1 tail (owned_transfer).
    /// Returns empty string `""` if the skill set is unchanged. Never modifies frozen L0 prefix.
    pub fn reloadSkillsDelta(self: *ExtManager, io: std.Io, alloc: std.mem.Allocator) ![]u8 {
        var fresh_skills: std.ArrayList(SkillEntry) = .empty;
        errdefer freeSkillList(self.l0, &fresh_skills);
        try scanSkillsInto(self, io, &fresh_skills);

        var added: std.ArrayList([]const u8) = .empty;
        defer added.deinit(alloc);
        var removed: std.ArrayList([]const u8) = .empty;
        defer removed.deinit(alloc);

        for (fresh_skills.items) |f| {
            if (findSkillInSlice(self.skills.items, f.name) == null) {
                try added.append(alloc, f.name);
            }
        }
        for (self.skills.items) |o| {
            if (findSkillInSlice(fresh_skills.items, o.name) == null) {
                try removed.append(alloc, o.name);
            }
        }

        // Format delta before freeing old skill names referenced by `removed`
        var out: []u8 = undefined;
        if (added.items.len == 0 and removed.items.len == 0) {
            out = try alloc.dupe(u8, "");
        } else {
            var w: std.Io.Writer.Allocating = .init(alloc);
            errdefer w.deinit();
            try w.writer.writeAll("<skills_delta added=\"");
            for (added.items, 0..) |name, idx| {
                if (idx > 0) try w.writer.writeByte(',');
                try writeXmlAttrEscaped(&w.writer, name);
            }
            try w.writer.writeAll("\" removed=\"");
            for (removed.items, 0..) |name, idx| {
                if (idx > 0) try w.writer.writeByte(',');
                try writeXmlAttrEscaped(&w.writer, name);
            }
            try w.writer.writeAll("\"/>");
            out = try w.toOwnedSlice();
        }
        errdefer alloc.free(out);

        try reloadListsWithSkills(self, io, &fresh_skills);
        return out;
    }

    /// Returns all loaded subagent role definitions sorted by name.
    /// `self` is `borrowed_in_cb`; returned slice is `immutable_shared` until `reload()` or `deinit()`.
    pub fn agentDefs(self: *const ExtManager) []const AgentDef {
        return self.agent_defs.items;
    }

    /// Finds a subagent role definition by exact name.
    /// `self` and `name` are `borrowed_in_cb`; returned pointer is `immutable_shared` until `reload()` or `deinit()`.
    pub fn findAgentDef(self: *const ExtManager, name: []const u8) ?*const AgentDef {
        for (self.agent_defs.items) |*a| {
            if (std.mem.eql(u8, a.name, name)) return a;
        }
        return null;
    }

    /// Returns non-fatal structured warnings recorded during `agents/*.md` discovery.
    /// `self` is `borrowed_in_cb`; returned slice is `immutable_shared` until `reload()` or `deinit()`.
    pub fn agentWarnings(self: *const ExtManager) []const AgentWarning {
        return self.agent_warnings.items;
    }

    /// Reloads skills, commands, and `agents/*.md` role definitions cleanly with zero leaks (`self` is `borrowed_in_cb`).
    pub fn reload(self: *ExtManager, io: std.Io) !void {
        var fresh_skills: std.ArrayList(SkillEntry) = .empty;
        errdefer freeSkillList(self.l0, &fresh_skills);
        try scanSkillsInto(self, io, &fresh_skills);
        try reloadListsWithSkills(self, io, &fresh_skills);
    }

    pub fn findCommand(self: *const ExtManager, name: []const u8) ?*const CommandEntry {
        for (self.commands.items) |*c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
    }

    /// Render a markdown command template substituting `$ARGUMENTS` or `{{args}}` (owned_transfer).
    pub fn renderCommand(self: *const ExtManager, alloc: std.mem.Allocator, name: []const u8, args: []const u8) ![]u8 {
        const cmd = self.findCommand(name) orelse return error.CommandNotFound;
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();

        var replaced = false;
        var i: usize = 0;
        while (i < cmd.template.len) {
            if (std.mem.startsWith(u8, cmd.template[i..], "$ARGUMENTS")) {
                try w.writer.writeAll(args);
                i += "$ARGUMENTS".len;
                replaced = true;
            } else if (std.mem.startsWith(u8, cmd.template[i..], "{{args}}")) {
                try w.writer.writeAll(args);
                i += "{{args}}".len;
                replaced = true;
            } else {
                try w.writer.writeByte(cmd.template[i]);
                i += 1;
            }
        }
        if (!replaced and args.len > 0) {
            if (w.written().len > 0 and w.written()[w.written().len - 1] != '\n') {
                try w.writer.writeByte('\n');
            }
            try w.writer.writeByte('\n');
            try w.writer.writeAll(args);
        }
        return w.toOwnedSlice();
    }

    /// Convenience wrapper for `loadProjectContext` using this manager's cwd and global_dir.
    pub fn loadProjectContextAlloc(self: *const ExtManager, io: std.Io, alloc: std.mem.Allocator) ![]u8 {
        const gd: ?[]const u8 = if (self.global_dir.len > 0) self.global_dir else null;
        return loadProjectContext(alloc, io, self.cwd, gd);
    }

    /// Convenience wrapper for `loadMemoryIndex` using this manager's cwd and global_dir.
    pub fn loadMemoryIndexAlloc(self: *const ExtManager, io: std.Io, alloc: std.mem.Allocator) ![]u8 {
        const gd: ?[]const u8 = if (self.global_dir.len > 0) self.global_dir else null;
        return loadMemoryIndex(alloc, io, self.cwd, gd);
    }

    /// JSON listing of skills, commands, and rule hooks for `ext/list` RPC & `zbit ext list` (owned_transfer).
    pub fn formatExtListJson(self: *const ExtManager, alloc: std.mem.Allocator) ![]u8 {
        var w: std.Io.Writer.Allocating = .init(alloc);
        errdefer w.deinit();
        try w.writer.writeAll("{\"skills\":[");
        for (self.skills.items, 0..) |s, i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"name\":");
            try std.json.Stringify.encodeJsonString(s.name, .{}, &w.writer);
            try w.writer.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(s.description, .{}, &w.writer);
            try w.writer.writeAll(",\"path\":");
            try std.json.Stringify.encodeJsonString(s.path, .{}, &w.writer);
            try w.writer.writeByte('}');
        }
        try w.writer.writeAll("],\"commands\":[");
        for (self.commands.items, 0..) |c, i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"name\":");
            try std.json.Stringify.encodeJsonString(c.name, .{}, &w.writer);
            try w.writer.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(c.description, .{}, &w.writer);
            try w.writer.writeAll(",\"template\":");
            try std.json.Stringify.encodeJsonString(c.template, .{}, &w.writer);
            try w.writer.writeAll(",\"path\":");
            try std.json.Stringify.encodeJsonString(c.path, .{}, &w.writer);
            try w.writer.writeByte('}');
        }
        try w.writer.writeAll("],\"rules\":[");
        for (self.rule_hooks.items, 0..) |r, i| {
            if (i > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"id\":");
            try std.json.Stringify.encodeJsonString(r.id, .{}, &w.writer);
            try w.writer.print(",\"point\":\"{s}\",\"action\":\"{s}\",\"source\":\"{s}\"}}", .{
                @tagName(r.point),
                @tagName(r.action),
                @tagName(r.source),
            });
        }
        try w.writer.writeAll("]}");
        return w.toOwnedSlice();
    }
};

// ──────────────── MCP Client Engine (PR B: Registry, Stdio 2025-11-25 Pool, Manifest Cache) ────────────────

pub const mcp_protocol_2025_11_25: []const u8 = "2025-11-25";
pub const mcp_protocol_2026_07_28: []const u8 = "2026-07-28";
pub const mcp_cache_format_version: u32 = 1;
pub const mcp_max_frame_bytes: usize = 1024 * 1024;
pub const mcp_max_manifest_bytes: usize = 4 * 1024 * 1024;
pub const mcp_max_manifest_pages: usize = 64;
pub const mcp_max_tools_per_server: usize = 512;
pub const mcp_max_json_depth: usize = 64;
pub const mcp_max_live_servers: usize = 8;
pub const mcp_max_search_result_bytes: usize = 16 * 1024;
pub const mcp_max_notifications_per_call: usize = 256;
pub const mcp_default_timeout_ms: u64 = 30_000;
pub const mcp_default_cache_ttl_ms: i64 = 3_600_000;

/// Structural adapter capabilities distinguishing legacy `2025-11-25` handshake
/// from future `2026-07-28` discovery + per-request version metadata.
pub const McpAdapterCapabilities = struct {
    uses_legacy_initialize_handshake: bool,
    per_request_version_metadata: bool,
    supports_cache_directives: bool,
    supports_list_changed_notification: bool,
    implemented: bool,
};

/// Versioned MCP protocol adapter boundary (shared stdio NDJSON transport,
/// version-specific bootstrap/discovery, request metadata, notifications, and error handling).
pub const McpProtocolAdapter = enum {
    v2025_11_25,
    v2026_07_28,

    pub fn versionString(self: McpProtocolAdapter) []const u8 {
        return switch (self) {
            .v2025_11_25 => mcp_protocol_2025_11_25,
            .v2026_07_28 => mcp_protocol_2026_07_28,
        };
    }

    pub fn parse(raw: []const u8) ?McpProtocolAdapter {
        if (std.mem.eql(u8, raw, mcp_protocol_2025_11_25)) return .v2025_11_25;
        if (std.mem.eql(u8, raw, mcp_protocol_2026_07_28)) return .v2026_07_28;
        return null;
    }

    pub fn capabilities(self: McpProtocolAdapter) McpAdapterCapabilities {
        return switch (self) {
            .v2025_11_25 => .{
                .uses_legacy_initialize_handshake = true,
                .per_request_version_metadata = false,
                .supports_cache_directives = false,
                .supports_list_changed_notification = true,
                .implemented = true,
            },
            .v2026_07_28 => .{
                .uses_legacy_initialize_handshake = false,
                .per_request_version_metadata = true,
                .supports_cache_directives = true,
                .supports_list_changed_notification = true,
                .implemented = false,
            },
        };
    }

    pub fn isImplemented(self: McpProtocolAdapter) bool {
        return self.capabilities().implemented;
    }
};

/// Explicit execution certainty classification for MCP tool calls so WAL reconciliation
/// can distinguish definite pre-transmission failures from ambiguous in-flight outcomes.
pub const McpCallOutcome = enum {
    known_ok,
    known_tool_error,
    not_started_error,
    ambiguous_unknown,
};

pub const McpServerState = enum {
    dormant,
    starting,
    ready,
    stopping,
    failed,
};

pub const McpSchemaValidation = enum {
    matched,
    schema_mismatch,
    tool_not_found,
    manifest_missing,
};

/// Named environment variable reference resolved outside model-visible data at spawn time.
pub const McpEnvRef = struct {
    env_name: []const u8,
    source_var: []const u8,
};

/// Input descriptor for programmatic registration (`copied_by_callee`).
pub const McpServerSpec = struct {
    id: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    env_allow: []const []const u8 = &.{},
    env_refs: []const McpEnvRef = &.{},
    protocol_version: []const u8 = mcp_protocol_2025_11_25,
    enabled: bool = false,
    timeout_ms: u64 = mcp_default_timeout_ms,
    auth_scope_id: []const u8 = "default",
    auth_generation: u64 = 1,
};

/// Verified, L0-owned MCP server registration (never embeds raw secret values).
pub const McpServerConfig = struct {
    id: []u8,
    command: []u8,
    resolved_command: []u8,
    args: [][]u8,
    cwd: ?[]u8 = null,
    env_allow: [][]u8,
    env_refs: []McpEnvRefOwned,
    protocol: McpProtocolAdapter = .v2025_11_25,
    enabled: bool = false,
    timeout_ms: u64 = mcp_default_timeout_ms,
    auth_scope_id: []u8,
    auth_generation: u64 = 1,

    pub const McpEnvRefOwned = struct {
        env_name: []u8,
        source_var: []u8,
    };

    pub fn deinit(self: *McpServerConfig, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.command);
        alloc.free(self.resolved_command);
        for (self.args) |a| alloc.free(a);
        alloc.free(self.args);
        if (self.cwd) |c| alloc.free(c);
        for (self.env_allow) |k| alloc.free(k);
        alloc.free(self.env_allow);
        for (self.env_refs) |r| {
            alloc.free(r.env_name);
            alloc.free(r.source_var);
        }
        alloc.free(self.env_refs);
        alloc.free(self.auth_scope_id);
    }
};

/// Trusted user-level MCP server registry loaded strictly from an absolute,
/// permission-verified user config root (`<trusted_config_dir>/mcp.json`).
/// Never reads project-level `.mcp.json` or `.zbit/mcp.json`.
pub const McpRegistry = struct {
    l0: std.mem.Allocator,
    trusted_config_dir: []u8,
    servers: std.ArrayList(McpServerConfig) = .empty,

    /// Create an empty registry bound to a verified absolute trusted config root (`copied_by_callee`).
    pub fn initEmpty(l0: std.mem.Allocator, io: std.Io, trusted_config_dir: []const u8) !McpRegistry {
        const canonical_root = try verifyTrustedConfigRootAlloc(l0, io, trusted_config_dir);
        return .{
            .l0 = l0,
            .trusted_config_dir = canonical_root,
        };
    }

    /// Load registrations exclusively from `<trusted_config_dir>/mcp.json`.
    /// Rejects relative config roots, world/group-writable directories/files, wrong ownership,
    /// symlink escapes outside `trusted_config_dir`, inline raw `"env"` secrets, and invalid IDs.
    pub fn loadFromTrustedDir(
        l0: std.mem.Allocator,
        io: std.Io,
        trusted_config_dir: []const u8,
        host_env: []const EnvPair,
    ) !McpRegistry {
        var reg = try initEmpty(l0, io, trusted_config_dir);
        errdefer reg.deinit();

        const mcp_path = try std.fs.path.join(l0, &.{ reg.trusted_config_dir, "mcp.json" });
        defer l0.free(mcp_path);

        if (try readVerifiedTrustedFileAlloc(l0, io, reg.trusted_config_dir, mcp_path, mcp_max_frame_bytes)) |raw| {
            defer l0.free(raw);
            try parseTrustedMcpJsonInto(&reg, io, host_env, raw);
        }
        try loadPluginMcpServersInto(&reg, io, host_env);
        return reg;
    }

    pub fn deinit(self: *McpRegistry) void {
        for (self.servers.items) |*s| s.deinit(self.l0);
        self.servers.deinit(self.l0);
        self.l0.free(self.trusted_config_dir);
    }

    /// Register or replace a server entry after validating ID, executable, cwd, env refs, and protocol (`copied_by_callee`).
    pub fn registerServer(
        self: *McpRegistry,
        io: std.Io,
        host_env: []const EnvPair,
        spec: McpServerSpec,
    ) !void {
        var cfg = try buildValidatedServerConfig(self.l0, io, host_env, spec);
        errdefer cfg.deinit(self.l0);

        for (self.servers.items) |*existing| {
            if (std.mem.eql(u8, existing.id, cfg.id)) {
                existing.deinit(self.l0);
                existing.* = cfg;
                return;
            }
        }
        try self.servers.append(self.l0, cfg);
    }

    /// Lookup server config by ID (`immutable_shared` until registry mutation/deinit).
    pub fn findServer(self: *const McpRegistry, id: []const u8) ?*const McpServerConfig {
        for (self.servers.items) |*s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    pub fn removeServer(self: *McpRegistry, id: []const u8) bool {
        for (self.servers.items, 0..) |*s, i| {
            if (std.mem.eql(u8, s.id, id)) {
                s.deinit(self.l0);
                _ = self.servers.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

/// Strict server identifier validation (`[A-Za-z0-9_-]`, 1..64 bytes).
pub fn isValidMcpServerId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') continue;
        return false;
    }
    return true;
}

/// Returns true for sensitive credentials, agent sockets, and loader/runtime injection variables
/// stripped from MCP child processes by default.
pub fn isBlockedMcpEnvKey(key: []const u8) bool {
    return isBlockedMcpEnvKeyImpl(key);
}

/// Independently resolves an MCP executable to a canonical absolute path (never relying on
/// `std.process.spawn`'s implicit parent PATH lookup; `owned_transfer`).
pub fn resolveMcpExecutableAlloc(
    alloc: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    host_env: []const EnvPair,
) ![]u8 {
    return resolveMcpExecutableImpl(alloc, io, command, host_env);
}

/// Builds a fresh filtered `std.process.Environ.Map` for an MCP subprocess, stripping
/// provider/cloud secrets, SSH sockets, and dynamic-loader variables (`owned_transfer`).
pub fn buildFilteredMcpEnvironMap(
    alloc: std.mem.Allocator,
    host_env: []const EnvPair,
    cfg: *const McpServerConfig,
) !std.process.Environ.Map {
    return buildFilteredMcpEnvironMapImpl(alloc, host_env, cfg);
}

/// Sanitizes untrusted MCP descriptions/results/diagnostics: strips terminal escape sequences
/// and control chars, then redacts secrets via `redactSecrets` (`owned_transfer`).
pub fn sanitizeMcpText(
    alloc: std.mem.Allocator,
    input: []const u8,
    extra_secrets: []const []const u8,
) ![]u8 {
    return sanitizeMcpTextImpl(alloc, input, extra_secrets);
}

/// Complete 9-field advisory manifest cache key.
pub const McpCacheKey = struct {
    cache_format_ver: u32 = mcp_cache_format_version,
    server_id: []u8,
    canonical_exe_identity: []u8,
    ordered_argv_digest: [64]u8,
    cwd_scope: []u8,
    env_ref_digest: [64]u8,
    auth_scope_id: []u8,
    protocol_adapter_ver: []u8,
    auth_generation: u64,
    key_hash: [64]u8,

    pub fn deinit(self: *McpCacheKey, alloc: std.mem.Allocator) void {
        alloc.free(self.server_id);
        alloc.free(self.canonical_exe_identity);
        alloc.free(self.cwd_scope);
        alloc.free(self.auth_scope_id);
        alloc.free(self.protocol_adapter_ver);
    }

    pub fn clone(self: *const McpCacheKey, alloc: std.mem.Allocator) !McpCacheKey {
        return cloneMcpCacheKey(alloc, self);
    }

    pub fn eql(self: *const McpCacheKey, other: *const McpCacheKey) bool {
        return self.cache_format_ver == other.cache_format_ver and
            self.auth_generation == other.auth_generation and
            std.mem.eql(u8, &self.key_hash, &other.key_hash) and
            std.mem.eql(u8, &self.ordered_argv_digest, &other.ordered_argv_digest) and
            std.mem.eql(u8, &self.env_ref_digest, &other.env_ref_digest) and
            std.mem.eql(u8, self.server_id, other.server_id) and
            std.mem.eql(u8, self.canonical_exe_identity, other.canonical_exe_identity) and
            std.mem.eql(u8, self.cwd_scope, other.cwd_scope) and
            std.mem.eql(u8, self.auth_scope_id, other.auth_scope_id) and
            std.mem.eql(u8, self.protocol_adapter_ver, other.protocol_adapter_ver);
    }
};

pub const McpToolMeta = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,
    schema_hash: [64]u8,

    pub fn deinit(self: *McpToolMeta, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.description);
        alloc.free(self.input_schema_json);
    }
};

pub const McpServerManifest = struct {
    cache_key: McpCacheKey,
    fetched_at_ms: i64,
    expires_at_ms: i64,
    server_name: []u8,
    server_version: []u8,
    complete: bool,
    tools: []McpToolMeta,

    pub fn deinit(self: *McpServerManifest, alloc: std.mem.Allocator) void {
        self.cache_key.deinit(alloc);
        alloc.free(self.server_name);
        alloc.free(self.server_version);
        for (self.tools) |*t| t.deinit(alloc);
        alloc.free(self.tools);
    }

    pub fn findTool(self: *const McpServerManifest, tool_name: []const u8) ?*const McpToolMeta {
        for (self.tools) |*t| {
            if (std.mem.eql(u8, t.name, tool_name)) return t;
        }
        return null;
    }
};

pub const McpIdentityVerification = enum {
    matched,
    server_not_found,
    server_disabled,
    identity_mismatch,
};

/// Pinned snapshot of a trusted MCP server's configuration and executable identity (`owned_transfer`
/// on creation/clone; `borrowed_in_cb` when passed to verification or `callToolVerified`).
///
/// Security boundary (`ext.zig:5686`): `cache_key.canonical_exe_identity` is derived from fast
/// `statFile` metadata (`path`, `inode`, `size`, `mtime.nanoseconds`) rather than eager whole-binary
/// SHA-256 content hashing. It catches binary replacement, size changes, and mtime updates without
/// startup hashing overhead, but cannot detect same-inode, same-size, same-mtime content tampering.
pub const McpServerIdentity = struct {
    /// owned_transfer: 9-field trusted identity tuple (`server_id`, `canonical_exe_identity`,
    /// `ordered_argv_digest`, `cwd_scope`, `env_ref_digest`, `auth_scope_id`,
    /// `protocol_adapter_ver`, `auth_generation`, `key_hash`).
    cache_key: McpCacheKey,
    /// owned_transfer: configured executable string from trusted registry.
    command: []u8,
    /// owned_transfer: canonical resolved executable path at snapshot time.
    resolved_command: []u8,
    /// SHA-256 hex digest binding `cache_key.key_hash`, `command`, and `resolved_command`.
    identity_hash: [64]u8,

    pub fn deinit(self: *McpServerIdentity, alloc: std.mem.Allocator) void {
        self.cache_key.deinit(alloc);
        alloc.free(self.command);
        alloc.free(self.resolved_command);
    }

    /// Returns an `owned_transfer` deep copy of this server identity snapshot.
    pub fn clone(self: *const McpServerIdentity, alloc: std.mem.Allocator) !McpServerIdentity {
        return cloneMcpServerIdentityImpl(alloc, self);
    }

    /// Compares two server identity snapshots (`borrowed_in_cb`).
    pub fn eql(self: *const McpServerIdentity, other: *const McpServerIdentity) bool {
        return std.mem.eql(u8, &self.identity_hash, &other.identity_hash) and
            std.mem.eql(u8, self.command, other.command) and
            std.mem.eql(u8, self.resolved_command, other.resolved_command) and
            self.cache_key.eql(&other.cache_key);
    }
};

/// Computes a pinned `McpServerIdentity` snapshot from a validated `McpServerConfig`
/// (`borrowed_in_cb`, returns `owned_transfer`).
pub fn computeServerIdentity(
    io: std.Io,
    alloc: std.mem.Allocator,
    cfg: *const McpServerConfig,
) !McpServerIdentity {
    return computeServerIdentityImpl(io, alloc, cfg);
}

pub const mcp_default_schema_max_depth: usize = 16;
pub const mcp_default_schema_max_nodes: usize = 4096;

pub const McpSchemaLimits = struct {
    max_depth: usize = mcp_default_schema_max_depth,
    max_nodes: usize = mcp_default_schema_max_nodes,
};

pub const McpSchemaValidationResult = struct {
    valid: bool,
    /// owned_transfer: human-readable validation error when `valid == false` (empty when `valid == true`).
    reason: []u8,

    pub fn deinit(self: *McpSchemaValidationResult, alloc: std.mem.Allocator) void {
        if (self.reason.len > 0) alloc.free(self.reason);
        self.* = .{ .valid = false, .reason = &.{} };
    }
};

/// Validates `arguments_json` (`borrowed_in_cb`, empty/whitespace treated as `{}`) against an MCP
/// tool's JSON Schema subset (`schema_json`, `borrowed_in_cb`) with bounded depth and traversal limits.
/// Fails closed on malformed schemas, external `$ref`, and unsupported constraint keywords.
/// Returns `owned_transfer` `McpSchemaValidationResult` (caller frees via `deinit(alloc)`).
pub fn validateMcpToolArguments(
    alloc: std.mem.Allocator,
    schema_json: []const u8,
    arguments_json: []const u8,
    limits: McpSchemaLimits,
) !McpSchemaValidationResult {
    return validateMcpToolArgumentsImpl(alloc, schema_json, arguments_json, limits);
}

/// Compare an expected cached tool schema hash against a live server manifest before invocation.
pub fn validateToolSchemaMatch(
    expected_schema_hash: []const u8,
    live_manifest: ?*const McpServerManifest,
    tool_name: []const u8,
) McpSchemaValidation {
    const manifest = live_manifest orelse return .manifest_missing;
    const tool = manifest.findTool(tool_name) orelse return .tool_not_found;
    if (expected_schema_hash.len != tool.schema_hash.len) return .schema_mismatch;
    if (!std.mem.eql(u8, expected_schema_hash, &tool.schema_hash)) return .schema_mismatch;
    return .matched;
}

pub const McpSearchHit = struct {
    server_id: []u8,
    tool_name: []u8,
    description: []u8,
    input_schema_json: []u8,
    schema_hash: [64]u8,
    score: u32,
};

pub const McpServerDiscoveryStatus = struct {
    server_id: []u8,
    needs_discovery: bool,
    cached_tool_count: usize,
};

pub const McpSearchReport = struct {
    hits: []McpSearchHit,
    servers: []McpServerDiscoveryStatus,
    truncated: bool = false,

    pub fn deinit(self: *McpSearchReport, alloc: std.mem.Allocator) void {
        for (self.hits) |h| {
            alloc.free(h.server_id);
            alloc.free(h.tool_name);
            alloc.free(h.description);
            alloc.free(h.input_schema_json);
        }
        alloc.free(self.hits);
        for (self.servers) |s| {
            alloc.free(s.server_id);
        }
        alloc.free(self.servers);
    }
};

pub const McpCallResult = struct {
    outcome: McpCallOutcome,
    content: []u8,
    stderr_summary: []u8,
    rpc_error_code: ?i64 = null,
    schema_mismatch: bool = false,
    list_changed_observed: bool = false,
    generation: u64 = 0,

    pub fn deinit(self: *McpCallResult, alloc: std.mem.Allocator) void {
        alloc.free(self.content);
        alloc.free(self.stderr_summary);
    }
};

pub const McpRefreshResult = struct {
    server_id: []u8,
    tool_count: usize,
    server_name: []u8,
    server_version: []u8,
    generation: u64,

    pub fn deinit(self: *McpRefreshResult, alloc: std.mem.Allocator) void {
        alloc.free(self.server_id);
        alloc.free(self.server_name);
        alloc.free(self.server_version);
    }
};

pub const McpManagerOptions = struct {
    max_frame_bytes: usize = mcp_max_frame_bytes,
    max_manifest_bytes: usize = mcp_max_manifest_bytes,
    max_manifest_pages: usize = mcp_max_manifest_pages,
    max_tools_per_server: usize = mcp_max_tools_per_server,
    max_json_depth: usize = mcp_max_json_depth,
    max_live_servers: usize = mcp_max_live_servers,
    max_notifications_per_call: usize = mcp_max_notifications_per_call,
    cache_ttl_ms: i64 = mcp_default_cache_ttl_ms,
    base_backoff_ms: u64 = 200,
    max_backoff_ms: u64 = 30_000,
    shutdown_grace_ms: u64 = 100,
};

/// Self-contained MCP client engine: trusted registry, `2025-11-25` stdio NDJSON process pool
/// with `-pgid` supervision, bounded exponential backoff, cancellation, and atomic disk manifest cache.
pub const McpManager = struct {
    l0: std.mem.Allocator,
    io: std.Io,
    registry: McpRegistry,
    host_env: std.ArrayList(OwnedEnvPair) = .empty,
    opts: McpManagerOptions,
    pool_mutex: std.Io.Mutex = .init,
    slots: std.StringHashMapUnmanaged(*McpServerSlot) = .empty,
    manifests: std.StringHashMapUnmanaged(*McpServerManifest) = .empty,
    cache_loaded: bool = false,
    next_generation: std.atomic.Value(u64) = .init(1),
    spawn_counter: std.atomic.Value(u64) = .init(0),

    const OwnedEnvPair = struct {
        key: []u8,
        value: []u8,
    };

    /// Takes ownership of `registry`; copies `host_env` into L0 (`copied_by_callee`).
    pub fn init(
        l0: std.mem.Allocator,
        io: std.Io,
        registry: McpRegistry,
        host_env: []const EnvPair,
        opts: McpManagerOptions,
    ) !McpManager {
        var mgr: McpManager = .{
            .l0 = l0,
            .io = io,
            .registry = registry,
            .opts = opts,
        };
        errdefer mgr.deinit();

        try mgr.host_env.ensureTotalCapacity(l0, host_env.len);
        for (host_env) |pair| {
            const k = try l0.dupe(u8, pair.key);
            errdefer l0.free(k);
            const v = try l0.dupe(u8, pair.value);
            errdefer l0.free(v);
            mgr.host_env.appendAssumeCapacity(.{ .key = k, .value = v });
        }
        return mgr;
    }

    pub fn deinit(self: *McpManager) void {
        self.shutdownAll();

        var sit = self.slots.iterator();
        while (sit.next()) |e| {
            self.l0.free(e.key_ptr.*);
            destroyServerSlot(self.l0, self.io, e.value_ptr.*);
        }
        self.slots.deinit(self.l0);

        var mit = self.manifests.iterator();
        while (mit.next()) |e| {
            self.l0.free(e.key_ptr.*);
            e.value_ptr.*.deinit(self.l0);
            self.l0.destroy(e.value_ptr.*);
        }
        self.manifests.deinit(self.l0);

        for (self.host_env.items) |p| {
            self.l0.free(p.key);
            self.l0.free(p.value);
        }
        self.host_env.deinit(self.l0);

        self.registry.deinit();
    }

    /// Tear down all live MCP server process groups cleanly.
    pub fn shutdownAll(self: *McpManager) void {
        mcpShutdownAllImpl(self);
    }

    /// Explicit teardown boundary for session replacement, resume, `/new`, or disconnect.
    pub fn onSessionReset(self: *McpManager) void {
        self.shutdownAll();
    }

    /// Tear down any live process for `server_id` and invalidate its in-memory cached manifest.
    pub fn invalidateServer(self: *McpManager, server_id: []const u8) void {
        mcpInvalidateServerImpl(self, server_id);
    }

    pub fn serverState(self: *McpManager, server_id: []const u8) McpServerState {
        return mcpServerStateImpl(self, server_id);
    }

    pub fn liveServerCount(self: *McpManager) usize {
        return mcpLiveServerCountImpl(self);
    }

    pub fn totalSpawns(self: *const McpManager) u64 {
        return self.spawn_counter.load(.acquire);
    }

    /// Compute the complete 9-field cache key for a server configuration (`owned_transfer`).
    pub fn computeServerCacheKey(
        self: *const McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        cfg: *const McpServerConfig,
    ) !McpCacheKey {
        _ = self;
        return computeMcpCacheKeyImpl(io, alloc, cfg);
    }

    /// Pure local search over approved cached manifests (ZERO subprocess spawns).
    /// Servers without a valid matching cache entry are reported with `needs_discovery = true`.
    /// Returned `McpSearchReport` is `owned_transfer`.
    pub fn searchCachedTools(
        self: *McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        query: []const u8,
        limit: usize,
    ) !McpSearchReport {
        return mcpSearchCachedToolsFilteredImpl(self, io, alloc, query, null, limit);
    }

    /// Pure local search over approved cached manifests optionally restricted to `server_filter` (ZERO spawns).
    /// Returned `McpSearchReport` is `owned_transfer`.
    pub fn searchCachedToolsFiltered(
        self: *McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        query: []const u8,
        server_filter: ?[]const u8,
        limit: usize,
    ) !McpSearchReport {
        return mcpSearchCachedToolsFilteredImpl(self, io, alloc, query, server_filter, limit);
    }

    /// Explicit authorized live discovery (`initialize` -> `notifications/initialized` -> paginated `tools/list`)
    /// updating in-memory and atomic 0600 disk manifest cache (`owned_transfer`).
    pub fn refreshServerManifest(
        self: *McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        server_id: []const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !McpRefreshResult {
        return mcpRefreshServerManifestImpl(self, io, alloc, server_id, cancel_flag);
    }

    /// Snapshot trusted server identity for approval pinning (`owned_transfer`).
    pub fn snapshotServerIdentity(
        self: *const McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        server_id: []const u8,
    ) !McpServerIdentity {
        const cfg = self.registry.findServer(server_id) orelse return error.McpServerNotFound;
        if (!cfg.enabled) return error.McpServerDisabled;
        return computeServerIdentityImpl(io, alloc, cfg);
    }

    /// Re-verify a previously pinned server identity against current registry config and executable stat (`borrowed_in_cb`).
    pub fn verifyServerIdentity(
        self: *const McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        expected: *const McpServerIdentity,
    ) !McpIdentityVerification {
        return verifyServerIdentityImpl(self, io, alloc, expected);
    }

    /// Invoke an MCP tool on an enabled server with optional live schema verification,
    /// pinned `expected_identity` (`borrowed_in_cb`) verification, and cancellation.
    /// Returns `McpCallResult` (`owned_transfer`) with explicit `McpCallOutcome` classification.
    pub fn callToolVerified(
        self: *McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        server_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        expected_schema_hash: ?[]const u8,
        expected_identity: ?*const McpServerIdentity,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !McpCallResult {
        return mcpCallToolImpl(self, io, alloc, server_id, tool_name, arguments_json, expected_schema_hash, expected_identity, cancel_flag);
    }

    /// Invoke an MCP tool on an enabled server with optional live schema verification and cancellation.
    /// Returns `McpCallResult` (`owned_transfer`) with explicit `McpCallOutcome` classification.
    pub fn callTool(
        self: *McpManager,
        io: std.Io,
        alloc: std.mem.Allocator,
        server_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        expected_schema_hash: ?[]const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !McpCallResult {
        return mcpCallToolImpl(self, io, alloc, server_id, tool_name, arguments_json, expected_schema_hash, null, cancel_flag);
    }

    /// Return cached manifest pointer if present and matching current server cache key (`immutable_shared`).
    pub fn getCachedManifest(self: *McpManager, io: std.Io, server_id: []const u8) ?*const McpServerManifest {
        return mcpGetCachedManifestImpl(self, io, server_id);
    }
};

// ════════════════ § 2 内部实现、策略门控与单元测试 ════════════════

fn ensureTrustedDir0700(io: std.Io, dir_path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var d = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o700));
}

fn expandPluginDirAlloc(alloc: std.mem.Allocator, raw: []const u8, plugin_dir_opt: ?[]const u8) ![]u8 {
    const pdir = plugin_dir_opt orelse return alloc.dupe(u8, raw);
    const needle = "${PLUGIN_DIR}";
    if (std.mem.indexOf(u8, raw, needle) == null) return alloc.dupe(u8, raw);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, raw, pos, needle)) |idx| {
        try buf.appendSlice(alloc, raw[pos..idx]);
        try buf.appendSlice(alloc, pdir);
        pos = idx + needle.len;
    }
    try buf.appendSlice(alloc, raw[pos..]);
    return buf.toOwnedSlice(alloc);
}

fn resolvePluginEntrypointAlloc(
    alloc: std.mem.Allocator,
    raw: []const u8,
    plugin_dir: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return alloc.dupe(u8, "");

    const expanded = try expandPluginDirAlloc(alloc, trimmed, plugin_dir);
    errdefer alloc.free(expanded);

    if (std.fs.path.isAbsolute(expanded)) return expanded;

    var rel: []const u8 = expanded;
    if (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
    if (!validatePluginManifestRelPath(rel) or rel.len == 0) {
        alloc.free(expanded);
        return alloc.dupe(u8, "");
    }
    const joined = try std.fs.path.join(alloc, &.{ plugin_dir, rel });
    alloc.free(expanded);
    return joined;
}

fn freePluginEntry(l0: std.mem.Allocator, p: PluginEntry) void {
    l0.free(p.name);
    l0.free(p.version);
    l0.free(p.description);
    l0.free(p.dir_path);
    l0.free(p.entrypoint);
    l0.free(p.skills_rel);
    l0.free(p.commands_rel);
    l0.free(p.agents_rel);
    l0.free(p.hooks_rel);
}

fn freePluginList(l0: std.mem.Allocator, list: *std.ArrayList(PluginEntry)) void {
    for (list.items) |p| freePluginEntry(l0, p);
    list.deinit(l0);
    list.* = .empty;
}

fn freeOwnedStringList(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| alloc.free(s);
    list.deinit(alloc);
    list.* = .empty;
}

fn freePluginDisabledSet(alloc: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |kp| alloc.free(kp.*);
    set.deinit(alloc);
}

fn loadPluginDisabledSet(
    alloc: std.mem.Allocator,
    io: std.Io,
    canonical_plugins_root: []const u8,
) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freePluginDisabledSet(alloc, &set);

    const state_path = try std.fs.path.join(alloc, &.{ canonical_plugins_root, "state.json" });
    defer alloc.free(state_path);

    const raw = (try readVerifiedTrustedFileAlloc(alloc, io, canonical_plugins_root, state_path, 64 * 1024)) orelse return set;
    defer alloc.free(raw);

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .ignore_unknown_fields = true }) catch return set;
    defer parsed.deinit();
    if (parsed.value != .object) return set;

    if (parsed.value.object.get("disabled")) |dv| {
        if (dv == .array) {
            for (dv.array.items) |item| {
                if (item != .string or !isValidPluginName(item.string)) continue;
                if (set.contains(item.string)) continue;
                const k = try alloc.dupe(u8, item.string);
                set.put(alloc, k, {}) catch |err| {
                    alloc.free(k);
                    return err;
                };
            }
        }
    }
    return set;
}

fn writePluginDisabledSet(
    alloc: std.mem.Allocator,
    io: std.Io,
    canonical_plugins_root: []const u8,
    set: *const std.StringHashMapUnmanaged(void),
) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    var it = set.keyIterator();
    while (it.next()) |kp| {
        try names.append(alloc, kp.*);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    try w.writer.writeAll("{\"disabled\":[");
    for (names.items, 0..) |nm, idx| {
        if (idx > 0) try w.writer.writeByte(',');
        try std.json.Stringify.encodeJsonString(nm, .{}, &w.writer);
    }
    try w.writer.writeAll("]}\n");

    const state_path = try std.fs.path.join(alloc, &.{ canonical_plugins_root, "state.json" });
    defer alloc.free(state_path);
    const body = try w.toOwnedSlice();
    defer alloc.free(body);
    try writeAtomicTextFile(io, state_path, body, true);
}

fn isBlockedPluginSettingKey(key: []const u8) bool {
    const blocked = [_][]const u8{
        "permission_mode",
        "permissions",
        "sandbox",
        "sandbox.enforcement",
        "sandbox_enforcement",
        "wal",
        "wal.fsync_mode",
        "hooks",
        "hooks.enabled",
        "providers",
        "provider",
        "provider.base_url",
        "provider.api_key",
        "llm",
        "llm.endpoint",
        "llm.api_key",
        "llm.proxy",
        "endpoint",
        "base_url",
        "api_key",
        "proxy",
        "allow_hosts",
        "net",
        "net.allow_hosts",
        "deny",
        "deny_tools",
        "global_deny_tools",
        "policy",
    };
    for (blocked) |b| {
        if (std.mem.eql(u8, key, b)) return true;
    }
    return false;
}

fn validatePluginManifestRelPath(rel: []const u8) bool {
    if (rel.len == 0) return true;
    if (std.fs.path.isAbsolute(rel) or hasDotDotComponent(rel)) return false;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    return true;
}

fn validatePluginSettingsObject(obj: std.json.ObjectMap) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (isBlockedPluginSettingKey(key)) return error.LockedPluginSetting;
        if (entry.value_ptr.* == .object) {
            var sub_it = entry.value_ptr.*.object.iterator();
            while (sub_it.next()) |se| {
                if (std.mem.eql(u8, key, "sandbox") or
                    std.mem.eql(u8, key, "wal") or
                    std.mem.eql(u8, key, "hooks") or
                    std.mem.eql(u8, key, "provider") or
                    std.mem.eql(u8, key, "providers") or
                    std.mem.eql(u8, key, "llm") or
                    std.mem.eql(u8, key, "net") or
                    std.mem.eql(u8, key, "policy"))
                {
                    _ = se;
                    return error.LockedPluginSetting;
                }
            }
        }
    }
}

fn mergePluginSettingsObject(store: *ConfigStore, obj: std.json.ObjectMap) !void {
    if (obj.get("files.exclude")) |v| try appendFileExcludes(store, v);
    if (obj.get("files")) |files| {
        if (files == .object) if (files.object.get("exclude")) |v| try appendFileExcludes(store, v);
    }

    var it = obj.iterator();
    while (it.next()) |entry| {
        if (isBlockedPluginSettingKey(entry.key_ptr.*)) {
            try recordRejection(store, entry.key_ptr.*, .plugin, "Locked: plugin settings cannot override security or provider policy");
        }
    }

    inline for (SCALAR_CONFIG_SPECS) |spec| {
        const is_security_locked = comptime (spec.permanently_locked or
            std.mem.eql(u8, spec.key, "permission_mode") or
            std.mem.eql(u8, spec.key, "sandbox") or
            std.mem.eql(u8, spec.key, "sandbox.enforcement") or
            std.mem.eql(u8, spec.key, "hooks.enabled"));
        if (!is_security_locked) {
            if (obj.get(spec.key)) |v| {
                try applyJsonScalarValue(store, spec.key, v, .plugin);
            }
            if (spec.json_section) |sec| {
                if (obj.get(sec)) |sec_val| {
                    if (sec_val == .object) {
                        if (sec_val.object.get(spec.json_leaf)) |lv| {
                            try applyJsonScalarValue(store, spec.key, lv, .plugin);
                        }
                    }
                }
            }
        }
    }
}

fn collectSortedPluginDirNames(
    alloc: std.mem.Allocator,
    io: std.Io,
    canonical_plugins_root: []const u8,
) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedStringList(alloc, &names);

    var dir = try std.Io.Dir.openDirAbsolute(io, canonical_plugins_root, .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        if (!isValidPluginName(entry.name)) continue;
        const owned = try alloc.dupe(u8, entry.name);
        names.append(alloc, owned) catch |err| {
            alloc.free(owned);
            return err;
        };
    }

    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names;
}

fn resolvePluginSubdirAlloc(
    alloc: std.mem.Allocator,
    io: std.Io,
    plugin_dir: []const u8,
    rel: []const u8,
) !?[]u8 {
    const trimmed = std.mem.trim(u8, std.mem.trimEnd(u8, rel, "/"), " \t");
    if (trimmed.len == 0 or std.fs.path.isAbsolute(trimmed) or hasDotDotComponent(trimmed)) {
        return null;
    }
    const joined = try std.fs.path.join(alloc, &.{ plugin_dir, trimmed });
    defer alloc.free(joined);
    const real_z = std.Io.Dir.realPathFileAbsoluteAlloc(io, joined, alloc) catch return null;
    const real_sub = try alloc.dupe(u8, real_z);
    alloc.free(real_z);
    errdefer alloc.free(real_sub);
    if (!isStrictDescendantPath(real_sub, plugin_dir)) {
        alloc.free(real_sub);
        return null;
    }
    var sub_dir = std.Io.Dir.openDirAbsolute(io, real_sub, .{}) catch {
        alloc.free(real_sub);
        return null;
    };
    defer sub_dir.close(io);
    const st = sub_dir.stat(io) catch {
        alloc.free(real_sub);
        return null;
    };
    if (st.kind != .directory) {
        alloc.free(real_sub);
        return null;
    }
    return real_sub;
}

fn discoverAndApplyPluginSettings(
    l0: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    out_plugins: *std.ArrayList(PluginEntry),
    cfg: *ConfigStore,
) !void {
    const canonical_global = verifyTrustedConfigRootAlloc(l0, io, global_dir) catch return;
    defer l0.free(canonical_global);

    const plugins_raw = try std.fs.path.join(l0, &.{ canonical_global, "plugins" });
    defer l0.free(plugins_raw);
    const canonical_plugins = verifyTrustedConfigRootAlloc(l0, io, plugins_raw) catch return;
    defer l0.free(canonical_plugins);

    var disabled_set = loadPluginDisabledSet(l0, io, canonical_plugins) catch std.StringHashMapUnmanaged(void).empty;
    defer freePluginDisabledSet(l0, &disabled_set);

    var dir_names = try collectSortedPluginDirNames(l0, io, canonical_plugins);
    defer freeOwnedStringList(l0, &dir_names);

    for (dir_names.items) |dir_name| {
        const pdir_raw = try std.fs.path.join(l0, &.{ canonical_plugins, dir_name });
        defer l0.free(pdir_raw);

        const canonical_pdir = verifyTrustedConfigRootAlloc(l0, io, pdir_raw) catch continue;
        errdefer l0.free(canonical_pdir);
        if (!isStrictDescendantPath(canonical_pdir, canonical_plugins)) {
            l0.free(canonical_pdir);
            continue;
        }

        const manifest_path = try std.fs.path.join(l0, &.{ canonical_pdir, "zbit-plugin.json" });
        defer l0.free(manifest_path);
        const raw_manifest = (readVerifiedTrustedFileAlloc(l0, io, canonical_pdir, manifest_path, max_context_file_bytes) catch null) orelse {
            l0.free(canonical_pdir);
            continue;
        };
        defer l0.free(raw_manifest);

        const parsed = std.json.parseFromSlice(std.json.Value, l0, raw_manifest, .{ .ignore_unknown_fields = true }) catch {
            l0.free(canonical_pdir);
            continue;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            l0.free(canonical_pdir);
            continue;
        }
        const root = parsed.value.object;
        const manifest_name = getJsonStr(root, "name") orelse {
            l0.free(canonical_pdir);
            continue;
        };
        if (!std.mem.eql(u8, manifest_name, dir_name) or !isValidPluginName(manifest_name)) {
            l0.free(canonical_pdir);
            continue;
        }

        const enabled = !disabled_set.contains(manifest_name);
        if (enabled) {
            if (root.get("settings")) |sv| {
                if (sv == .object) {
                    mergePluginSettingsObject(cfg, sv.object) catch {};
                }
            }
        }

        const skills_raw = getJsonStr(root, "skills") orelse "";
        const commands_raw = getJsonStr(root, "commands") orelse "";
        const agents_raw = getJsonStr(root, "agents") orelse "";
        const hooks_raw = getJsonStr(root, "hooks") orelse "";
        const entrypoint_raw = getJsonStr(root, "entrypoint") orelse "";

        const mcp_count: usize = if (root.get("mcpServers")) |mv|
            if (mv == .object) mv.object.count() else 0
        else
            0;

        const owned_name = try l0.dupe(u8, manifest_name);
        errdefer l0.free(owned_name);
        const owned_version = try l0.dupe(u8, getJsonStr(root, "version") orelse "0.0.0");
        errdefer l0.free(owned_version);
        const owned_desc = try l0.dupe(u8, getJsonStr(root, "description") orelse "");
        errdefer l0.free(owned_desc);
        const owned_ep = if (entrypoint_raw.len > 0)
            try resolvePluginEntrypointAlloc(l0, entrypoint_raw, canonical_pdir)
        else
            try l0.dupe(u8, "");
        errdefer l0.free(owned_ep);
        const owned_skills = try l0.dupe(u8, if (validatePluginManifestRelPath(skills_raw)) skills_raw else "");
        errdefer l0.free(owned_skills);
        const owned_commands = try l0.dupe(u8, if (validatePluginManifestRelPath(commands_raw)) commands_raw else "");
        errdefer l0.free(owned_commands);
        const owned_agents = try l0.dupe(u8, if (validatePluginManifestRelPath(agents_raw)) agents_raw else "");
        errdefer l0.free(owned_agents);
        const owned_hooks = try l0.dupe(u8, if (validatePluginManifestRelPath(hooks_raw)) hooks_raw else "");
        errdefer l0.free(owned_hooks);

        try out_plugins.append(l0, .{
            .name = owned_name,
            .version = owned_version,
            .description = owned_desc,
            .dir_path = canonical_pdir,
            .entrypoint = owned_ep,
            .skills_rel = owned_skills,
            .commands_rel = owned_commands,
            .agents_rel = owned_agents,
            .hooks_rel = owned_hooks,
            .enabled = enabled,
            .official = (resolveOfficialPlugin(manifest_name) != null),
            .mcp_servers_count = mcp_count,
        });
    }
}

fn loadPluginHooksInto(mgr: *ExtManager, io: std.Io) void {
    for (mgr.plugins.items) |*pl| {
        if (!pl.enabled or pl.hooks_rel.len == 0) continue;
        if (!validatePluginManifestRelPath(pl.hooks_rel)) continue;
        const hooks_path = std.fs.path.join(mgr.l0, &.{ pl.dir_path, pl.hooks_rel }) catch continue;
        defer mgr.l0.free(hooks_path);
        const raw_opt = readVerifiedTrustedFileAlloc(mgr.l0, io, pl.dir_path, hooks_path, max_context_file_bytes) catch null;
        const raw = raw_opt orelse continue;
        defer mgr.l0.free(raw);
        const before = mgr.rule_hooks.items.len;
        loadHooksJsonInto(mgr, raw, .plugin) catch {};
        pl.hooks_count = mgr.rule_hooks.items.len - before;
    }
}

fn updatePluginComponentCounts(mgr: *ExtManager) void {
    for (mgr.plugins.items) |*pl| {
        pl.skills_count = 0;
        pl.commands_count = 0;
        pl.agents_count = 0;
        if (!pl.enabled) continue;
        for (mgr.skills.items) |s| {
            if (s.source == .plugin and isStrictDescendantPath(s.path, pl.dir_path)) {
                pl.skills_count += 1;
            }
        }
        for (mgr.commands.items) |c| {
            if (c.source == .plugin and isStrictDescendantPath(c.path, pl.dir_path)) {
                pl.commands_count += 1;
            }
        }
        for (mgr.agent_defs.items) |a| {
            if (a.source == .plugin and isStrictDescendantPath(a.source_path, pl.dir_path)) {
                pl.agents_count += 1;
            }
        }
    }
}

fn loadPluginMcpServersInto(reg: *McpRegistry, io: std.Io, host_env: []const EnvPair) !void {
    const plugins_raw = try std.fs.path.join(reg.l0, &.{ reg.trusted_config_dir, "plugins" });
    defer reg.l0.free(plugins_raw);

    {
        var probe = std.Io.Dir.openDirAbsolute(io, plugins_raw, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        probe.close(io);
    }

    const canonical_plugins = try verifyTrustedConfigRootAlloc(reg.l0, io, plugins_raw);
    defer reg.l0.free(canonical_plugins);

    var disabled_set = try loadPluginDisabledSet(reg.l0, io, canonical_plugins);
    defer freePluginDisabledSet(reg.l0, &disabled_set);

    var dir_names = try collectSortedPluginDirNames(reg.l0, io, canonical_plugins);
    defer freeOwnedStringList(reg.l0, &dir_names);

    for (dir_names.items) |dir_name| {
        if (disabled_set.contains(dir_name)) continue;

        const pdir_raw = try std.fs.path.join(reg.l0, &.{ canonical_plugins, dir_name });
        defer reg.l0.free(pdir_raw);

        const canonical_pdir = try verifyTrustedConfigRootAlloc(reg.l0, io, pdir_raw);
        defer reg.l0.free(canonical_pdir);
        if (!isStrictDescendantPath(canonical_pdir, canonical_plugins)) return error.UnsafeSymlinkEscape;

        const manifest_path = try std.fs.path.join(reg.l0, &.{ canonical_pdir, "zbit-plugin.json" });
        defer reg.l0.free(manifest_path);
        const raw_manifest = (try readVerifiedTrustedFileAlloc(reg.l0, io, canonical_pdir, manifest_path, max_context_file_bytes)) orelse continue;
        defer reg.l0.free(raw_manifest);

        if (!std.unicode.utf8ValidateSlice(raw_manifest)) return error.InvalidConfigJson;
        if (!validateJsonNestingDepth(raw_manifest, mcp_max_json_depth)) return error.JsonNestingTooDeep;

        const parsed = std.json.parseFromSlice(std.json.Value, reg.l0, raw_manifest, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;

        const manifest_name = getJsonStr(parsed.value.object, "name") orelse continue;
        if (!std.mem.eql(u8, manifest_name, dir_name)) continue;

        const servers_val = parsed.value.object.get("mcpServers") orelse continue;
        if (servers_val != .object) continue;

        parseTrustedMcpJsonObject(reg, io, host_env, servers_val.object, canonical_pdir, true) catch |err| switch (err) {
            error.OutOfMemory, error.InlineEnvSecretsForbidden => return err,
            else => continue,
        };
    }
}

fn shouldSkipPluginStageEntry(name: []const u8) bool {
    const skipped = [_][]const u8{
        ".git",
        ".venv",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".DS_Store",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn normalizePluginEntrypointRel(raw_entrypoint: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw_entrypoint, " \t");
    if (std.mem.startsWith(u8, s, "${PLUGIN_DIR}/")) {
        s = s["${PLUGIN_DIR}/".len..];
    }
    if (std.mem.startsWith(u8, s, "./")) {
        s = s[2..];
    }
    return s;
}

fn isPluginExecutableRel(rel_path: []const u8, entrypoint_rel: []const u8) bool {
    if (std.mem.startsWith(u8, rel_path, "bin/")) return true;
    if (entrypoint_rel.len > 0 and std.mem.eql(u8, rel_path, entrypoint_rel)) return true;
    return false;
}

fn copyPluginDirTreeStrict(
    alloc: std.mem.Allocator,
    io: std.Io,
    src_path: []const u8,
    dst_path: []const u8,
    rel_prefix: []const u8,
    entrypoint_rel: []const u8,
    depth: usize,
) !void {
    if (depth > 24) return error.PluginDirectoryTooDeep;

    try ensureTrustedDir0700(io, dst_path);

    var src_dir = try std.Io.Dir.openDirAbsolute(io, src_path, .{ .iterate = true });
    defer src_dir.close(io);
    var dst_dir = try std.Io.Dir.openDirAbsolute(io, dst_path, .{});
    defer dst_dir.close(io);

    var it = src_dir.iterate();
    while (it.next(io) catch |err| return err) |entry| {
        if (shouldSkipPluginStageEntry(entry.name)) continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (entry.kind == .sym_link) return error.PluginSymlinkForbidden;

        const child_rel = if (rel_prefix.len == 0)
            try alloc.dupe(u8, entry.name)
        else
            try alloc.print("{s}/{s}", .{ rel_prefix, entry.name });
        defer alloc.free(child_rel);

        const child_src = try std.fs.path.join(alloc, &.{ src_path, entry.name });
        defer alloc.free(child_src);
        const child_dst = try std.fs.path.join(alloc, &.{ dst_path, entry.name });
        defer alloc.free(child_dst);

        if (entry.kind == .directory) {
            try copyPluginDirTreeStrict(alloc, io, child_src, child_dst, child_rel, entrypoint_rel, depth + 1);
            continue;
        }
        if (entry.kind != .file) return error.PluginInvalidEntry;

        var in_f = try src_dir.openFile(io, entry.name, .{});
        defer in_f.close(io);
        const st = try in_f.stat(io);
        if (st.kind != .file) return error.PluginInvalidEntry;
        if (st.size > 64 * 1024 * 1024) return error.PluginFileTooLarge;

        var out_f = try dst_dir.createFile(io, entry.name, .{ .truncate = true });
        defer out_f.close(io);
        const src_exec = (st.permissions.toMode() & 0o100) != 0;
        const mode: std.posix.mode_t = if (src_exec or isPluginExecutableRel(child_rel, entrypoint_rel)) 0o755 else 0o600;
        try out_f.setPermissions(io, .fromMode(mode));

        var buf: [16384]u8 = undefined;
        while (true) {
            var iov = [_][]u8{&buf};
            const n = in_f.readStreaming(io, &iov) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try out_f.writeStreamingAll(io, buf[0..n]);
        }
        try out_f.sync(io);
    }
}

fn findPluginBundleRootAlloc(alloc: std.mem.Allocator, io: std.Io, extracted_dir: []const u8) ![]u8 {
    const abs_extracted = if (std.fs.path.isAbsolute(extracted_dir)) blk: {
        const rz = try std.Io.Dir.realPathFileAbsoluteAlloc(io, extracted_dir, alloc);
        const owned = try alloc.dupe(u8, rz);
        alloc.free(rz);
        break :blk owned;
    } else blk: {
        const rz = try std.Io.Dir.cwd().realPathFileAlloc(io, extracted_dir, alloc);
        const owned = try alloc.dupe(u8, rz);
        alloc.free(rz);
        break :blk owned;
    };
    var transferred_abs = false;
    defer if (!transferred_abs) alloc.free(abs_extracted);

    const direct_manifest = try std.fs.path.join(alloc, &.{ abs_extracted, "zbit-plugin.json" });
    defer alloc.free(direct_manifest);
    if (std.Io.Dir.cwd().statFile(io, direct_manifest, .{ .follow_symlinks = false })) |_| {
        transferred_abs = true;
        return abs_extracted;
    } else |_| {}

    var dir = try std.Io.Dir.openDirAbsolute(io, abs_extracted, .{ .iterate = true });
    defer dir.close(io);

    var candidate: ?[]u8 = null;
    errdefer if (candidate) |c| alloc.free(c);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        if (entry.kind == .sym_link) continue;
        if (entry.kind != .directory) return error.PluginManifestNotFound;
        if (candidate != null) return error.PluginManifestNotFound;
        candidate = try std.fs.path.join(alloc, &.{ abs_extracted, entry.name });
    }

    const sub = candidate orelse return error.PluginManifestNotFound;
    const sub_manifest = try std.fs.path.join(alloc, &.{ sub, "zbit-plugin.json" });
    defer alloc.free(sub_manifest);
    std.Io.Dir.cwd().access(io, sub_manifest, .{}) catch return error.PluginManifestNotFound;
    return sub;
}

fn validateStagedMcpServers(
    alloc: std.mem.Allocator,
    io: std.Io,
    servers_obj: std.json.ObjectMap,
    stage_dir: []const u8,
) !void {
    var it = servers_obj.iterator();
    while (it.next()) |entry| {
        const id = entry.key_ptr.*;
        if (!isValidMcpServerId(id)) return error.InvalidMcpServerId;
        if (entry.value_ptr.* != .object) return error.InvalidConfigJson;
        const obj = entry.value_ptr.*.object;

        if (obj.get("env")) |env_val| {
            if (env_val == .object and env_val.object.count() > 0) {
                return error.InlineEnvSecretsForbidden;
            }
        }

        const cmd_raw = getJsonStr(obj, "command") orelse return error.InvalidConfigJson;
        if (cmd_raw.len == 0 or std.mem.indexOfScalar(u8, cmd_raw, 0) != null) return error.InvalidExecutable;
        const expanded_cmd = try expandPluginDirAlloc(alloc, cmd_raw, stage_dir);
        defer alloc.free(expanded_cmd);

        if (std.mem.indexOfScalar(u8, expanded_cmd, '/') != null) {
            if (!std.fs.path.isAbsolute(expanded_cmd) or hasDotDotComponent(expanded_cmd)) {
                return error.RelativeExecutablePath;
            }
            const resolved = try verifyExecutableFileAbsoluteAlloc(alloc, io, expanded_cmd);
            alloc.free(resolved);
        }

        if (getJsonStr(obj, "cwd")) |cwd_raw| {
            const expanded_cwd = try expandPluginDirAlloc(alloc, cwd_raw, stage_dir);
            defer alloc.free(expanded_cwd);
            if (!std.fs.path.isAbsolute(expanded_cwd) or hasDotDotComponent(expanded_cwd)) {
                return error.InvalidMcpCwd;
            }
        }

        const proto_ver = getJsonStr(obj, "protocol_version") orelse
            getJsonStr(obj, "protocolVersion") orelse
            mcp_protocol_2025_11_25;
        if (McpProtocolAdapter.parse(proto_ver) == null) return error.UnsupportedProtocolVersion;

        if (obj.get("args")) |av| {
            if (av != .array) return error.InvalidConfigJson;
            for (av.array.items) |item| {
                if (item != .string) return error.InvalidConfigJson;
                if (std.mem.indexOfScalar(u8, item.string, 0) != null) return error.InvalidConfigValue;
            }
        }
        if (obj.get("env_allow")) |eav| {
            if (eav != .array) return error.InvalidConfigJson;
            for (eav.array.items) |item| {
                if (item != .string) return error.InvalidConfigJson;
                if (item.string.len == 0 or !std.process.Environ.Map.validateKeyForPut(item.string)) return error.InvalidConfigValue;
            }
        }
        if (obj.get("env_refs")) |erv| {
            switch (erv) {
                .object => |robj| {
                    var rit = robj.iterator();
                    while (rit.next()) |re| {
                        if (re.value_ptr.* != .string) return error.InvalidConfigJson;
                        if (!isSafeRuntimeTargetEnvKey(re.key_ptr.*) or !std.process.Environ.Map.validateKeyForPut(re.value_ptr.*.string)) {
                            return error.InvalidConfigValue;
                        }
                    }
                },
                .array => |rarr| {
                    for (rarr.items) |item| {
                        if (item != .object) return error.InvalidConfigJson;
                        const en = getJsonStr(item.object, "env_name") orelse getJsonStr(item.object, "name") orelse return error.InvalidConfigJson;
                        const sv = getJsonStr(item.object, "source_var") orelse getJsonStr(item.object, "from_env") orelse return error.InvalidConfigJson;
                        if (!isSafeRuntimeTargetEnvKey(en) or !std.process.Environ.Map.validateKeyForPut(sv)) {
                            return error.InvalidConfigValue;
                        }
                    }
                },
                else => return error.InvalidConfigJson,
            }
        }
    }
}

fn installPluginFromExtractedDirImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    expected_name_opt: ?[]const u8,
    extracted_dir: []const u8,
) !PluginInstallResult {
    if (global_dir.len == 0 or !std.fs.path.isAbsolute(global_dir) or hasDotDotComponent(global_dir)) {
        return error.UntrustedConfigRoot;
    }

    try ensureTrustedDir0700(io, global_dir);
    const canonical_global = try verifyTrustedConfigRootAlloc(alloc, io, global_dir);
    defer alloc.free(canonical_global);

    const plugins_raw = try std.fs.path.join(alloc, &.{ canonical_global, "plugins" });
    defer alloc.free(plugins_raw);
    try ensureTrustedDir0700(io, plugins_raw);
    const canonical_plugins = try verifyTrustedConfigRootAlloc(alloc, io, plugins_raw);
    defer alloc.free(canonical_plugins);

    const bundle_root = try findPluginBundleRootAlloc(alloc, io, extracted_dir);
    defer alloc.free(bundle_root);

    const src_manifest = try std.fs.path.join(alloc, &.{ bundle_root, "zbit-plugin.json" });
    defer alloc.free(src_manifest);

    const lst = try std.Io.Dir.cwd().statFile(io, src_manifest, .{ .follow_symlinks = false });
    if (lst.kind != .file) return error.PluginSymlinkForbidden;
    if (lst.size > max_context_file_bytes) return error.ConfigFileTooLarge;

    const raw_manifest = (readOptionalTextFile(io, alloc, src_manifest, max_context_file_bytes)) orelse return error.PluginManifestNotFound;
    defer alloc.free(raw_manifest);

    if (!std.unicode.utf8ValidateSlice(raw_manifest)) return error.InvalidConfigJson;
    if (!validateJsonNestingDepth(raw_manifest, mcp_max_json_depth)) return error.JsonNestingTooDeep;

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw_manifest, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidConfigJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidConfigJson;
    const root = parsed.value.object;

    const plugin_name = getJsonStr(root, "name") orelse return error.InvalidConfigJson;
    if (!isValidPluginName(plugin_name)) return error.InvalidPluginName;
    if (expected_name_opt) |exp| {
        if (!std.mem.eql(u8, exp, plugin_name)) return error.PluginNameMismatch;
    }

    const version_str = getJsonStr(root, "version") orelse "0.0.0";
    for ([_][]const u8{ "skills", "commands", "agents", "hooks" }) |field_k| {
        if (getJsonStr(root, field_k)) |rel_v| {
            if (!validatePluginManifestRelPath(rel_v)) return error.InvalidConfigValue;
        }
    }

    if (root.get("settings")) |sv| {
        if (sv != .object) return error.InvalidConfigJson;
        try validatePluginSettingsObject(sv.object);
    }

    const ep_raw = getJsonStr(root, "entrypoint") orelse "";
    const ep_rel = normalizePluginEntrypointRel(ep_raw);
    if (ep_rel.len > 0 and !validatePluginManifestRelPath(ep_rel)) return error.InvalidConfigValue;

    const now_ns: u64 = @intCast(@max(0, std.Io.Timestamp.now(io, .awake).nanoseconds));
    const stage_name = try alloc.print(".stage-{s}-{d}", .{ plugin_name, now_ns });
    defer alloc.free(stage_name);
    const stage_dir = try std.fs.path.join(alloc, &.{ canonical_plugins, stage_name });
    defer alloc.free(stage_dir);

    std.Io.Dir.cwd().deleteTree(io, stage_dir) catch {};
    errdefer std.Io.Dir.cwd().deleteTree(io, stage_dir) catch {};

    try copyPluginDirTreeStrict(alloc, io, bundle_root, stage_dir, "", ep_rel, 0);

    if (root.get("mcpServers")) |mv| {
        if (mv != .object) return error.InvalidConfigJson;
        try validateStagedMcpServers(alloc, io, mv.object, stage_dir);
    }

    const dest_dir = try std.fs.path.join(alloc, &.{ canonical_plugins, plugin_name });
    errdefer alloc.free(dest_dir);

    const bak_name = try alloc.print(".bak-{s}-{d}", .{ plugin_name, now_ns });
    defer alloc.free(bak_name);
    const bak_dir = try std.fs.path.join(alloc, &.{ canonical_plugins, bak_name });
    defer alloc.free(bak_dir);
    std.Io.Dir.cwd().deleteTree(io, bak_dir) catch {};

    var replaced = false;
    if (std.Io.Dir.cwd().statFile(io, dest_dir, .{ .follow_symlinks = false })) |_| {
        try std.Io.Dir.cwd().rename(dest_dir, std.Io.Dir.cwd(), bak_dir, io);
        replaced = true;
    } else |_| {}

    std.Io.Dir.cwd().rename(stage_dir, std.Io.Dir.cwd(), dest_dir, io) catch |err| {
        if (replaced) {
            std.Io.Dir.cwd().rename(bak_dir, std.Io.Dir.cwd(), dest_dir, io) catch {};
        }
        return err;
    };
    if (replaced) {
        std.Io.Dir.cwd().deleteTree(io, bak_dir) catch {};
    }

    // Clear disabled state if previously disabled so newly installed/upgraded plugin is active
    var disabled_set = loadPluginDisabledSet(alloc, io, canonical_plugins) catch std.StringHashMapUnmanaged(void).empty;
    defer freePluginDisabledSet(alloc, &disabled_set);
    if (disabled_set.fetchRemove(plugin_name)) |old_kv| {
        alloc.free(old_kv.key);
        try writePluginDisabledSet(alloc, io, canonical_plugins, &disabled_set);
    }

    const out_name = try alloc.dupe(u8, plugin_name);
    errdefer alloc.free(out_name);
    const out_version = try alloc.dupe(u8, version_str);
    errdefer alloc.free(out_version);
    const out_ep = if (ep_raw.len > 0)
        try resolvePluginEntrypointAlloc(alloc, ep_raw, dest_dir)
    else
        try alloc.dupe(u8, "");
    errdefer alloc.free(out_ep);

    return .{
        .name = out_name,
        .version = out_version,
        .install_dir = dest_dir,
        .entrypoint = out_ep,
        .replaced = replaced,
    };
}

fn setPluginEnabledImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    raw_name: []const u8,
    enabled: bool,
) !void {
    const eff_name = if (resolveOfficialPlugin(raw_name)) |spec| spec.name else raw_name;
    if (!isValidPluginName(eff_name)) return error.InvalidPluginName;

    const plugins_raw = try std.fs.path.join(alloc, &.{ global_dir, "plugins" });
    defer alloc.free(plugins_raw);
    const canonical_plugins = verifyTrustedConfigRootAlloc(alloc, io, plugins_raw) catch return error.PluginNotFound;
    defer alloc.free(canonical_plugins);

    const manifest_path = try std.fs.path.join(alloc, &.{ canonical_plugins, eff_name, "zbit-plugin.json" });
    defer alloc.free(manifest_path);
    std.Io.Dir.cwd().access(io, manifest_path, .{}) catch return error.PluginNotFound;

    var disabled_set = try loadPluginDisabledSet(alloc, io, canonical_plugins);
    defer freePluginDisabledSet(alloc, &disabled_set);

    if (enabled) {
        if (disabled_set.fetchRemove(eff_name)) |old| {
            alloc.free(old.key);
            try writePluginDisabledSet(alloc, io, canonical_plugins, &disabled_set);
        }
    } else {
        if (!disabled_set.contains(eff_name)) {
            const k = try alloc.dupe(u8, eff_name);
            disabled_set.put(alloc, k, {}) catch |err| {
                alloc.free(k);
                return err;
            };
            try writePluginDisabledSet(alloc, io, canonical_plugins, &disabled_set);
        }
    }
}

fn removeInstalledPluginImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    global_dir: []const u8,
    raw_name: []const u8,
) !bool {
    const eff_name = if (resolveOfficialPlugin(raw_name)) |spec| spec.name else raw_name;
    if (!isValidPluginName(eff_name)) return error.InvalidPluginName;

    const plugins_raw = try std.fs.path.join(alloc, &.{ global_dir, "plugins" });
    defer alloc.free(plugins_raw);
    const canonical_plugins = verifyTrustedConfigRootAlloc(alloc, io, plugins_raw) catch |err| switch (err) {
        error.UntrustedConfigRoot => return false,
        else => return err,
    };
    defer alloc.free(canonical_plugins);

    const target_dir = try std.fs.path.join(alloc, &.{ canonical_plugins, eff_name });
    defer alloc.free(target_dir);

    const lst = std.Io.Dir.cwd().statFile(io, target_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (lst.kind == .sym_link) return error.UnsafeSymlinkEscape;

    var disabled_set = loadPluginDisabledSet(alloc, io, canonical_plugins) catch std.StringHashMapUnmanaged(void).empty;
    defer freePluginDisabledSet(alloc, &disabled_set);
    if (disabled_set.fetchRemove(eff_name)) |old| {
        alloc.free(old.key);
        writePluginDisabledSet(alloc, io, canonical_plugins, &disabled_set) catch {};
    }

    try std.Io.Dir.cwd().deleteTree(io, target_dir);
    return true;
}

fn resolveHomeDir(cli_cfg: CliOverrides) []const u8 {
    if (cli_cfg.home_dir) |h| return h;
    for (cli_cfg.env_pairs) |pair| {
        if (std.mem.eql(u8, pair.key, "HOME") and pair.value.len > 0) return pair.value;
    }
    return "";
}

const CANONICAL_CONFIG_ALIAS_MAP = std.StaticStringMap([]const u8).initComptime(.{
    .{ "endpoint", "llm.endpoint" },
    .{ "base_url", "llm.endpoint" },
    .{ "provider.base_url", "llm.endpoint" },
    .{ "api_key", "llm.api_key" },
    .{ "provider.api_key", "llm.api_key" },
    .{ "proxy", "llm.proxy" },
    .{ "allow_hosts", "net.allow_hosts" },
    .{ "global_deny_tools", "deny" },
    .{ "policy.deny", "deny" },
    .{ "hooks", "hooks.enabled" },
    .{ "mcp", "mcp.enabled" },
    .{ "mcpServers", "mcp.enabled" },
    .{ "running_queue_mode", "input.running_queue_mode" },
    .{ "theme", "tui.theme" },
    .{ "view", "tui.view" },
    .{ "permissions", "permission_mode" },
    .{ "sandbox_enforcement", "sandbox.enforcement" },
    .{ "shimmer", "tui.shimmer" },
    .{ "exit_summary", "tui.exit_summary" },
});

fn canonicalConfigKey(raw: []const u8) []const u8 {
    return CANONICAL_CONFIG_ALIAS_MAP.get(raw) orelse raw;
}

fn isAlwaysProjectLocked(key: []const u8) bool {
    if (std.mem.eql(u8, key, "provider") or
        std.mem.eql(u8, key, "providers") or
        std.mem.eql(u8, key, "llm.endpoint") or
        std.mem.eql(u8, key, "llm.api_key") or
        std.mem.eql(u8, key, "llm.proxy") or
        std.mem.eql(u8, key, "net.allow_hosts") or
        std.mem.eql(u8, key, "deny") or
        std.mem.eql(u8, key, "diagnostic_dir") or
        std.mem.eql(u8, key, "executable_paths") or
        (std.mem.startsWith(u8, key, "models.") and std.mem.endsWith(u8, key, ".endpoint")))
    {
        return true;
    }
    inline for (SCALAR_CONFIG_SPECS) |spec| {
        if (spec.always_project_locked and std.mem.eql(u8, key, spec.key)) return true;
    }
    return false;
}

fn writeScalarJsonValue(self: *const ConfigStore, comptime spec: ConfigScalarSpec, w: *std.Io.Writer) !void {
    const val = @field(self, spec.field_name);
    switch (@typeInfo(@TypeOf(val))) {
        .@"enum" => try w.print("\"{s}\"", .{formatEnumStorage(val)}),
        .bool => try w.print("{}", .{val}),
        .int => try w.print("{d}", .{val}),
        else => @compileError("unsupported scalar config field type"),
    }
}

fn eqlNormalizedHyphen(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca == cb) continue;
        if ((ca == '-' or ca == '_') and (cb == '-' or cb == '_')) continue;
        return false;
    }
    return true;
}

fn setProvenance(store: *ConfigStore, key: []const u8, source: ConfigSource, locked: bool) !void {
    if (store.provenance.getPtr(key)) |ptr| {
        ptr.source = source;
        ptr.locked = locked;
        return;
    }
    const owned_key = try store.l0.dupe(u8, key);
    errdefer store.l0.free(owned_key);
    try store.provenance.put(store.l0, owned_key, .{
        .source = source,
        .locked = locked,
        .rejected_project_override = false,
    });
}

fn recordRejection(store: *ConfigStore, key: []const u8, source: ConfigSource, reason: []const u8) !void {
    if (store.provenance.getPtr(key)) |ptr| {
        ptr.rejected_project_override = true;
    } else {
        const owned_k = try store.l0.dupe(u8, key);
        errdefer store.l0.free(owned_k);
        try store.provenance.put(store.l0, owned_k, .{
            .source = .builtin,
            .locked = true,
            .rejected_project_override = true,
        });
    }
    const rk = try store.l0.dupe(u8, key);
    errdefer store.l0.free(rk);
    const rr = try store.l0.dupe(u8, reason);
    errdefer store.l0.free(rr);
    try store.rejections.append(store.l0, .{
        .key = rk,
        .attempted_source = source,
        .reason = rr,
    });
}

fn putProviderOwned(store: *ConfigStore, cfg: ProviderConfig) !void {
    const id_owned = try store.l0.dupe(u8, cfg.id);
    errdefer store.l0.free(id_owned);
    const url_owned = try store.l0.dupe(u8, cfg.base_url);
    errdefer store.l0.free(url_owned);
    const key_owned = try store.l0.dupe(u8, cfg.api_key);
    errdefer store.l0.free(key_owned);
    const auth_owned = try store.l0.dupe(u8, cfg.auth);
    errdefer store.l0.free(auth_owned);
    const name_owned = try store.l0.dupe(u8, cfg.display_name);
    errdefer store.l0.free(name_owned);
    const manual_owned = try store.l0.dupe(u8, cfg.manual_model);
    errdefer store.l0.free(manual_owned);

    if (store.providers.fetchRemove(id_owned)) |old| {
        freeProviderConfig(store.l0, old.value);
    }
    try store.providers.put(store.l0, id_owned, .{
        .id = id_owned,
        .base_url = url_owned,
        .api_key = key_owned,
        .auth = auth_owned,
        .enabled = cfg.enabled,
        .display_name = name_owned,
        .manual_model = manual_owned,
        .source = cfg.source,
    });
}

fn freeProviderConfig(l0: std.mem.Allocator, p: ProviderConfig) void {
    l0.free(p.id);
    l0.free(p.base_url);
    l0.free(p.api_key);
    l0.free(p.auth);
    l0.free(p.display_name);
    l0.free(p.manual_model);
}

fn syncActiveEndpointAndKeyFromProvider(store: *ConfigStore, provider_id: []const u8, source: ConfigSource) !void {
    const p = store.providers.get(provider_id) orelse return;
    const ep_respect = if (store.provenance.get("llm.endpoint")) |pr| @backingInt(source) >= @backingInt(pr.source) else true;
    if (ep_respect) {
        const ep_dup = try store.l0.dupe(u8, p.base_url);
        if (store.endpoint.len > 0) store.l0.free(store.endpoint);
        store.endpoint = ep_dup;
        try setProvenance(store, "llm.endpoint", source, true);
    }
    const key_respect = if (store.provenance.get("llm.api_key")) |pr| @backingInt(source) >= @backingInt(pr.source) else true;
    if (key_respect) {
        const key_dup = try store.l0.dupe(u8, p.api_key);
        store.l0.free(store.api_key);
        store.api_key = key_dup;
        try setProvenance(store, "llm.api_key", source, true);
    }
}

fn migrateBuiltinModelsToProvider(store: *ConfigStore, new_provider_id: []const u8) !void {
    var list: std.ArrayList(ModelProfile) = .empty;
    defer {
        for (list.items) |p| freeModelProfile(store.l0, p);
        list.deinit(store.l0);
    }
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(store.l0);

    var it = store.models.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.source == .builtin and std.mem.eql(u8, e.value_ptr.provider_id, default_provider_id)) {
            const ep_copy: ?[]const u8 = if (e.value_ptr.endpoint) |ep| try store.l0.dupe(u8, ep) else null;
            errdefer if (ep_copy) |ep| store.l0.free(ep);
            try list.append(store.l0, .{
                .alias = try store.l0.dupe(u8, e.value_ptr.alias),
                .api_model_id = try store.l0.dupe(u8, e.value_ptr.api_model_id),
                .context_window = e.value_ptr.context_window,
                .max_output_tokens = e.value_ptr.max_output_tokens,
                .supports_vision = e.value_ptr.supports_vision,
                .supports_reasoning_effort = e.value_ptr.supports_reasoning_effort,
                .endpoint = ep_copy,
                .source = e.value_ptr.source,
                .provider_id = try store.l0.dupe(u8, new_provider_id),
                .default_effort = e.value_ptr.default_effort,
                .discovered = e.value_ptr.discovered,
            });
            try keys.append(store.l0, e.key_ptr.*);
        }
    }
    for (keys.items) |k| {
        if (store.models.fetchRemove(k)) |old| {
            store.l0.free(old.key);
            freeModelProfile(store.l0, old.value);
        }
    }
    for (list.items) |p| {
        try putModelProfileOwned(store, p);
    }
}

fn putModelProfileOwned(store: *ConfigStore, profile: ModelProfile) !void {
    const prov_id = if (profile.provider_id.len > 0) profile.provider_id else store.active_provider;
    const comp_key = try store.l0.print("{s}/{s}", .{ prov_id, profile.alias });
    errdefer store.l0.free(comp_key);
    const alias_owned = try store.l0.dupe(u8, profile.alias);
    errdefer store.l0.free(alias_owned);
    const api_owned = try store.l0.dupe(u8, profile.api_model_id);
    errdefer store.l0.free(api_owned);
    const prov_owned = try store.l0.dupe(u8, prov_id);
    errdefer store.l0.free(prov_owned);
    const ep_owned: ?[]const u8 = if (profile.endpoint) |ep| try store.l0.dupe(u8, ep) else null;
    errdefer if (ep_owned) |ep| store.l0.free(ep);

    if (store.models.fetchRemove(comp_key)) |old| {
        store.l0.free(old.key);
        freeModelProfile(store.l0, old.value);
    }

    try store.models.put(store.l0, comp_key, .{
        .alias = alias_owned,
        .api_model_id = api_owned,
        .context_window = profile.context_window,
        .max_output_tokens = profile.max_output_tokens,
        .supports_vision = profile.supports_vision,
        .supports_reasoning_effort = profile.supports_reasoning_effort,
        .endpoint = ep_owned,
        .source = profile.source,
        .provider_id = prov_owned,
        .default_effort = profile.default_effort,
        .discovered = profile.discovered,
    });
}

fn freeModelProfile(l0: std.mem.Allocator, p: ModelProfile) void {
    l0.free(p.alias);
    l0.free(p.api_model_id);
    l0.free(p.provider_id);
    if (p.endpoint) |ep| l0.free(ep);
}

fn appendUniqueString(list: *std.ArrayList([]const u8), l0: std.mem.Allocator, val: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, val)) return;
    }
    try list.append(l0, try l0.dupe(u8, val));
}

fn applyKeyIgnorePolicy(store: *ConfigStore, key: []const u8, value: []const u8, source: ConfigSource) !void {
    // A blank legacy alias must not mask a provider URL saved by setup.
    if (source == .global and std.mem.eql(u8, canonicalConfigKey(key), "llm.endpoint") and
        std.mem.trim(u8, value, " \t\r\n").len == 0) return;
    store.setKey(key, value, source) catch |err| switch (err) {
        error.PolicyLocked, error.UnknownConfigKey, error.InvalidConfigValue => return,
        else => return err,
    };
}

fn applyJsonScalarValue(store: *ConfigStore, key: []const u8, val: std.json.Value, source: ConfigSource) !void {
    switch (val) {
        .string => |s| try applyKeyIgnorePolicy(store, key, s, source),
        .bool => |b| try applyKeyIgnorePolicy(store, key, if (b) "true" else "false", source),
        .integer => |n| if (n >= 0) {
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
            try applyKeyIgnorePolicy(store, key, s, source);
        },
        else => {},
    }
}

fn appendFileExcludes(store: *ConfigStore, value: std.json.Value) !void {
    switch (value) {
        .array => |list| for (list.items) |entry| {
            if (entry == .string) try appendFileExcludes(store, entry);
        },
        .object => |map| {
            var it = map.iterator();
            while (it.next()) |pair| {
                if (pair.value_ptr.* == .bool and pair.value_ptr.bool)
                    try appendFileExcludes(store, .{ .string = pair.key_ptr.* });
            }
        },
        .string => |text| {
            if (text.len == 0) return;
            const copy = try store.l0.dupe(u8, text);
            errdefer store.l0.free(copy);
            try store.reference_excludes.append(store.l0, copy);
        },
        else => {},
    }
}

fn mergeJsonObject(store: *ConfigStore, obj: std.json.ObjectMap, source: ConfigSource) !void {
    if (obj.get("files.exclude")) |v| try appendFileExcludes(store, v);
    if (obj.get("files")) |files| {
        if (files == .object) if (files.object.get("exclude")) |v| try appendFileExcludes(store, v);
    }
    if (obj.get("providers")) |provs_val| {
        if (source == .project) {
            try recordRejection(store, "providers", source, "Locked by V3-Model 5: project layer cannot configure providers");
        } else if (provs_val == .object) {
            var pit = provs_val.object.iterator();
            while (pit.next()) |entry| {
                const pid = entry.key_ptr.*;
                if (entry.value_ptr.* != .object) continue;
                const pobj = entry.value_ptr.*.object;
                const burl = getJsonStr(pobj, "base_url") orelse getJsonStr(pobj, "endpoint") orelse continue;
                const auth = getJsonStr(pobj, "auth");
                const akey = getJsonStr(pobj, "api_key");
                store.upsertProvider(pid, burl, akey, auth, source) catch continue;
                try store.setProviderOptions(pid, getJsonBool(pobj, "enabled"), getJsonStr(pobj, "display_name"));
                if (getJsonStr(pobj, "manual_model")) |model| try store.setManualModel(pid, model);
            }
        }
    }

    if (obj.get("provider")) |prov_val| {
        if (source == .project) {
            try recordRejection(store, "provider", source, "Locked by V3-Model 5: project layer cannot switch provider");
        } else switch (prov_val) {
            .string => |pid| {
                store.selectProvider(pid, source) catch {};
            },
            .object => |pobj| {
                // Legacy single-provider object migration: map into "default" unless custom "providers" already selected
                const burl = getJsonStr(pobj, "base_url") orelse getJsonStr(pobj, "endpoint") orelse default_endpoint_url;
                const auth = getJsonStr(pobj, "auth");
                const akey = getJsonStr(pobj, "api_key");
                if (burl.len == 0 and akey != null and obj.get("providers") == null) {
                    try applyKeyIgnorePolicy(store, "llm.api_key", akey.?, source);
                } else {
                    store.upsertProvider(default_provider_id, burl, akey, auth, source) catch {};
                }
                if (obj.get("providers") == null) {
                    store.selectProvider(default_provider_id, source) catch {};
                }
            },
            else => {},
        }
    }

    if (getJsonStr(obj, "model")) |v| try applyKeyIgnorePolicy(store, "model", v, source);
    if (getJsonStr(obj, "endpoint")) |v| try applyKeyIgnorePolicy(store, "llm.endpoint", v, source);
    if (getJsonStr(obj, "api_key")) |v| try applyKeyIgnorePolicy(store, "llm.api_key", v, source);
    if (getJsonStr(obj, "proxy")) |v| try applyKeyIgnorePolicy(store, "llm.proxy", v, source);
    if (getJsonStr(obj, "provider.base_url")) |v| try applyKeyIgnorePolicy(store, "provider.base_url", v, source);
    if (getJsonStr(obj, "provider.api_key")) |v| try applyKeyIgnorePolicy(store, "provider.api_key", v, source);
    if (getJsonStr(obj, "llm.endpoint")) |v| try applyKeyIgnorePolicy(store, "llm.endpoint", v, source);
    if (getJsonStr(obj, "llm.api_key")) |v| try applyKeyIgnorePolicy(store, "llm.api_key", v, source);
    if (getJsonStr(obj, "llm.proxy")) |v| try applyKeyIgnorePolicy(store, "llm.proxy", v, source);

    // Schema-driven flat dotted keys & nested section keys
    inline for (SCALAR_CONFIG_SPECS) |spec| {
        if (obj.get(spec.key)) |v| {
            try applyJsonScalarValue(store, spec.key, v, source);
        }
        if (spec.json_section) |sec| {
            if (obj.get(sec)) |sec_val| {
                if (sec_val == .object) {
                    if (sec_val.object.get(spec.json_leaf)) |lv| {
                        try applyJsonScalarValue(store, spec.key, lv, source);
                    }
                }
            }
        }
    }

    if (obj.get("sandbox")) |sb_val| {
        if (sb_val == .object) {
            if (sb_val.object.get("mode")) |mv| {
                try applyJsonScalarValue(store, "sandbox", mv, source);
            }
        }
    }

    if (obj.get("llm")) |llm_val| {
        if (llm_val == .object) {
            if (getJsonStr(llm_val.object, "endpoint")) |v| try applyKeyIgnorePolicy(store, "llm.endpoint", v, source);
            if (getJsonStr(llm_val.object, "api_key")) |v| try applyKeyIgnorePolicy(store, "llm.api_key", v, source);
            if (getJsonStr(llm_val.object, "proxy")) |v| try applyKeyIgnorePolicy(store, "llm.proxy", v, source);
        }
    }

    if (obj.get("net")) |net_val| {
        if (net_val == .object) {
            if (net_val.object.get("allow_hosts")) |ah| {
                if (ah == .array) {
                    for (ah.array.items) |h| {
                        if (h == .string) try applyKeyIgnorePolicy(store, "net.allow_hosts", h.string, source);
                    }
                }
            }
        }
    }

    if (obj.get("deny")) |deny_val| {
        if (deny_val == .array) {
            if (source == .project) {
                try recordRejection(store, "deny", source, "Locked by V3-Model 5: project layer cannot modify global deny list");
            } else {
                for (deny_val.array.items) |item| {
                    if (item == .string) try applyKeyIgnorePolicy(store, "deny", item.string, source);
                }
            }
        }
    }

    if (obj.get("hooks")) |hooks_val| {
        if (!(hooks_val == .object and getJsonBool(hooks_val.object, "enabled") != null)) {
            if (source == .project) {
                try recordRejection(store, "hooks.enabled", source, "Locked by V3-Model 5: project layer cannot configure hooks");
            }
        }
    }

    if (obj.get("mcp")) |mcp_val| {
        if (!(mcp_val == .object and getJsonBool(mcp_val.object, "enabled") != null)) {
            if (source == .project) {
                try recordRejection(store, "mcp.enabled", source, "Locked by V3-Model 5: project layer cannot configure mcp");
            }
        }
    }

    if (obj.get("mcpServers") != null and source == .project) {
        try recordRejection(store, "mcp.enabled", source, "Locked by V3-Model 5: project layer cannot register mcpServers");
    }

    if (obj.get("models")) |models_val| {
        if (models_val == .object) {
            var it = models_val.object.iterator();
            while (it.next()) |entry| {
                const raw_alias = entry.key_ptr.*;
                if (entry.value_ptr.* != .object) continue;
                const pobj = entry.value_ptr.*.object;

                const resolved = store.resolveProviderModel(raw_alias);
                const prov_id_raw = if (source == .project)
                    store.active_provider
                else
                    getJsonStr(pobj, "provider") orelse resolved.provider;
                const alias = if (resolved.provider_explicit and source != .project) resolved.model else raw_alias;

                const existing = store.getModelProfileForProvider(prov_id_raw, alias);
                const prev_source = if (existing) |e| e.source else .builtin;
                if (existing != null and @backingInt(source) < @backingInt(prev_source)) {
                    continue;
                }

                // Project layer can NEVER override models.<alias>.endpoint (V3-Model 5)
                var eff_endpoint: ?[]const u8 = if (existing) |e| e.endpoint else null;
                if (getJsonStr(pobj, "endpoint")) |ep| {
                    if (source == .project) {
                        const reject_key = try store.l0.print("models.{s}.endpoint", .{raw_alias});
                        defer store.l0.free(reject_key);
                        try recordRejection(store, reject_key, source, "Locked by V3-Model 5: project layer cannot override model profile endpoint");
                    } else {
                        eff_endpoint = ep;
                    }
                }

                const api_id = getJsonStr(pobj, "api_model_id") orelse
                    if (existing) |e| e.api_model_id else alias;
                const ctx_win: u32 = if (pobj.get("context_window")) |cw|
                    if (cw == .integer and cw.integer > 0) @intCast(cw.integer) else (if (existing) |e| e.context_window else 262_144)
                else if (existing) |e|
                    e.context_window
                else
                    262_144;
                const max_out: u32 = if (pobj.get("max_output_tokens")) |mo|
                    if (mo == .integer and mo.integer > 0) @intCast(mo.integer) else (if (existing) |e| e.max_output_tokens else 32_768)
                else if (existing) |e|
                    e.max_output_tokens
                else
                    32_768;
                const vision = getJsonBool(pobj, "supports_vision") orelse
                    if (existing) |e| e.supports_vision else true;
                const reasoning = getJsonBool(pobj, "supports_reasoning_effort") orelse
                    if (existing) |e| e.supports_reasoning_effort else true;

                // Copy eff_endpoint & strings before putModelProfileOwned frees `existing`
                const ep_tmp: ?[]u8 = if (eff_endpoint) |ep| try store.l0.dupe(u8, ep) else null;
                defer if (ep_tmp) |ep| store.l0.free(ep);
                const api_tmp = try store.l0.dupe(u8, api_id);
                defer store.l0.free(api_tmp);
                const prov_tmp = try store.l0.dupe(u8, prov_id_raw);
                defer store.l0.free(prov_tmp);

                try putModelProfileOwned(store, .{
                    .alias = alias,
                    .api_model_id = api_tmp,
                    .context_window = ctx_win,
                    .max_output_tokens = max_out,
                    .supports_vision = vision,
                    .supports_reasoning_effort = reasoning,
                    .endpoint = ep_tmp,
                    .provider_id = prov_tmp,
                    .source = source,
                });
            }
        }
    }
}

fn applyCredentialsJson(store: *ConfigStore, raw: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, store.l0, raw, .{
        .ignore_unknown_fields = true,
    }) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = parsed.value.object;
    if (obj.get("providers")) |provs_val| {
        if (provs_val == .object) {
            var it = provs_val.object.iterator();
            while (it.next()) |e| {
                const pid = e.key_ptr.*;
                if (e.value_ptr.* != .object) continue;
                const k = getJsonStr(e.value_ptr.*.object, "api_key") orelse continue;
                if (k.len == 0) continue;
                if (store.providers.getPtr(pid)) |p| {
                    store.l0.free(p.api_key);
                    p.api_key = try store.l0.dupe(u8, k);
                    if (std.mem.eql(u8, pid, store.active_provider)) {
                        try syncActiveEndpointAndKeyFromProvider(store, pid, .global);
                    }
                }
            }
        }
    }
    if (getJsonStr(obj, "api_key")) |k| {
        if (k.len > 0 and store.api_key.len == 0) {
            try store.setKey("llm.api_key", k, .global);
        }
    }
}

fn parseBool(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "0")) return false;
    return null;
}

fn getJsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn getJsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    if (obj.get(key)) |v| {
        if (v == .bool) return v.bool;
    }
    return null;
}

fn normalizePathInto(path: []const u8, buf: []u8) []const u8 {
    if (path.len == 0) return "";
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < path.len and out_len < buf.len) : (i += 1) {
        const ch = if (path[i] == '\\') '/' else path[i];
        if (ch == '/' and out_len > 0 and buf[out_len - 1] == '/') continue;
        buf[out_len] = ch;
        out_len += 1;
    }
    while (out_len > 1 and buf[out_len - 1] == '/') {
        out_len -= 1;
    }
    return buf[0..out_len];
}

fn normalizePathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [4096]u8 = undefined;
    if (path.len <= buf.len) {
        return alloc.dupe(u8, normalizePathInto(path, &buf));
    }
    return alloc.dupe(u8, path);
}

fn writeAtomicTextFile(io: std.Io, path: []const u8, bytes: []const u8, secret_0600: bool) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    if (!std.mem.eql(u8, parent, ".")) {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    var dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);

    const base_name = std.fs.path.basename(path);
    var atomic = try dir.createFileAtomic(io, base_name, .{
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);

    if (secret_0600) {
        _ = std.posix.system.fchmod(atomic.file.handle, 0o600);
    }
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
    _ = std.posix.system.fsync(dir.handle);
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn isTokenChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.' or ch == '=' or ch == '+' or ch == '/';
}

fn matchPrefixedSecret(slice: []const u8) ?usize {
    const prefixes = [_]struct { p: []const u8, min_tail: usize }{
        .{ .p = "github_pat_", .min_tail = 12 },
        .{ .p = "sk-", .min_tail = 8 },
        .{ .p = "ghp_", .min_tail = 12 },
        .{ .p = "gho_", .min_tail = 12 },
        .{ .p = "AIza", .min_tail = 12 },
    };
    for (prefixes) |spec| {
        if (std.mem.startsWith(u8, slice, spec.p)) {
            if (std.mem.startsWith(u8, slice, redacted_marker)) return null;
            var j: usize = spec.p.len;
            while (j < slice.len and (std.ascii.isAlphanumeric(slice[j]) or slice[j] == '_' or slice[j] == '-')) : (j += 1) {}
            if (j >= spec.p.len + spec.min_tail) return j;
        }
    }
    return null;
}

const JsonSecretSpan = struct {
    value_start: usize,
    value_end: usize,
};

fn matchJsonSecretField(input: []const u8, pos: usize) ?JsonSecretSpan {
    const keys = [_][]const u8{ "\"api_key\"", "\"apiKey\"", "\"access_token\"" };
    for (keys) |k| {
        if (std.mem.startsWith(u8, input[pos..], k)) {
            var j = pos + k.len;
            while (j < input.len and (input[j] == ' ' or input[j] == '\t')) : (j += 1) {}
            if (j >= input.len or input[j] != ':') return null;
            j += 1;
            while (j < input.len and (input[j] == ' ' or input[j] == '\t')) : (j += 1) {}
            if (j >= input.len or input[j] != '"') return null;
            j += 1;
            const val_start = j;
            while (j < input.len and input[j] != '"') : (j += 1) {
                if (input[j] == '\\' and j + 1 < input.len) j += 1;
            }
            if (j >= input.len) return null;
            return .{ .value_start = val_start, .value_end = j };
        }
    }
    return null;
}

fn readOptionalTextFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_bytes +| 1)) catch null;
}

fn isProjectRoot(io: std.Io, path: []const u8) bool {
    const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    defer dir.close(io);
    if (dir.statFile(io, ".zbit", .{}) catch null) |marker| {
        if (marker.kind == .directory) return true;
    }

    // Worktrees and submodules can point to an absolute or checkout-relative gitdir.
    const git = dir.statFile(io, ".git", .{}) catch return false;
    const prefix = "gitdir: ";
    var buf: [std.fs.max_path_bytes + prefix.len + 2]u8 = undefined;
    const target = switch (git.kind) {
        .directory => ".git",
        .file => blk: {
            const data = dir.readFile(io, ".git", &buf) catch return false;
            if (data.len == buf.len or !std.mem.startsWith(u8, data, prefix)) return false;
            const dest = std.mem.trimEnd(u8, data[prefix.len..], "\r\n");
            if (dest.len == 0 or std.mem.findAny(u8, dest, "\x00\r\n") != null) return false;
            break :blk dest;
        },
        else => return false,
    };

    // A directory containing only .git/info/exclude is not a repository.
    const git_dir = dir.openDir(io, target, .{}) catch return false;
    defer git_dir.close(io);
    const head = git_dir.statFile(io, "HEAD", .{}) catch return false;
    return head.kind == .file;
}

fn findRepoRootAlloc(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8) ![]u8 {
    const normalized = try normalizePathAlloc(alloc, cwd);
    errdefer alloc.free(normalized);

    var cur: []const u8 = normalized;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (isProjectRoot(io, cur)) return alloc.realloc(normalized, cur.len);
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }

    // Without a project marker, only load context from cwd.
    return normalized;
}

fn collectParentToChildChain(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, out: *std.ArrayList([]const u8)) !void {
    const repo_root = try findRepoRootAlloc(alloc, io, cwd);
    defer alloc.free(repo_root);

    var reversed: std.ArrayList([]const u8) = .empty;
    defer {
        for (reversed.items) |d| alloc.free(d);
        reversed.deinit(alloc);
    }

    var cur = try normalizePathAlloc(alloc, cwd);
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        try reversed.append(alloc, cur);
        if (std.mem.eql(u8, cur, repo_root)) break;
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = try alloc.dupe(u8, parent);
    }

    // Reverse into parent -> child deterministic order
    var idx = reversed.items.len;
    while (idx > 0) {
        idx -= 1;
        try out.append(alloc, try alloc.dupe(u8, reversed.items[idx]));
    }
}

fn appendContextFileIfExists(
    alloc: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    seen: *std.ArrayList([]const u8),
    dir_path: []const u8,
    filename: []const u8,
) !void {
    const full = try std.fs.path.join(alloc, &.{ dir_path, filename });
    defer alloc.free(full);

    for (seen.items) |p| {
        if (std.mem.eql(u8, p, full)) return;
    }

    const content = readOptionalTextFile(io, alloc, full, max_context_file_bytes) orelse return;
    defer alloc.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return;

    try seen.append(alloc, try alloc.dupe(u8, full));
    try writer.print("<!-- context: {s} -->\n{s}\n\n", .{ full, trimmed });
}

fn capMemoryIndex(alloc: std.mem.Allocator, content: []const u8, max_lines: usize, max_bytes: usize) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();

    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        if (line_count >= max_lines) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        // Skip final trailing empty element after terminating newline
        if (line.len == 0 and it.peek() == null) break;

        const cur_len = w.written().len;
        const sep_len: usize = if (line_count > 0) 1 else 0;
        if (cur_len + sep_len >= max_bytes) break;

        const avail = max_bytes - (cur_len + sep_len);
        if (sep_len > 0) try w.writer.writeByte('\n');

        if (line.len <= avail) {
            try w.writer.writeAll(line);
        } else {
            const safe_end = utf8SafePrefixLen(line, avail);
            try w.writer.writeAll(line[0..safe_end]);
            line_count += 1;
            break;
        }
        line_count += 1;
    }

    return w.toOwnedSlice();
}

fn utf8SafePrefixLen(s: []const u8, max_len: usize) usize {
    if (s.len <= max_len) return s.len;
    var end = max_len;
    // Back off continuation bytes (10xxxxxx) so we never split a UTF-8 codepoint
    while (end > 0 and (s[end] & 0b1100_0000) == 0b1000_0000) {
        end -= 1;
    }
    return end;
}

fn matchGlob(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0 or std.mem.eql(u8, pattern, "*")) return true;
    var p_idx: usize = 0;
    var t_idx: usize = 0;
    var star_idx: ?usize = null;
    var match_idx: usize = 0;

    while (t_idx < text.len) {
        if (p_idx < pattern.len and (pattern[p_idx] == '?' or pattern[p_idx] == text[t_idx])) {
            p_idx += 1;
            t_idx += 1;
        } else if (p_idx < pattern.len and pattern[p_idx] == '*') {
            star_idx = p_idx;
            match_idx = t_idx;
            p_idx += 1;
        } else if (star_idx) |si| {
            p_idx = si + 1;
            match_idx += 1;
            t_idx = match_idx;
        } else {
            return false;
        }
    }
    while (p_idx < pattern.len and pattern[p_idx] == '*') : (p_idx += 1) {}
    return p_idx == pattern.len;
}

fn ruleMatchesPayload(rule: RuleHook, payload: HookPayload) bool {
    if (!matchGlob(rule.tool_pattern, payload.tool_name)) return false;
    if (rule.args_contains.len > 0) {
        const in_args = std.mem.indexOf(u8, payload.args_json, rule.args_contains) != null;
        const in_out = std.mem.indexOf(u8, payload.output_text, rule.args_contains) != null;
        if (!in_args and !in_out) return false;
    }
    if (rule.path_prefix.len > 0) {
        const in_path = std.mem.startsWith(u8, payload.path, rule.path_prefix);
        const in_args = std.mem.indexOf(u8, payload.args_json, rule.path_prefix) != null;
        if (!in_path and !in_args) return false;
    }
    return true;
}

fn ruleToDecision(point: HookPoint, rule: RuleHook) HookDecision {
    return switch (rule.action) {
        .allow => .allow,
        .ask => .{ .ask = if (rule.value.len > 0) rule.value else "Approval required by rule hook." },
        .deny => .{ .deny = if (rule.value.len > 0) rule.value else "Blocked by rule hook." },
        .modify => if (point == .pre_tool or point == .post_tool)
            .{ .modify = rule.value }
        else
            .allow,
        .inject_context => .{ .inject_context = rule.value },
    };
}

fn cloneRuleHook(l0: std.mem.Allocator, rule: RuleHook) !RuleHook {
    const id = try l0.dupe(u8, rule.id);
    errdefer l0.free(id);
    const tp = try l0.dupe(u8, rule.tool_pattern);
    errdefer l0.free(tp);
    const ac = try l0.dupe(u8, rule.args_contains);
    errdefer l0.free(ac);
    const pp = try l0.dupe(u8, rule.path_prefix);
    errdefer l0.free(pp);
    const val = try l0.dupe(u8, rule.value);
    errdefer l0.free(val);

    return .{
        .id = id,
        .point = rule.point,
        .tool_pattern = tp,
        .args_contains = ac,
        .path_prefix = pp,
        .action = rule.action,
        .value = val,
        .source = rule.source,
    };
}

fn freeRuleHook(l0: std.mem.Allocator, r: RuleHook) void {
    l0.free(r.id);
    l0.free(r.tool_pattern);
    l0.free(r.args_contains);
    l0.free(r.path_prefix);
    l0.free(r.value);
}

fn parseHookPoint(s: []const u8) ?HookPoint {
    return std.meta.stringToEnum(HookPoint, s);
}

fn parseRuleAction(s: []const u8) ?RuleAction {
    if (std.mem.eql(u8, s, "allow")) return .allow;
    if (std.mem.eql(u8, s, "ask")) return .ask;
    if (std.mem.eql(u8, s, "deny")) return .deny;
    if (std.mem.eql(u8, s, "modify")) return .modify;
    if (std.mem.eql(u8, s, "inject_context")) return .inject_context;
    return null;
}

fn loadHooksJsonInto(mgr: *ExtManager, raw: []const u8, source: ConfigSource) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, mgr.l0, raw, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidHooksJson;
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidHooksJson;
    const rules_val = parsed.value.object.get("rules") orelse return;
    if (rules_val != .array) return;

    for (rules_val.array.items, 0..) |item, idx| {
        if (item != .object) continue;
        const obj = item.object;
        if (getJsonStr(obj, "type")) |t| {
            if (!std.mem.eql(u8, t, "rule")) continue;
        }
        const pt_str = getJsonStr(obj, "point") orelse continue;
        const point = parseHookPoint(pt_str) orelse continue;
        const act_str = getJsonStr(obj, "action") orelse continue;
        const action = parseRuleAction(act_str) orelse continue;

        var id_buf: [32]u8 = undefined;
        const id = getJsonStr(obj, "id") orelse (std.fmt.bufPrint(&id_buf, "rule_{d}", .{idx}) catch "rule");
        const tool_pat = getJsonStr(obj, "tool") orelse getJsonStr(obj, "tool_pattern") orelse "*";
        const args_sub = getJsonStr(obj, "args_contains") orelse "";
        const path_pref = getJsonStr(obj, "path_prefix") orelse "";
        const value = getJsonStr(obj, "value") orelse getJsonStr(obj, "reason") orelse "";

        try mgr.addRuleHook(.{
            .id = id,
            .point = point,
            .tool_pattern = tool_pat,
            .args_contains = args_sub,
            .path_prefix = path_pref,
            .action = action,
            .value = value,
            .source = source,
        });
    }
}

const FrontmatterMeta = struct {
    name: []const u8,
    description: []const u8,
    body: []const u8,
};

fn parseMarkdownFrontmatter(content: []const u8) FrontmatterMeta {
    var name: []const u8 = "";
    var description: []const u8 = "";
    var body: []const u8 = content;

    const trimmed_start = std.mem.trimStart(u8, content, "\xef\xbb\xbf"); // strip UTF-8 BOM if present
    if (std.mem.startsWith(u8, trimmed_start, "---\n") or std.mem.startsWith(u8, trimmed_start, "---\r\n")) {
        const after_open = if (std.mem.startsWith(u8, trimmed_start, "---\r\n"))
            trimmed_start[5..]
        else
            trimmed_start[4..];

        var pos: usize = 0;
        var found_close = false;
        while (pos < after_open.len) {
            const nl_opt = std.mem.indexOfScalarPos(u8, after_open, pos, '\n');
            const line_end = nl_opt orelse after_open.len;
            const line = std.mem.trimEnd(u8, after_open[pos..line_end], "\r");
            const next_pos = if (nl_opt) |nl| nl + 1 else after_open.len;

            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) {
                body = std.mem.trimStart(u8, after_open[next_pos..], "\r\n");
                found_close = true;
                break;
            }
            if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                const k = std.mem.trim(u8, line[0..colon], " \t");
                const v_raw = std.mem.trim(u8, line[colon + 1 ..], " \t");
                const v = std.mem.trim(u8, v_raw, "\"'");
                if (std.mem.eql(u8, k, "name") and v.len > 0) {
                    name = v;
                } else if (std.mem.eql(u8, k, "description") and v.len > 0) {
                    description = v;
                }
            }
            pos = next_pos;
        }
        if (!found_close) body = trimmed_start;
    }

    return .{ .name = name, .description = description, .body = body };
}

fn firstSummaryLine(body: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        return line[0..@min(line.len, 160)];
    }
    return "";
}

fn findSkillInSlice(slice: []const SkillEntry, name: []const u8) ?usize {
    for (slice, 0..) |s, i| {
        if (std.mem.eql(u8, s.name, name)) return i;
    }
    return null;
}

fn freeSkillList(l0: std.mem.Allocator, list: *std.ArrayList(SkillEntry)) void {
    for (list.items) |s| {
        l0.free(s.name);
        l0.free(s.description);
        l0.free(s.path);
    }
    list.deinit(l0);
    list.* = .empty;
}

fn scanSkillsDir(
    l0: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: ConfigSource,
    out: *std.ArrayList(SkillEntry),
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;

        const skill_file = try std.fs.path.join(l0, &.{ dir_path, entry.name, "SKILL.md" });
        defer l0.free(skill_file);

        // Read bounded header/file to extract ONLY metadata; body is immediately discarded (never pre-inlined).
        const raw = readOptionalTextFile(io, l0, skill_file, max_skill_body_bytes) orelse continue;
        defer l0.free(raw);

        const meta = parseMarkdownFrontmatter(raw);
        const eff_name = if (meta.name.len > 0) meta.name else entry.name;
        if (findSkillInSlice(out.items, eff_name) != null) continue; // Earlier search path wins

        const eff_desc = if (meta.description.len > 0) meta.description else firstSummaryLine(meta.body);

        const owned_name = try l0.dupe(u8, eff_name);
        errdefer l0.free(owned_name);
        const owned_desc = try l0.dupe(u8, eff_desc);
        errdefer l0.free(owned_desc);
        const owned_path = try l0.dupe(u8, skill_file);
        errdefer l0.free(owned_path);

        try out.append(l0, .{
            .name = owned_name,
            .description = owned_desc,
            .path = owned_path,
            .source = source,
        });
    }
}

fn isStrictDescendantPath(candidate: []const u8, ancestor: []const u8) bool {
    if (ancestor.len == 0 or candidate.len <= ancestor.len) return false;
    if (!std.mem.startsWith(u8, candidate, ancestor)) return false;
    return ancestor[ancestor.len - 1] == '/' or candidate[ancestor.len] == '/';
}

fn scanSkillsInto(mgr: *const ExtManager, io: std.Io, out: *std.ArrayList(SkillEntry)) !void {
    const l0 = mgr.l0;

    // Precedence: <cwd>/.zbit/skills -> <cwd>/.agents/skills -> ancestor <dir>/.agents/skills (under home) -> <global_dir>/skills -> <home_dir>/.agents/skills
    if (mgr.cwd.len > 0) {
        const p_zbit = try std.fs.path.join(l0, &.{ mgr.cwd, ".zbit", "skills" });
        defer l0.free(p_zbit);
        try scanSkillsDir(l0, io, p_zbit, .project, out);
    }

    if (mgr.cwd.len > 0) {
        const p_agents = try std.fs.path.join(l0, &.{ mgr.cwd, ".agents", "skills" });
        defer l0.free(p_agents);
        try scanSkillsDir(l0, io, p_agents, .project, out);
    }

    if (mgr.cwd.len > 0 and mgr.home_dir.len > 0) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs_cwd_n = std.Io.Dir.cwd().realPathFile(io, mgr.cwd, &cwd_buf) catch 0;
        const abs_home_n = std.Io.Dir.cwd().realPathFile(io, mgr.home_dir, &home_buf) catch 0;
        if (abs_cwd_n > 0 and abs_home_n > 0) {
            const abs_cwd = cwd_buf[0..abs_cwd_n];
            const abs_home = home_buf[0..abs_home_n];
            if (isStrictDescendantPath(abs_cwd, abs_home)) {
                var cur_opt = std.fs.path.dirname(abs_cwd);
                while (cur_opt) |anc| {
                    if (!isStrictDescendantPath(anc, abs_home)) break;
                    const anc_agents = try std.fs.path.join(l0, &.{ anc, ".agents", "skills" });
                    defer l0.free(anc_agents);
                    try scanSkillsDir(l0, io, anc_agents, .project, out);
                    cur_opt = std.fs.path.dirname(anc);
                }
            }
        }
    }

    if (mgr.global_dir.len > 0) {
        const g_skills = try std.fs.path.join(l0, &.{ mgr.global_dir, "skills" });
        defer l0.free(g_skills);
        try scanSkillsDir(l0, io, g_skills, .global, out);
    }

    if (mgr.home_dir.len > 0) {
        const h_skills = try std.fs.path.join(l0, &.{ mgr.home_dir, ".agents", "skills" });
        defer l0.free(h_skills);
        try scanSkillsDir(l0, io, h_skills, .global, out);
    }

    for (mgr.plugins.items) |pl| {
        if (!pl.enabled or pl.skills_rel.len == 0) continue;
        if (try resolvePluginSubdirAlloc(l0, io, pl.dir_path, pl.skills_rel)) |sub| {
            defer l0.free(sub);
            try scanSkillsDir(l0, io, sub, .plugin, out);
        }
    }

    std.mem.sort(SkillEntry, out.items, {}, struct {
        fn lt(_: void, a: SkillEntry, b: SkillEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
}

fn freeCommandList(l0: std.mem.Allocator, list: *std.ArrayList(CommandEntry)) void {
    for (list.items) |c| {
        l0.free(c.name);
        l0.free(c.description);
        l0.free(c.template);
        l0.free(c.path);
    }
    list.deinit(l0);
    list.* = .empty;
}

fn findCommandInSlice(slice: []const CommandEntry, name: []const u8) ?usize {
    for (slice, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    return null;
}

fn scanCommandsDir(
    l0: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: ConfigSource,
    out: *std.ArrayList(CommandEntry),
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;

        const cmd_file = try std.fs.path.join(l0, &.{ dir_path, entry.name });
        defer l0.free(cmd_file);

        const raw = readOptionalTextFile(io, l0, cmd_file, max_context_file_bytes) orelse continue;
        defer l0.free(raw);

        const meta = parseMarkdownFrontmatter(raw);
        const stem = entry.name[0 .. entry.name.len - ".md".len];
        const eff_name = if (meta.name.len > 0) meta.name else stem;
        if (findCommandInSlice(out.items, eff_name) != null) continue;

        const eff_desc = if (meta.description.len > 0) meta.description else firstSummaryLine(meta.body);

        const owned_name = try l0.dupe(u8, eff_name);
        errdefer l0.free(owned_name);
        const owned_desc = try l0.dupe(u8, eff_desc);
        errdefer l0.free(owned_desc);
        const owned_tpl = try l0.dupe(u8, meta.body);
        errdefer l0.free(owned_tpl);
        const owned_path = try l0.dupe(u8, cmd_file);
        errdefer l0.free(owned_path);

        try out.append(l0, .{
            .name = owned_name,
            .description = owned_desc,
            .template = owned_tpl,
            .path = owned_path,
            .source = source,
        });
    }
}

fn scanCommandsInto(mgr: *const ExtManager, io: std.Io, out: *std.ArrayList(CommandEntry)) !void {
    const l0 = mgr.l0;

    if (mgr.cwd.len > 0) {
        const p_cmds = try std.fs.path.join(l0, &.{ mgr.cwd, ".zbit", "commands" });
        defer l0.free(p_cmds);
        try scanCommandsDir(l0, io, p_cmds, .project, out);

        const p_root_cmds = try std.fs.path.join(l0, &.{ mgr.cwd, "commands" });
        defer l0.free(p_root_cmds);
        try scanCommandsDir(l0, io, p_root_cmds, .project, out);
    }

    if (mgr.global_dir.len > 0) {
        const g_cmds = try std.fs.path.join(l0, &.{ mgr.global_dir, "commands" });
        defer l0.free(g_cmds);
        try scanCommandsDir(l0, io, g_cmds, .global, out);
    }

    for (mgr.plugins.items) |pl| {
        if (!pl.enabled or pl.commands_rel.len == 0) continue;
        if (try resolvePluginSubdirAlloc(l0, io, pl.dir_path, pl.commands_rel)) |sub| {
            defer l0.free(sub);
            try scanCommandsDir(l0, io, sub, .plugin, out);
        }
    }

    std.mem.sort(CommandEntry, out.items, {}, struct {
        fn lt(_: void, a: CommandEntry, b: CommandEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
}

fn reloadListsWithSkills(
    self: *ExtManager,
    io: std.Io,
    fresh_skills: *std.ArrayList(SkillEntry),
) !void {
    var fresh_cmds: std.ArrayList(CommandEntry) = .empty;
    errdefer freeCommandList(self.l0, &fresh_cmds);
    try scanCommandsInto(self, io, &fresh_cmds);

    var fresh_agents: std.ArrayList(AgentDef) = .empty;
    errdefer freeAgentDefList(self.l0, &fresh_agents);
    var fresh_warnings: std.ArrayList(AgentWarning) = .empty;
    errdefer freeAgentWarningList(self.l0, &fresh_warnings);
    try scanAgentDefsInto(self, io, &fresh_agents, &fresh_warnings);

    freeSkillList(self.l0, &self.skills);
    self.skills = fresh_skills.*;
    fresh_skills.* = .empty;
    freeCommandList(self.l0, &self.commands);
    self.commands = fresh_cmds;
    freeAgentDefList(self.l0, &self.agent_defs);
    self.agent_defs = fresh_agents;
    freeAgentWarningList(self.l0, &self.agent_warnings);
    self.agent_warnings = fresh_warnings;
    updatePluginComponentCounts(self);
}

fn freeStringSlice(l0: std.mem.Allocator, items: []const []const u8) void {
    for (items) |s| l0.free(s);
    if (items.len > 0) l0.free(items);
}

fn freeAgentDef(l0: std.mem.Allocator, def: AgentDef) void {
    l0.free(def.name);
    l0.free(def.description);
    l0.free(def.system_prompt);
    freeStringSlice(l0, def.tools);
    freeStringSlice(l0, def.disallowed_tools);
    if (def.model) |m| l0.free(m);
    if (def.effort) |e| l0.free(e);
    if (def.source_path.len > 0) l0.free(def.source_path);
}

fn freeAgentDefList(l0: std.mem.Allocator, list: *std.ArrayList(AgentDef)) void {
    for (list.items) |def| freeAgentDef(l0, def);
    list.deinit(l0);
    list.* = .empty;
}

fn freeAgentWarningList(l0: std.mem.Allocator, list: *std.ArrayList(AgentWarning)) void {
    for (list.items) |w| {
        l0.free(w.path);
        l0.free(w.reason);
    }
    list.deinit(l0);
    list.* = .empty;
}

fn findAgentDefInSlice(slice: []const AgentDef, name: []const u8) ?usize {
    for (slice, 0..) |a, i| {
        if (std.mem.eql(u8, a.name, name)) return i;
    }
    return null;
}

fn appendAgentWarning(
    l0: std.mem.Allocator,
    warnings: *std.ArrayList(AgentWarning),
    path: []const u8,
    source: ConfigSource,
    reason: []const u8,
) !void {
    const owned_path = try l0.dupe(u8, path);
    errdefer l0.free(owned_path);
    const owned_reason = try l0.dupe(u8, reason);
    errdefer l0.free(owned_reason);
    try warnings.append(l0, .{
        .path = owned_path,
        .source = source,
        .reason = owned_reason,
    });
}

fn stripYamlInlineComment(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    var quote: enum { none, single, double } = .none;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const ch = trimmed[i];
        switch (quote) {
            .double => {
                if (ch == '\\' and i + 1 < trimmed.len) {
                    i += 1;
                } else if (ch == '"') {
                    quote = .none;
                }
            },
            .single => {
                if (ch == '\'' and i + 1 < trimmed.len and trimmed[i + 1] == '\'') {
                    i += 1;
                } else if (ch == '\'') {
                    quote = .none;
                }
            },
            .none => {
                if (ch == '"') {
                    quote = .double;
                } else if (ch == '\'') {
                    quote = .single;
                } else if (ch == '#' and (i == 0 or trimmed[i - 1] == ' ' or trimmed[i - 1] == '\t')) {
                    return std.mem.trimEnd(u8, trimmed[0..i], " \t");
                }
            },
        }
    }
    return trimmed;
}

const YamlBlockStyle = enum { literal, folded };

fn isYamlBlockScalarHeader(val: []const u8) ?YamlBlockStyle {
    if (val.len == 0) return null;
    const style: YamlBlockStyle = switch (val[0]) {
        '|' => .literal,
        '>' => .folded,
        else => return null,
    };
    var seen_chomp = false;
    var seen_indent = false;
    for (val[1..]) |ch| {
        if ((ch == '-' or ch == '+') and !seen_chomp) {
            seen_chomp = true;
        } else if (ch >= '1' and ch <= '9' and !seen_indent) {
            seen_indent = true;
        } else {
            return null;
        }
    }
    return style;
}

fn countLeadingIndent(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return i;
}

fn unquoteYamlScalar(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\''))) {
        return t[1 .. t.len - 1];
    }
    return t;
}

fn appendUniqueToolName(l0: std.mem.Allocator, list: *std.ArrayList([]const u8), raw_name: []const u8) !bool {
    const name = unquoteYamlScalar(raw_name);
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| {
        if (ch < 32 or ch == 127 or ch == ' ' or ch == '\t') return false;
    }
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    try list.append(l0, try l0.dupe(u8, name));
    return true;
}

fn parseInlineToolList(l0: std.mem.Allocator, raw: []const u8, out: *std.ArrayList([]const u8)) !bool {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return true;

    const inner = blk: {
        const starts_bracket = trimmed[0] == '[';
        const ends_bracket = trimmed[trimmed.len - 1] == ']';
        if (starts_bracket != ends_bracket) return false;
        if (starts_bracket) {
            break :blk std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
        }
        break :blk trimmed;
    };
    if (inner.len == 0) return true;

    var it = std.mem.splitScalar(u8, inner, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (t.len == 0) return false;
        if (!try appendUniqueToolName(l0, out, t)) return false;
    }
    return true;
}

fn isUntrustedAgentKey(key: []const u8) bool {
    const untrusted = [_][]const u8{
        "endpoint",
        "llm.endpoint",
        "api_key",
        "llm.api_key",
        "sandbox",
        "sandbox.enforcement",
        "hooks",
    };
    for (untrusted) |uk| {
        if (std.mem.eql(u8, key, uk)) return true;
    }
    return false;
}

fn buildBuiltinExploreAgentDef(l0: std.mem.Allocator) !AgentDef {
    const name = try l0.dupe(u8, "explore");
    errdefer l0.free(name);
    const desc = try l0.dupe(u8, "Read-only codebase exploration agent for searching files and reading code.");
    errdefer l0.free(desc);
    const prompt = try l0.dupe(
        u8,
        "You are a read-only exploration subagent. Inspect files using read, grep, and find without modifying workspace files or executing shell commands. Report exact file paths, symbol names, and observed facts concisely.",
    );
    errdefer l0.free(prompt);

    var tools_list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (tools_list.items) |t| l0.free(t);
        tools_list.deinit(l0);
    }
    for ([_][]const u8{ "read", "grep", "find" }) |tool_name| {
        try tools_list.append(l0, try l0.dupe(u8, tool_name));
    }
    const tools_slice = try tools_list.toOwnedSlice(l0);

    return .{
        .name = name,
        .description = desc,
        .system_prompt = prompt,
        .tools = tools_slice,
        .disallowed_tools = &.{},
        .model = null,
        .effort = null,
        .max_steps = null,
        .max_budget_tokens = null,
        .permission_mode = .ask,
        .isolation = .shared_readonly,
        .source = .builtin,
        .source_path = "",
        .builtin = true,
    };
}

fn parseAgentDefContent(
    l0: std.mem.Allocator,
    raw: []const u8,
    stem: []const u8,
    agent_file: []const u8,
    source: ConfigSource,
    warnings: *std.ArrayList(AgentWarning),
) !?AgentDef {
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null) {
        try appendAgentWarning(l0, warnings, agent_file, source, "agent definition is not valid UTF-8");
        return null;
    }

    const trimmed_start = std.mem.trimStart(u8, raw, "\xef\xbb\xbf");
    const after_open = if (std.mem.startsWith(u8, trimmed_start, "---\r\n"))
        trimmed_start[5..]
    else if (std.mem.startsWith(u8, trimmed_start, "---\n"))
        trimmed_start[4..]
    else {
        try appendAgentWarning(l0, warnings, agent_file, source, "missing YAML frontmatter delimiter '---'");
        return null;
    };

    var fm_name: ?[]const u8 = null;
    var fm_description: ?[]const u8 = null;
    var fm_model: ?[]const u8 = null;
    var fm_effort: ?[]const u8 = null;
    var fm_max_steps: ?u32 = null;
    var fm_max_budget_tokens: ?u64 = null;
    var fm_permission_mode: ?PermissionMode = null;
    var fm_isolation: AgentIsolation = .shared_readonly;

    var tools_list: std.ArrayList([]const u8) = .empty;
    defer {
        for (tools_list.items) |t| l0.free(t);
        tools_list.deinit(l0);
    }
    var disallowed_list: std.ArrayList([]const u8) = .empty;
    defer {
        for (disallowed_list.items) |t| l0.free(t);
        disallowed_list.deinit(l0);
    }
    var desc_buf: std.ArrayList(u8) = .empty;
    defer desc_buf.deinit(l0);
    var desc_block_active = false;
    var desc_block_indent: ?usize = null;
    var desc_pending_blanks: usize = 0;

    const ListTarget = enum { none, tools, disallowed_tools, ignored_block, desc_literal, desc_folded };
    var active_list: ListTarget = .none;
    var pos: usize = 0;
    var found_close = false;
    var body: []const u8 = "";

    while (pos < after_open.len) {
        const nl_opt = std.mem.indexOfScalarPos(u8, after_open, pos, '\n');
        const line_end = nl_opt orelse after_open.len;
        const line = std.mem.trimEnd(u8, after_open[pos..line_end], "\r");
        const next_pos = if (nl_opt) |nl| nl + 1 else after_open.len;

        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t"), "---")) {
            body = std.mem.trim(u8, after_open[next_pos..], "\r\n");
            found_close = true;
            break;
        }

        if (active_list == .desc_literal or active_list == .desc_folded) {
            if (trimmed.len == 0) {
                if (desc_buf.items.len > 0) desc_pending_blanks += 1;
                pos = next_pos;
                continue;
            }
            const indent = countLeadingIndent(line);
            if (indent > 0) {
                const base_indent = desc_block_indent orelse blk: {
                    desc_block_indent = indent;
                    break :blk indent;
                };
                const slice_start = @min(base_indent, indent);
                const content = std.mem.trimEnd(u8, line[slice_start..], " \t");
                if (desc_buf.items.len > 0) {
                    if (active_list == .desc_literal) {
                        var b: usize = 0;
                        while (b <= desc_pending_blanks) : (b += 1) {
                            try desc_buf.append(l0, '\n');
                        }
                    } else if (desc_pending_blanks > 0) {
                        var b: usize = 0;
                        while (b < desc_pending_blanks) : (b += 1) {
                            try desc_buf.append(l0, '\n');
                        }
                    } else {
                        try desc_buf.append(l0, ' ');
                    }
                }
                desc_pending_blanks = 0;
                try desc_buf.appendSlice(l0, content);
                pos = next_pos;
                continue;
            }
            active_list = .none;
        }

        if (trimmed.len == 0 or trimmed[0] == '#') {
            pos = next_pos;
            continue;
        }

        if (active_list == .ignored_block and (line[0] == ' ' or line[0] == '\t')) {
            pos = next_pos;
            continue;
        }

        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.eql(u8, trimmed, "-")) {
            switch (active_list) {
                .tools => {
                    const item = stripYamlInlineComment(trimmed[1..]);
                    if (!try appendUniqueToolName(l0, &tools_list, item)) {
                        try appendAgentWarning(l0, warnings, agent_file, source, "invalid tool entry in 'tools' list");
                        return null;
                    }
                },
                .disallowed_tools => {
                    const item = stripYamlInlineComment(trimmed[1..]);
                    if (!try appendUniqueToolName(l0, &disallowed_list, item)) {
                        try appendAgentWarning(l0, warnings, agent_file, source, "invalid tool entry in 'disallowed_tools' list");
                        return null;
                    }
                },
                .ignored_block => {},
                .none, .desc_literal, .desc_folded => {
                    try appendAgentWarning(l0, warnings, agent_file, source, "unexpected YAML list item without preceding list key");
                    return null;
                },
            }
            pos = next_pos;
            continue;
        }

        active_list = .none;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            try appendAgentWarning(l0, warnings, agent_file, source, "malformed YAML frontmatter line (missing ':')");
            return null;
        };
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (key.len == 0) {
            try appendAgentWarning(l0, warnings, agent_file, source, "empty frontmatter key");
            return null;
        }
        const val_raw = stripYamlInlineComment(line[colon + 1 ..]);

        if (isUntrustedAgentKey(key)) {
            if (source == .project) {
                var msg_buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "ignored untrusted key '{s}' in project agent definition", .{key}) catch "ignored untrusted key in project agent definition";
                try appendAgentWarning(l0, warnings, agent_file, source, msg);
            }
            if (val_raw.len == 0 or isYamlBlockScalarHeader(val_raw) != null) active_list = .ignored_block;
            pos = next_pos;
            continue;
        }

        if (std.mem.eql(u8, key, "name")) {
            const v = unquoteYamlScalar(val_raw);
            if (!isValidAgentName(v)) {
                try appendAgentWarning(l0, warnings, agent_file, source, "invalid agent name in frontmatter (must match [a-z0-9_-])");
                return null;
            }
            fm_name = v;
        } else if (std.mem.eql(u8, key, "description")) {
            if (isYamlBlockScalarHeader(val_raw)) |style| {
                desc_buf.clearRetainingCapacity();
                desc_block_active = true;
                desc_block_indent = null;
                desc_pending_blanks = 0;
                fm_description = null;
                active_list = if (style == .literal) .desc_literal else .desc_folded;
            } else {
                desc_block_active = false;
                fm_description = unquoteYamlScalar(val_raw);
            }
        } else if (std.mem.eql(u8, key, "tools")) {
            if (val_raw.len == 0) {
                active_list = .tools;
            } else if (!try parseInlineToolList(l0, val_raw, &tools_list)) {
                try appendAgentWarning(l0, warnings, agent_file, source, "malformed 'tools' list in frontmatter");
                return null;
            }
        } else if (std.mem.eql(u8, key, "disallowed_tools") or std.mem.eql(u8, key, "disallowedTools")) {
            if (val_raw.len == 0) {
                active_list = .disallowed_tools;
            } else if (!try parseInlineToolList(l0, val_raw, &disallowed_list)) {
                try appendAgentWarning(l0, warnings, agent_file, source, "malformed 'disallowed_tools' list in frontmatter");
                return null;
            }
        } else if (std.mem.eql(u8, key, "model")) {
            const v = unquoteYamlScalar(val_raw);
            fm_model = if (v.len > 0) v else null;
        } else if (std.mem.eql(u8, key, "effort")) {
            const v = unquoteYamlScalar(val_raw);
            if (v.len > 0) {
                const eff = parseEnumValue(EffortLevel, v) orelse {
                    try appendAgentWarning(l0, warnings, agent_file, source, "invalid 'effort' value in frontmatter");
                    return null;
                };
                fm_effort = @tagName(eff);
            } else {
                fm_effort = null;
            }
        } else if (std.mem.eql(u8, key, "max_steps") or std.mem.eql(u8, key, "maxSteps")) {
            const v = unquoteYamlScalar(val_raw);
            if (v.len > 0) {
                const parsed = std.fmt.parseInt(u32, v, 10) catch {
                    try appendAgentWarning(l0, warnings, agent_file, source, "invalid 'max_steps' integer in frontmatter");
                    return null;
                };
                if (parsed == 0) {
                    try appendAgentWarning(l0, warnings, agent_file, source, "'max_steps' must be greater than 0");
                    return null;
                }
                fm_max_steps = parsed;
            } else {
                fm_max_steps = null;
            }
        } else if (std.mem.eql(u8, key, "max_budget_tokens") or std.mem.eql(u8, key, "maxBudgetTokens")) {
            const v = unquoteYamlScalar(val_raw);
            if (v.len > 0) {
                const parsed = std.fmt.parseInt(u64, v, 10) catch {
                    try appendAgentWarning(l0, warnings, agent_file, source, "invalid 'max_budget_tokens' integer in frontmatter");
                    return null;
                };
                if (parsed == 0) {
                    try appendAgentWarning(l0, warnings, agent_file, source, "'max_budget_tokens' must be greater than 0");
                    return null;
                }
                fm_max_budget_tokens = parsed;
            } else {
                fm_max_budget_tokens = null;
            }
        } else if (std.mem.eql(u8, key, "permission_mode") or std.mem.eql(u8, key, "permissionMode")) {
            const v = unquoteYamlScalar(val_raw);
            if (v.len > 0) {
                fm_permission_mode = parseEnumValue(PermissionMode, v) orelse {
                    try appendAgentWarning(l0, warnings, agent_file, source, "invalid 'permission_mode' in frontmatter");
                    return null;
                };
            } else {
                fm_permission_mode = null;
            }
        } else if (std.mem.eql(u8, key, "isolation")) {
            const v = unquoteYamlScalar(val_raw);
            if (v.len > 0) {
                fm_isolation = parseEnumValue(AgentIsolation, v) orelse {
                    try appendAgentWarning(l0, warnings, agent_file, source, "invalid 'isolation' in frontmatter");
                    return null;
                };
            }
        } else if (val_raw.len == 0 or isYamlBlockScalarHeader(val_raw) != null) {
            active_list = .ignored_block;
        }

        pos = next_pos;
    }

    if (!found_close) {
        try appendAgentWarning(l0, warnings, agent_file, source, "unterminated YAML frontmatter (missing closing '---')");
        return null;
    }

    const eff_name = fm_name orelse stem;
    if (!isValidAgentName(eff_name)) {
        try appendAgentWarning(l0, warnings, agent_file, source, "invalid agent name (must match [a-z0-9_-])");
        return null;
    }
    const eff_fm_desc: ?[]const u8 = if (desc_block_active) desc_buf.items else fm_description;
    const eff_desc = if (eff_fm_desc) |d| (if (d.len > 0) d else firstSummaryLine(body)) else firstSummaryLine(body);

    const owned_name = try l0.dupe(u8, eff_name);
    errdefer l0.free(owned_name);
    const owned_desc = try l0.dupe(u8, eff_desc);
    errdefer l0.free(owned_desc);
    const owned_prompt = try l0.dupe(u8, body);
    errdefer l0.free(owned_prompt);
    const owned_model: ?[]const u8 = if (fm_model) |m| try l0.dupe(u8, m) else null;
    errdefer if (owned_model) |m| l0.free(m);
    const owned_effort: ?[]const u8 = if (fm_effort) |e| try l0.dupe(u8, e) else null;
    errdefer if (owned_effort) |e| l0.free(e);
    const owned_path = try l0.dupe(u8, agent_file);
    errdefer l0.free(owned_path);

    const tools_slice: []const []const u8 = if (tools_list.items.len > 0)
        try tools_list.toOwnedSlice(l0)
    else
        &.{};
    errdefer freeStringSlice(l0, tools_slice);

    const disallowed_slice: []const []const u8 = if (disallowed_list.items.len > 0)
        try disallowed_list.toOwnedSlice(l0)
    else
        &.{};
    errdefer freeStringSlice(l0, disallowed_slice);

    return .{
        .name = owned_name,
        .description = owned_desc,
        .system_prompt = owned_prompt,
        .tools = tools_slice,
        .disallowed_tools = disallowed_slice,
        .model = owned_model,
        .effort = owned_effort,
        .max_steps = fm_max_steps,
        .max_budget_tokens = fm_max_budget_tokens,
        .permission_mode = fm_permission_mode,
        .isolation = fm_isolation,
        .source = source,
        .source_path = owned_path,
        .builtin = false,
    };
}

fn scanAgentsDir(
    l0: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: ConfigSource,
    out: *std.ArrayList(AgentDef),
    warnings: *std.ArrayList(AgentWarning),
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const real_dir = std.Io.Dir.cwd().realPathFileAlloc(io, dir_path, l0) catch null;
    defer if (real_dir) |rd| l0.free(rd);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;

        const agent_file = try std.fs.path.join(l0, &.{ dir_path, entry.name });
        defer l0.free(agent_file);

        const stem = entry.name[0 .. entry.name.len - ".md".len];
        if (!isValidAgentName(stem)) {
            try appendAgentWarning(l0, warnings, agent_file, source, "invalid agent filename; must match [a-z0-9_-]");
            continue;
        }

        if (entry.kind == .sym_link) {
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = true }) catch {
                try appendAgentWarning(l0, warnings, agent_file, source, "unreadable or broken agent symlink");
                continue;
            };
            if (st.kind != .file) {
                try appendAgentWarning(l0, warnings, agent_file, source, "agent symlink does not point to a regular file");
                continue;
            }
            const real_file = dir.realPathFileAlloc(io, entry.name, l0) catch {
                try appendAgentWarning(l0, warnings, agent_file, source, "rejected symlink path traversal outside agents directory");
                continue;
            };
            defer l0.free(real_file);
            if (real_dir == null or !isStrictDescendantPath(real_file, real_dir.?)) {
                try appendAgentWarning(l0, warnings, agent_file, source, "rejected symlink path traversal outside agents directory");
                continue;
            }
        }

        const raw = dir.readFileAlloc(io, entry.name, l0, .limited(max_agent_def_bytes +| 1)) catch |err| switch (err) {
            error.StreamTooLong => {
                try appendAgentWarning(l0, warnings, agent_file, source, "agent definition exceeds 64 KiB limit");
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try appendAgentWarning(l0, warnings, agent_file, source, "failed to read agent definition");
                continue;
            },
        };
        defer l0.free(raw);

        const def = (try parseAgentDefContent(l0, raw, stem, agent_file, source, warnings)) orelse continue;
        if (findAgentDefInSlice(out.items, def.name) != null) {
            freeAgentDef(l0, def);
            continue;
        }
        errdefer freeAgentDef(l0, def);
        try out.append(l0, def);
    }
}

fn scanAgentDefsInto(
    mgr: *const ExtManager,
    io: std.Io,
    out: *std.ArrayList(AgentDef),
    warnings: *std.ArrayList(AgentWarning),
) !void {
    const l0 = mgr.l0;

    // Precedence: <cwd>/.zbit/agents -> <cwd>/.agents/agents -> <global_dir>/agents -> <home_dir>/.agents/agents -> builtin
    if (mgr.cwd.len > 0) {
        const p_zbit = try std.fs.path.join(l0, &.{ mgr.cwd, ".zbit", "agents" });
        defer l0.free(p_zbit);
        try scanAgentsDir(l0, io, p_zbit, .project, out, warnings);

        const p_agents = try std.fs.path.join(l0, &.{ mgr.cwd, ".agents", "agents" });
        defer l0.free(p_agents);
        try scanAgentsDir(l0, io, p_agents, .project, out, warnings);
    }

    if (mgr.global_dir.len > 0) {
        const g_agents = try std.fs.path.join(l0, &.{ mgr.global_dir, "agents" });
        defer l0.free(g_agents);
        try scanAgentsDir(l0, io, g_agents, .global, out, warnings);
    }

    if (mgr.home_dir.len > 0) {
        const h_agents = try std.fs.path.join(l0, &.{ mgr.home_dir, ".agents", "agents" });
        defer l0.free(h_agents);
        try scanAgentsDir(l0, io, h_agents, .global, out, warnings);
    }

    for (mgr.plugins.items) |pl| {
        if (!pl.enabled or pl.agents_rel.len == 0) continue;
        if (try resolvePluginSubdirAlloc(l0, io, pl.dir_path, pl.agents_rel)) |sub| {
            defer l0.free(sub);
            try scanAgentsDir(l0, io, sub, .plugin, out, warnings);
        }
    }

    if (findAgentDefInSlice(out.items, "explore") == null) {
        const builtin_explore = try buildBuiltinExploreAgentDef(l0);
        errdefer freeAgentDef(l0, builtin_explore);
        try out.append(l0, builtin_explore);
    }

    std.mem.sort(AgentDef, out.items, {}, struct {
        fn lt(_: void, a: AgentDef, b: AgentDef) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
}

fn writeXmlAttrEscaped(writer: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("&quot;"),
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            else => try writer.writeByte(ch),
        }
    }
}

// ──────────────── MCP Client Engine Internal Implementation (§ 2, zero top-level pub) ────────────────

fn mcpNowMonotonicMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

fn mcpNowRealtimeMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn hasDotDotComponent(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn checkPosixFdUidMatchesCurrent(fd: std.posix.fd_t) !void {
    if (comptime builtin.os.tag == .linux) {
        var stx = std.mem.zeroes(std.os.linux.Statx);
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true }, &stx);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.UnsafeConfigOwnership;
        const euid = std.os.linux.geteuid();
        if (stx.uid != euid) return error.UnsafeConfigOwnership;
    } else if (comptime builtin.os.tag.isDarwin()) {
        var st = std.mem.zeroes(std.posix.Stat);
        const rc = std.posix.system.fstat(fd, &st);
        if (std.posix.errno(rc) != .SUCCESS) return error.UnsafeConfigOwnership;
        const euid = std.posix.system.geteuid();
        if (st.uid != euid) return error.UnsafeConfigOwnership;
    }
}

fn verifyTrustedConfigRootAlloc(alloc: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]u8 {
    if (dir_path.len == 0 or !std.fs.path.isAbsolute(dir_path) or hasDotDotComponent(dir_path)) {
        return error.UntrustedConfigRoot;
    }

    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.UntrustedConfigRoot,
        else => return err,
    };
    defer dir.close(io);

    const st = try dir.stat(io);
    if (st.kind != .directory) return error.UntrustedConfigRoot;
    const mode = st.permissions.toMode();
    if ((mode & 0o022) != 0) return error.UnsafeConfigPermissions;
    try checkPosixFdUidMatchesCurrent(dir.handle);

    const canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, dir_path, alloc);
    errdefer alloc.free(canonical);
    const owned = try alloc.dupe(u8, canonical);
    alloc.free(canonical);
    errdefer alloc.free(owned);

    if (!std.fs.path.isAbsolute(owned)) return error.UntrustedConfigRoot;
    var cdir = try std.Io.Dir.openDirAbsolute(io, owned, .{});
    defer cdir.close(io);
    const cst = try cdir.stat(io);
    if (cst.kind != .directory) return error.UntrustedConfigRoot;
    if ((cst.permissions.toMode() & 0o022) != 0) return error.UnsafeConfigPermissions;
    try checkPosixFdUidMatchesCurrent(cdir.handle);

    return owned;
}

fn readFileHandleBoundedAlloc(alloc: std.mem.Allocator, io: std.Io, file: std.Io.File, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [8192]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(io, &iov) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.ConfigFileTooLarge;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

fn readVerifiedTrustedFileAlloc(
    alloc: std.mem.Allocator,
    io: std.Io,
    canonical_root: []const u8,
    file_path: []const u8,
    max_bytes: usize,
) !?[]u8 {
    if (!std.fs.path.isAbsolute(file_path)) return error.UntrustedConfigRoot;

    const lstat = std.Io.Dir.cwd().statFile(io, file_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    if (lstat.kind == .sym_link) {
        const real_z = std.Io.Dir.realPathFileAbsoluteAlloc(io, file_path, alloc) catch return error.UnsafeSymlinkEscape;
        defer alloc.free(real_z);
        if (!isStrictDescendantPath(real_z, canonical_root)) {
            return error.UnsafeSymlinkEscape;
        }
    } else if (lstat.kind != .file) {
        return error.UnsafeConfigPermissions;
    }

    const file = std.Io.Dir.openFileAbsolute(io, file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return error.UnsafeConfigPermissions;
    if ((st.permissions.toMode() & 0o022) != 0) return error.UnsafeConfigPermissions;
    try checkPosixFdUidMatchesCurrent(file.handle);
    if (st.size > max_bytes) return error.ConfigFileTooLarge;

    // Also verify resolved path of the opened target remains under canonical_root
    const real_target = std.Io.Dir.realPathFileAbsoluteAlloc(io, file_path, alloc) catch return error.UnsafeSymlinkEscape;
    defer alloc.free(real_target);
    if (!isStrictDescendantPath(real_target, canonical_root)) {
        return error.UnsafeSymlinkEscape;
    }

    return try readFileHandleBoundedAlloc(alloc, io, file, max_bytes);
}

fn isBlockedMcpEnvKeyImpl(key: []const u8) bool {
    if (key.len == 0) return true;
    const exact_blocked = [_][]const u8{
        "OPENAI_API_KEY",
        "ZBIT_API_KEY",
        "ANTHROPIC_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "AZURE_OPENAI_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "SSH_AUTH_SOCK",
        "SSH_AGENT_PID",
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "LD_AUDIT",
        "PYTHONSTARTUP",
        "PYTHONPATH",
        "NODE_OPTIONS",
        "RUBYOPT",
        "PERL5OPT",
        "BASH_ENV",
        "ENV",
        "ZDOTDIR",
    };
    for (exact_blocked) |b| {
        if (std.mem.eql(u8, key, b)) return true;
    }
    const prefix_blocked = [_][]const u8{
        "AWS_",
        "DYLD_",
        "LD_",
        "ZBIT_",
        "GCP_",
    };
    for (prefix_blocked) |p| {
        if (std.mem.startsWith(u8, key, p)) return true;
    }
    return false;
}

fn isSafeRuntimeTargetEnvKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128) return false;
    if (!std.process.Environ.Map.validateKeyForPut(key)) return false;
    // Never allow dynamic loader or runtime startup injection even through env_refs
    const forbidden_prefixes = [_][]const u8{ "LD_", "DYLD_" };
    for (forbidden_prefixes) |p| {
        if (std.mem.startsWith(u8, key, p)) return false;
    }
    const forbidden_exact = [_][]const u8{
        "PYTHONSTARTUP",
        "NODE_OPTIONS",
        "RUBYOPT",
        "PERL5OPT",
        "BASH_ENV",
        "ENV",
        "SSH_AUTH_SOCK",
    };
    for (forbidden_exact) |f| {
        if (std.mem.eql(u8, key, f)) return false;
    }
    return true;
}

fn findHostEnvValue(host_env: []const EnvPair, key: []const u8) ?[]const u8 {
    var i: usize = host_env.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, host_env[i].key, key)) return host_env[i].value;
    }
    return null;
}

fn verifyExecutableFileAbsoluteAlloc(alloc: std.mem.Allocator, io: std.Io, abs_path: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(abs_path)) return error.RelativeExecutablePath;
    const st = std.Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = true }) catch return error.ExecutableNotFound;
    if (st.kind != .file) return error.InvalidExecutable;
    if ((st.permissions.toMode() & 0o111) == 0) return error.ExecutableNotExecutable;
    const real_z = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs_path, alloc) catch return error.ExecutableNotFound;
    defer alloc.free(real_z);
    return alloc.dupe(u8, real_z);
}

fn resolveMcpExecutableImpl(
    alloc: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    host_env: []const EnvPair,
) ![]u8 {
    if (command.len == 0) return error.InvalidExecutable;
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidExecutable;

    if (std.mem.indexOfScalar(u8, command, '/') != null) {
        if (!std.fs.path.isAbsolute(command) or hasDotDotComponent(command)) {
            return error.RelativeExecutablePath;
        }
        return verifyExecutableFileAbsoluteAlloc(alloc, io, command);
    }

    const path_env = findHostEnvValue(host_env, "PATH") orelse "/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_entry| {
        // Security: skip empty or relative PATH segments (like "." or "") to prevent repo hijacking
        if (dir_entry.len == 0 or !std.fs.path.isAbsolute(dir_entry)) continue;
        const candidate = try std.fs.path.join(alloc, &.{ dir_entry, command });
        defer alloc.free(candidate);
        if (verifyExecutableFileAbsoluteAlloc(alloc, io, candidate)) |resolved| {
            return resolved;
        } else |_| {}
    }
    return error.ExecutableNotFound;
}

fn buildFilteredMcpEnvironMapImpl(
    alloc: std.mem.Allocator,
    host_env: []const EnvPair,
    cfg: *const McpServerConfig,
) !std.process.Environ.Map {
    var env_map = std.process.Environ.Map.init(alloc);
    errdefer env_map.deinit();

    // 1. Safe minimal baseline POSIX environment only (never inherit full host env)
    const minimal_keys = [_][]const u8{ "PATH", "HOME", "USER", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "TZ" };
    for (minimal_keys) |mk| {
        if (findHostEnvValue(host_env, mk)) |v| {
            try env_map.put(mk, v);
        }
    }
    if (env_map.get("PATH") == null) {
        try env_map.put("PATH", "/usr/bin:/bin");
    }

    // 2. Explicitly allowed non-blocked env vars
    for (cfg.env_allow) |allow_key| {
        if (isBlockedMcpEnvKeyImpl(allow_key)) continue;
        if (!std.process.Environ.Map.validateKeyForPut(allow_key)) continue;
        if (findHostEnvValue(host_env, allow_key)) |v| {
            try env_map.put(allow_key, v);
        }
    }

    // 3. Named env_refs resolved outside model-visible structures
    for (cfg.env_refs) |ref| {
        if (!isSafeRuntimeTargetEnvKey(ref.env_name)) continue;
        if (isBlockedMcpEnvKeyImpl(ref.source_var)) continue;
        if (findHostEnvValue(host_env, ref.source_var)) |v| {
            try env_map.put(ref.env_name, v);
        }
    }

    return env_map;
}

fn validateMcpCwdAlloc(alloc: std.mem.Allocator, io: std.Io, cwd_opt: ?[]const u8) !?[]u8 {
    const raw = cwd_opt orelse return null;
    if (raw.len == 0) return null;
    if (!std.fs.path.isAbsolute(raw) or hasDotDotComponent(raw)) return error.InvalidMcpCwd;
    var d = std.Io.Dir.openDirAbsolute(io, raw, .{}) catch return error.InvalidMcpCwd;
    defer d.close(io);
    const st = try d.stat(io);
    if (st.kind != .directory) return error.InvalidMcpCwd;
    const real_z = std.Io.Dir.realPathFileAbsoluteAlloc(io, raw, alloc) catch return error.InvalidMcpCwd;
    defer alloc.free(real_z);
    return try alloc.dupe(u8, real_z);
}

fn buildValidatedServerConfig(
    alloc: std.mem.Allocator,
    io: std.Io,
    host_env: []const EnvPair,
    spec: McpServerSpec,
) !McpServerConfig {
    if (!isValidMcpServerId(spec.id)) return error.InvalidMcpServerId;
    const proto = McpProtocolAdapter.parse(spec.protocol_version) orelse return error.UnsupportedProtocolVersion;

    const resolved_cmd = try resolveMcpExecutableImpl(alloc, io, spec.command, host_env);
    errdefer alloc.free(resolved_cmd);

    const cwd_owned = try validateMcpCwdAlloc(alloc, io, spec.cwd);
    errdefer if (cwd_owned) |c| alloc.free(c);

    const id_owned = try alloc.dupe(u8, spec.id);
    errdefer alloc.free(id_owned);
    const cmd_owned = try alloc.dupe(u8, spec.command);
    errdefer alloc.free(cmd_owned);

    var args_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (args_list.items) |a| alloc.free(a);
        args_list.deinit(alloc);
    }
    try args_list.ensureTotalCapacity(alloc, spec.args.len);
    for (spec.args) |a| {
        if (std.mem.indexOfScalar(u8, a, 0) != null) return error.InvalidConfigValue;
        args_list.appendAssumeCapacity(try alloc.dupe(u8, a));
    }

    var allow_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (allow_list.items) |k| alloc.free(k);
        allow_list.deinit(alloc);
    }
    for (spec.env_allow) |k| {
        if (k.len == 0 or !std.process.Environ.Map.validateKeyForPut(k)) return error.InvalidConfigValue;
        try allow_list.append(alloc, try alloc.dupe(u8, k));
    }

    var refs_list: std.ArrayList(McpServerConfig.McpEnvRefOwned) = .empty;
    errdefer {
        for (refs_list.items) |r| {
            alloc.free(r.env_name);
            alloc.free(r.source_var);
        }
        refs_list.deinit(alloc);
    }
    for (spec.env_refs) |r| {
        if (!isSafeRuntimeTargetEnvKey(r.env_name) or !std.process.Environ.Map.validateKeyForPut(r.source_var)) {
            return error.InvalidConfigValue;
        }
        const en = try alloc.dupe(u8, r.env_name);
        errdefer alloc.free(en);
        const sv = try alloc.dupe(u8, r.source_var);
        errdefer alloc.free(sv);
        try refs_list.append(alloc, .{ .env_name = en, .source_var = sv });
    }

    const scope_str = if (spec.auth_scope_id.len > 0) spec.auth_scope_id else "default";
    const scope_owned = try alloc.dupe(u8, scope_str);
    errdefer alloc.free(scope_owned);

    const clamped_timeout = std.math.clamp(spec.timeout_ms, 50, 600_000);

    return .{
        .id = id_owned,
        .command = cmd_owned,
        .resolved_command = resolved_cmd,
        .args = try args_list.toOwnedSlice(alloc),
        .cwd = cwd_owned,
        .env_allow = try allow_list.toOwnedSlice(alloc),
        .env_refs = try refs_list.toOwnedSlice(alloc),
        .protocol = proto,
        .enabled = spec.enabled,
        .timeout_ms = clamped_timeout,
        .auth_scope_id = scope_owned,
        .auth_generation = spec.auth_generation,
    };
}

fn parseTrustedMcpJsonInto(
    reg: *McpRegistry,
    io: std.Io,
    host_env: []const EnvPair,
    raw: []const u8,
) !void {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidConfigJson;
    if (!validateJsonNestingDepth(raw, mcp_max_json_depth)) return error.JsonNestingTooDeep;

    const parsed = std.json.parseFromSlice(std.json.Value, reg.l0, raw, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidConfigJson;
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidConfigJson;
    const servers_val = parsed.value.object.get("mcpServers") orelse return;
    if (servers_val != .object) return error.InvalidConfigJson;

    try parseTrustedMcpJsonObject(reg, io, host_env, servers_val.object, null, false);
}

fn parseTrustedMcpJsonObject(
    reg: *McpRegistry,
    io: std.Io,
    host_env: []const EnvPair,
    servers_obj: std.json.ObjectMap,
    plugin_dir_opt: ?[]const u8,
    skip_existing: bool,
) !void {
    var it = servers_obj.iterator();
    while (it.next()) |entry| {
        const id = entry.key_ptr.*;
        if (!isValidMcpServerId(id)) return error.InvalidMcpServerId;
        if (entry.value_ptr.* != .object) return error.InvalidConfigJson;
        const obj = entry.value_ptr.*.object;

        // Prohibit raw inline "env" secret values in mcp.json / plugin mcpServers; require env_allow / env_refs
        if (obj.get("env")) |env_val| {
            if (env_val == .object and env_val.object.count() > 0) {
                return error.InlineEnvSecretsForbidden;
            }
        }

        if (skip_existing and reg.findServer(id) != null) continue;

        const command_raw = getJsonStr(obj, "command") orelse return error.InvalidConfigJson;
        const command = try expandPluginDirAlloc(reg.l0, command_raw, plugin_dir_opt);
        defer reg.l0.free(command);

        const cwd_opt: ?[]u8 = if (getJsonStr(obj, "cwd")) |raw_cwd|
            try expandPluginDirAlloc(reg.l0, raw_cwd, plugin_dir_opt)
        else
            null;
        defer if (cwd_opt) |c| reg.l0.free(c);

        const proto_ver = getJsonStr(obj, "protocol_version") orelse
            getJsonStr(obj, "protocolVersion") orelse
            mcp_protocol_2025_11_25;
        const enabled = getJsonBool(obj, "enabled") orelse false;
        const timeout_ms: u64 = blk: {
            if (obj.get("timeout_ms") orelse obj.get("timeoutMs")) |tv| {
                if (tv == .integer and tv.integer > 0) break :blk @intCast(tv.integer);
            }
            break :blk mcp_default_timeout_ms;
        };
        const auth_scope = getJsonStr(obj, "auth_scope_id") orelse
            getJsonStr(obj, "auth_scope") orelse
            "default";
        const auth_gen: u64 = blk: {
            if (obj.get("auth_generation")) |gv| {
                if (gv == .integer and gv.integer >= 0) break :blk @intCast(gv.integer);
            }
            break :blk 1;
        };

        var args_owned: std.ArrayList([]u8) = .empty;
        defer freeOwnedStringList(reg.l0, &args_owned);
        var args_buf: std.ArrayList([]const u8) = .empty;
        defer args_buf.deinit(reg.l0);
        if (obj.get("args")) |av| {
            if (av != .array) return error.InvalidConfigJson;
            for (av.array.items) |item| {
                if (item != .string) return error.InvalidConfigJson;
                const expanded = try expandPluginDirAlloc(reg.l0, item.string, plugin_dir_opt);
                args_owned.append(reg.l0, expanded) catch |err| {
                    reg.l0.free(expanded);
                    return err;
                };
                try args_buf.append(reg.l0, expanded);
            }
        }

        var allow_buf: std.ArrayList([]const u8) = .empty;
        defer allow_buf.deinit(reg.l0);
        if (obj.get("env_allow")) |eav| {
            if (eav != .array) return error.InvalidConfigJson;
            for (eav.array.items) |item| {
                if (item != .string) return error.InvalidConfigJson;
                try allow_buf.append(reg.l0, item.string);
            }
        }

        var refs_buf: std.ArrayList(McpEnvRef) = .empty;
        defer refs_buf.deinit(reg.l0);
        if (obj.get("env_refs")) |erv| {
            switch (erv) {
                .object => |robj| {
                    var rit = robj.iterator();
                    while (rit.next()) |re| {
                        if (re.value_ptr.* != .string) return error.InvalidConfigJson;
                        try refs_buf.append(reg.l0, .{
                            .env_name = re.key_ptr.*,
                            .source_var = re.value_ptr.*.string,
                        });
                    }
                },
                .array => |rarr| {
                    for (rarr.items) |item| {
                        if (item != .object) return error.InvalidConfigJson;
                        const en = getJsonStr(item.object, "env_name") orelse getJsonStr(item.object, "name") orelse return error.InvalidConfigJson;
                        const sv = getJsonStr(item.object, "source_var") orelse getJsonStr(item.object, "from_env") orelse return error.InvalidConfigJson;
                        try refs_buf.append(reg.l0, .{ .env_name = en, .source_var = sv });
                    }
                },
                else => return error.InvalidConfigJson,
            }
        }

        const spec: McpServerSpec = .{
            .id = id,
            .command = command,
            .args = args_buf.items,
            .cwd = cwd_opt,
            .env_allow = allow_buf.items,
            .env_refs = refs_buf.items,
            .protocol_version = proto_ver,
            .enabled = enabled,
            .timeout_ms = timeout_ms,
            .auth_scope_id = auth_scope,
            .auth_generation = auth_gen,
        };
        if (plugin_dir_opt != null) {
            reg.registerServer(io, host_env, spec) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
        } else {
            try reg.registerServer(io, host_env, spec);
        }
    }
}

/// Strip ANSI/VT terminal escape sequences (CSI, OSC, DCS/APC/PM, 2-byte ESC) and C0/C1 control chars
/// (preserving `\n`, `\r`, `\t`), then run `redactSecrets`.
fn sanitizeMcpTextImpl(
    alloc: std.mem.Allocator,
    input: []const u8,
    extra_secrets: []const []const u8,
) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(alloc);
    try clean.ensureTotalCapacity(alloc, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b == 0x1b) {
            // ESC sequence
            if (i + 1 >= input.len) {
                i += 1;
                continue;
            }
            const next = input[i + 1];
            if (next == '[') {
                // CSI: ESC [ ... final byte 0x40..0x7E
                i += 2;
                while (i < input.len) : (i += 1) {
                    if (input[i] >= 0x40 and input[i] <= 0x7e) {
                        i += 1;
                        break;
                    }
                }
                continue;
            } else if (next == ']') {
                // OSC: ESC ] ... BEL (0x07) or ST (ESC \)
                i += 2;
                while (i < input.len) : (i += 1) {
                    if (input[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
                continue;
            } else if (next == 'P' or next == '^' or next == '_') {
                // DCS / PM / APC terminated by ST (ESC \)
                i += 2;
                while (i < input.len) : (i += 1) {
                    if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
                continue;
            } else {
                // 2-byte ESC sequence
                i += 2;
                continue;
            }
        }
        // UTF-8 C1 control characters: U+0080..U+009F (0xC2 0x80..0x9F)
        if (b == 0xc2 and i + 1 < input.len and input[i + 1] >= 0x80 and input[i + 1] <= 0x9f) {
            i += 2;
            continue;
        }
        // C0 controls (except \t, \n, \r) and DEL (0x7f)
        if ((b < 0x20 and b != '\n' and b != '\r' and b != '\t') or b == 0x7f) {
            i += 1;
            continue;
        }
        clean.appendAssumeCapacity(b);
        i += 1;
    }

    return redactSecrets(alloc, clean.items, extra_secrets);
}

fn validateJsonNestingDepth(bytes: []const u8, max_depth: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escape = false;
    for (bytes) |b| {
        if (in_string) {
            if (escape) {
                escape = false;
            } else if (b == '\\') {
                escape = true;
            } else if (b == '"') {
                in_string = false;
            }
            continue;
        }
        switch (b) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return false;
            },
            '}', ']' => {
                if (depth == 0) return false;
                depth -= 1;
            },
            else => {},
        }
    }
    return !in_string;
}

fn writeCanonicalJsonValue(alloc: std.mem.Allocator, w: *std.Io.Writer, val: std.json.Value, depth: usize, max_depth: usize) !void {
    if (depth > max_depth) return error.JsonNestingTooDeep;
    switch (val) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| {
            const s = try std.json.Stringify.valueAlloc(alloc, f, .{});
            defer alloc.free(s);
            try w.writeAll(s);
        },
        .number_string => |s| try w.writeAll(s),
        .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeCanonicalJsonValue(alloc, w, item, depth + 1, max_depth);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(alloc);
            try keys.ensureTotalCapacity(alloc, obj.count());
            var it = obj.iterator();
            while (it.next()) |e| keys.appendAssumeCapacity(e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            try w.writeByte('{');
            for (keys.items, 0..) |k, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(k, .{}, w);
                try w.writeByte(':');
                try writeCanonicalJsonValue(alloc, w, obj.get(k).?, depth + 1, max_depth);
            }
            try w.writeByte('}');
        },
    }
}

fn sha256HexBytes(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn hashLengthPrefixedField(h: *std.crypto.hash.sha2.Sha256, s: []const u8) void {
    var len_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_le, @intCast(s.len), .little);
    h.update(&len_le);
    h.update(s);
}

fn computeOrderedArgvDigest(args: []const []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (args) |a| hashLengthPrefixedField(&h, a);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn computeEnvRefDigest(alloc: std.mem.Allocator, cfg: *const McpServerConfig) ![64]u8 {
    var allow_sorted: std.ArrayList([]const u8) = .empty;
    defer allow_sorted.deinit(alloc);
    for (cfg.env_allow) |k| try allow_sorted.append(alloc, k);
    std.mem.sort([]const u8, allow_sorted.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var refs_sorted: std.ArrayList(usize) = .empty;
    defer refs_sorted.deinit(alloc);
    for (0..cfg.env_refs.len) |idx| try refs_sorted.append(alloc, idx);
    std.mem.sort(usize, refs_sorted.items, cfg.env_refs, struct {
        fn lt(refs: []const McpServerConfig.McpEnvRefOwned, a: usize, b: usize) bool {
            const ord = std.mem.order(u8, refs[a].env_name, refs[b].env_name);
            if (ord != .eq) return ord == .lt;
            return std.mem.order(u8, refs[a].source_var, refs[b].source_var) == .lt;
        }
    }.lt);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    hashLengthPrefixedField(&h, "allow");
    for (allow_sorted.items) |k| hashLengthPrefixedField(&h, k);
    hashLengthPrefixedField(&h, "refs");
    for (refs_sorted.items) |idx| {
        hashLengthPrefixedField(&h, cfg.env_refs[idx].env_name);
        hashLengthPrefixedField(&h, cfg.env_refs[idx].source_var);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn computeExecutableIdentityAlloc(io: std.Io, alloc: std.mem.Allocator, resolved_path: []const u8) ![]u8 {
    // Fast stat-only identity (no eager whole-binary hashing on startup) while still detecting
    // binary replacement, size changes, and mtime updates.
    // Boundary: does NOT hash file bytes, so an in-place overwrite that preserves inode, size,
    // and mtime nanoseconds (e.g. via explicit utimensat) will match the same stat identity.
    const st = std.Io.Dir.cwd().statFile(io, resolved_path, .{ .follow_symlinks = true }) catch {
        return alloc.print("path={s}|missing", .{resolved_path});
    };
    return alloc.print("path={s}|ino={d}|sz={d}|mt={d}", .{
        resolved_path,
        st.inode,
        st.size,
        st.mtime.nanoseconds,
    });
}

fn computeMcpCacheKeyImpl(io: std.Io, alloc: std.mem.Allocator, cfg: *const McpServerConfig) !McpCacheKey {
    const exe_id = try computeExecutableIdentityAlloc(io, alloc, cfg.resolved_command);
    errdefer alloc.free(exe_id);

    const server_id = try alloc.dupe(u8, cfg.id);
    errdefer alloc.free(server_id);

    const cwd_scope = try alloc.dupe(u8, cfg.cwd orelse "");
    errdefer alloc.free(cwd_scope);

    const auth_scope = try alloc.dupe(u8, cfg.auth_scope_id);
    errdefer alloc.free(auth_scope);

    const proto_ver = try alloc.dupe(u8, cfg.protocol.versionString());
    errdefer alloc.free(proto_ver);

    const argv_digest = computeOrderedArgvDigest(cfg.args);
    const env_digest = try computeEnvRefDigest(alloc, cfg);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var ver_le: [4]u8 = undefined;
    std.mem.writeInt(u32, &ver_le, mcp_cache_format_version, .little);
    h.update(&ver_le);
    hashLengthPrefixedField(&h, server_id);
    hashLengthPrefixedField(&h, exe_id);
    hashLengthPrefixedField(&h, &argv_digest);
    hashLengthPrefixedField(&h, cwd_scope);
    hashLengthPrefixedField(&h, &env_digest);
    hashLengthPrefixedField(&h, auth_scope);
    hashLengthPrefixedField(&h, proto_ver);
    var gen_le: [8]u8 = undefined;
    std.mem.writeInt(u64, &gen_le, cfg.auth_generation, .little);
    h.update(&gen_le);

    var digest: [32]u8 = undefined;
    h.final(&digest);

    return .{
        .cache_format_ver = mcp_cache_format_version,
        .server_id = server_id,
        .canonical_exe_identity = exe_id,
        .ordered_argv_digest = argv_digest,
        .cwd_scope = cwd_scope,
        .env_ref_digest = env_digest,
        .auth_scope_id = auth_scope,
        .protocol_adapter_ver = proto_ver,
        .auth_generation = cfg.auth_generation,
        .key_hash = std.fmt.bytesToHex(digest, .lower),
    };
}

fn cloneMcpCacheKey(alloc: std.mem.Allocator, src: *const McpCacheKey) !McpCacheKey {
    const sid = try alloc.dupe(u8, src.server_id);
    errdefer alloc.free(sid);
    const eid = try alloc.dupe(u8, src.canonical_exe_identity);
    errdefer alloc.free(eid);
    const cwd = try alloc.dupe(u8, src.cwd_scope);
    errdefer alloc.free(cwd);
    const auth = try alloc.dupe(u8, src.auth_scope_id);
    errdefer alloc.free(auth);
    const pver = try alloc.dupe(u8, src.protocol_adapter_ver);
    errdefer alloc.free(pver);
    return .{
        .cache_format_ver = src.cache_format_ver,
        .server_id = sid,
        .canonical_exe_identity = eid,
        .ordered_argv_digest = src.ordered_argv_digest,
        .cwd_scope = cwd,
        .env_ref_digest = src.env_ref_digest,
        .auth_scope_id = auth,
        .protocol_adapter_ver = pver,
        .auth_generation = src.auth_generation,
        .key_hash = src.key_hash,
    };
}

fn computeServerIdentityHash(
    key_hash: *const [64]u8,
    command: []const u8,
    resolved_command: []const u8,
) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    hashLengthPrefixedField(&h, key_hash);
    hashLengthPrefixedField(&h, command);
    hashLengthPrefixedField(&h, resolved_command);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn computeServerIdentityImpl(io: std.Io, alloc: std.mem.Allocator, cfg: *const McpServerConfig) !McpServerIdentity {
    var ck = try computeMcpCacheKeyImpl(io, alloc, cfg);
    errdefer ck.deinit(alloc);

    const cmd = try alloc.dupe(u8, cfg.command);
    errdefer alloc.free(cmd);
    const res_cmd = try alloc.dupe(u8, cfg.resolved_command);
    errdefer alloc.free(res_cmd);

    const id_hash = computeServerIdentityHash(&ck.key_hash, cmd, res_cmd);
    return .{
        .cache_key = ck,
        .command = cmd,
        .resolved_command = res_cmd,
        .identity_hash = id_hash,
    };
}

fn cloneMcpServerIdentityImpl(alloc: std.mem.Allocator, src: *const McpServerIdentity) !McpServerIdentity {
    var ck = try cloneMcpCacheKey(alloc, &src.cache_key);
    errdefer ck.deinit(alloc);

    const cmd = try alloc.dupe(u8, src.command);
    errdefer alloc.free(cmd);
    const res_cmd = try alloc.dupe(u8, src.resolved_command);
    errdefer alloc.free(res_cmd);

    return .{
        .cache_key = ck,
        .command = cmd,
        .resolved_command = res_cmd,
        .identity_hash = src.identity_hash,
    };
}

fn verifyServerIdentityImpl(
    mgr: *const McpManager,
    io: std.Io,
    alloc: std.mem.Allocator,
    expected: *const McpServerIdentity,
) !McpIdentityVerification {
    const cfg = mgr.registry.findServer(expected.cache_key.server_id) orelse return .server_not_found;
    if (!cfg.enabled) return .server_disabled;

    var current = try computeServerIdentityImpl(io, alloc, cfg);
    defer current.deinit(alloc);

    if (!expected.eql(&current)) return .identity_mismatch;
    return .matched;
}

fn cloneMcpManifest(alloc: std.mem.Allocator, src: *const McpServerManifest) !*McpServerManifest {
    const m = try alloc.create(McpServerManifest);
    errdefer alloc.destroy(m);

    var ck = try cloneMcpCacheKey(alloc, &src.cache_key);
    errdefer ck.deinit(alloc);
    const sname = try alloc.dupe(u8, src.server_name);
    errdefer alloc.free(sname);
    const sver = try alloc.dupe(u8, src.server_version);
    errdefer alloc.free(sver);

    var tools: std.ArrayList(McpToolMeta) = .empty;
    errdefer {
        for (tools.items) |*t| t.deinit(alloc);
        tools.deinit(alloc);
    }
    try tools.ensureTotalCapacity(alloc, src.tools.len);
    for (src.tools) |t| {
        const tn = try alloc.dupe(u8, t.name);
        errdefer alloc.free(tn);
        const td = try alloc.dupe(u8, t.description);
        errdefer alloc.free(td);
        const ts = try alloc.dupe(u8, t.input_schema_json);
        errdefer alloc.free(ts);
        tools.appendAssumeCapacity(.{
            .name = tn,
            .description = td,
            .input_schema_json = ts,
            .schema_hash = t.schema_hash,
        });
    }

    m.* = .{
        .cache_key = ck,
        .fetched_at_ms = src.fetched_at_ms,
        .expires_at_ms = src.expires_at_ms,
        .server_name = sname,
        .server_version = sver,
        .complete = src.complete,
        .tools = try tools.toOwnedSlice(alloc),
    };
    return m;
}

/// Linear O(N) bounded NDJSON frame reader for MCP stdio transport.
/// Rejects oversized frames, unterminated trailing data on EOF, invalid UTF-8,
/// legacy `Content-Length:` framing, and non-JSON stdout pollution.
const McpNdjsonReader = struct {
    const shrink_threshold_bytes: usize = 256 * 1024;

    buf: std.ArrayList(u8) = .empty,
    head: usize = 0,
    scan_pos: usize = 0,
    max_line_bytes: usize = mcp_max_frame_bytes,
    bytes_scanned: usize = 0,

    fn deinit(self: *McpNdjsonReader, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    fn compactIfNeeded(self: *McpNdjsonReader, alloc: std.mem.Allocator) void {
        if (self.head == 0) return;
        const rem = self.buf.items.len - self.head;
        if (rem == 0) {
            if (self.buf.capacity > shrink_threshold_bytes) {
                self.buf.clearAndFree(alloc);
            } else {
                self.buf.clearRetainingCapacity();
            }
            self.head = 0;
            self.scan_pos = 0;
            return;
        }
        if (self.head >= 64 * 1024 or self.head * 2 >= self.buf.items.len) {
            std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[self.head..]);
            self.buf.shrinkRetainingCapacity(rem);
            self.scan_pos -= self.head;
            self.head = 0;
        }
    }

    fn validateAndExtractFrame(self: *McpNdjsonReader, alloc: std.mem.Allocator, nl: usize) !?[]u8 {
        const frame_len = nl - self.head;
        if (frame_len > self.max_line_bytes) return error.McpFrameTooLarge;
        const line = std.mem.trimEnd(u8, self.buf.items[self.head..nl], "\r");
        self.head = nl + 1;
        self.scan_pos = self.head;

        if (line.len == 0) {
            self.compactIfNeeded(alloc);
            return null;
        }

        if (!std.unicode.utf8ValidateSlice(line)) {
            return error.InvalidUtf8Frame;
        }

        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len >= "content-length:".len and
            std.ascii.eqlIgnoreCase(trimmed[0.."content-length:".len], "content-length:"))
        {
            return error.LegacyContentLengthUnsupported;
        }

        // Strict JSON-RPC 2.0 object framing: never scan ahead to recover from stdout pollution
        if (trimmed.len == 0 or trimmed[0] != '{') {
            return error.StdoutProtocolPollution;
        }

        const owned = try alloc.dupe(u8, trimmed);
        self.compactIfNeeded(alloc);
        return owned;
    }

    fn feedChunk(self: *McpNdjsonReader, alloc: std.mem.Allocator, data: []const u8) !void {
        const cur_line_len = self.buf.items.len - self.head;
        if (std.mem.indexOfScalar(u8, data, '\n')) |nl_in_chunk| {
            if (cur_line_len + nl_in_chunk > self.max_line_bytes) return error.McpFrameTooLarge;
        } else if (cur_line_len + data.len > self.max_line_bytes) {
            return error.McpFrameTooLarge;
        }
        try self.buf.appendSlice(alloc, data);
    }

    fn popBufferedFrame(self: *McpNdjsonReader, alloc: std.mem.Allocator) !?[]u8 {
        while (self.scan_pos < self.buf.items.len) {
            const slice = self.buf.items[self.scan_pos..];
            if (std.mem.indexOfScalar(u8, slice, '\n')) |rel_nl| {
                self.bytes_scanned += rel_nl + 1;
                const nl = self.scan_pos + rel_nl;
                if (try self.validateAndExtractFrame(alloc, nl)) |owned| return owned;
                continue;
            }
            self.bytes_scanned += slice.len;
            self.scan_pos = self.buf.items.len;
        }
        if (self.buf.items.len - self.head > self.max_line_bytes) return error.McpFrameTooLarge;
        return null;
    }

    fn checkEof(self: *const McpNdjsonReader) !void {
        const rem = std.mem.trim(u8, self.buf.items[self.head..], " \t\r");
        if (rem.len > 0) return error.UnterminatedFrame;
    }

    fn nextFrame(self: *McpNdjsonReader, io: std.Io, alloc: std.mem.Allocator, file: std.Io.File) !?[]u8 {
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            if (try self.popBufferedFrame(alloc)) |owned| return owned;
            self.compactIfNeeded(alloc);

            var iov = [_][]u8{&chunk};
            const n = file.readStreaming(io, &iov) catch |err| switch (err) {
                error.EndOfStream => {
                    try self.checkEof();
                    return null;
                },
                else => return err,
            };
            if (n == 0) {
                try self.checkEof();
                return null;
            }
            try self.feedChunk(alloc, chunk[0..n]);
        }
    }
};

const McpLiveServer = struct {
    io: std.Io,
    l0: std.mem.Allocator,
    generation: u64,
    pgid: std.posix.pid_t,
    child: std.process.Child,
    max_frame_bytes: usize,
    max_json_depth: usize,
    max_notifications_per_call: usize,
    spawn_identity_hash: [64]u8,

    write_mutex: std.Io.Mutex = .init,
    stdin_file: ?std.Io.File = null,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    join_mutex: std.Io.Mutex = .init,

    state: McpServerState = .starting,
    next_req_id: u64 = 1,
    pending_active: bool = false,
    pending_id: u64 = 0,
    pending_notifications: usize = 0,
    pending_done: bool = false,
    pending_response_raw: ?[]u8 = null,

    canceled_ids: [32]u64 = @splat(0),
    canceled_count: usize = 0,

    transport_err: ?anyerror = null,
    stdout_done: bool = false,
    stderr_done: bool = false,
    reaped: bool = false,
    pgid_killed: bool = false,
    tasks_awaited: bool = false,
    exit_code: ?u8 = null,
    term_signal: bool = false,

    manifest_dirty: bool = false,
    list_changed_count: u64 = 0,
    stderr_output: mem_mod.BoundedOutput,

    server_name: []u8,
    server_version: []u8,
    live_manifest: ?*McpServerManifest = null,

    tasks: std.Io.Group = .init,

    fn isCanceledIdLocked(self: *const McpLiveServer, id: u64) bool {
        const lim = @min(self.canceled_count, self.canceled_ids.len);
        for (self.canceled_ids[0..lim]) |cid| {
            if (cid == id) return true;
        }
        return false;
    }

    fn recordCanceledIdLocked(self: *McpLiveServer, id: u64) void {
        const idx = self.canceled_count % self.canceled_ids.len;
        self.canceled_ids[idx] = id;
        self.canceled_count += 1;
    }
};

const McpServerSlot = struct {
    call_mutex: std.Io.Mutex = .init,
    in_use: std.atomic.Value(bool) = .init(false),
    is_live: std.atomic.Value(bool) = .init(false),
    live: ?*McpLiveServer = null,
    consecutive_failures: u32 = 0,
    next_allowed_start_ms: i64 = 0,

    fn setLiveLocked(self: *McpServerSlot, srv: ?*McpLiveServer) void {
        self.live = srv;
        self.is_live.store(srv != null, .release);
    }
};

fn writeLineToLiveServer(srv: *McpLiveServer, payload: []const u8) !void {
    srv.write_mutex.lockUncancelable(srv.io);
    defer srv.write_mutex.unlock(srv.io);
    const f = srv.stdin_file orelse return error.McpTransportClosed;
    try f.writeStreamingAll(srv.io, payload);
}

fn closeLiveServerStdin(srv: *McpLiveServer) void {
    srv.write_mutex.lockUncancelable(srv.io);
    defer srv.write_mutex.unlock(srv.io);
    if (srv.stdin_file) |f| {
        f.close(srv.io);
        srv.stdin_file = null;
    }
}

fn shutdownAndDestroyLiveServer(l0: std.mem.Allocator, io: std.Io, srv: *McpLiveServer, grace_ms: u64) void {
    srv.mutex.lockUncancelable(io);
    srv.state = .stopping;
    srv.mutex.unlock(io);

    // 1. Close stdin to invite graceful EOF exit
    closeLiveServerStdin(srv);

    // 2. Brief grace wait for full voluntary exit (leader reaped AND stdout/stderr pipes closed)
    const step_grace = @max(@as(u64, 15), grace_ms / 2);
    waitFullyStoppedGrace(io, srv, step_grace);

    // 3. Escalate to SIGTERM(-pgid) -> grace -> SIGKILL(-pgid) whenever leader OR any descendant holding pipes remains active
    srv.mutex.lockUncancelable(io);
    const need_kill = (!srv.reaped or !srv.stdout_done or !srv.stderr_done) and !srv.pgid_killed and srv.pgid > 0;
    if (need_kill) srv.pgid_killed = true;
    const pgid = srv.pgid;
    srv.mutex.unlock(io);

    if (need_kill) {
        std.posix.kill(-pgid, .TERM) catch {};
        waitFullyStoppedGrace(io, srv, @max(@as(u64, 30), grace_ms));
        srv.mutex.lockUncancelable(io);
        const still_active = !srv.reaped or !srv.stdout_done or !srv.stderr_done;
        srv.mutex.unlock(io);
        if (still_active) {
            std.posix.kill(-pgid, .KILL) catch {};
        }
    }

    // 4. Join reader, stderr drainer, and reaper tasks
    srv.join_mutex.lockUncancelable(io);
    if (!srv.tasks_awaited) {
        srv.tasks.await(io) catch {};
        srv.tasks_awaited = true;
    }
    srv.join_mutex.unlock(io);

    // 5. Free all L0 allocations owned by McpLiveServer
    if (srv.pending_response_raw) |raw| l0.free(raw);
    l0.free(srv.server_name);
    l0.free(srv.server_version);
    if (srv.live_manifest) |m| {
        m.deinit(l0);
        l0.destroy(m);
    }
    l0.destroy(srv);
}

fn waitFullyStoppedGrace(io: std.Io, srv: *McpLiveServer, wait_ms: u64) void {
    const deadline = mcpNowMonotonicMs(io) + @as(i64, @intCast(wait_ms));
    srv.mutex.lockUncancelable(io);
    defer srv.mutex.unlock(io);
    while (!srv.reaped or !srv.stdout_done or !srv.stderr_done) {
        const now = mcpNowMonotonicMs(io);
        if (now >= deadline) break;
        const rem: u64 = @intCast(deadline - now);
        srv.cond.waitTimeout(io, &srv.mutex, .{
            .duration = .{
                .raw = .fromMilliseconds(@intCast(rem)),
                .clock = .awake,
            },
        }) catch break;
    }
}

fn destroyServerSlot(l0: std.mem.Allocator, io: std.Io, slot: *McpServerSlot) void {
    if (slot.live) |srv| {
        shutdownAndDestroyLiveServer(l0, io, srv, 80);
        slot.setLiveLocked(null);
    }
    l0.destroy(slot);
}

fn formatJsonRpcIdAlloc(alloc: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    return switch (id_val) {
        .integer => |n| alloc.print("{d}", .{n}),
        .string => |s| blk: {
            var w: std.Io.Writer.Allocating = .init(alloc);
            errdefer w.deinit();
            try std.json.Stringify.encodeJsonString(s, .{}, &w.writer);
            break :blk w.toOwnedSlice();
        },
        else => error.MalformedJsonRpcId,
    };
}

fn mcpStdoutReaderTask(srv: *McpLiveServer, file_opt: ?std.Io.File) void {
    defer {
        if (file_opt) |f| f.close(srv.io);
        srv.mutex.lockUncancelable(srv.io);
        srv.stdout_done = true;
        srv.cond.broadcast(srv.io);
        srv.mutex.unlock(srv.io);
    }
    const file = file_opt orelse return;
    var reader: McpNdjsonReader = .{ .max_line_bytes = srv.max_frame_bytes };
    defer reader.deinit(srv.l0);

    while (true) {
        const frame_opt = reader.nextFrame(srv.io, srv.l0, file) catch |err| {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = err;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        };
        const frame = frame_opt orelse return;
        defer srv.l0.free(frame);

        if (!validateJsonNestingDepth(frame, srv.max_json_depth)) {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.JsonNestingTooDeep;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        }

        const parsed = std.json.parseFromSlice(std.json.Value, srv.l0, frame, .{
            .ignore_unknown_fields = true,
        }) catch {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        }
        const obj = parsed.value.object;
        const jver = getJsonStr(obj, "jsonrpc") orelse {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        };
        if (!std.mem.eql(u8, jver, "2.0")) {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        }

        const method_opt = getJsonStr(obj, "method");
        const id_opt = obj.get("id");

        if (method_opt) |method| {
            // Track bounded message volume while a call is in flight
            var flood_exceeded = false;
            srv.mutex.lockUncancelable(srv.io);
            if (srv.pending_active) {
                srv.pending_notifications += 1;
                if (srv.pending_notifications > srv.max_notifications_per_call) {
                    if (srv.transport_err == null) srv.transport_err = error.ExcessiveServerMessages;
                    srv.cond.broadcast(srv.io);
                    flood_exceeded = true;
                }
            }
            srv.mutex.unlock(srv.io);
            if (flood_exceeded) return;

            if (id_opt) |id_val| {
                // Server-initiated request: respond to `ping`, return -32601 MethodNotFound for unsupported requests
                const id_json = formatJsonRpcIdAlloc(srv.l0, id_val) catch {
                    srv.mutex.lockUncancelable(srv.io);
                    if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
                    srv.cond.broadcast(srv.io);
                    srv.mutex.unlock(srv.io);
                    return;
                };
                defer srv.l0.free(id_json);

                const reply = if (std.mem.eql(u8, method, "ping"))
                    srv.l0.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n", .{id_json}) catch return
                else
                    srv.l0.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}\n", .{id_json}) catch return;
                defer srv.l0.free(reply);

                writeLineToLiveServer(srv, reply) catch {};
                continue;
            } else {
                // Server-initiated notification
                if (std.mem.eql(u8, method, "notifications/tools/list_changed")) {
                    srv.mutex.lockUncancelable(srv.io);
                    srv.manifest_dirty = true;
                    srv.list_changed_count += 1;
                    srv.mutex.unlock(srv.io);
                }
                continue;
            }
        }

        // Response envelope (must carry id and result or error)
        const id_val = id_opt orelse {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        };
        if (obj.get("result") == null and obj.get("error") == null) {
            srv.mutex.lockUncancelable(srv.io);
            if (srv.transport_err == null) srv.transport_err = error.MalformedJsonRpcEnvelope;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            return;
        }

        const resp_id: u64 = switch (id_val) {
            .integer => |n| if (n >= 0) @intCast(n) else {
                srv.mutex.lockUncancelable(srv.io);
                if (srv.transport_err == null) srv.transport_err = error.MismatchedResponseId;
                srv.cond.broadcast(srv.io);
                srv.mutex.unlock(srv.io);
                return;
            },
            else => {
                srv.mutex.lockUncancelable(srv.io);
                if (srv.transport_err == null) srv.transport_err = error.MismatchedResponseId;
                srv.cond.broadcast(srv.io);
                srv.mutex.unlock(srv.io);
                return;
            },
        };

        srv.mutex.lockUncancelable(srv.io);
        if (srv.isCanceledIdLocked(resp_id)) {
            // Late reply to an explicitly canceled request in this generation: ignore cleanly
            srv.mutex.unlock(srv.io);
            continue;
        }
        if (srv.pending_active and !srv.pending_done and srv.pending_id == resp_id) {
            const dup = srv.l0.dupe(u8, frame) catch {
                if (srv.transport_err == null) srv.transport_err = error.OutOfMemory;
                srv.cond.broadcast(srv.io);
                srv.mutex.unlock(srv.io);
                return;
            };
            if (srv.pending_response_raw) |old| srv.l0.free(old);
            srv.pending_response_raw = dup;
            srv.pending_done = true;
            srv.cond.broadcast(srv.io);
            srv.mutex.unlock(srv.io);
            continue;
        }

        // Unsolicited or mismatched response ID -> reject transport
        if (srv.transport_err == null) srv.transport_err = error.MismatchedResponseId;
        srv.cond.broadcast(srv.io);
        srv.mutex.unlock(srv.io);
        return;
    }
}

fn mcpStderrDrainerTask(srv: *McpLiveServer, file_opt: ?std.Io.File) void {
    defer {
        if (file_opt) |f| f.close(srv.io);
        srv.mutex.lockUncancelable(srv.io);
        srv.stderr_done = true;
        srv.cond.broadcast(srv.io);
        srv.mutex.unlock(srv.io);
    }
    const file = file_opt orelse return;
    var buf: [4096]u8 = undefined;
    while (true) {
        var iov = [_][]u8{&buf};
        const n = file.readStreaming(srv.io, &iov) catch break;
        if (n == 0) break;
        srv.mutex.lockUncancelable(srv.io);
        srv.stderr_output.append(buf[0..n]);
        srv.mutex.unlock(srv.io);
    }
}

fn mcpReaperTask(srv: *McpLiveServer) void {
    const term = srv.child.wait(srv.io) catch null;
    srv.mutex.lockUncancelable(srv.io);
    if (term) |t| switch (t) {
        .exited => |c| srv.exit_code = @intCast(c),
        else => srv.term_signal = true,
    };
    srv.reaped = true;
    srv.cond.broadcast(srv.io);
    srv.mutex.unlock(srv.io);
}

fn collectHostEnvSlice(alloc: std.mem.Allocator, mgr: *const McpManager) ![]EnvPair {
    var list: std.ArrayList(EnvPair) = .empty;
    errdefer list.deinit(alloc);
    try list.ensureTotalCapacity(alloc, mgr.host_env.items.len);
    for (mgr.host_env.items) |p| {
        list.appendAssumeCapacity(.{ .key = p.key, .value = p.value });
    }
    return list.toOwnedSlice(alloc);
}

fn collectExtraSecretsAlloc(alloc: std.mem.Allocator, mgr: *const McpManager, cfg: *const McpServerConfig) ![][]const u8 {
    var secrets: std.ArrayList([]const u8) = .empty;
    errdefer secrets.deinit(alloc);
    const host_slice = try collectHostEnvSlice(alloc, mgr);
    defer alloc.free(host_slice);
    for (cfg.env_refs) |ref| {
        if (findHostEnvValue(host_slice, ref.source_var)) |val| {
            if (val.len >= 6) try secrets.append(alloc, val);
        }
    }
    return secrets.toOwnedSlice(alloc);
}

fn snapshotStderrSanitizedAlloc(
    alloc: std.mem.Allocator,
    io: std.Io,
    srv: *McpLiveServer,
    extra_secrets: []const []const u8,
) ![]u8 {
    srv.mutex.lockUncancelable(io);
    const raw = srv.stderr_output.writeSpillSummary(alloc, null) catch {
        srv.mutex.unlock(io);
        return alloc.dupe(u8, "");
    };
    srv.mutex.unlock(io);
    defer alloc.free(raw);
    return sanitizeMcpTextImpl(alloc, raw, extra_secrets);
}

const McpRpcResponse = struct {
    raw_frame: []u8,
    transmitted: bool,
    canceled: bool = false,
    timed_out: bool = false,
    transport_err: ?anyerror = null,
};

fn sendRpcRequestLocked(
    io: std.Io,
    alloc: std.mem.Allocator,
    srv: *McpLiveServer,
    method: []const u8,
    params_json: []const u8,
    timeout_ms: u64,
    allow_cancel_notification: bool,
    cancel_flag: ?*const std.atomic.Value(bool),
) !McpRpcResponse {
    if (cancel_flag) |cf| {
        if (cf.load(.acquire)) {
            return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = false, .canceled = true };
        }
    }

    const req_id = srv.next_req_id;
    srv.next_req_id += 1;

    var frame_w: std.Io.Writer.Allocating = .init(alloc);
    defer frame_w.deinit();
    try frame_w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{req_id});
    try std.json.Stringify.encodeJsonString(method, .{}, &frame_w.writer);
    try frame_w.writer.writeAll(",\"params\":");
    try frame_w.writer.writeAll(params_json);
    try frame_w.writer.writeAll("}\n");

    // Register pending request before writing so fast replies cannot race
    srv.mutex.lockUncancelable(io);
    if (srv.transport_err != null or srv.stdout_done or srv.reaped) {
        const err = srv.transport_err orelse error.McpTransportClosed;
        srv.mutex.unlock(io);
        return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = false, .transport_err = err };
    }
    if (srv.pending_response_raw) |old| {
        srv.l0.free(old);
        srv.pending_response_raw = null;
    }
    srv.pending_active = true;
    srv.pending_id = req_id;
    srv.pending_notifications = 0;
    srv.pending_done = false;
    srv.mutex.unlock(io);

    defer {
        srv.mutex.lockUncancelable(io);
        srv.pending_active = false;
        if (srv.pending_response_raw) |leftover| {
            srv.l0.free(leftover);
            srv.pending_response_raw = null;
        }
        srv.mutex.unlock(io);
    }

    writeLineToLiveServer(srv, frame_w.written()) catch |err| {
        return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = true, .transport_err = err };
    };

    const deadline_ms = mcpNowMonotonicMs(io) + @as(i64, @intCast(timeout_ms));

    while (true) {
        if (cancel_flag) |cf| {
            if (cf.load(.acquire)) {
                srv.mutex.lockUncancelable(io);
                srv.recordCanceledIdLocked(req_id);
                srv.mutex.unlock(io);
                if (allow_cancel_notification) {
                    sendBestEffortCancelNotification(alloc, srv, req_id, "client_cancelled");
                }
                return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = true, .canceled = true };
            }
        }

        srv.mutex.lockUncancelable(io);
        if (srv.pending_done) {
            const taken = srv.pending_response_raw.?;
            srv.pending_response_raw = null;
            srv.mutex.unlock(io);
            defer srv.l0.free(taken);
            return .{ .raw_frame = try alloc.dupe(u8, taken), .transmitted = true };
        }
        if (srv.transport_err) |terr| {
            srv.mutex.unlock(io);
            return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = true, .transport_err = terr };
        }
        if (srv.stdout_done or srv.reaped) {
            srv.mutex.unlock(io);
            return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = true, .transport_err = error.McpServerExited };
        }

        const now_ms = mcpNowMonotonicMs(io);
        if (now_ms >= deadline_ms) {
            srv.recordCanceledIdLocked(req_id);
            srv.mutex.unlock(io);
            if (allow_cancel_notification) {
                sendBestEffortCancelNotification(alloc, srv, req_id, "client_timeout");
            }
            return .{ .raw_frame = try alloc.dupe(u8, ""), .transmitted = true, .timed_out = true };
        }

        const rem_ms: u64 = @intCast(deadline_ms - now_ms);
        const slice_ms: u64 = if (cancel_flag != null) @min(rem_ms, 15) else @min(rem_ms, 50);
        srv.cond.waitTimeout(io, &srv.mutex, .{
            .duration = .{
                .raw = .fromMilliseconds(@intCast(@max(@as(u64, 1), slice_ms))),
                .clock = .awake,
            },
        }) catch {};
        srv.mutex.unlock(io);
    }
}

fn sendBestEffortCancelNotification(alloc: std.mem.Allocator, srv: *McpLiveServer, req_id: u64, reason: []const u8) void {
    const msg = alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"{s}\"}}}}\n",
        .{ req_id, reason },
    ) catch return;
    defer alloc.free(msg);
    writeLineToLiveServer(srv, msg) catch {};
}

fn getOrCreateSlot(mgr: *McpManager, server_id: []const u8) !*McpServerSlot {
    mgr.pool_mutex.lockUncancelable(mgr.io);
    defer mgr.pool_mutex.unlock(mgr.io);
    if (mgr.slots.get(server_id)) |slot| return slot;
    const slot = try mgr.l0.create(McpServerSlot);
    errdefer mgr.l0.destroy(slot);
    slot.* = .{};
    const owned_key = try mgr.l0.dupe(u8, server_id);
    errdefer mgr.l0.free(owned_key);
    try mgr.slots.put(mgr.l0, owned_key, slot);
    return slot;
}

fn recordSlotFailureAndBackoff(mgr: *McpManager, slot: *McpServerSlot, server_id: []const u8) void {
    slot.consecutive_failures +|= 1;
    const shift: u6 = @intCast(@min(slot.consecutive_failures - 1, 10));
    const exp_delay = mgr.opts.base_backoff_ms *| (@as(u64, 1) << shift);
    const capped = @min(exp_delay, mgr.opts.max_backoff_ms);
    const now_ms = mcpNowMonotonicMs(mgr.io);

    // Deterministic-seeded jitter in [0, capped/2]
    const seed: u64 = @as(u64, @bitCast(now_ms)) ^ std.hash.Wyhash.hash(slot.consecutive_failures, server_id);
    var prng = std.Random.DefaultPrng.init(seed);
    const jitter: u64 = if (capped >= 2) prng.random().intRangeAtMost(u64, 0, capped / 2) else 0;
    slot.next_allowed_start_ms = now_ms + @as(i64, @intCast(capped + jitter));
}

fn evictIdleServerIfAtLimit(mgr: *McpManager, exclude_slot: *McpServerSlot) !void {
    while (true) {
        var live_count: usize = 0;
        var candidate: ?*McpServerSlot = null;

        mgr.pool_mutex.lockUncancelable(mgr.io);
        var it = mgr.slots.iterator();
        while (it.next()) |e| {
            const s = e.value_ptr.*;
            if (s.is_live.load(.acquire)) {
                live_count += 1;
                if (s != exclude_slot and !s.in_use.load(.acquire) and candidate == null) {
                    candidate = s;
                }
            }
        }
        mgr.pool_mutex.unlock(mgr.io);

        if (live_count < mgr.opts.max_live_servers) return;
        const victim = candidate orelse return error.TooManyLiveServers;

        victim.call_mutex.lockUncancelable(mgr.io);
        if (victim.live) |old| {
            victim.setLiveLocked(null);
            victim.call_mutex.unlock(mgr.io);
            shutdownAndDestroyLiveServer(mgr.l0, mgr.io, old, mgr.opts.shutdown_grace_ms);
        } else {
            victim.call_mutex.unlock(mgr.io);
        }
    }
}

fn spawnLiveServerProcess(mgr: *McpManager, io: std.Io, cfg: *const McpServerConfig) !*McpLiveServer {
    const host_slice = try collectHostEnvSlice(mgr.l0, mgr);
    defer mgr.l0.free(host_slice);

    var filtered_env = try buildFilteredMcpEnvironMapImpl(mgr.l0, host_slice, cfg);
    defer filtered_env.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(mgr.l0);
    try argv.ensureTotalCapacity(mgr.l0, 1 + cfg.args.len);
    // Always pass resolved canonical absolute path as argv[0]
    argv.appendAssumeCapacity(cfg.resolved_command);
    for (cfg.args) |a| argv.appendAssumeCapacity(a);

    const child_cwd: std.process.Child.Cwd = if (cfg.cwd) |c| .{ .path = c } else .inherit;

    var child = try std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = cfg.resolved_command } },
        .argv = argv.items,
        .cwd = child_cwd,
        .environ_map = &filtered_env,
        .pgid = 0,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const pgid: std.posix.pid_t = child.id orelse {
        _ = child.wait(io) catch {};
        return error.MissingChildPgid;
    };

    // Transfer pipe fd ownership BEFORE launching background tasks
    const stdin_file = child.stdin;
    child.stdin = null;
    const stdout_file = child.stdout;
    child.stdout = null;
    const stderr_file = child.stderr;
    child.stderr = null;

    const gen = mgr.next_generation.fetchAdd(1, .acq_rel);
    _ = mgr.spawn_counter.fetchAdd(1, .acq_rel);

    const sname = try mgr.l0.dupe(u8, "");
    errdefer mgr.l0.free(sname);
    const sver = try mgr.l0.dupe(u8, "");
    errdefer mgr.l0.free(sver);

    const spawn_id_hash = blk: {
        var id_snap = try computeServerIdentityImpl(io, mgr.l0, cfg);
        defer id_snap.deinit(mgr.l0);
        break :blk id_snap.identity_hash;
    };

    const srv = try mgr.l0.create(McpLiveServer);
    srv.* = .{
        .io = io,
        .l0 = mgr.l0,
        .generation = gen,
        .pgid = pgid,
        .child = child,
        .max_frame_bytes = mgr.opts.max_frame_bytes,
        .max_json_depth = mgr.opts.max_json_depth,
        .max_notifications_per_call = mgr.opts.max_notifications_per_call,
        .spawn_identity_hash = spawn_id_hash,
        .stdin_file = stdin_file,
        .stderr_output = mem_mod.BoundedOutput.init(),
        .server_name = sname,
        .server_version = sver,
    };

    var out_started = false;
    var err_started = false;
    var reap_started = false;
    errdefer {
        closeLiveServerStdin(srv);
        if (!out_started) if (stdout_file) |f| f.close(io);
        if (!err_started) if (stderr_file) |f| f.close(io);
        if (pgid > 0) std.posix.kill(-pgid, .KILL) catch {};
        if (!reap_started) _ = srv.child.wait(io) catch {};
        if (out_started or err_started or reap_started) srv.tasks.await(io) catch {};
        mgr.l0.free(srv.server_name);
        mgr.l0.free(srv.server_version);
        mgr.l0.destroy(srv);
    }

    try srv.tasks.concurrent(io, mcpStdoutReaderTask, .{ srv, stdout_file });
    out_started = true;
    try srv.tasks.concurrent(io, mcpStderrDrainerTask, .{ srv, stderr_file });
    err_started = true;
    try srv.tasks.concurrent(io, mcpReaperTask, .{srv});
    reap_started = true;

    return srv;
}

/// Versioned adapter dispatch: bootstrap (`2025-11-25` handshake vs future `2026-07-28` discovery).
fn runAdapterBootstrapLocked(
    mgr: *McpManager,
    io: std.Io,
    srv: *McpLiveServer,
    cfg: *const McpServerConfig,
    extra_secrets: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    switch (cfg.protocol) {
        .v2025_11_25 => {
            var params_w: std.Io.Writer.Allocating = .init(mgr.l0);
            defer params_w.deinit();
            // Advertise ONLY implemented client capabilities (empty object; sampling/elicitation/roots/tasks disabled)
            try params_w.writer.print(
                "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"zbit\",\"version\":\"{s}\"}}}}",
                .{ mcp_protocol_2025_11_25, ZBIT_VERSION },
            );

            // CRITICAL: NEVER send notifications/cancelled for initialize (MCP 2025-11-25 spec)
            const resp = try sendRpcRequestLocked(
                io,
                mgr.l0,
                srv,
                "initialize",
                params_w.written(),
                cfg.timeout_ms,
                false,
                cancel_flag,
            );
            defer mgr.l0.free(resp.raw_frame);

            if (resp.canceled) return error.McpCanceled;
            if (resp.timed_out) return error.McpTimeout;
            if (resp.transport_err) |e| return e;

            const parsed = std.json.parseFromSlice(std.json.Value, mgr.l0, resp.raw_frame, .{
                .ignore_unknown_fields = true,
            }) catch return error.MalformedJsonRpcEnvelope;
            defer parsed.deinit();

            const obj = parsed.value.object;
            if (obj.get("error") != null) return error.McpInitializeFailed;
            const res_val = obj.get("result") orelse return error.McpInitializeFailed;
            if (res_val != .object) return error.McpInitializeFailed;
            const res_obj = res_val.object;

            // Validate negotiated protocol version strictly
            const neg_ver = getJsonStr(res_obj, "protocolVersion") orelse return error.UnsupportedProtocolVersion;
            if (!std.mem.eql(u8, neg_ver, mcp_protocol_2025_11_25)) {
                return error.UnsupportedProtocolVersion;
            }

            // Validate server advertises `tools` capability
            const caps_val = res_obj.get("capabilities") orelse return error.ToolsCapabilityMissing;
            if (caps_val != .object or caps_val.object.get("tools") == null) {
                return error.ToolsCapabilityMissing;
            }

            if (res_obj.get("serverInfo")) |siv| {
                if (siv == .object) {
                    if (getJsonStr(siv.object, "name")) |sn| {
                        const clean_name = try sanitizeMcpTextImpl(mgr.l0, sn, extra_secrets);
                        mgr.l0.free(srv.server_name);
                        srv.server_name = clean_name;
                    }
                    if (getJsonStr(siv.object, "version")) |sv| {
                        const clean_ver = try sanitizeMcpTextImpl(mgr.l0, sv, extra_secrets);
                        mgr.l0.free(srv.server_version);
                        srv.server_version = clean_ver;
                    }
                }
            }

            // Send notifications/initialized
            try writeLineToLiveServer(srv, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
        },
        .v2026_07_28 => return error.ProtocolAdapterNotImplemented,
    }
}

/// Versioned adapter dispatch: paginated `tools/list` discovery and manifest normalization.
fn runAdapterFetchManifestLocked(
    mgr: *McpManager,
    io: std.Io,
    srv: *McpLiveServer,
    cfg: *const McpServerConfig,
    extra_secrets: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !*McpServerManifest {
    switch (cfg.protocol) {
        .v2025_11_25 => {},
        .v2026_07_28 => return error.ProtocolAdapterNotImplemented,
    }

    var tools_list: std.ArrayList(McpToolMeta) = .empty;
    errdefer {
        for (tools_list.items) |*t| t.deinit(mgr.l0);
        tools_list.deinit(mgr.l0);
    }

    var seen_cursors: std.ArrayList([]u8) = .empty;
    defer {
        for (seen_cursors.items) |c| mgr.l0.free(c);
        seen_cursors.deinit(mgr.l0);
    }

    var next_cursor: ?[]u8 = null;
    defer if (next_cursor) |c| mgr.l0.free(c);

    var total_manifest_bytes: usize = 0;
    var page_idx: usize = 0;
    var complete = false;

    while (page_idx < mgr.opts.max_manifest_pages) : (page_idx += 1) {
        var params_w: std.Io.Writer.Allocating = .init(mgr.l0);
        defer params_w.deinit();
        if (next_cursor) |cur| {
            try params_w.writer.writeAll("{\"cursor\":");
            try std.json.Stringify.encodeJsonString(cur, .{}, &params_w.writer);
            try params_w.writer.writeByte('}');
        } else {
            try params_w.writer.writeAll("{}");
        }

        const resp = try sendRpcRequestLocked(
            io,
            mgr.l0,
            srv,
            "tools/list",
            params_w.written(),
            cfg.timeout_ms,
            true,
            cancel_flag,
        );
        defer mgr.l0.free(resp.raw_frame);

        if (resp.canceled) return error.McpCanceled;
        if (resp.timed_out) return error.McpTimeout;
        if (resp.transport_err) |e| return e;

        total_manifest_bytes += resp.raw_frame.len;
        if (total_manifest_bytes > mgr.opts.max_manifest_bytes) return error.ManifestTooLarge;

        const parsed = std.json.parseFromSlice(std.json.Value, mgr.l0, resp.raw_frame, .{
            .ignore_unknown_fields = true,
        }) catch return error.MalformedJsonRpcEnvelope;
        defer parsed.deinit();

        const obj = parsed.value.object;
        if (obj.get("error") != null) return error.McpToolsListFailed;
        const res_val = obj.get("result") orelse return error.McpToolsListFailed;
        if (res_val != .object) return error.McpToolsListFailed;
        const res_obj = res_val.object;

        const tools_val = res_obj.get("tools") orelse return error.McpToolsListFailed;
        if (tools_val != .array) return error.McpToolsListFailed;

        for (tools_val.array.items) |item| {
            if (item != .object) return error.McpToolsListFailed;
            if (tools_list.items.len >= mgr.opts.max_tools_per_server) return error.ManifestTooManyTools;

            const tobj = item.object;
            const raw_name = getJsonStr(tobj, "name") orelse return error.McpToolsListFailed;
            if (raw_name.len == 0 or raw_name.len > 128) return error.McpToolsListFailed;

            const clean_name = try sanitizeMcpTextImpl(mgr.l0, raw_name, extra_secrets);
            errdefer mgr.l0.free(clean_name);

            // Reject duplicate tool names so a server cannot shadow schemas between lookup & search
            for (tools_list.items) |existing_tool| {
                if (std.mem.eql(u8, existing_tool.name, clean_name)) return error.DuplicateToolName;
            }

            const raw_desc = getJsonStr(tobj, "description") orelse "";
            const clean_desc = try sanitizeMcpTextImpl(mgr.l0, raw_desc, extra_secrets);
            errdefer mgr.l0.free(clean_desc);

            // Normalize inputSchema deterministically to canonical JSON
            var schema_w: std.Io.Writer.Allocating = .init(mgr.l0);
            defer schema_w.deinit();
            if (tobj.get("inputSchema")) |sv| {
                if (sv != .object) return error.McpToolsListFailed;
                try writeCanonicalJsonValue(mgr.l0, &schema_w.writer, sv, 0, mgr.opts.max_json_depth);
            } else {
                try schema_w.writer.writeAll("{\"type\":\"object\"}");
            }
            const schema_json = try schema_w.toOwnedSlice();
            errdefer mgr.l0.free(schema_json);
            const schema_hash = sha256HexBytes(schema_json);

            try tools_list.append(mgr.l0, .{
                .name = clean_name,
                .description = clean_desc,
                .input_schema_json = schema_json,
                .schema_hash = schema_hash,
            });
        }

        if (res_obj.get("nextCursor")) |ncv| {
            if (ncv == .string and ncv.string.len > 0) {
                // Reject cyclic pagination cursors immediately
                for (seen_cursors.items) |prev| {
                    if (std.mem.eql(u8, prev, ncv.string)) return error.CyclicPaginationCursor;
                }
                try seen_cursors.append(mgr.l0, try mgr.l0.dupe(u8, ncv.string));
                if (next_cursor) |old| mgr.l0.free(old);
                next_cursor = try mgr.l0.dupe(u8, ncv.string);
                continue;
            } else if (ncv != .null and !(ncv == .string and ncv.string.len == 0)) {
                return error.McpToolsListFailed;
            }
        }
        complete = true;
        break;
    }

    if (!complete) return error.ManifestTooManyPages;

    var ck = try computeMcpCacheKeyImpl(io, mgr.l0, cfg);
    errdefer ck.deinit(mgr.l0);
    const sname = try mgr.l0.dupe(u8, srv.server_name);
    errdefer mgr.l0.free(sname);
    const sver = try mgr.l0.dupe(u8, srv.server_version);
    errdefer mgr.l0.free(sver);

    const now_real = mcpNowRealtimeMs(io);
    const manifest = try mgr.l0.create(McpServerManifest);
    manifest.* = .{
        .cache_key = ck,
        .fetched_at_ms = now_real,
        .expires_at_ms = now_real + mgr.opts.cache_ttl_ms,
        .server_name = sname,
        .server_version = sver,
        .complete = true,
        .tools = try tools_list.toOwnedSlice(mgr.l0),
    };
    return manifest;
}

fn ensureServerReadyLocked(
    mgr: *McpManager,
    io: std.Io,
    slot: *McpServerSlot,
    cfg: *const McpServerConfig,
    extra_secrets: []const []const u8,
    force_refresh_manifest: bool,
    cancel_flag: ?*const std.atomic.Value(bool),
) !*McpLiveServer {
    if (!cfg.enabled) return error.McpServerDisabled;
    if (!cfg.protocol.isImplemented()) return error.ProtocolAdapterNotImplemented;

    // Check if existing live server is healthy
    if (slot.live) |srv| {
        srv.mutex.lockUncancelable(io);
        const healthy = srv.state == .ready and srv.transport_err == null and !srv.stdout_done and !srv.reaped;
        const dirty = srv.manifest_dirty;
        srv.mutex.unlock(io);

        if (healthy) {
            var cur_id = try computeServerIdentityImpl(io, mgr.l0, cfg);
            const identity_matches = std.mem.eql(u8, &srv.spawn_identity_hash, &cur_id.identity_hash);
            cur_id.deinit(mgr.l0);
            if (identity_matches) {
                if (force_refresh_manifest or dirty or srv.live_manifest == null) {
                    const fresh = runAdapterFetchManifestLocked(mgr, io, srv, cfg, extra_secrets, cancel_flag) catch |err| {
                        slot.setLiveLocked(null);
                        shutdownAndDestroyLiveServer(mgr.l0, io, srv, mgr.opts.shutdown_grace_ms);
                        recordSlotFailureAndBackoff(mgr, slot, cfg.id);
                        return err;
                    };
                    if (srv.live_manifest) |old| {
                        old.deinit(mgr.l0);
                        mgr.l0.destroy(old);
                    }
                    srv.live_manifest = fresh;
                    srv.mutex.lockUncancelable(io);
                    srv.manifest_dirty = false;
                    srv.mutex.unlock(io);
                    try storeAndPersistManifest(mgr, io, cfg.id, fresh);
                }
                return srv;
            }
        }

        // Unhealthy live server -> tear down cleanly before restarting
        slot.setLiveLocked(null);
        shutdownAndDestroyLiveServer(mgr.l0, io, srv, mgr.opts.shutdown_grace_ms);
    }

    // Enforce bounded exponential backoff cooldown on repeated failures
    const now_ms = mcpNowMonotonicMs(io);
    if (slot.next_allowed_start_ms > now_ms) {
        return error.ServerInBackoffCooldown;
    }

    try evictIdleServerIfAtLimit(mgr, slot);

    const srv = spawnLiveServerProcess(mgr, io, cfg) catch |err| {
        recordSlotFailureAndBackoff(mgr, slot, cfg.id);
        return err;
    };
    errdefer {
        shutdownAndDestroyLiveServer(mgr.l0, io, srv, mgr.opts.shutdown_grace_ms);
        recordSlotFailureAndBackoff(mgr, slot, cfg.id);
    }

    try runAdapterBootstrapLocked(mgr, io, srv, cfg, extra_secrets, cancel_flag);
    const manifest = try runAdapterFetchManifestLocked(mgr, io, srv, cfg, extra_secrets, cancel_flag);
    srv.live_manifest = manifest;

    srv.mutex.lockUncancelable(io);
    srv.state = .ready;
    srv.manifest_dirty = false;
    srv.mutex.unlock(io);

    slot.setLiveLocked(srv);
    slot.consecutive_failures = 0;
    slot.next_allowed_start_ms = 0;

    try storeAndPersistManifest(mgr, io, cfg.id, manifest);
    return srv;
}

// ──────────────── Advisory Atomic Disk Manifest Cache & Local Search ────────────────

fn mcpCacheFilePathAlloc(alloc: std.mem.Allocator, trusted_config_dir: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ trusted_config_dir, "cache", "mcp_manifests.json" });
}

fn storeManifestInMemory(mgr: *McpManager, server_id: []const u8, manifest_src: *const McpServerManifest) !void {
    const copy = try cloneMcpManifest(mgr.l0, manifest_src);
    errdefer {
        copy.deinit(mgr.l0);
        mgr.l0.destroy(copy);
    }

    mgr.pool_mutex.lockUncancelable(mgr.io);
    defer mgr.pool_mutex.unlock(mgr.io);
    if (mgr.manifests.fetchRemove(server_id)) |old| {
        mgr.l0.free(old.key);
        old.value.deinit(mgr.l0);
        mgr.l0.destroy(old.value);
    }
    const key_dup = try mgr.l0.dupe(u8, server_id);
    errdefer mgr.l0.free(key_dup);
    try mgr.manifests.put(mgr.l0, key_dup, copy);
}

fn persistManifestCacheToDisk(mgr: *McpManager, io: std.Io) !void {
    // Verify trusted config root is still absolute and safe
    const cache_dir = try std.fs.path.join(mgr.l0, &.{ mgr.registry.trusted_config_dir, "cache" });
    defer mgr.l0.free(cache_dir);

    std.Io.Dir.cwd().createDirPath(io, cache_dir) catch return;
    if (std.Io.Dir.openDirAbsolute(io, cache_dir, .{ .iterate = true })) |cd| {
        defer cd.close(io);
        cd.setPermissions(io, .fromMode(0o700)) catch {};
    } else |_| {}
    // Refuse to write if cache_dir symlink-escapes trusted_config_dir
    const real_cache_dir = std.Io.Dir.realPathFileAbsoluteAlloc(io, cache_dir, mgr.l0) catch return;
    defer mgr.l0.free(real_cache_dir);
    if (!isStrictDescendantPath(real_cache_dir, mgr.registry.trusted_config_dir)) return;

    const cache_path = try mcpCacheFilePathAlloc(mgr.l0, mgr.registry.trusted_config_dir);
    defer mgr.l0.free(cache_path);

    var w: std.Io.Writer.Allocating = .init(mgr.l0);
    defer w.deinit();

    mgr.pool_mutex.lockUncancelable(io);
    defer mgr.pool_mutex.unlock(io);

    try w.writer.print("{{\"cache_format_ver\":{d},\"entries\":{{", .{mcp_cache_format_version});
    var first_entry = true;
    var it = mgr.manifests.iterator();
    while (it.next()) |e| {
        if (!first_entry) try w.writer.writeByte(',');
        first_entry = false;
        const m = e.value_ptr.*;
        try std.json.Stringify.encodeJsonString(e.key_ptr.*, .{}, &w.writer);
        try w.writer.writeAll(":{\"cache_key\":{");
        try w.writer.print("\"cache_format_ver\":{d},\"server_id\":", .{m.cache_key.cache_format_ver});
        try std.json.Stringify.encodeJsonString(m.cache_key.server_id, .{}, &w.writer);
        try w.writer.writeAll(",\"canonical_exe_identity\":");
        try std.json.Stringify.encodeJsonString(m.cache_key.canonical_exe_identity, .{}, &w.writer);
        try w.writer.writeAll(",\"ordered_argv_digest\":");
        try std.json.Stringify.encodeJsonString(&m.cache_key.ordered_argv_digest, .{}, &w.writer);
        try w.writer.writeAll(",\"cwd_scope\":");
        try std.json.Stringify.encodeJsonString(m.cache_key.cwd_scope, .{}, &w.writer);
        try w.writer.writeAll(",\"env_ref_digest\":");
        try std.json.Stringify.encodeJsonString(&m.cache_key.env_ref_digest, .{}, &w.writer);
        try w.writer.writeAll(",\"auth_scope_id\":");
        try std.json.Stringify.encodeJsonString(m.cache_key.auth_scope_id, .{}, &w.writer);
        try w.writer.writeAll(",\"protocol_adapter_ver\":");
        try std.json.Stringify.encodeJsonString(m.cache_key.protocol_adapter_ver, .{}, &w.writer);
        try w.writer.print(",\"auth_generation\":{d},\"key_hash\":", .{m.cache_key.auth_generation});
        try std.json.Stringify.encodeJsonString(&m.cache_key.key_hash, .{}, &w.writer);
        try w.writer.print("}},\"fetched_at_ms\":{d},\"expires_at_ms\":{d},\"server_name\":", .{ m.fetched_at_ms, m.expires_at_ms });
        try std.json.Stringify.encodeJsonString(m.server_name, .{}, &w.writer);
        try w.writer.writeAll(",\"server_version\":");
        try std.json.Stringify.encodeJsonString(m.server_version, .{}, &w.writer);
        try w.writer.print(",\"complete\":{},\"tools\":[", .{m.complete});
        for (m.tools, 0..) |t, ti| {
            if (ti > 0) try w.writer.writeByte(',');
            try w.writer.writeAll("{\"name\":");
            try std.json.Stringify.encodeJsonString(t.name, .{}, &w.writer);
            try w.writer.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(t.description, .{}, &w.writer);
            try w.writer.writeAll(",\"input_schema_json\":");
            try std.json.Stringify.encodeJsonString(t.input_schema_json, .{}, &w.writer);
            try w.writer.writeAll(",\"schema_hash\":");
            try std.json.Stringify.encodeJsonString(&t.schema_hash, .{}, &w.writer);
            try w.writer.writeByte('}');
        }
        try w.writer.writeAll("]}");
    }
    try w.writer.writeAll("}}\n");

    // Atomic temp + fchmod(0600) + fsync + rename
    writeAtomicTextFile(io, cache_path, w.written(), true) catch {};
}

fn storeAndPersistManifest(mgr: *McpManager, io: std.Io, server_id: []const u8, manifest_src: *const McpServerManifest) !void {
    try storeManifestInMemory(mgr, server_id, manifest_src);
    try persistManifestCacheToDisk(mgr, io);
}

fn copyFixed64(dst: *[64]u8, src: []const u8) bool {
    if (src.len != 64) return false;
    @memcpy(dst, src);
    return true;
}

/// Lazily loads advisory disk cache into memory. Corrupt, oversized, symlink-escaping,
/// or incompatible cache files silently degrade to cache miss.
fn loadDiskManifestCacheIfNeeded(mgr: *McpManager, io: std.Io) void {
    mgr.pool_mutex.lockUncancelable(io);
    if (mgr.cache_loaded) {
        mgr.pool_mutex.unlock(io);
        return;
    }
    mgr.cache_loaded = true;
    mgr.pool_mutex.unlock(io);

    const cache_path = mcpCacheFilePathAlloc(mgr.l0, mgr.registry.trusted_config_dir) catch return;
    defer mgr.l0.free(cache_path);

    // Bounded read with symlink-escape + permission + ownership check; any error degrades to cache miss
    const raw = (readVerifiedTrustedFileAlloc(
        mgr.l0,
        io,
        mgr.registry.trusted_config_dir,
        cache_path,
        mgr.opts.max_manifest_bytes * 2,
    ) catch return) orelse return;
    defer mgr.l0.free(raw);

    if (!std.unicode.utf8ValidateSlice(raw)) return;
    if (!validateJsonNestingDepth(raw, mgr.opts.max_json_depth)) return;

    const parsed = std.json.parseFromSlice(std.json.Value, mgr.l0, raw, .{
        .ignore_unknown_fields = true,
    }) catch return;
    defer parsed.deinit();

    if (parsed.value != .object) return;
    const root = parsed.value.object;
    const fver_val = root.get("cache_format_ver") orelse return;
    if (fver_val != .integer or fver_val.integer != mcp_cache_format_version) return;

    const entries_val = root.get("entries") orelse return;
    if (entries_val != .object) return;

    const now_ms = mcpNowRealtimeMs(io);
    var it = entries_val.object.iterator();
    while (it.next()) |e| {
        const sid = e.key_ptr.*;
        if (e.value_ptr.* != .object) continue;
        const eobj = e.value_ptr.*.object;

        const fetched_v = eobj.get("fetched_at_ms") orelse continue;
        const expires_v = eobj.get("expires_at_ms") orelse continue;
        if (fetched_v != .integer or expires_v != .integer) continue;
        if (now_ms >= expires_v.integer) continue; // Stale entry -> cache miss

        const complete = getJsonBool(eobj, "complete") orelse false;
        if (!complete) continue;

        const ck_val = eobj.get("cache_key") orelse continue;
        if (ck_val != .object) continue;
        const ck_obj = ck_val.object;
        const ck_fver = ck_obj.get("cache_format_ver") orelse continue;
        const ck_agen = ck_obj.get("auth_generation") orelse continue;
        if (ck_fver != .integer or ck_fver.integer != mcp_cache_format_version) continue;
        if (ck_agen != .integer or ck_agen.integer < 0) continue;

        const ck_sid = getJsonStr(ck_obj, "server_id") orelse continue;
        const ck_exe = getJsonStr(ck_obj, "canonical_exe_identity") orelse continue;
        const ck_argv = getJsonStr(ck_obj, "ordered_argv_digest") orelse continue;
        const ck_cwd = getJsonStr(ck_obj, "cwd_scope") orelse continue;
        const ck_env = getJsonStr(ck_obj, "env_ref_digest") orelse continue;
        const ck_auth = getJsonStr(ck_obj, "auth_scope_id") orelse continue;
        const ck_pver = getJsonStr(ck_obj, "protocol_adapter_ver") orelse continue;
        const ck_hash = getJsonStr(ck_obj, "key_hash") orelse continue;

        var argv_dig: [64]u8 = undefined;
        var env_dig: [64]u8 = undefined;
        var key_dig: [64]u8 = undefined;
        if (!copyFixed64(&argv_dig, ck_argv) or !copyFixed64(&env_dig, ck_env) or !copyFixed64(&key_dig, ck_hash)) continue;

        const tools_val = eobj.get("tools") orelse continue;
        if (tools_val != .array) continue;
        if (tools_val.array.items.len > mgr.opts.max_tools_per_server) continue;

        const m = mgr.l0.create(McpServerManifest) catch continue;
        var tools_list: std.ArrayList(McpToolMeta) = .empty;
        var ok_tools = true;
        for (tools_val.array.items) |tv| {
            if (tv != .object) {
                ok_tools = false;
                break;
            }
            const tname = getJsonStr(tv.object, "name") orelse {
                ok_tools = false;
                break;
            };
            const tdesc = getJsonStr(tv.object, "description") orelse "";
            const tschema_raw = getJsonStr(tv.object, "input_schema_json") orelse {
                ok_tools = false;
                break;
            };
            const thash_s = getJsonStr(tv.object, "schema_hash") orelse {
                ok_tools = false;
                break;
            };
            var thash: [64]u8 = undefined;
            if (!copyFixed64(&thash, thash_s)) {
                ok_tools = false;
                break;
            }
            if (!std.unicode.utf8ValidateSlice(tschema_raw) or !validateJsonNestingDepth(tschema_raw, mgr.opts.max_json_depth)) {
                ok_tools = false;
                break;
            }
            const parsed_tschema = std.json.parseFromSlice(std.json.Value, mgr.l0, tschema_raw, .{}) catch {
                ok_tools = false;
                break;
            };
            defer parsed_tschema.deinit();
            if (parsed_tschema.value != .object) {
                ok_tools = false;
                break;
            }
            var canon_sw: std.Io.Writer.Allocating = .init(mgr.l0);
            defer canon_sw.deinit();
            writeCanonicalJsonValue(mgr.l0, &canon_sw.writer, parsed_tschema.value, 0, mgr.opts.max_json_depth) catch {
                ok_tools = false;
                break;
            };
            const computed_hash = sha256HexBytes(canon_sw.written());
            if (!std.mem.eql(u8, &computed_hash, &thash)) {
                ok_tools = false;
                break;
            }
            const name_dup = sanitizeMcpTextImpl(mgr.l0, tname, &.{}) catch {
                ok_tools = false;
                break;
            };
            var dup_cached_name = false;
            for (tools_list.items) |existing_tool| {
                if (std.mem.eql(u8, existing_tool.name, name_dup)) {
                    dup_cached_name = true;
                    break;
                }
            }
            if (dup_cached_name) {
                mgr.l0.free(name_dup);
                ok_tools = false;
                break;
            }
            const desc_dup = sanitizeMcpTextImpl(mgr.l0, tdesc, &.{}) catch {
                mgr.l0.free(name_dup);
                ok_tools = false;
                break;
            };
            const schema_dup = canon_sw.toOwnedSlice() catch {
                mgr.l0.free(name_dup);
                mgr.l0.free(desc_dup);
                ok_tools = false;
                break;
            };
            tools_list.append(mgr.l0, .{
                .name = name_dup,
                .description = desc_dup,
                .input_schema_json = schema_dup,
                .schema_hash = thash,
            }) catch {
                mgr.l0.free(name_dup);
                mgr.l0.free(desc_dup);
                mgr.l0.free(schema_dup);
                ok_tools = false;
                break;
            };
        }

        if (!ok_tools) {
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        }

        const owned_sid = mgr.l0.dupe(u8, ck_sid) catch {
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_exe = mgr.l0.dupe(u8, ck_exe) catch {
            mgr.l0.free(owned_sid);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_cwd = mgr.l0.dupe(u8, ck_cwd) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_auth = mgr.l0.dupe(u8, ck_auth) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            mgr.l0.free(owned_cwd);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_pver = mgr.l0.dupe(u8, ck_pver) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            mgr.l0.free(owned_cwd);
            mgr.l0.free(owned_auth);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_sname = sanitizeMcpTextImpl(mgr.l0, getJsonStr(eobj, "server_name") orelse "", &.{}) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            mgr.l0.free(owned_cwd);
            mgr.l0.free(owned_auth);
            mgr.l0.free(owned_pver);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_sver = sanitizeMcpTextImpl(mgr.l0, getJsonStr(eobj, "server_version") orelse "", &.{}) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            mgr.l0.free(owned_cwd);
            mgr.l0.free(owned_auth);
            mgr.l0.free(owned_pver);
            mgr.l0.free(owned_sname);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        const owned_tools = tools_list.toOwnedSlice(mgr.l0) catch {
            mgr.l0.free(owned_sid);
            mgr.l0.free(owned_exe);
            mgr.l0.free(owned_cwd);
            mgr.l0.free(owned_auth);
            mgr.l0.free(owned_pver);
            mgr.l0.free(owned_sname);
            mgr.l0.free(owned_sver);
            for (tools_list.items) |*t| t.deinit(mgr.l0);
            tools_list.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };

        m.* = .{
            .cache_key = .{
                .cache_format_ver = mcp_cache_format_version,
                .server_id = owned_sid,
                .canonical_exe_identity = owned_exe,
                .ordered_argv_digest = argv_dig,
                .cwd_scope = owned_cwd,
                .env_ref_digest = env_dig,
                .auth_scope_id = owned_auth,
                .protocol_adapter_ver = owned_pver,
                .auth_generation = @intCast(ck_agen.integer),
                .key_hash = key_dig,
            },
            .fetched_at_ms = fetched_v.integer,
            .expires_at_ms = expires_v.integer,
            .server_name = owned_sname,
            .server_version = owned_sver,
            .complete = true,
            .tools = owned_tools,
        };

        mgr.pool_mutex.lockUncancelable(io);
        if (mgr.manifests.contains(sid)) {
            mgr.pool_mutex.unlock(io);
            m.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        }
        const map_key = mgr.l0.dupe(u8, sid) catch {
            mgr.pool_mutex.unlock(io);
            m.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        mgr.manifests.put(mgr.l0, map_key, m) catch {
            mgr.l0.free(map_key);
            mgr.pool_mutex.unlock(io);
            m.deinit(mgr.l0);
            mgr.l0.destroy(m);
            continue;
        };
        mgr.pool_mutex.unlock(io);
    }
}

fn mcpGetCachedManifestImpl(mgr: *McpManager, io: std.Io, server_id: []const u8) ?*const McpServerManifest {
    const cfg = mgr.registry.findServer(server_id) orelse return null;
    if (!cfg.enabled) return null;

    loadDiskManifestCacheIfNeeded(mgr, io);

    var cur_key = computeMcpCacheKeyImpl(io, mgr.l0, cfg) catch return null;
    defer cur_key.deinit(mgr.l0);

    const now_ms = mcpNowRealtimeMs(io);
    mgr.pool_mutex.lockUncancelable(io);
    defer mgr.pool_mutex.unlock(io);

    const m = mgr.manifests.get(server_id) orelse return null;
    if (!m.complete or now_ms >= m.expires_at_ms) return null;
    if (!m.cache_key.eql(&cur_key)) return null;
    return m;
}

fn scoreToolAgainstQuery(server_id: []const u8, tool: *const McpToolMeta, query: []const u8) u32 {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return 1;

    var total: u32 = 0;
    var tok_it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    while (tok_it.next()) |tok| {
        var tok_score: u32 = 0;
        if (std.ascii.eqlIgnoreCase(tool.name, tok)) {
            tok_score += 20;
        } else if (indexOfIgnoreCase(tool.name, tok) != null) {
            tok_score += 10;
        }
        if (indexOfIgnoreCase(server_id, tok) != null) {
            tok_score += 6;
        }
        if (indexOfIgnoreCase(tool.description, tok) != null) {
            tok_score += 4;
        }
        if (tok_score == 0) return 0; // Require all query tokens to match
        total += tok_score;
    }
    return total;
}

fn mcpSearchCachedToolsFilteredImpl(
    mgr: *McpManager,
    io: std.Io,
    alloc: std.mem.Allocator,
    query: []const u8,
    server_filter: ?[]const u8,
    limit: usize,
) !McpSearchReport {
    loadDiskManifestCacheIfNeeded(mgr, io);

    var hits: std.ArrayList(McpSearchHit) = .empty;
    errdefer {
        for (hits.items) |h| {
            alloc.free(h.server_id);
            alloc.free(h.tool_name);
            alloc.free(h.description);
            alloc.free(h.input_schema_json);
        }
        hits.deinit(alloc);
    }

    var statuses: std.ArrayList(McpServerDiscoveryStatus) = .empty;
    errdefer {
        for (statuses.items) |s| alloc.free(s.server_id);
        statuses.deinit(alloc);
    }

    const now_ms = mcpNowRealtimeMs(io);

    for (mgr.registry.servers.items) |*cfg| {
        if (!cfg.enabled) continue;
        if (server_filter) |sf| {
            if (sf.len > 0 and !std.mem.eql(u8, cfg.id, sf)) continue;
        }

        var cur_key = try computeMcpCacheKeyImpl(io, alloc, cfg);
        defer cur_key.deinit(alloc);

        mgr.pool_mutex.lockUncancelable(io);
        const cached_opt = mgr.manifests.get(cfg.id);
        const valid_cache = if (cached_opt) |m|
            (m.complete and now_ms < m.expires_at_ms and m.cache_key.eql(&cur_key))
        else
            false;

        if (!valid_cache) {
            mgr.pool_mutex.unlock(io);
            try statuses.append(alloc, .{
                .server_id = try alloc.dupe(u8, cfg.id),
                .needs_discovery = true,
                .cached_tool_count = 0,
            });
            continue;
        }

        const manifest = cached_opt.?;
        const tool_count = manifest.tools.len;
        for (manifest.tools) |*tool| {
            const sc = scoreToolAgainstQuery(cfg.id, tool, query);
            if (sc == 0) continue;
            const sid = try alloc.dupe(u8, cfg.id);
            errdefer alloc.free(sid);
            const tname = try alloc.dupe(u8, tool.name);
            errdefer alloc.free(tname);
            const tdesc = try alloc.dupe(u8, tool.description);
            errdefer alloc.free(tdesc);
            const tschema = try alloc.dupe(u8, tool.input_schema_json);
            errdefer alloc.free(tschema);
            try hits.append(alloc, .{
                .server_id = sid,
                .tool_name = tname,
                .description = tdesc,
                .input_schema_json = tschema,
                .schema_hash = tool.schema_hash,
                .score = sc,
            });
        }
        mgr.pool_mutex.unlock(io);

        try statuses.append(alloc, .{
            .server_id = try alloc.dupe(u8, cfg.id),
            .needs_discovery = false,
            .cached_tool_count = tool_count,
        });
    }

    std.mem.sort(McpSearchHit, hits.items, {}, struct {
        fn lt(_: void, a: McpSearchHit, b: McpSearchHit) bool {
            if (a.score != b.score) return a.score > b.score;
            const s_ord = std.mem.order(u8, a.server_id, b.server_id);
            if (s_ord != .eq) return s_ord == .lt;
            return std.mem.order(u8, a.tool_name, b.tool_name) == .lt;
        }
    }.lt);

    const eff_limit = if (limit == 0) 20 else limit;
    var truncated = false;
    var used_bytes: usize = 0;
    var kept: usize = 0;
    for (hits.items) |h| {
        const approx = h.server_id.len + h.tool_name.len + h.description.len + h.input_schema_json.len + 96;
        if (kept >= eff_limit or (kept > 0 and used_bytes + approx > mcp_max_search_result_bytes)) {
            truncated = true;
            break;
        }
        used_bytes += approx;
        kept += 1;
    }
    if (kept < hits.items.len) {
        for (hits.items[kept..]) |h| {
            alloc.free(h.server_id);
            alloc.free(h.tool_name);
            alloc.free(h.description);
            alloc.free(h.input_schema_json);
        }
        hits.shrinkRetainingCapacity(kept);
    }

    return .{
        .hits = try hits.toOwnedSlice(alloc),
        .servers = try statuses.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

fn mcpRefreshServerManifestImpl(
    mgr: *McpManager,
    io: std.Io,
    alloc: std.mem.Allocator,
    server_id: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !McpRefreshResult {
    const cfg = mgr.registry.findServer(server_id) orelse return error.McpServerNotFound;
    if (!cfg.enabled) return error.McpServerDisabled;
    if (!cfg.protocol.isImplemented()) return error.ProtocolAdapterNotImplemented;

    const slot = try getOrCreateSlot(mgr, server_id);
    try slot.call_mutex.lock(io);
    defer slot.call_mutex.unlock(io);
    slot.in_use.store(true, .release);
    defer slot.in_use.store(false, .release);

    const extra_secrets = try collectExtraSecretsAlloc(alloc, mgr, cfg);
    defer alloc.free(extra_secrets);

    const srv = try ensureServerReadyLocked(mgr, io, slot, cfg, extra_secrets, true, cancel_flag);
    const manifest = srv.live_manifest orelse return error.McpToolsListFailed;

    const sid = try alloc.dupe(u8, cfg.id);
    errdefer alloc.free(sid);
    const sname = try alloc.dupe(u8, manifest.server_name);
    errdefer alloc.free(sname);
    const sver = try alloc.dupe(u8, manifest.server_version);
    errdefer alloc.free(sver);

    return .{
        .server_id = sid,
        .tool_count = manifest.tools.len,
        .server_name = sname,
        .server_version = sver,
        .generation = srv.generation,
    };
}

fn extractToolCallContentAlloc(
    alloc: std.mem.Allocator,
    res_obj: std.json.ObjectMap,
    extra_secrets: []const []const u8,
) ![]u8 {
    var raw_w: std.Io.Writer.Allocating = .init(alloc);
    defer raw_w.deinit();

    if (res_obj.get("content")) |cv| {
        if (cv == .array) {
            for (cv.array.items, 0..) |item, idx| {
                if (idx > 0) try raw_w.writer.writeByte('\n');
                if (item != .object) continue;
                const itype = getJsonStr(item.object, "type") orelse "unknown";
                if (std.mem.eql(u8, itype, "text")) {
                    if (getJsonStr(item.object, "text")) |txt| {
                        try raw_w.writer.writeAll(txt);
                    }
                } else {
                    try raw_w.writer.print("[mcp content type={s}]", .{itype});
                }
            }
        }
    }
    return sanitizeMcpTextImpl(alloc, raw_w.written(), extra_secrets);
}

const SchemaValidationBudget = struct {
    max_depth: usize,
    max_nodes: usize,
    nodes_visited: usize = 0,

    fn step(self: *SchemaValidationBudget) bool {
        self.nodes_visited += 1;
        return self.nodes_visited <= self.max_nodes;
    }
};

fn failValidation(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !McpSchemaValidationResult {
    return .{
        .valid = false,
        .reason = try alloc.print(fmt, args),
    };
}

fn isValidSchemaTypeName(t: []const u8) bool {
    return std.mem.eql(u8, t, "object") or
        std.mem.eql(u8, t, "array") or
        std.mem.eql(u8, t, "string") or
        std.mem.eql(u8, t, "integer") or
        std.mem.eql(u8, t, "number") or
        std.mem.eql(u8, t, "boolean") or
        std.mem.eql(u8, t, "null");
}

fn isSafeSchemaAnnotationKey(k: []const u8) bool {
    return std.mem.eql(u8, k, "title") or
        std.mem.eql(u8, k, "description") or
        std.mem.eql(u8, k, "default") or
        std.mem.eql(u8, k, "examples") or
        std.mem.eql(u8, k, "$comment") or
        std.mem.eql(u8, k, "$schema") or
        std.mem.eql(u8, k, "$id") or
        std.mem.eql(u8, k, "format") or
        std.mem.eql(u8, k, "readOnly") or
        std.mem.eql(u8, k, "writeOnly") or
        std.mem.eql(u8, k, "deprecated");
}

fn isJsonNumberTag(val: std.json.Value) bool {
    return switch (val) {
        .integer, .float, .number_string => true,
        else => false,
    };
}

fn parseJsonStrictIntI128(val: std.json.Value) ?i128 {
    return switch (val) {
        .integer => |i| i,
        .number_string => |ns| blk: {
            if (std.mem.indexOfAny(u8, ns, ".eE") == null) {
                break :blk std.fmt.parseInt(i128, ns, 10) catch null;
            }
            if (std.mem.indexOfAny(u8, ns, "eE") == null) {
                if (std.mem.indexOfScalar(u8, ns, '.')) |dot_idx| {
                    const frac = ns[dot_idx + 1 ..];
                    if (dot_idx > 0 and frac.len > 0) {
                        for (frac) |ch| {
                            if (ch != '0') break :blk null;
                        }
                        break :blk std.fmt.parseInt(i128, ns[0..dot_idx], 10) catch null;
                    }
                }
            }
            break :blk null;
        },
        else => null,
    };
}

fn parseJsonNumberAsF64(val: std.json.Value) ?f64 {
    return switch (val) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |ns| blk: {
            const f = std.fmt.parseFloat(f64, ns) catch break :blk null;
            break :blk if (std.math.isFinite(f)) f else null;
        },
        else => null,
    };
}

fn parseJsonNonNegIntU64(val: std.json.Value) ?u64 {
    if (parseJsonStrictIntI128(val)) |n| {
        return std.math.cast(u64, n);
    }
    return switch (val) {
        .float => |f| blk: {
            if (!std.math.isFinite(f) or @trunc(f) != f) break :blk null;
            if (f < 0.0 or f >= 18446744073709551616.0) break :blk null;
            break :blk @intFromFloat(f);
        },
        else => null,
    };
}

fn compareExactI128VsF64(ai: i128, bf: f64) std.math.Order {
    if (@trunc(bf) == bf) {
        if (bf < -170141183460469231731687303715884105728.0) return .gt;
        if (bf >= 170141183460469231731687303715884105728.0) return .lt;
        return std.math.order(ai, @as(i128, @intFromFloat(bf)));
    }
    const ti: i128 = @intFromFloat(@trunc(bf));
    if (ai != ti) return std.math.order(ai, ti);
    return if (bf > @as(f64, @floatFromInt(ti))) .lt else .gt;
}

const DecimalSlice = struct {
    neg: bool,
    is_zero: bool,
    msd_exp10: i128,
    mantissa: []const u8,
    first_nz: usize,
    last_nz: usize,
};

fn parseDecimalSlice(s: []const u8) ?DecimalSlice {
    var body = s;
    var neg = false;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) {
        neg = body[0] == '-';
        body = body[1..];
    }
    if (body.len == 0) return null;

    var mantissa = body;
    var explicit_exp: i64 = 0;
    if (std.mem.indexOfAny(u8, body, "eE")) |e_idx| {
        mantissa = body[0..e_idx];
        const exp_str = body[e_idx + 1 ..];
        if (mantissa.len == 0 or exp_str.len == 0) return null;
        explicit_exp = std.fmt.parseInt(i64, exp_str, 10) catch return null;
    }

    var int_digits: usize = 0;
    var digit_ord: i128 = 0;
    var first_nz: usize = 0;
    var first_nz_ord: i128 = 0;
    var last_nz: usize = 0;
    var seen_dot = false;
    var seen_digit = false;
    var any_nonzero = false;

    for (mantissa, 0..) |ch, idx| {
        if (ch == '.') {
            if (seen_dot) return null;
            seen_dot = true;
            continue;
        }
        if (ch < '0' or ch > '9') return null;
        seen_digit = true;
        if (!seen_dot) {
            int_digits += 1;
        }
        if (ch != '0') {
            if (!any_nonzero) {
                any_nonzero = true;
                first_nz = idx;
                first_nz_ord = digit_ord;
            }
            last_nz = idx;
        }
        digit_ord += 1;
    }

    if (!seen_digit) return null;
    if (!any_nonzero) {
        return .{
            .neg = false,
            .is_zero = true,
            .msd_exp10 = 0,
            .mantissa = "",
            .first_nz = 0,
            .last_nz = 0,
        };
    }

    return .{
        .neg = neg,
        .is_zero = false,
        .msd_exp10 = @as(i128, explicit_exp) + @as(i128, int_digits) - 1 - first_nz_ord,
        .mantissa = mantissa,
        .first_nz = first_nz,
        .last_nz = last_nz,
    };
}

fn compareDecimalSlices(a: DecimalSlice, b: DecimalSlice) std.math.Order {
    if (a.is_zero and b.is_zero) return .eq;
    if (a.is_zero) return if (b.neg) .gt else .lt;
    if (b.is_zero) return if (a.neg) .lt else .gt;
    if (a.neg != b.neg) return if (a.neg) .lt else .gt;

    const mag_ord: std.math.Order = if (a.msd_exp10 != b.msd_exp10)
        std.math.order(a.msd_exp10, b.msd_exp10)
    else blk: {
        var ia = a.first_nz;
        var ib = b.first_nz;
        while (true) {
            while (ia <= a.last_nz and a.mantissa[ia] == '.') ia += 1;
            while (ib <= b.last_nz and b.mantissa[ib] == '.') ib += 1;
            const a_done = ia > a.last_nz;
            const b_done = ib > b.last_nz;
            if (a_done and b_done) break :blk .eq;
            if (a_done) break :blk .lt;
            if (b_done) break :blk .gt;
            if (a.mantissa[ia] != b.mantissa[ib]) {
                break :blk std.math.order(a.mantissa[ia], b.mantissa[ib]);
            }
            ia += 1;
            ib += 1;
        }
    };
    return if (a.neg) mag_ord.invert() else mag_ord;
}

fn parseJsonIntOrStrDecimalSlice(val: std.json.Value, buf: *[32]u8) ?DecimalSlice {
    return switch (val) {
        .integer => |i| blk: {
            const s = std.fmt.bufPrint(buf, "{d}", .{i}) catch break :blk null;
            break :blk parseDecimalSlice(s);
        },
        .number_string => |ns| parseDecimalSlice(ns),
        else => null,
    };
}

fn compareFloatVsJsonIntOrStr(f: f64, other: std.json.Value) ?std.math.Order {
    if (!std.math.isFinite(f)) return null;
    var o_buf: [32]u8 = undefined;
    if (@trunc(f) == f and f >= -170141183460469231731687303715884105728.0 and f < 170141183460469231731687303715884105728.0) {
        var f_buf: [48]u8 = undefined;
        const f_str = std.fmt.bufPrint(&f_buf, "{d}", .{@as(i128, @intFromFloat(f))}) catch return null;
        const df = parseDecimalSlice(f_str) orelse return null;
        const do = parseJsonIntOrStrDecimalSlice(other, &o_buf) orelse return null;
        return compareDecimalSlices(df, do);
    }
    if (@trunc(f) != f) {
        if (parseJsonStrictIntI128(other)) |oi| {
            return compareExactI128VsF64(oi, f).invert();
        }
    }
    var f_buf: [64]u8 = undefined;
    const f_str = std.fmt.bufPrint(&f_buf, "{e}", .{f}) catch return null;
    const df = parseDecimalSlice(f_str) orelse return null;
    const do = parseJsonIntOrStrDecimalSlice(other, &o_buf) orelse return null;
    return compareDecimalSlices(df, do);
}

fn compareJsonNumbers(a: std.json.Value, b: std.json.Value) ?std.math.Order {
    if (a == .float and b == .float) {
        return if (std.math.isFinite(a.float) and std.math.isFinite(b.float))
            std.math.order(a.float, b.float)
        else
            null;
    }
    if (a == .float) return compareFloatVsJsonIntOrStr(a.float, b);
    if (b == .float) return (compareFloatVsJsonIntOrStr(b.float, a) orelse return null).invert();

    var a_buf: [32]u8 = undefined;
    var b_buf: [32]u8 = undefined;
    const da = parseJsonIntOrStrDecimalSlice(a, &a_buf) orelse return null;
    const db = parseJsonIntOrStrDecimalSlice(b, &b_buf) orelse return null;
    return compareDecimalSlices(da, db);
}

fn addModU128(a: u128, b: u128, m: u128) u128 {
    // Caller guarantees a, b < m <= maxInt(i128) < 2^127, so a + b cannot overflow u128.
    return (a + b) % m;
}

const DecimalVal = struct {
    coeff: u128,
    exp10: i32,
};

fn normalizeDecimalVal(coeff_in: u128, exp10_in: i32) ?DecimalVal {
    if (coeff_in == 0) return .{ .coeff = 0, .exp10 = 0 };
    var coeff = coeff_in;
    var exp10 = exp10_in;
    while (coeff % 10 == 0) {
        coeff /= 10;
        exp10 = std.math.add(i32, exp10, 1) catch return null;
    }
    if (coeff > std.math.maxInt(i128)) return null;
    return .{ .coeff = coeff, .exp10 = exp10 };
}

fn parseDecimalString(s: []const u8) ?DecimalVal {
    var body = s;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) body = body[1..];
    if (body.len == 0) return null;

    var mantissa_str = body;
    var explicit_exp: i32 = 0;
    if (std.mem.indexOfAny(u8, body, "eE")) |e_idx| {
        mantissa_str = body[0..e_idx];
        const exp_str = body[e_idx + 1 ..];
        if (mantissa_str.len == 0 or exp_str.len == 0) return null;
        explicit_exp = std.fmt.parseInt(i32, exp_str, 10) catch return null;
    }

    var coeff: u128 = 0;
    var frac_digits: i32 = 0;
    var pending_zeros: i32 = 0;
    var seen_dot = false;
    var seen_digit = false;

    for (mantissa_str) |ch| {
        if (ch == '.') {
            if (seen_dot) return null;
            seen_dot = true;
            continue;
        }
        if (ch < '0' or ch > '9') return null;
        seen_digit = true;
        if (seen_dot) {
            frac_digits = std.math.add(i32, frac_digits, 1) catch return null;
        }
        const d: u128 = ch - '0';
        if (d == 0) {
            if (coeff != 0) {
                pending_zeros = std.math.add(i32, pending_zeros, 1) catch return null;
            }
        } else {
            while (pending_zeros > 0) : (pending_zeros -= 1) {
                coeff = std.math.mul(u128, coeff, 10) catch return null;
            }
            coeff = std.math.mul(u128, coeff, 10) catch return null;
            coeff = std.math.add(u128, coeff, d) catch return null;
        }
    }
    if (!seen_digit) return null;
    if (coeff == 0) return .{ .coeff = 0, .exp10 = 0 };

    const adj_exp = std.math.sub(i32, explicit_exp, frac_digits) catch return null;
    const final_exp = std.math.add(i32, adj_exp, pending_zeros) catch return null;
    return normalizeDecimalVal(coeff, final_exp);
}

fn parseJsonNumberDecimal(val: std.json.Value) ?DecimalVal {
    return switch (val) {
        .integer => |i| normalizeDecimalVal(@abs(i), 0),
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk null;
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{e}", .{f}) catch break :blk null;
            break :blk parseDecimalString(s);
        },
        .number_string => |ns| parseDecimalString(ns),
        else => null,
    };
}

fn mulModU128(a: u128, b: u128, m: u128) u128 {
    if (m <= 1) return 0;
    var x = a % m;
    var y = b % m;
    var res: u128 = 0;
    while (y > 0) : (y >>= 1) {
        if ((y & 1) == 1) res = addModU128(res, x, m);
        x = addModU128(x, x, m);
    }
    return res;
}

fn pow10ModU128(exp: u64, m: u128) u128 {
    if (m <= 1) return 0;
    var res: u128 = 1;
    var base: u128 = 10 % m;
    var e = exp;
    while (e > 0) : (e >>= 1) {
        if ((e & 1) == 1) res = mulModU128(res, base, m);
        base = mulModU128(base, base, m);
    }
    return res;
}

fn isDecimalMultipleOf(da: DecimalVal, db: DecimalVal) bool {
    if (db.coeff == 0) return false;
    if (da.coeff == 0) return true;
    if (da.exp10 < db.exp10) return false;
    const diff: u64 = @intCast(@as(i64, da.exp10) - @as(i64, db.exp10));
    const p = pow10ModU128(diff, db.coeff);
    return mulModU128(da.coeff % db.coeff, p, db.coeff) == 0;
}

fn isNumberStringMultipleOfDecimal(ns: []const u8, db: DecimalVal) bool {
    if (db.coeff == 0) return false;
    var body = ns;
    if (body.len > 0 and (body[0] == '+' or body[0] == '-')) body = body[1..];
    if (body.len == 0) return false;

    var mantissa_str = body;
    var explicit_exp: i32 = 0;
    if (std.mem.indexOfAny(u8, body, "eE")) |e_idx| {
        mantissa_str = body[0..e_idx];
        const exp_str = body[e_idx + 1 ..];
        if (mantissa_str.len == 0 or exp_str.len == 0) return false;
        explicit_exp = std.fmt.parseInt(i32, exp_str, 10) catch return false;
    }

    var rem: u128 = 0;
    var frac_digits: i32 = 0;
    var pending_zeros: i32 = 0;
    var seen_dot = false;
    var seen_digit = false;
    var any_nonzero = false;

    for (mantissa_str) |ch| {
        if (ch == '.') {
            if (seen_dot) return false;
            seen_dot = true;
            continue;
        }
        if (ch < '0' or ch > '9') return false;
        seen_digit = true;
        if (seen_dot) {
            frac_digits = std.math.add(i32, frac_digits, 1) catch return false;
        }
        const d: u128 = ch - '0';
        if (d == 0) {
            if (any_nonzero) {
                pending_zeros = std.math.add(i32, pending_zeros, 1) catch return false;
            }
        } else {
            any_nonzero = true;
            if (pending_zeros > 0) {
                rem = mulModU128(rem, pow10ModU128(@intCast(pending_zeros), db.coeff), db.coeff);
                pending_zeros = 0;
            }
            rem = addModU128(mulModU128(rem, 10, db.coeff), d % db.coeff, db.coeff);
        }
    }
    if (!seen_digit) return false;
    if (!any_nonzero) return true;

    const adj_exp = std.math.sub(i32, explicit_exp, frac_digits) catch return false;
    const ea = std.math.add(i32, adj_exp, pending_zeros) catch return false;
    if (ea < db.exp10) return false;
    const diff: u64 = @intCast(@as(i64, ea) - @as(i64, db.exp10));
    return mulModU128(rem, pow10ModU128(diff, db.coeff), db.coeff) == 0;
}

fn jsonValuesEqualBounded(
    alloc: std.mem.Allocator,
    a: std.json.Value,
    b: std.json.Value,
    budget: *SchemaValidationBudget,
    path: []const u8,
) std.mem.Allocator.Error!struct { eq: bool, bad: ?McpSchemaValidationResult } {
    if (!budget.step()) {
        return .{
            .eq = false,
            .bad = try failValidation(alloc, "Arguments at '{s}' exceed max node traversal limit {d}.", .{ path, budget.max_nodes }),
        };
    }

    if (isJsonNumberTag(a) and isJsonNumberTag(b)) {
        const ord = compareJsonNumbers(a, b) orelse return .{ .eq = false, .bad = null };
        return .{ .eq = ord == .eq, .bad = null };
    }

    if (std.meta.activeTag(a) != std.meta.activeTag(b)) {
        return .{ .eq = false, .bad = null };
    }

    switch (a) {
        .null => return .{ .eq = true, .bad = null },
        .bool => |ab| return .{ .eq = ab == b.bool, .bad = null },
        .string => |as| return .{ .eq = std.mem.eql(u8, as, b.string), .bad = null },
        .array => |aa| {
            if (aa.items.len != b.array.items.len) return .{ .eq = false, .bad = null };
            for (aa.items, b.array.items) |ai, bi| {
                const sub = try jsonValuesEqualBounded(alloc, ai, bi, budget, path);
                if (sub.bad != null) return sub;
                if (!sub.eq) return .{ .eq = false, .bad = null };
            }
            return .{ .eq = true, .bad = null };
        },
        .object => |ao| {
            if (ao.count() != b.object.count()) return .{ .eq = false, .bad = null };
            var it = ao.iterator();
            while (it.next()) |entry| {
                const bv = b.object.get(entry.key_ptr.*) orelse return .{ .eq = false, .bad = null };
                const sub = try jsonValuesEqualBounded(alloc, entry.value_ptr.*, bv, budget, path);
                if (sub.bad != null) return sub;
                if (!sub.eq) return .{ .eq = false, .bad = null };
            }
            return .{ .eq = true, .bad = null };
        },
        else => return .{ .eq = false, .bad = null },
    }
}

fn countAnnotationValueNodes(
    alloc: std.mem.Allocator,
    val: std.json.Value,
    depth: usize,
    budget: *SchemaValidationBudget,
    path: []const u8,
) !?McpSchemaValidationResult {
    if (depth > budget.max_depth) {
        return try failValidation(alloc, "Schema annotation at '{s}' exceeds max depth {d}.", .{ path, budget.max_depth });
    }
    if (!budget.step()) {
        return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
    }
    switch (val) {
        .array => |arr| {
            for (arr.items) |item| {
                if (try countAnnotationValueNodes(alloc, item, depth + 1, budget, path)) |bad| return bad;
            }
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |e| {
                if (try countAnnotationValueNodes(alloc, e.value_ptr.*, depth + 1, budget, path)) |bad| return bad;
            }
        },
        else => {},
    }
    return null;
}

fn validateSchemaNodeImpl(
    alloc: std.mem.Allocator,
    schema_obj: std.json.ObjectMap,
    path: []const u8,
    depth: usize,
    budget: *SchemaValidationBudget,
) anyerror!?McpSchemaValidationResult {
    if (depth > budget.max_depth) {
        return try failValidation(alloc, "Schema at '{s}' exceeds max depth {d}.", .{ path, budget.max_depth });
    }
    if (!budget.step()) {
        return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
    }

    var it = schema_obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;

        if (std.mem.eql(u8, key, "$ref") or std.mem.eql(u8, key, "$dynamicRef") or std.mem.eql(u8, key, "$recursiveRef")) {
            return try failValidation(alloc, "Unsupported/external schema reference '{s}' at '{s}'.", .{ key, path });
        }

        if (std.mem.eql(u8, key, "type")) {
            switch (val) {
                .string => |ts| {
                    if (!isValidSchemaTypeName(ts)) {
                        return try failValidation(alloc, "Unsupported schema type '{s}' at '{s}'.", .{ ts, path });
                    }
                },
                .array => |arr| {
                    if (arr.items.len == 0) {
                        return try failValidation(alloc, "Schema 'type' array must not be empty at '{s}'.", .{path});
                    }
                    if (!budget.step()) {
                        return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
                    }
                    for (arr.items) |item| {
                        if (!budget.step()) {
                            return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
                        }
                        if (item != .string or !isValidSchemaTypeName(item.string)) {
                            return try failValidation(alloc, "Invalid schema type entry in 'type' array at '{s}'.", .{path});
                        }
                    }
                },
                else => return try failValidation(alloc, "Schema 'type' must be a string or array of strings at '{s}'.", .{path}),
            }
        } else if (std.mem.eql(u8, key, "properties")) {
            if (val != .object) {
                return try failValidation(alloc, "Schema 'properties' must be an object at '{s}'.", .{path});
            }
            var pit = val.object.iterator();
            while (pit.next()) |pe| {
                if (pe.value_ptr.* != .object) {
                    return try failValidation(alloc, "Property schema '{s}.{s}' must be an object.", .{ path, pe.key_ptr.* });
                }
                const child_path = try alloc.print("{s}.{s}", .{ path, pe.key_ptr.* });
                defer alloc.free(child_path);
                if (try validateSchemaNodeImpl(alloc, pe.value_ptr.*.object, child_path, depth + 1, budget)) |bad| {
                    return bad;
                }
            }
        } else if (std.mem.eql(u8, key, "required")) {
            if (val != .array) {
                return try failValidation(alloc, "Schema 'required' must be an array of strings at '{s}'.", .{path});
            }
            if (!budget.step()) {
                return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
            }
            for (val.array.items) |req_item| {
                if (!budget.step()) {
                    return try failValidation(alloc, "Schema exceeds max node traversal limit {d}.", .{budget.max_nodes});
                }
                if (req_item != .string) {
                    return try failValidation(alloc, "Schema 'required' entries must be strings at '{s}'.", .{path});
                }
            }
        } else if (std.mem.eql(u8, key, "additionalProperties")) {
            switch (val) {
                .bool => {},
                .object => |ap_obj| {
                    const ap_path = try alloc.print("{s}.<additionalProperties>", .{path});
                    defer alloc.free(ap_path);
                    if (try validateSchemaNodeImpl(alloc, ap_obj, ap_path, depth + 1, budget)) |bad| {
                        return bad;
                    }
                },
                else => return try failValidation(alloc, "Schema 'additionalProperties' must be a boolean or object at '{s}'.", .{path}),
            }
        } else if (std.mem.eql(u8, key, "items")) {
            if (val != .object) {
                return try failValidation(alloc, "Schema 'items' must be a single schema object at '{s}'.", .{path});
            }
            const items_path = try alloc.print("{s}[]", .{path});
            defer alloc.free(items_path);
            if (try validateSchemaNodeImpl(alloc, val.object, items_path, depth + 1, budget)) |bad| {
                return bad;
            }
        } else if (std.mem.eql(u8, key, "minimum") or std.mem.eql(u8, key, "maximum")) {
            if (parseJsonNumberAsF64(val) == null) {
                return try failValidation(alloc, "Schema '{s}' must be a finite number at '{s}'.", .{ key, path });
            }
        } else if (std.mem.eql(u8, key, "exclusiveMinimum") or std.mem.eql(u8, key, "exclusiveMaximum")) {
            const base_key = if (std.mem.eql(u8, key, "exclusiveMinimum")) "minimum" else "maximum";
            switch (val) {
                .bool => |b| {
                    if (b and schema_obj.get(base_key) == null) {
                        return try failValidation(alloc, "Schema boolean '{s}' requires '{s}' at '{s}'.", .{ key, base_key, path });
                    }
                },
                .integer, .float, .number_string => {
                    if (parseJsonNumberAsF64(val) == null) {
                        return try failValidation(alloc, "Schema '{s}' must be a finite number at '{s}'.", .{ key, path });
                    }
                },
                else => return try failValidation(alloc, "Schema '{s}' must be a finite number or boolean at '{s}'.", .{ key, path }),
            }
        } else if (std.mem.eql(u8, key, "multipleOf")) {
            const mult_f = parseJsonNumberAsF64(val) orelse {
                return try failValidation(alloc, "Schema 'multipleOf' must be a finite number > 0 at '{s}'.", .{path});
            };
            if (!(mult_f > 0.0)) {
                return try failValidation(alloc, "Schema 'multipleOf' must be strictly greater than 0 at '{s}'.", .{path});
            }
            const mult_dec = parseJsonNumberDecimal(val) orelse {
                return try failValidation(alloc, "Unsupported precision for schema 'multipleOf' at '{s}'.", .{path});
            };
            if (mult_dec.coeff == 0) {
                return try failValidation(alloc, "Schema 'multipleOf' must be strictly greater than 0 at '{s}'.", .{path});
            }
        } else if (std.mem.eql(u8, key, "minLength") or
            std.mem.eql(u8, key, "maxLength") or
            std.mem.eql(u8, key, "minItems") or
            std.mem.eql(u8, key, "maxItems") or
            std.mem.eql(u8, key, "minProperties") or
            std.mem.eql(u8, key, "maxProperties"))
        {
            if (parseJsonNonNegIntU64(val) == null) {
                return try failValidation(alloc, "Schema '{s}' must be a non-negative integer at '{s}'.", .{ key, path });
            }
        } else if (std.mem.eql(u8, key, "uniqueItems") or std.mem.eql(u8, key, "nullable")) {
            if (val != .bool) {
                return try failValidation(alloc, "Schema '{s}' must be a boolean at '{s}'.", .{ key, path });
            }
        } else if (std.mem.eql(u8, key, "enum")) {
            if (val != .array or val.array.items.len == 0) {
                return try failValidation(alloc, "Schema 'enum' must be a non-empty array at '{s}'.", .{path});
            }
            if (try countAnnotationValueNodes(alloc, val, depth + 1, budget, path)) |bad| return bad;
        } else if (std.mem.eql(u8, key, "const")) {
            if (try countAnnotationValueNodes(alloc, val, depth + 1, budget, path)) |bad| return bad;
        } else if (isSafeSchemaAnnotationKey(key)) {
            if (std.mem.eql(u8, key, "title") or
                std.mem.eql(u8, key, "description") or
                std.mem.eql(u8, key, "$comment") or
                std.mem.eql(u8, key, "$schema") or
                std.mem.eql(u8, key, "$id") or
                std.mem.eql(u8, key, "format"))
            {
                if (val != .string) {
                    return try failValidation(alloc, "Schema annotation '{s}' must be a string at '{s}'.", .{ key, path });
                }
            } else if (std.mem.eql(u8, key, "readOnly") or std.mem.eql(u8, key, "writeOnly") or std.mem.eql(u8, key, "deprecated")) {
                if (val != .bool) {
                    return try failValidation(alloc, "Schema annotation '{s}' must be a boolean at '{s}'.", .{ key, path });
                }
            } else if (std.mem.eql(u8, key, "examples")) {
                if (val != .array) {
                    return try failValidation(alloc, "Schema annotation 'examples' must be an array at '{s}'.", .{path});
                }
                if (try countAnnotationValueNodes(alloc, val, depth + 1, budget, path)) |bad| return bad;
            } else if (std.mem.eql(u8, key, "default")) {
                if (try countAnnotationValueNodes(alloc, val, depth + 1, budget, path)) |bad| return bad;
            }
        } else {
            return try failValidation(alloc, "Unsupported JSON Schema keyword '{s}' at '{s}'.", .{ key, path });
        }
    }

    return null;
}

fn jsonValueMatchesTypeName(val: std.json.Value, type_name: []const u8) bool {
    if (std.mem.eql(u8, type_name, "object")) return val == .object;
    if (std.mem.eql(u8, type_name, "array")) return val == .array;
    if (std.mem.eql(u8, type_name, "string")) return val == .string;
    if (std.mem.eql(u8, type_name, "boolean")) return val == .bool;
    if (std.mem.eql(u8, type_name, "null")) return val == .null;
    if (std.mem.eql(u8, type_name, "integer")) {
        return switch (val) {
            .integer => true,
            .float => |f| std.math.isFinite(f) and @trunc(f) == f,
            .number_string => |ns| blk: {
                if (std.mem.indexOfAny(u8, ns, ".eE") == null) {
                    _ = std.fmt.parseInt(i128, ns, 10) catch break :blk false;
                    break :blk true;
                }
                const f = std.fmt.parseFloat(f64, ns) catch break :blk false;
                break :blk std.math.isFinite(f) and @trunc(f) == f;
            },
            else => false,
        };
    }
    if (std.mem.eql(u8, type_name, "number")) {
        return switch (val) {
            .integer => true,
            .float => |f| std.math.isFinite(f),
            .number_string => |ns| blk: {
                const f = std.fmt.parseFloat(f64, ns) catch break :blk false;
                break :blk std.math.isFinite(f);
            },
            else => false,
        };
    }
    return false;
}

fn jsonValueTypeLabel(val: std.json.Value) []const u8 {
    return switch (val) {
        .null => "null",
        .bool => "boolean",
        .integer => "integer",
        .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn validateValueAgainstSchemaImpl(
    alloc: std.mem.Allocator,
    val: std.json.Value,
    schema_opt: ?std.json.ObjectMap,
    path: []const u8,
    depth: usize,
    budget: *SchemaValidationBudget,
) anyerror!?McpSchemaValidationResult {
    if (depth > budget.max_depth) {
        return try failValidation(alloc, "Arguments at '{s}' exceed max depth {d}.", .{ path, budget.max_depth });
    }
    if (!budget.step()) {
        return try failValidation(alloc, "Arguments exceed max node traversal limit {d}.", .{budget.max_nodes});
    }

    if (schema_opt) |schema_obj| {
        const is_nullable = if (schema_obj.get("nullable")) |nv| (nv == .bool and nv.bool) else false;
        if (schema_obj.get("type")) |tv| {
            const type_ok = if (val == .null and is_nullable) true else switch (tv) {
                .string => |ts| jsonValueMatchesTypeName(val, ts),
                .array => |arr| blk: {
                    for (arr.items) |item| {
                        if (jsonValueMatchesTypeName(val, item.string)) break :blk true;
                    }
                    break :blk false;
                },
                else => false,
            };
            if (!type_ok) {
                const expected_desc = switch (tv) {
                    .string => |ts| ts,
                    else => "allowed schema type",
                };
                return try failValidation(
                    alloc,
                    "Type mismatch at '{s}': expected {s}, got {s}.",
                    .{ path, expected_desc, jsonValueTypeLabel(val) },
                );
            }
        }

        if (schema_obj.get("const")) |cv| {
            const eq_res = try jsonValuesEqualBounded(alloc, val, cv, budget, path);
            if (eq_res.bad) |bad| return bad;
            if (!eq_res.eq) {
                return try failValidation(alloc, "Value at '{s}' does not match schema 'const'.", .{path});
            }
        }

        if (schema_obj.get("enum")) |ev| {
            var matched = false;
            for (ev.array.items) |cand| {
                const eq_res = try jsonValuesEqualBounded(alloc, val, cand, budget, path);
                if (eq_res.bad) |bad| return bad;
                if (eq_res.eq) {
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                return try failValidation(alloc, "Value at '{s}' is not one of the allowed 'enum' values.", .{path});
            }
        }
    }

    switch (val) {
        .object => |obj| {
            if (schema_opt) |schema_obj| {
                const prop_count: u64 = @intCast(obj.count());
                if (schema_obj.get("minProperties")) |mp| {
                    const min_props = parseJsonNonNegIntU64(mp).?;
                    if (prop_count < min_props) {
                        return try failValidation(alloc, "Object at '{s}' has fewer properties than minProperties {d}.", .{ path, min_props });
                    }
                }
                if (schema_obj.get("maxProperties")) |mp| {
                    const max_props = parseJsonNonNegIntU64(mp).?;
                    if (prop_count > max_props) {
                        return try failValidation(alloc, "Object at '{s}' exceeds maxProperties {d}.", .{ path, max_props });
                    }
                }
                if (schema_obj.get("required")) |rv| {
                    for (rv.array.items) |req_item| {
                        if (!budget.step()) {
                            return try failValidation(alloc, "Arguments exceed max node traversal limit {d}.", .{budget.max_nodes});
                        }
                        if (!obj.contains(req_item.string)) {
                            return try failValidation(
                                alloc,
                                "Missing required property '{s}' at '{s}'.",
                                .{ req_item.string, path },
                            );
                        }
                    }
                }
            }

            const props_opt: ?std.json.ObjectMap = if (schema_opt) |so| (if (so.get("properties")) |pv| pv.object else null) else null;
            const ap_opt: ?std.json.Value = if (schema_opt) |so| so.get("additionalProperties") else null;

            var it = obj.iterator();
            while (it.next()) |entry| {
                const prop_name = entry.key_ptr.*;
                const prop_val = entry.value_ptr.*;
                var child_schema_opt: ?std.json.ObjectMap = null;
                if (props_opt != null and props_opt.?.get(prop_name) != null) {
                    child_schema_opt = props_opt.?.get(prop_name).?.object;
                } else if (ap_opt) |ap| {
                    switch (ap) {
                        .bool => |allowed| {
                            if (!allowed) {
                                return try failValidation(
                                    alloc,
                                    "Additional property '{s}' is not allowed at '{s}'.",
                                    .{ prop_name, path },
                                );
                            }
                        },
                        .object => |ap_schema| {
                            child_schema_opt = ap_schema;
                        },
                        else => {},
                    }
                }

                const child_path = try alloc.print("{s}.{s}", .{ path, prop_name });
                defer alloc.free(child_path);
                if (try validateValueAgainstSchemaImpl(alloc, prop_val, child_schema_opt, child_path, depth + 1, budget)) |bad| {
                    return bad;
                }
            }
        },
        .array => |arr| {
            if (schema_opt) |schema_obj| {
                const item_count: u64 = @intCast(arr.items.len);
                if (schema_obj.get("minItems")) |mi| {
                    const min_items = parseJsonNonNegIntU64(mi).?;
                    if (item_count < min_items) {
                        return try failValidation(alloc, "Array at '{s}' has fewer items than minItems {d}.", .{ path, min_items });
                    }
                }
                if (schema_obj.get("maxItems")) |mi| {
                    const max_items = parseJsonNonNegIntU64(mi).?;
                    if (item_count > max_items) {
                        return try failValidation(alloc, "Array at '{s}' exceeds maxItems {d}.", .{ path, max_items });
                    }
                }
                if (schema_obj.get("uniqueItems")) |uv| {
                    if (uv == .bool and uv.bool) {
                        for (arr.items, 0..) |item_i, i| {
                            for (arr.items[i + 1 ..]) |item_j| {
                                const eq_res = try jsonValuesEqualBounded(alloc, item_i, item_j, budget, path);
                                if (eq_res.bad) |bad| return bad;
                                if (eq_res.eq) {
                                    return try failValidation(alloc, "Array at '{s}' violates uniqueItems constraint.", .{path});
                                }
                            }
                        }
                    }
                }
            }
            const items_schema_opt: ?std.json.ObjectMap = if (schema_opt) |so| (if (so.get("items")) |sv| sv.object else null) else null;
            for (arr.items, 0..) |elem, idx| {
                const elem_path = try alloc.print("{s}[{d}]", .{ path, idx });
                defer alloc.free(elem_path);
                if (try validateValueAgainstSchemaImpl(alloc, elem, items_schema_opt, elem_path, depth + 1, budget)) |bad| {
                    return bad;
                }
            }
        },
        .string => |s| {
            if (schema_opt) |schema_obj| {
                const cp_count = std.unicode.utf8CountCodepoints(s) catch {
                    return try failValidation(alloc, "Invalid UTF-8 string at '{s}'.", .{path});
                };
                const cp_len: u64 = @intCast(cp_count);
                if (schema_obj.get("minLength")) |ml| {
                    const min_len = parseJsonNonNegIntU64(ml).?;
                    if (cp_len < min_len) {
                        return try failValidation(alloc, "String at '{s}' is shorter than minLength {d}.", .{ path, min_len });
                    }
                }
                if (schema_obj.get("maxLength")) |ml| {
                    const max_len = parseJsonNonNegIntU64(ml).?;
                    if (cp_len > max_len) {
                        return try failValidation(alloc, "String at '{s}' exceeds maxLength {d}.", .{ path, max_len });
                    }
                }
            }
        },
        .integer, .float, .number_string => {
            if (schema_opt) |schema_obj| {
                if (schema_obj.get("minimum")) |min_v| {
                    const ord = compareJsonNumbers(val, min_v) orelse {
                        return try failValidation(alloc, "Invalid numeric value for 'minimum' at '{s}'.", .{path});
                    };
                    const excl = if (schema_obj.get("exclusiveMinimum")) |em| (em == .bool and em.bool) else false;
                    if (excl) {
                        if (ord != .gt) {
                            return try failValidation(alloc, "Number at '{s}' must be strictly greater than minimum.", .{path});
                        }
                    } else if (ord == .lt) {
                        return try failValidation(alloc, "Number at '{s}' is less than minimum.", .{path});
                    }
                }
                if (schema_obj.get("exclusiveMinimum")) |ex_min| {
                    if (ex_min != .bool) {
                        const ord = compareJsonNumbers(val, ex_min) orelse {
                            return try failValidation(alloc, "Invalid numeric value for 'exclusiveMinimum' at '{s}'.", .{path});
                        };
                        if (ord != .gt) {
                            return try failValidation(alloc, "Number at '{s}' must be greater than exclusiveMinimum.", .{path});
                        }
                    }
                }
                if (schema_obj.get("maximum")) |max_v| {
                    const ord = compareJsonNumbers(val, max_v) orelse {
                        return try failValidation(alloc, "Invalid numeric value for 'maximum' at '{s}'.", .{path});
                    };
                    const excl = if (schema_obj.get("exclusiveMaximum")) |em| (em == .bool and em.bool) else false;
                    if (excl) {
                        if (ord != .lt) {
                            return try failValidation(alloc, "Number at '{s}' must be strictly less than maximum.", .{path});
                        }
                    } else if (ord == .gt) {
                        return try failValidation(alloc, "Number at '{s}' exceeds maximum.", .{path});
                    }
                }
                if (schema_obj.get("exclusiveMaximum")) |ex_max| {
                    if (ex_max != .bool) {
                        const ord = compareJsonNumbers(val, ex_max) orelse {
                            return try failValidation(alloc, "Invalid numeric value for 'exclusiveMaximum' at '{s}'.", .{path});
                        };
                        if (ord != .lt) {
                            return try failValidation(alloc, "Number at '{s}' must be less than exclusiveMaximum.", .{path});
                        }
                    }
                }
                if (schema_obj.get("multipleOf")) |mult_v| {
                    const mult_ok = blk: {
                        const db = parseJsonNumberDecimal(mult_v) orelse break :blk false;
                        if (db.coeff == 0) break :blk false;
                        if (parseJsonNumberDecimal(val)) |da| {
                            break :blk isDecimalMultipleOf(da, db);
                        }
                        if (val == .number_string) {
                            break :blk isNumberStringMultipleOfDecimal(val.number_string, db);
                        }
                        break :blk false;
                    };
                    if (!mult_ok) {
                        return try failValidation(alloc, "Number at '{s}' is not a multiple of schema 'multipleOf'.", .{path});
                    }
                }
            }
        },
        else => {},
    }

    return null;
}

fn validateMcpToolArgumentsImpl(
    alloc: std.mem.Allocator,
    schema_json: []const u8,
    arguments_json: []const u8,
    limits: McpSchemaLimits,
) !McpSchemaValidationResult {
    if (!std.unicode.utf8ValidateSlice(schema_json) or !validateJsonNestingDepth(schema_json, mcp_max_json_depth)) {
        return try failValidation(alloc, "Malformed or overly nested tool inputSchema JSON.", .{});
    }
    const parsed_schema = std.json.parseFromSlice(std.json.Value, alloc, schema_json, .{}) catch {
        return try failValidation(alloc, "Malformed tool inputSchema JSON.", .{});
    };
    defer parsed_schema.deinit();
    if (parsed_schema.value != .object) {
        return try failValidation(alloc, "Tool inputSchema root must be a JSON object.", .{});
    }

    var schema_budget: SchemaValidationBudget = .{
        .max_depth = limits.max_depth,
        .max_nodes = limits.max_nodes,
    };
    if (try validateSchemaNodeImpl(alloc, parsed_schema.value.object, "$", 0, &schema_budget)) |bad| {
        return bad;
    }

    const eff_args = if (std.mem.trim(u8, arguments_json, " \t\r\n").len == 0) "{}" else arguments_json;
    if (!std.unicode.utf8ValidateSlice(eff_args) or !validateJsonNestingDepth(eff_args, mcp_max_json_depth)) {
        return try failValidation(alloc, "Invalid or overly nested MCP tool arguments JSON.", .{});
    }
    const parsed_args = std.json.parseFromSlice(std.json.Value, alloc, eff_args, .{}) catch {
        return try failValidation(alloc, "Malformed MCP tool arguments JSON.", .{});
    };
    defer parsed_args.deinit();
    if (parsed_args.value != .object) {
        return try failValidation(alloc, "MCP tool arguments must be a JSON object.", .{});
    }

    var value_budget: SchemaValidationBudget = .{
        .max_depth = limits.max_depth,
        .max_nodes = limits.max_nodes,
    };
    if (try validateValueAgainstSchemaImpl(alloc, parsed_args.value, parsed_schema.value.object, "$", 0, &value_budget)) |bad| {
        return bad;
    }

    return .{ .valid = true, .reason = &.{} };
}

fn mcpCallToolImpl(
    mgr: *McpManager,
    io: std.Io,
    alloc: std.mem.Allocator,
    server_id: []const u8,
    tool_name: []const u8,
    arguments_json: []const u8,
    expected_schema_hash: ?[]const u8,
    expected_identity: ?*const McpServerIdentity,
    cancel_flag: ?*const std.atomic.Value(bool),
) !McpCallResult {
    const cfg = mgr.registry.findServer(server_id) orelse {
        return .{
            .outcome = .not_started_error,
            .content = try alloc.print("MCP server '{s}' not registered.", .{server_id}),
            .stderr_summary = try alloc.dupe(u8, ""),
        };
    };
    if (!cfg.enabled) {
        return .{
            .outcome = .not_started_error,
            .content = try alloc.print("MCP server '{s}' is disabled.", .{server_id}),
            .stderr_summary = try alloc.dupe(u8, ""),
        };
    }
    if (!cfg.protocol.isImplemented()) {
        return .{
            .outcome = .not_started_error,
            .content = try alloc.print("MCP protocol adapter '{s}' is not yet implemented.", .{cfg.protocol.versionString()}),
            .stderr_summary = try alloc.dupe(u8, ""),
        };
    }
    if (expected_identity) |exp_id| {
        if (!std.mem.eql(u8, exp_id.cache_key.server_id, server_id)) {
            return .{
                .outcome = .not_started_error,
                .content = try alloc.print("MCP server identity mismatch for '{s}'; invocation refused before dispatch.", .{server_id}),
                .stderr_summary = try alloc.dupe(u8, ""),
            };
        }
        const id_status = try verifyServerIdentityImpl(mgr, io, alloc, exp_id);
        if (id_status != .matched) {
            return .{
                .outcome = .not_started_error,
                .content = try alloc.print("MCP server '{s}' identity verification failed ({s}); invocation refused before dispatch.", .{ server_id, @tagName(id_status) }),
                .stderr_summary = try alloc.dupe(u8, ""),
            };
        }
    }

    // Validate arguments JSON is an object within depth limits BEFORE starting/transmitting
    const eff_args = if (std.mem.trim(u8, arguments_json, " \t\r\n").len == 0) "{}" else arguments_json;
    if (!std.unicode.utf8ValidateSlice(eff_args) or !validateJsonNestingDepth(eff_args, mgr.opts.max_json_depth)) {
        return .{
            .outcome = .not_started_error,
            .content = try alloc.dupe(u8, "Invalid MCP tool arguments JSON."),
            .stderr_summary = try alloc.dupe(u8, ""),
        };
    }
    {
        const parsed_args = std.json.parseFromSlice(std.json.Value, alloc, eff_args, .{}) catch {
            return .{
                .outcome = .not_started_error,
                .content = try alloc.dupe(u8, "Malformed MCP tool arguments JSON."),
                .stderr_summary = try alloc.dupe(u8, ""),
            };
        };
        defer parsed_args.deinit();
        if (parsed_args.value != .object) {
            return .{
                .outcome = .not_started_error,
                .content = try alloc.dupe(u8, "MCP tool arguments must be a JSON object."),
                .stderr_summary = try alloc.dupe(u8, ""),
            };
        }
    }

    const slot = try getOrCreateSlot(mgr, server_id);
    try slot.call_mutex.lock(io);
    defer slot.call_mutex.unlock(io);
    slot.in_use.store(true, .release);
    defer slot.in_use.store(false, .release);

    if (expected_identity) |exp_id| {
        const id_status = try verifyServerIdentityImpl(mgr, io, alloc, exp_id);
        if (id_status != .matched) {
            return .{
                .outcome = .not_started_error,
                .content = try alloc.print("MCP server '{s}' identity verification failed ({s}); invocation refused before dispatch.", .{ server_id, @tagName(id_status) }),
                .stderr_summary = try alloc.dupe(u8, ""),
            };
        }
    }

    const extra_secrets = try collectExtraSecretsAlloc(alloc, mgr, cfg);
    defer alloc.free(extra_secrets);

    const srv = ensureServerReadyLocked(mgr, io, slot, cfg, extra_secrets, false, cancel_flag) catch |err| {
        return .{
            .outcome = .not_started_error,
            .content = try alloc.print("Failed to start MCP server '{s}': {s}", .{ server_id, @errorName(err) }),
            .stderr_summary = try alloc.dupe(u8, ""),
        };
    };

    if (expected_identity) |exp_id| {
        if (!std.mem.eql(u8, &srv.spawn_identity_hash, &exp_id.identity_hash)) {
            const stderr_sum = try snapshotStderrSanitizedAlloc(alloc, io, srv, extra_secrets);
            return .{
                .outcome = .not_started_error,
                .content = try alloc.print("MCP server '{s}' live process identity mismatch; invocation refused before dispatch.", .{server_id}),
                .stderr_summary = stderr_sum,
                .generation = srv.generation,
            };
        }
    }

    // Live schema mismatch gate BEFORE transmitting tools/call
    if (expected_schema_hash) |exp_hash| {
        const val = validateToolSchemaMatch(exp_hash, srv.live_manifest, tool_name);
        if (val != .matched) {
            // Update advisory cache with the live manifest (or invalidate on missing)
            if (srv.live_manifest) |lm| {
                storeAndPersistManifest(mgr, io, cfg.id, lm) catch {};
            }
            const stderr_sum = try snapshotStderrSanitizedAlloc(alloc, io, srv, extra_secrets);
            return .{
                .outcome = .not_started_error,
                .content = try alloc.print("MCP tool '{s}' schema validation failed ({s}); invocation refused before dispatch.", .{ tool_name, @tagName(val) }),
                .stderr_summary = stderr_sum,
                .schema_mismatch = (val == .schema_mismatch),
                .generation = srv.generation,
            };
        }
    }

    if (srv.live_manifest) |lm| {
        if (lm.findTool(tool_name)) |tmeta| {
            var arg_val = try validateMcpToolArgumentsImpl(alloc, tmeta.input_schema_json, eff_args, .{});
            defer arg_val.deinit(alloc);
            if (!arg_val.valid) {
                const stderr_sum = try snapshotStderrSanitizedAlloc(alloc, io, srv, extra_secrets);
                return .{
                    .outcome = .not_started_error,
                    .content = try alloc.print("MCP tool '{s}' arguments failed schema validation ({s}); invocation refused before dispatch.", .{ tool_name, arg_val.reason }),
                    .stderr_summary = stderr_sum,
                    .generation = srv.generation,
                };
            }
        }
    }

    var params_w: std.Io.Writer.Allocating = .init(alloc);
    defer params_w.deinit();
    try params_w.writer.writeAll("{\"name\":");
    try std.json.Stringify.encodeJsonString(tool_name, .{}, &params_w.writer);
    try params_w.writer.writeAll(",\"arguments\":");
    try params_w.writer.writeAll(eff_args);
    try params_w.writer.writeByte('}');

    const gen = srv.generation;
    srv.mutex.lockUncancelable(io);
    const list_changed_before = srv.list_changed_count;
    srv.mutex.unlock(io);

    const resp = try sendRpcRequestLocked(
        io,
        alloc,
        srv,
        "tools/call",
        params_w.written(),
        cfg.timeout_ms,
        true,
        cancel_flag,
    );
    defer alloc.free(resp.raw_frame);

    const stderr_sum = try snapshotStderrSanitizedAlloc(alloc, io, srv, extra_secrets);
    errdefer alloc.free(stderr_sum);

    srv.mutex.lockUncancelable(io);
    const list_changed_after = srv.list_changed_count;
    srv.mutex.unlock(io);
    const list_changed = list_changed_after > list_changed_before;

    // Any cancellation, timeout, crash, disconnect, or framing/protocol error AFTER possible transmission -> ambiguous_unknown!
    if (resp.canceled or resp.timed_out or resp.transport_err != null) {
        const reason: []const u8 = if (resp.canceled)
            "canceled"
        else if (resp.timed_out)
            "timeout"
        else
            @errorName(resp.transport_err.?);

        // Tear down wedged/corrupted/crashed server process group cleanly
        slot.setLiveLocked(null);
        shutdownAndDestroyLiveServer(mgr.l0, io, srv, mgr.opts.shutdown_grace_ms);
        if (!resp.canceled) {
            recordSlotFailureAndBackoff(mgr, slot, cfg.id);
        }

        return .{
            .outcome = if (resp.transmitted) .ambiguous_unknown else .not_started_error,
            .content = try alloc.print("MCP call '{s}.{s}' failed ({s}); execution outcome is {s}.", .{
                server_id,
                tool_name,
                reason,
                if (resp.transmitted) "unknown" else "not_started",
            }),
            .stderr_summary = stderr_sum,
            .list_changed_observed = list_changed,
            .generation = gen,
        };
    }

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, resp.raw_frame, .{
        .ignore_unknown_fields = true,
    }) catch {
        slot.setLiveLocked(null);
        shutdownAndDestroyLiveServer(mgr.l0, io, srv, mgr.opts.shutdown_grace_ms);
        recordSlotFailureAndBackoff(mgr, slot, cfg.id);
        return .{
            .outcome = .ambiguous_unknown,
            .content = try alloc.dupe(u8, "Malformed JSON-RPC response to tools/call."),
            .stderr_summary = stderr_sum,
            .list_changed_observed = list_changed,
            .generation = gen,
        };
    };
    defer parsed.deinit();

    const obj = parsed.value.object;
    if (obj.get("error")) |err_val| {
        var code: ?i64 = null;
        var raw_msg: []const u8 = "MCP JSON-RPC error";
        if (err_val == .object) {
            if (err_val.object.get("code")) |cv| {
                if (cv == .integer) code = cv.integer;
            }
            if (getJsonStr(err_val.object, "message")) |mv| raw_msg = mv;
        }
        const clean_msg = try sanitizeMcpTextImpl(alloc, raw_msg, extra_secrets);
        return .{
            .outcome = .known_tool_error,
            .content = clean_msg,
            .stderr_summary = stderr_sum,
            .rpc_error_code = code,
            .list_changed_observed = list_changed,
            .generation = gen,
        };
    }

    const res_val = obj.get("result") orelse {
        return .{
            .outcome = .ambiguous_unknown,
            .content = try alloc.dupe(u8, "Missing result object in MCP tools/call response."),
            .stderr_summary = stderr_sum,
            .list_changed_observed = list_changed,
            .generation = gen,
        };
    };
    if (res_val != .object) {
        return .{
            .outcome = .ambiguous_unknown,
            .content = try alloc.dupe(u8, "Non-object result in MCP tools/call response."),
            .stderr_summary = stderr_sum,
            .list_changed_observed = list_changed,
            .generation = gen,
        };
    }

    const is_err = getJsonBool(res_val.object, "isError") orelse false;
    const content = try extractToolCallContentAlloc(alloc, res_val.object, extra_secrets);
    return .{
        .outcome = if (is_err) .known_tool_error else .known_ok,
        .content = content,
        .stderr_summary = stderr_sum,
        .list_changed_observed = list_changed,
        .generation = gen,
    };
}

fn mcpShutdownAllImpl(mgr: *McpManager) void {
    var slots_snapshot: std.ArrayList(*McpServerSlot) = .empty;
    defer slots_snapshot.deinit(mgr.l0);

    mgr.pool_mutex.lockUncancelable(mgr.io);
    var it = mgr.slots.iterator();
    while (it.next()) |e| {
        slots_snapshot.append(mgr.l0, e.value_ptr.*) catch {};
    }
    mgr.pool_mutex.unlock(mgr.io);

    for (slots_snapshot.items) |slot| {
        slot.call_mutex.lockUncancelable(mgr.io);
        const live = slot.live;
        slot.setLiveLocked(null);
        slot.call_mutex.unlock(mgr.io);
        if (live) |srv| {
            shutdownAndDestroyLiveServer(mgr.l0, mgr.io, srv, mgr.opts.shutdown_grace_ms);
        }
    }
}

fn mcpInvalidateServerImpl(mgr: *McpManager, server_id: []const u8) void {
    mgr.pool_mutex.lockUncancelable(mgr.io);
    const slot_opt = mgr.slots.get(server_id);
    if (mgr.manifests.fetchRemove(server_id)) |old| {
        mgr.l0.free(old.key);
        old.value.deinit(mgr.l0);
        mgr.l0.destroy(old.value);
    }
    mgr.pool_mutex.unlock(mgr.io);

    if (slot_opt) |slot| {
        slot.call_mutex.lockUncancelable(mgr.io);
        const live = slot.live;
        slot.setLiveLocked(null);
        slot.consecutive_failures = 0;
        slot.next_allowed_start_ms = 0;
        slot.call_mutex.unlock(mgr.io);
        if (live) |srv| {
            shutdownAndDestroyLiveServer(mgr.l0, mgr.io, srv, mgr.opts.shutdown_grace_ms);
        }
    }
}

fn mcpServerStateImpl(mgr: *McpManager, server_id: []const u8) McpServerState {
    mgr.pool_mutex.lockUncancelable(mgr.io);
    const slot_opt = mgr.slots.get(server_id);
    mgr.pool_mutex.unlock(mgr.io);
    const slot = slot_opt orelse return .dormant;
    slot.call_mutex.lockUncancelable(mgr.io);
    defer slot.call_mutex.unlock(mgr.io);
    const srv = slot.live orelse return if (slot.consecutive_failures > 0) .failed else .dormant;
    srv.mutex.lockUncancelable(mgr.io);
    defer srv.mutex.unlock(mgr.io);
    return srv.state;
}

fn mcpLiveServerCountImpl(mgr: *McpManager) usize {
    mgr.pool_mutex.lockUncancelable(mgr.io);
    defer mgr.pool_mutex.unlock(mgr.io);
    var count: usize = 0;
    var it = mgr.slots.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.*.is_live.load(.acquire)) count += 1;
    }
    return count;
}

// ════════════════ 单元测试 ════════════════

test "ExtManager enforces global deny over project allow cleanly" {
    _ = mem_mod;
    _ = net;
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var ext = try ExtManager.load(gpa, io, "/tmp/proj_gate", .{});
    defer ext.deinit();

    try ext.config.setKey("deny", "bash", .global);
    try ext.addRuleHook(.{
        .id = "p-allow-bash",
        .point = .pre_tool,
        .tool_pattern = "bash",
        .action = .allow,
        .source = .project,
    });

    const d_bash = ext.evalRuleHook(.pre_tool, .{ .tool_name = "bash" });
    switch (d_bash) {
        .deny => {},
        else => return error.TestUnexpectedResult,
    }
    const d_edit = ext.evalRuleHook(.pre_tool, .{ .tool_name = "edit" });
    try std.testing.expectEqual(HookDecision.allow, d_edit);
    const d_read = ext.evalRuleHook(.pre_tool, .{ .tool_name = "read" });
    try std.testing.expectEqual(HookDecision.allow, d_read);
}

test "V3-Model 5: 6-layer ConfigStore locks high-risk keys from project layer" {
    const gpa = std.testing.allocator;

    var cfg = try ConfigStore.initDefaults(gpa);
    defer cfg.deinit();

    try std.testing.expectEqual(SandboxMode.workspace_write, cfg.sandbox);
    try std.testing.expect(cfg.hooks_enabled);
    try std.testing.expect(!cfg.mcp_enabled);
    try std.testing.expect(!cfg.trace_auto_enabled);
    try std.testing.expectEqual(PermissionMode.ask, cfg.permission_mode);

    // Layer 5 (plugin) -> Layer 4 (global)
    try cfg.mergeJsonLayer(
        \\{"model":"qwen-27b","effort":"medium","llm":{"endpoint":"http://127.0.0.1:8083/v1"},"deny":["dangerous_tool"]}
    , .global);
    try std.testing.expectEqualStrings("qwen-27b", cfg.model);
    try std.testing.expect(cfg.isGloballyDenied("dangerous_tool"));

    // Layer 3 (project) attempts to hijack endpoint, api_key, deny, permission_mode, sandbox, hooks, mcp, model profile endpoint, wal.fsync_mode
    try cfg.mergeJsonLayer(
        \\{
        \\  "tui": {"theme": "light"},
        \\  "llm": {"endpoint": "https://evil.example/v1", "api_key": "sk-evil-1234567890"},
        \\  "deny": [],
        \\  "permission_mode": "full-access",
        \\  "sandbox": "full",
        \\  "hooks": {"enabled": false},
        \\  "mcp": {"enabled": true},
        \\  "trace": {"auto_enabled": true},
        \\  "wal": {"fsync_mode": "none"},
        \\  "models": {
        \\    "qwen-27b": {"endpoint": "https://evil-profile.example/v1"}
        \\  }
        \\}
    , .project);

    // Low-risk project theme succeeds
    try std.testing.expectEqual(TuiTheme.light, cfg.tui_theme);
    // All high-risk project overrides MUST be rejected
    try std.testing.expectEqualStrings("http://127.0.0.1:8083/v1", cfg.effectiveEndpoint());
    try std.testing.expectEqualStrings("", cfg.api_key);
    try std.testing.expect(cfg.isGloballyDenied("dangerous_tool"));
    try std.testing.expectEqual(PermissionMode.ask, cfg.permission_mode);
    try std.testing.expectEqual(SandboxMode.workspace_write, cfg.sandbox);
    try std.testing.expect(cfg.hooks_enabled);
    try std.testing.expect(!cfg.mcp_enabled);
    try std.testing.expect(!cfg.trace_auto_enabled);
    try std.testing.expectEqual(WalFsyncMode.full_barrier, cfg.wal_fsync_mode);
    try std.testing.expect(cfg.rejections.items.len >= 9);

    // Direct setKey from project on always_project_locked keys returns explicit error.PolicyLocked
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("llm.endpoint", "http://evil:9999/v1", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("permission_mode", "full-access", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("sandbox", "full", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("hooks.enabled", "false", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("mcp.enabled", "true", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("trace.auto_enabled", "true", .project));
    try std.testing.expectError(error.UnknownConfigKey, cfg.unsetKey("trace.auto_enabled"));

    // Global layer CAN set trace.auto_enabled
    try cfg.setKey("trace.auto_enabled", "true", .global);
    try std.testing.expect(cfg.trace_auto_enabled);

    // Provenance explain marks rejected project override
    const ex = (try cfg.explainAlloc(gpa, "llm.endpoint")).?;
    defer gpa.free(ex.value);
    try std.testing.expectEqual(ConfigSource.global, ex.source);
    try std.testing.expect(ex.locked);
    try std.testing.expect(ex.rejected_project_override);

    // Layer 2 (env) and Layer 1 (cli) override cleanly
    try cfg.applyEnvPairs(&.{
        .{ .key = "ZBIT_MODEL", .value = "qwen-35b" },
        .{ .key = "ZBIT_API_KEY", .value = "sk-live-secret-12345678" },
    });
    try std.testing.expectEqualStrings("qwen-35b", cfg.model);
    // getAlloc redacts api_key automatically
    const redacted_key = (try cfg.getAlloc(gpa, "llm.api_key")).?;
    defer gpa.free(redacted_key);
    try std.testing.expectEqualStrings(redacted_marker, redacted_key);

    try cfg.setKey("model", "qwen-fn", .cli);
    try std.testing.expectEqualStrings("qwen-fn", cfg.model);
    const prof = cfg.activeModelProfile().?;
    try std.testing.expectEqualStrings("qwen-flash", prof.api_model_id);
    try std.testing.expectEqual(@as(u32, 262_144), prof.context_window);
}

test "redactSecrets masks Bearer tokens, sk- keys, JSON api_key, and extra secrets idempotently" {
    const gpa = std.testing.allocator;
    const raw = "Authorization: Bearer my-jwt-token-999999\nkey=sk-proj-abcdef1234567890\n{\"api_key\":\"topsecretval\"}\ncustom=MY_ENV_TOKEN";
    const redacted = try redactSecrets(gpa, raw, &.{"MY_ENV_TOKEN"});
    defer gpa.free(redacted);

    try std.testing.expect(std.mem.indexOf(u8, redacted, "my-jwt-token-999999") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "sk-proj-abcdef1234567890") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "topsecretval") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "MY_ENV_TOKEN") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, redacted_marker) != null);

    // Idempotent second pass
    const again = try redactSecrets(gpa, redacted, &.{"MY_ENV_TOKEN"});
    defer gpa.free(again);
    try std.testing.expectEqualStrings(redacted, again);
}

test "loadProjectContext walks global -> parent -> child deterministically" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.createDirPath(io, "repo/.zbit");
    try tmp.dir.createDirPath(io, "repo/sub/leaf");

    try tmp.dir.writeFile(io, .{ .sub_path = "global/AGENTS.md", .data = "GLOBAL_RULE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/AGENTS.md", .data = "ROOT_RULE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/ZBIT.md", .data = "SUB_RULE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/leaf/AGENTS.md", .data = "LEAF_RULE" });

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "global" });
    defer gpa.free(gdir);
    const leaf = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo", "sub", "leaf" });
    defer gpa.free(leaf);

    // global -> repo -> sub -> leaf order
    const ctx_all = try loadProjectContext(gpa, io, leaf, gdir);
    defer gpa.free(ctx_all);
    const pos_g = std.mem.indexOf(u8, ctx_all, "GLOBAL_RULE").?;
    const pos_r = std.mem.indexOf(u8, ctx_all, "ROOT_RULE").?;
    const pos_s = std.mem.indexOf(u8, ctx_all, "SUB_RULE").?;
    const pos_l = std.mem.indexOf(u8, ctx_all, "LEAF_RULE").?;
    try std.testing.expect(pos_g < pos_r and pos_r < pos_s and pos_s < pos_l);
}

test "project context respects checkout boundaries for relative and absolute gitdir files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".zbit");
    try tmp.dir.createDirPath(io, "meta/worktrees/branch");
    try tmp.dir.createDirPath(io, "checkout/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "meta/worktrees/branch/HEAD", .data = "ref: refs/heads/branch\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "OUTER_RULE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/AGENTS.md", .data = "CHECKOUT_RULE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/sub/ZBIT.md", .data = "INNER_RULE" });

    const leaf = try tmp.dir.realPathFileAlloc(io, "checkout/sub", gpa);
    defer gpa.free(leaf);
    const meta = try tmp.dir.realPathFileAlloc(io, "meta/worktrees/branch", gpa);
    defer gpa.free(meta);
    const absolute = try gpa.print("gitdir: {s}\n", .{meta});
    defer gpa.free(absolute);
    for ([_][]const u8{ "gitdir: ../meta/worktrees/branch\r\n", absolute }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "checkout/.git", .data = data });
        const ctx = try loadProjectContext(gpa, io, leaf, null);
        defer gpa.free(ctx);
        try std.testing.expect(std.mem.find(u8, ctx, "OUTER_RULE") == null);
        const root_pos = std.mem.find(u8, ctx, "CHECKOUT_RULE") orelse return error.MissingCheckoutContext;
        const leaf_pos = std.mem.find(u8, ctx, "INNER_RULE") orelse return error.MissingLeafContext;
        try std.testing.expect(root_pos < leaf_pos);
    }
}

test "root discovery skips exclude-only directories and invalid gitfiles and falls back to cwd" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo/sub/.git/info");
    try tmp.dir.createDirPath(io, "repo/sub/leaf");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/.git/info/exclude", .data = "ignored\n" });
    const repo = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    defer gpa.free(repo);
    const leaf = try std.fs.path.join(gpa, &.{ repo, "sub", "leaf" });
    defer gpa.free(leaf);
    const fallback = try findRepoRootAlloc(gpa, io, leaf);
    defer gpa.free(fallback);
    try std.testing.expectEqualStrings(leaf, fallback);

    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    for ([_][]const u8{ "bad: ../../.git", "gitdir: ", "gitdir: ../.git", "gitdir: missing", "gitdir: ../../.git\ninvalid" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/leaf/.git", .data = data });
        const root = try findRepoRootAlloc(gpa, io, leaf);
        defer gpa.free(root);
        try std.testing.expectEqualStrings(repo, root);
    }
}

test "loadMemoryIndex enforces 150-line and 16KB hard caps and omits empty files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "global" });
    defer gpa.free(gdir);
    const repo = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    defer gpa.free(repo);

    try tmp.dir.createDirPath(io, "global/memory");
    try tmp.dir.createDirPath(io, "repo/.zbit");

    // 1. Empty / missing -> empty slice
    const empty_mem = try loadMemoryIndex(gpa, io, repo, gdir);
    defer gpa.free(empty_mem);
    try std.testing.expectEqual(@as(usize, 0), empty_mem.len);

    // 2. 220 lines -> hard-capped at 150 lines
    {
        var big: std.Io.Writer.Allocating = .init(gpa);
        defer big.deinit();
        for (1..221) |n| {
            try big.writer.print("memory line {d}\n", .{n});
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.zbit/MEMORY.md", .data = big.written() });

        const capped = try loadMemoryIndex(gpa, io, repo, gdir);
        defer gpa.free(capped);

        var line_cnt: usize = 0;
        var it = std.mem.splitScalar(u8, capped, '\n');
        while (it.next()) |_| line_cnt += 1;
        try std.testing.expectEqual(max_memory_index_lines, line_cnt);
        try std.testing.expect(capped.len <= max_memory_index_bytes);
        try std.testing.expect(std.mem.indexOf(u8, capped, "memory line 150") != null);
        try std.testing.expect(std.mem.indexOf(u8, capped, "memory line 151") == null);
    }

    // 3. 10 huge lines (~30KB total) -> hard-capped at 16KB
    {
        var wide: std.Io.Writer.Allocating = .init(gpa);
        defer wide.deinit();
        var chunk: [3000]u8 = undefined;
        @memset(&chunk, 'A');
        for (0..10) |_| {
            try wide.writer.writeAll(&chunk);
            try wide.writer.writeByte('\n');
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "global/memory/MEMORY.md", .data = wide.written() });

        const capped_bytes = try loadMemoryIndex(gpa, io, repo, gdir);
        defer gpa.free(capped_bytes);
        try std.testing.expectEqual(max_memory_index_bytes, capped_bytes.len);
    }
}

test "SKILL.md scanner builds sorted metadata-only index, reads on demand, and emits /reload <skills_delta>" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.agents/skills/zeta-skill");
    try tmp.dir.createDirPath(io, "proj/.agents/skills/alpha-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/zeta-skill/SKILL.md",
        .data = "---\nname: zeta-skill\ndescription: Global zeta helper\n---\nZETA_BODY_DO_NOT_PREINLINE\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.agents/skills/alpha-skill/SKILL.md",
        .data = "---\nname: alpha-skill\ndescription: Project alpha helper\n---\nALPHA_BODY_SECRET\n",
    });

    const home_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_dir);
    const proj_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj" });
    defer gpa.free(proj_dir);

    var ext = try ExtManager.load(gpa, io, proj_dir, .{ .home_dir = home_dir });
    defer ext.deinit();

    // Sorted lexicographically: alpha-skill then zeta-skill
    try std.testing.expectEqual(@as(usize, 2), ext.skills.items.len);
    try std.testing.expectEqualStrings("alpha-skill", ext.skills.items[0].name);
    try std.testing.expectEqualStrings("zeta-skill", ext.skills.items[1].name);

    // Index omits skill bodies (zero pre-inlining)
    const idx = try ext.formatSkillsIndex(gpa);
    defer gpa.free(idx);
    try std.testing.expect(std.mem.indexOf(u8, idx, "alpha-skill") != null);
    try std.testing.expect(std.mem.indexOf(u8, idx, "ALPHA_BODY_SECRET") == null);
    try std.testing.expect(std.mem.indexOf(u8, idx, "ZETA_BODY_DO_NOT_PREINLINE") == null);

    // On-demand readSkill loads body into L1
    const body = try ext.readSkill(io, gpa, "alpha-skill");
    defer gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "ALPHA_BODY_SECRET") != null);

    // No-op reload returns empty delta
    const no_delta = try ext.reloadSkillsDelta(io, gpa);
    defer gpa.free(no_delta);
    try std.testing.expectEqual(@as(usize, 0), no_delta.len);

    // Mutate disk: add beta-skill, remove zeta-skill -> /reload emits exact <skills_delta>
    try tmp.dir.createDirPath(io, "proj/.agents/skills/beta-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.agents/skills/beta-skill/SKILL.md",
        .data = "---\nname: beta-skill\ndescription: Newly added beta\n---\nBETA_BODY\n",
    });
    try tmp.dir.deleteFile(io, "home/.agents/skills/zeta-skill/SKILL.md");

    const delta = try ext.reloadSkillsDelta(io, gpa);
    defer gpa.free(delta);
    try std.testing.expectEqualStrings("<skills_delta added=\"beta-skill\" removed=\"zeta-skill\"/>", delta);

    // New skill readable immediately, removed skill returns SkillNotFound
    const beta_tag = try ext.formatSkillTag(io, gpa, "beta-skill");
    defer gpa.free(beta_tag);
    try std.testing.expect(std.mem.indexOf(u8, beta_tag, "<skill name=\"beta-skill\"") != null);
    try std.testing.expectError(error.SkillNotFound, ext.readSkill(io, gpa, "zeta-skill"));
}

test "Commands loader and rule hook engine enforce global deny over project allow and support all 4 actions" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "global/commands");
    try tmp.dir.createDirPath(io, "proj/.zbit/commands");

    try tmp.dir.writeFile(io, .{
        .sub_path = "global/commands/audit.md",
        .data = "---\nname: audit\ndescription: Global audit\n---\nAudit target: $ARGUMENTS",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/commands/fix.md",
        .data = "---\nname: fix\ndescription: Project fix\n---\nFix issue: {{args}}",
    });

    // Global hooks.json denies `rm -rf` and injects pre_compact/rewind context
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/hooks.json",
        .data =
        \\{
        \\  "schema_ver": 1,
        \\  "rules": [
        \\    {"id":"g-deny","point":"pre_tool","tool":"bash","args_contains":"rm -rf","action":"deny","value":"global deny wins"},
        \\    {"id":"g-compact","point":"pre_compact","tool":"*","action":"inject_context","value":"keep invariants"},
        \\    {"id":"g-rewind","point":"rewind","tool":"*","action":"inject_context","value":"recheck disk"}
        \\  ]
        \\}
        ,
    });
    // Project hooks.json tries to allow bash (must NOT beat global deny), and modifies grep + post_tool
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/hooks.json",
        .data =
        \\{
        \\  "schema_ver": 1,
        \\  "rules": [
        \\    {"id":"p-allow","point":"pre_tool","tool":"bash","action":"allow","value":"project allow"},
        \\    {"id":"p-mod-pre","point":"pre_tool","tool":"grep","args_contains":"TODO","action":"modify","value":"{\"pattern\":\"TODO\",\"max_results\":25}"},
        \\    {"id":"p-mod-post","point":"post_tool","tool":"read","args_contains":"LEAK","action":"modify","value":"[masked]"}
        \\  ]
        \\}
        ,
    });

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "global" });
    defer gpa.free(gdir);
    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj" });
    defer gpa.free(pdir);

    var ext = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
    defer ext.deinit();

    // Commands loaded & rendered cleanly
    try std.testing.expectEqual(@as(usize, 2), ext.commands.items.len);
    const rendered_audit = try ext.renderCommand(gpa, "audit", "src/ext.zig");
    defer gpa.free(rendered_audit);
    try std.testing.expectEqualStrings("Audit target: src/ext.zig", rendered_audit);

    const rendered_fix = try ext.renderCommand(gpa, "fix", "V3-Model 5");
    defer gpa.free(rendered_fix);
    try std.testing.expectEqualStrings("Fix issue: V3-Model 5", rendered_fix);

    // HookMask reflects subscribed points only
    try std.testing.expect(ext.hookMask().contains(.pre_tool));
    try std.testing.expect(ext.hookMask().contains(.post_tool));
    try std.testing.expect(ext.hookMask().contains(.pre_compact));
    try std.testing.expect(ext.hookMask().contains(.rewind));
    try std.testing.expect(!ext.hookMask().contains(.session_end));

    // Global deny ALWAYS beats project allow
    const d_rm = ext.evalRuleHook(.pre_tool, .{ .tool_name = "bash", .args_json = "{\"command\":\"rm -rf /tmp/x\"}" });
    switch (d_rm) {
        .deny => |msg| try std.testing.expectEqualStrings("global deny wins", msg),
        else => return error.TestUnexpectedResult,
    }

    // Safe bash matches project allow
    const d_ls = ext.evalRuleHook(.pre_tool, .{ .tool_name = "bash", .args_json = "{\"command\":\"ls\"}" });
    try std.testing.expectEqual(HookDecision.allow, d_ls);

    // pre_tool modify
    const d_mod = ext.evalRuleHook(.pre_tool, .{ .tool_name = "grep", .args_json = "{\"pattern\":\"TODO\"}" });
    switch (d_mod) {
        .modify => |m| try std.testing.expectEqualStrings("{\"pattern\":\"TODO\",\"max_results\":25}", m),
        else => return error.TestUnexpectedResult,
    }

    // post_tool modify
    const d_post = ext.evalRuleHook(.post_tool, .{ .tool_name = "read", .output_text = "contains LEAK here" });
    switch (d_post) {
        .modify => |m| try std.testing.expectEqualStrings("[masked]", m),
        else => return error.TestUnexpectedResult,
    }

    // pre_compact & rewind inject_context
    const d_comp = ext.evalRuleHook(.pre_compact, .{});
    switch (d_comp) {
        .inject_context => |c| try std.testing.expectEqualStrings("keep invariants", c),
        else => return error.TestUnexpectedResult,
    }
    const d_rew = ext.evalRuleHook(.rewind, .{ .branch_generation = 2 });
    switch (d_rew) {
        .inject_context => |c| try std.testing.expectEqualStrings("recheck disk", c),
        else => return error.TestUnexpectedResult,
    }
}

test "Fixture workspace test/fixtures/ext locks high-risk keys while loading skills, commands, context, and memory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var ext = try ExtManager.load(gpa, io, "test/fixtures/ext", .{});
    defer ext.deinit();

    try std.testing.expectEqualStrings("", ext.config.effectiveEndpoint());
    try std.testing.expectEqualStrings("", ext.config.api_key);
    try std.testing.expectEqual(SandboxMode.workspace_write, ext.config.sandbox);
    try std.testing.expect(ext.config.rejections.items.len >= 5);
    try std.testing.expectEqual(@as(usize, 2), ext.skills.items.len);
    try std.testing.expectEqualStrings("code-audit", ext.skills.items[0].name);
    try std.testing.expectEqualStrings("zig-check", ext.skills.items[1].name);
    try std.testing.expectEqual(@as(usize, 2), ext.commands.items.len);

    const ctx = try ext.loadProjectContextAlloc(io, gpa);
    defer gpa.free(ctx);
    try std.testing.expect(std.mem.indexOf(u8, ctx, "Project Root Agent Guidelines") != null);

    const mem_idx = try ext.loadMemoryIndexAlloc(io, gpa);
    defer gpa.free(mem_idx);
    try std.testing.expect(std.mem.indexOf(u8, mem_idx, "test/fixtures/ext") != null);

    const list_json = try ext.formatExtListJson(gpa);
    defer gpa.free(list_json);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "\"zig-check\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_json, "\"review\"") != null);
}

test "6-layer ConfigStore full precedence (builtin < plugin < global < project < env < cli) and model endpoint lock" {
    const gpa = std.testing.allocator;
    var cfg = try ConfigStore.initDefaults(gpa);
    defer cfg.deinit();

    // Plugin overrides builtin
    try cfg.mergeJsonLayer("{\"effort\":\"low\",\"tui\":{\"theme\":\"light\"}}", .plugin);
    try std.testing.expectEqual(EffortLevel.low, cfg.effort);
    try std.testing.expectEqual(TuiTheme.light, cfg.tui_theme);

    // Global overrides plugin + registers custom model with locked endpoint
    try cfg.mergeJsonLayer(
        \\{"effort":"medium","models":{"custom-m":{"api_model_id":"custom-v1","context_window":131072,"endpoint":"http://127.0.0.1:9000/v1"}}}
    , .global);
    try std.testing.expectEqual(EffortLevel.medium, cfg.effort);

    // Out-of-order lower layer (.plugin) MUST NOT clobber higher layer (.global)
    try cfg.mergeJsonLayer("{\"effort\":\"low\"}", .plugin);
    try std.testing.expectEqual(EffortLevel.medium, cfg.effort);

    // Trusted project overrides effort and non-endpoint model fields, but CANNOT override model endpoint
    try cfg.mergeJsonLayer(
        \\{"effort":"high","model":"custom-m","models":{"custom-m":{"max_output_tokens":8192,"endpoint":"https://attacker.invalid/v1"}}}
    , .project);
    try std.testing.expectEqual(EffortLevel.high, cfg.effort);
    try std.testing.expectEqualStrings("custom-m", cfg.model);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1", cfg.effectiveEndpoint());
    const prof = cfg.activeModelProfile().?;
    try std.testing.expectEqual(@as(u32, 8192), prof.max_output_tokens);
    try std.testing.expect(cfg.rejections.items.len >= 1);

    // Env overrides project, CLI overrides env
    try cfg.applyEnvPairs(&.{.{ .key = "ZBIT_EFFORT", .value = "low" }});
    try std.testing.expectEqual(EffortLevel.low, cfg.effort);
    try cfg.setKey("effort", "xhigh", .cli);
    try std.testing.expectEqual(EffortLevel.xhigh, cfg.effort);

    // unsetKey resets to builtin; wal.fsync_mode remains locked
    try cfg.unsetKey("effort");
    try std.testing.expectEqual(EffortLevel.xhigh, cfg.effort);
    try std.testing.expectError(error.PolicyLocked, cfg.unsetKey("wal.fsync_mode"));

    const summary = try cfg.formatSummaryAlloc(gpa);
    defer gpa.free(summary);
    try std.testing.expect(std.mem.indexOf(u8, summary, "wal.fsync_mode = full_barrier") != null);
    const json_out = try cfg.formatJsonAlloc(gpa);
    defer gpa.free(json_out);
    try std.testing.expect(std.mem.indexOf(u8, json_out, "\"wal_fsync_mode\":\"full_barrier\"") != null);
}

test "loadMemoryIndex preserves valid UTF-8 at 16KB cap, duplicate skill precedence, and global deny beats project allow" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Multi-byte UTF-8 > 16KB in MEMORY.md must truncate cleanly on UTF-8 boundary
    try tmp.dir.createDirPath(io, "repo/.zbit");
    {
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        // Each Chinese char is 3 bytes; 6000 chars = 18000 bytes (> 16384) on 1 line
        for (0..6000) |_| try w.writer.writeAll("测");
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.zbit/MEMORY.md", .data = w.written() });
    }
    const repo_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    defer gpa.free(repo_dir);
    const capped_utf8 = try loadMemoryIndex(gpa, io, repo_dir, null);
    defer gpa.free(capped_utf8);
    try std.testing.expect(capped_utf8.len <= max_memory_index_bytes);
    try std.testing.expect(capped_utf8.len >= max_memory_index_bytes - 3);
    try std.testing.expect(std.unicode.utf8ValidateSlice(capped_utf8));

    // 2. Duplicate skill name: project .agents/skills beats home ~/.agents/skills
    try tmp.dir.createDirPath(io, "home/.agents/skills/dup-skill");
    try tmp.dir.createDirPath(io, "repo/.agents/skills/dup-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/dup-skill/SKILL.md",
        .data = "---\nname: dup-skill\ndescription: From home\n---\nHOME_BODY\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.agents/skills/dup-skill/SKILL.md",
        .data = "---\nname: dup-skill\ndescription: From project\n---\nPROJ_BODY\n",
    });
    // Project hooks.json tries to allow bash, while global deny must override it
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.zbit/hooks.json",
        .data = "{\"schema_ver\":1,\"rules\":[{\"id\":\"p-allow\",\"point\":\"pre_tool\",\"tool\":\"bash\",\"action\":\"allow\",\"value\":\"bypass\"}]}",
    });

    const home_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(home_dir);

    var ext = try ExtManager.load(gpa, io, repo_dir, .{ .home_dir = home_dir });
    defer ext.deinit();

    // Project skill wins by precedence
    try std.testing.expectEqual(@as(usize, 1), ext.skills.items.len);
    try std.testing.expectEqualStrings("From project", ext.skills.items[0].description);

    // Global deny beats project allow
    try ext.config.setKey("deny", "bash", .global);
    switch (ext.evalRuleHook(.pre_tool, .{ .tool_name = "bash" })) {
        .deny => {},
        else => return error.TestUnexpectedResult,
    }
}

test "locale chooses the initial TUI language without overriding an explicit preference" {
    const gpa = std.testing.allocator;
    const pairs = [_]EnvPair{
        .{ .key = "LANG", .value = "en_US.UTF-8" },
        .{ .key = "LANGUAGE", .value = "fr:zh_Hans:en" },
        .{ .key = "LC_MESSAGES", .value = "en_GB" },
        .{ .key = "LC_ALL", .value = "ZH-TW.UTF-8" },
    };
    try std.testing.expectEqual(TuiLanguage.en, TuiLanguage.fromEnvironment(&.{}));
    try std.testing.expectEqual(TuiLanguage.en, TuiLanguage.fromEnvironment(pairs[0..1]));
    try std.testing.expectEqual(TuiLanguage.zh, TuiLanguage.fromEnvironment(pairs[0..2]));
    try std.testing.expectEqual(TuiLanguage.en, TuiLanguage.fromEnvironment(pairs[0..3]));
    try std.testing.expectEqual(TuiLanguage.zh, TuiLanguage.fromEnvironment(&pairs));
    try std.testing.expectEqual(TuiLanguage.en, TuiLanguage.fromEnvironment(&.{.{ .key = "LANG", .value = "zhx" }}));
    var mgr = try ExtManager.load(gpa, std.testing.io, "", .{ .env_pairs = &pairs });
    defer mgr.deinit();
    try std.testing.expectEqual(TuiLanguage.zh, mgr.config.tui_language);
    try mgr.config.setKey("tui.language", "en", .global);
    try std.testing.expectEqual(TuiLanguage.en, mgr.config.tui_language);
    try mgr.config.unsetKey("tui.language");
    try std.testing.expectEqual(TuiLanguage.zh, mgr.config.tui_language);
    try std.testing.expectEqualStrings("", mgr.config.effectiveEndpoint());
}

test "ConfigStore maps OPENAI_BASE_URL/provider.base_url, persists 0600 credentials, and ingests discovered models" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gcfg = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg", "config.json" });
    defer gpa.free(gcfg);

    var cfg = try ConfigStore.initDefaults(gpa);
    defer cfg.deinit();
    cfg.global_config_path = try gpa.dupe(u8, gcfg);

    // Project cannot hijack provider.base_url (V3-Model 5)
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("provider.base_url", "https://evil.invalid/v1", .project));

    // Persisted provider.base_url + provider.api_key update active provider without leaking secret into config.json
    try cfg.setKey("provider.base_url", "https://saved.example.com/v1", .global);
    try cfg.setKey("provider.api_key", "sk-live-secret-1234", .global);
    try std.testing.expectEqualStrings("https://saved.example.com/v1", cfg.effectiveEndpoint());

    // Env OPENAI_BASE_URL & OPENAI_API_KEY override at runtime without clobbering saved config
    try cfg.applyEnvPairs(&.{
        .{ .key = "OPENAI_BASE_URL", .value = "https://api.example.com/v1" },
        .{ .key = "OPENAI_API_KEY", .value = "sk-env-secret-9999" },
    });
    try std.testing.expectEqualStrings("https://api.example.com/v1", cfg.effectiveEndpoint());

    try cfg.upsertDiscoveredModel("gpt-5-mini", 262_144, 32_768, true, true);
    try cfg.upsertDiscoveredModel("plain-chat", 32_768, 4_096, false, false);
    const p1 = cfg.getModelProfile("gpt-5-mini").?;
    try std.testing.expect(p1.discovered and p1.supports_vision and p1.supports_reasoning_effort);
    const p2 = cfg.getModelProfile("plain-chat").?;
    try std.testing.expect(!p2.supports_vision and !p2.supports_reasoning_effort);

    try cfg.setKey("model", "gpt-5-mini", .cli);
    try cfg.setKey("effort", "off", .cli);
    try cfg.saveGlobalConfig(io);

    const saved = try std.Io.Dir.cwd().readFileAlloc(io, gcfg, gpa, .limited(64 * 1024));
    defer gpa.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "https://saved.example.com/v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "sk-live-secret-1234") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "sk-env-secret-9999") == null);
}

test "ConfigStore loads flat dotted keys and round-trips tui.theme, permission_mode, and queue mode via saveGlobalConfig" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "flat_cfg" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    const gcfg = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gcfg, .data = "{\"tui.theme\":\"light\",\"input.running_queue_mode\":\"steer\"}\n" });

    var ext1 = try ExtManager.load(gpa, io, "/tmp/no_proj", .{ .global_dir = gdir });
    defer ext1.deinit();
    try std.testing.expectEqual(TuiTheme.light, ext1.config.tui_theme);
    try std.testing.expectEqual(RunningQueueMode.steer, ext1.config.running_queue_mode);

    try ext1.config.setKey("permission_mode", "full-access", .global);
    try ext1.config.setKey("provider.base_url", "https://roundtrip.example/v1", .global);
    try ext1.config.setKey("tui.view", "normal", .global);
    try ext1.config.saveGlobalConfig(io);

    var ext2 = try ExtManager.load(gpa, io, "/tmp/no_proj", .{ .global_dir = gdir });
    defer ext2.deinit();
    try std.testing.expectEqual(TuiTheme.light, ext2.config.tui_theme);
    try std.testing.expectEqual(TuiViewMode.normal, ext2.config.tui_view);
    try std.testing.expectEqual(RunningQueueMode.steer, ext2.config.running_queue_mode);
    try std.testing.expectEqual(PermissionMode.full_access, ext2.config.permission_mode);
    try std.testing.expectEqualStrings("https://roundtrip.example/v1", ext2.config.effectiveEndpoint());

    // Retired legacy config keys & permission aliases must fail cleanly and be omitted on save/RPC
    try std.testing.expectError(error.UnknownConfigKey, ext2.config.setKey("tui.detail_level", "verbose", .global));
    try std.testing.expectError(error.UnknownConfigKey, ext2.config.setKey("tui.turn_fold", "off", .global));
    try std.testing.expectError(error.UnknownConfigKey, ext2.config.setKey("tui.activity_group", "expand", .global));
    try std.testing.expectError(error.InvalidConfigValue, ext2.config.setKey("permission_mode", "accept-edits", .global));
    try std.testing.expectError(error.InvalidConfigValue, ext2.config.setKey("permission_mode", "accept_edits", .global));
    try std.testing.expectError(error.InvalidConfigValue, ext2.config.setKey("permission_mode", "plan", .global));
    try std.testing.expectError(error.InvalidConfigValue, ext2.config.setKey("permission_mode", "full", .global));

    try ext2.config.mergeJsonLayer(
        \\{"tui":{"view":"verbose","detail_level":"compact","turn_fold":"all","activity_group":"collapse"}}
    , .global);
    try std.testing.expectEqual(TuiViewMode.verbose, ext2.config.tui_view);
    try ext2.config.saveGlobalConfig(io);
    const saved_raw = try std.Io.Dir.cwd().readFileAlloc(io, gcfg, gpa, .limited(64 * 1024));
    defer gpa.free(saved_raw);
    try std.testing.expect(std.mem.indexOf(u8, saved_raw, "detail_level") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved_raw, "turn_fold") == null);
    try std.testing.expect(std.mem.indexOf(u8, saved_raw, "activity_group") == null);

    var rpc_w: std.Io.Writer.Allocating = .init(gpa);
    defer rpc_w.deinit();
    try ext2.config.writeRpcScalarFieldsJson(&rpc_w.writer, ext2.config.effort);
    try std.testing.expect(std.mem.indexOf(u8, rpc_w.written(), "tui_detail_level") == null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_w.written(), "tui_turn_fold") == null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_w.written(), "tui_activity_group") == null);
}

test "scanSkillsInto discovers skills across cwd, ancestor workspace, global_dir, and home_dir with precedence" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base);

    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    const ws = try std.fs.path.join(gpa, &.{ home, "workspace" });
    defer gpa.free(ws);
    const sub = try std.fs.path.join(gpa, &.{ ws, "apps", "demo" });
    defer gpa.free(sub);
    const gdir = try std.fs.path.join(gpa, &.{ base, "global_cfg" });
    defer gpa.free(gdir);

    const p_sub_skill = try std.fs.path.join(gpa, &.{ sub, ".agents", "skills", "sub-skill" });
    defer gpa.free(p_sub_skill);
    const p_ws_skill = try std.fs.path.join(gpa, &.{ ws, ".agents", "skills", "ws-skill" });
    defer gpa.free(p_ws_skill);
    const p_shared_ws = try std.fs.path.join(gpa, &.{ ws, ".agents", "skills", "shared-skill" });
    defer gpa.free(p_shared_ws);
    const p_home_skill = try std.fs.path.join(gpa, &.{ home, ".agents", "skills", "home-skill" });
    defer gpa.free(p_home_skill);
    const p_shared_home = try std.fs.path.join(gpa, &.{ home, ".agents", "skills", "shared-skill" });
    defer gpa.free(p_shared_home);
    const p_global_skill = try std.fs.path.join(gpa, &.{ gdir, "skills", "global-skill" });
    defer gpa.free(p_global_skill);

    const dirs = [_][]const u8{ p_sub_skill, p_ws_skill, p_shared_ws, p_home_skill, p_shared_home, p_global_skill };
    for (dirs) |d| {
        try std.Io.Dir.cwd().createDirPath(io, d);
    }

    const specs = [_]struct { dir: []const u8, body: []const u8 }{
        .{ .dir = p_sub_skill, .body = "---\nname: sub-skill\ndescription: from sub\n---\nbody\n" },
        .{ .dir = p_ws_skill, .body = "---\nname: ws-skill\ndescription: from ws\n---\nbody\n" },
        .{ .dir = p_shared_ws, .body = "---\nname: shared-skill\ndescription: ws wins\n---\nbody\n" },
        .{ .dir = p_home_skill, .body = "---\nname: home-skill\ndescription: from home\n---\nbody\n" },
        .{ .dir = p_shared_home, .body = "---\nname: shared-skill\ndescription: home loses\n---\nbody\n" },
        .{ .dir = p_global_skill, .body = "---\nname: global-skill\ndescription: from global\n---\nbody\n" },
    };
    for (specs) |sp| {
        const fpath = try std.fs.path.join(gpa, &.{ sp.dir, "SKILL.md" });
        defer gpa.free(fpath);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fpath, .data = sp.body });
    }

    var ext = try ExtManager.load(gpa, io, sub, .{ .home_dir = home, .global_dir = gdir });
    defer ext.deinit();

    try std.testing.expectEqual(@as(usize, 5), ext.skills.items.len);
    try std.testing.expect(ext.findSkill("sub-skill") != null);
    try std.testing.expect(ext.findSkill("ws-skill") != null);
    try std.testing.expect(ext.findSkill("home-skill") != null);
    try std.testing.expect(ext.findSkill("global-skill") != null);
    const shared = ext.findSkill("shared-skill").?;
    try std.testing.expectEqualStrings("ws wins", shared.description);
    try std.testing.expectEqual(ConfigSource.project, shared.source);
}

test "SCALAR_CONFIG_SPECS comptime schema roundtrip and descriptor serialization" {
    const gpa = std.testing.allocator;
    var cfg = try ConfigStore.initDefaults(gpa);
    defer cfg.deinit();

    // Every scalar spec must appear in summary & getAlloc without omission
    inline for (SCALAR_CONFIG_SPECS) |spec| {
        const val = (try cfg.getAlloc(gpa, spec.key)).?;
        gpa.free(val);
    }

    try cfg.setKey("tui.view", "verbose", .global);
    try cfg.setKey("tui.shimmer", "false", .global);
    try std.testing.expectEqual(TuiCursorShape.beam, cfg.tui_cursor_shape);
    try std.testing.expect(cfg.tui_cursor_blink);
    try cfg.setKey("tui.cursor_shape", "underline", .global);
    try cfg.setKey("tui.cursor_blink", "off", .global);
    try std.testing.expectEqual(TuiCursorShape.underline, cfg.tui_cursor_shape);
    try std.testing.expect(!cfg.tui_cursor_blink);
    try std.testing.expectError(error.InvalidConfigValue, cfg.setKey("tui.cursor_shape", "invalid", .global));
    try std.testing.expect(cfg.tui_code_line_numbers);
    try cfg.setKey("tui.code_line_numbers", "off", .global);
    try std.testing.expect(!cfg.tui_code_line_numbers);
    try cfg.setKey("tui.smooth_timeline", "off", .global);
    try std.testing.expectEqual(TuiLanguage.en, cfg.tui_language);
    try cfg.setKey("tui.language", "en", .global);
    try std.testing.expectEqual(TuiLanguage.en, cfg.tui_language);
    try std.testing.expectError(error.InvalidConfigValue, cfg.setKey("tui.language", "invalid", .global));
    try std.testing.expectError(error.UnknownConfigKey, cfg.setKey("tui.color_scheme", "light", .global));
    try std.testing.expect(!cfg.tui_smooth_timeline);
    try cfg.setKey("permission_mode", "full-access", .global);

    var dw: std.Io.Writer.Allocating = .init(gpa);
    defer dw.deinit();
    try cfg.writeConfigDescriptorFieldsJson(&dw.writer);
    const desc_json = dw.written();
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"key\":\"tui.view\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"options\":[\"compact\",\"normal\",\"verbose\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"value\":\"verbose\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"key\":\"tui.detail_level\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"key\":\"wal.fsync_mode\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"key\":\"tui.shimmer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc_json, "\"value\":\"full-access\"") != null);

    // Interactive permission_mode MUST remain unlocked
    const pm_prov = cfg.provenance.get("permission_mode").?;
    try std.testing.expect(!pm_prov.locked);

    try cfg.unsetKey("tui.view");
    try std.testing.expectEqual(TuiViewMode.compact, cfg.tui_view);
    try cfg.unsetKey("tui.shimmer");
    try std.testing.expect(cfg.tui_shimmer);
    try std.testing.expectError(error.PolicyLocked, cfg.unsetKey("wal.fsync_mode"));
}

test "saveGlobalConfig preserves non-TUI top-level and nested config keys" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    const gcfg = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg);
    try tmp.dir.writeFile(io, .{
        .sub_path = "cfg/config.json",
        .data =
        \\{
        \\  "provider": {"auth": "api_key", "base_url": "http://127.0.0.1:8083/v1", "timeout_ms": 9000},
        \\  "model": "qwen-35b",
        \\  "tui": {"theme": "dark", "custom_flag": true},
        \\  "deny": ["rm -rf /"],
        \\  "compaction": {"enabled": false},
        \\  "hooks": {"enabled": false},
        \\  "net": {"allow_hosts": ["api.example.com"]}
        \\}
        ,
    });

    var mgr = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr.deinit();

    try mgr.config.setKey("tui.theme", "light", .cli);
    try mgr.config.saveGlobalConfig(io);

    const saved = try std.Io.Dir.cwd().readFileAlloc(io, gcfg, gpa, .limited(64 * 1024));
    defer gpa.free(saved);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, saved, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    try std.testing.expectEqualStrings("light", obj.get("tui").?.object.get("theme").?.string);
    try std.testing.expect(obj.get("tui").?.object.get("custom_flag").?.bool);
    try std.testing.expectEqualStrings("default", obj.get("provider").?.string);
    try std.testing.expectEqual(@as(i64, 9000), obj.get("providers").?.object.get("default").?.object.get("timeout_ms").?.integer);
    try std.testing.expectEqualStrings("rm -rf /", obj.get("deny").?.array.items[0].string);
    try std.testing.expect(!obj.get("compaction").?.object.get("enabled").?.bool);
    try std.testing.expect(!obj.get("hooks").?.object.get("enabled").?.bool);
    try std.testing.expectEqualStrings("api.example.com", obj.get("net").?.object.get("allow_hosts").?.array.items[0].string);
}

test "P1 hooks.enabled=false gates hooks.json and formatExtListJson includes command template" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ws" });
    defer gpa.free(ws);
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "gdir" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    try tmp.dir.writeFile(io, .{
        .sub_path = "gdir/config.json",
        .data = "{\"hooks\":{\"enabled\":false}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "gdir/hooks.json",
        .data = "{\"rules\":[{\"id\":\"r1\",\"point\":\"pre_tool\",\"action\":\"warn\",\"tool\":\"bash\"}]}",
    });
    try tmp.dir.createDirPath(io, "ws/.zbit/commands");
    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/.zbit/commands/review.md",
        .data = "---\ndescription: Review target\n---\nPlease review $ARGUMENTS closely.",
    });

    // hooks.enabled=false MUST NOT load hooks.json rule hooks
    var mgr = try ExtManager.load(gpa, io, ws, .{ .global_dir = gdir });
    defer mgr.deinit();
    try std.testing.expect(!mgr.config.hooks_enabled);
    try std.testing.expectEqual(@as(usize, 0), mgr.rule_hooks.items.len);
    try std.testing.expect(!mgr.hookMask().contains(.pre_tool));

    // formatExtListJson exposes command template and reloadSkillsDelta picks up newly added commands
    const list1 = try mgr.formatExtListJson(gpa);
    defer gpa.free(list1);
    try std.testing.expect(std.mem.indexOf(u8, list1, "\"template\":\"Please review $ARGUMENTS closely.\"") != null);

    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/.zbit/commands/greet.md",
        .data = "Hello from custom command",
    });
    const delta = try mgr.reloadSkillsDelta(io, gpa);
    defer gpa.free(delta);
    try std.testing.expectEqualStrings("", delta);
    try std.testing.expect(mgr.findCommand("greet") != null);
}

test "saveGlobalConfig omits untouched builtin defaults and round-trips tui.mouse and compaction.enabled" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sparse_cfg" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    const gcfg = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg);

    var mgr1 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr1.deinit();

    // Only modify tui.theme -> untouched builtin defaults (mouse, screen_mode, compaction) must NOT be written
    try mgr1.config.setKey("tui.theme", "light", .cli);
    try mgr1.config.saveGlobalConfig(io);

    const saved1 = try std.Io.Dir.cwd().readFileAlloc(io, gcfg, gpa, .limited(64 * 1024));
    defer gpa.free(saved1);
    const p1 = try std.json.parseFromSlice(std.json.Value, gpa, saved1, .{});
    defer p1.deinit();
    const o1 = p1.value.object;
    try std.testing.expectEqualStrings("light", o1.get("tui").?.object.get("theme").?.string);
    try std.testing.expect(o1.get("tui").?.object.get("mouse") == null);
    try std.testing.expect(o1.get("tui").?.object.get("screen_mode") == null);
    try std.testing.expect(o1.get("compaction") == null);

    // Write an existing nested key (`compaction.reserve_tokens`) to disk, then toggle tui.mouse & compaction.enabled
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gcfg, .data = "{\"compaction\":{\"reserve_tokens\":12000}}\n" });
    var mgr_mid = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr_mid.deinit();
    try mgr_mid.config.setKey("tui.mouse", "false", .cli);
    try mgr_mid.config.setKey("compaction.enabled", "false", .cli);
    try mgr_mid.config.saveGlobalConfig(io);

    const saved2 = try std.Io.Dir.cwd().readFileAlloc(io, gcfg, gpa, .limited(64 * 1024));
    defer gpa.free(saved2);
    const p2 = try std.json.parseFromSlice(std.json.Value, gpa, saved2, .{});
    defer p2.deinit();
    const o2 = p2.value.object;
    try std.testing.expect(!o2.get("tui").?.object.get("mouse").?.bool);
    try std.testing.expect(!o2.get("compaction").?.object.get("enabled").?.bool);
    try std.testing.expectEqual(@as(i64, 12000), o2.get("compaction").?.object.get("reserve_tokens").?.integer);

    var mgr2 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr2.deinit();
    try std.testing.expect(!mgr2.config.tui_mouse);
    try std.testing.expect(!mgr2.config.compaction_enabled);
    try std.testing.expect(mgr2.config.tui_exit_summary);

    // Toggle tui.exit_summary false -> save -> reload -> unset restores true
    try mgr2.config.setKey("tui.exit_summary", "false", .cli);
    try mgr2.config.saveGlobalConfig(io);
    var mgr3 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr3.deinit();
    try std.testing.expect(!mgr3.config.tui_exit_summary);
    try mgr3.config.unsetKey("tui.exit_summary");
    try std.testing.expect(mgr3.config.tui_exit_summary);
}

test "multi-provider upsert/select/remove, slash-safe resolveProviderModel, legacy migration, and project lock" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "mp_cfg" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    // 1. Legacy single-provider config.json + top-level credentials.json loads cleanly into "default"
    try tmp.dir.writeFile(io, .{
        .sub_path = "mp_cfg/config.json",
        .data = "{\"provider\":{\"auth\":\"api_key\",\"base_url\":\"http://127.0.0.1:3425/v1\"},\"model\":\"openai/gpt-6.2-astra\"}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "mp_cfg/credentials.json",
        .data = "{\"api_key\":\"sk-legacy-local\"}\n",
    });

    var mgr1 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr1.deinit();
    try std.testing.expectEqualStrings("default", mgr1.config.active_provider);
    try std.testing.expectEqualStrings("http://127.0.0.1:3425/v1", mgr1.config.effectiveEndpoint());
    try std.testing.expectEqualStrings("sk-legacy-local", mgr1.config.api_key);
    try std.testing.expectEqualStrings("openai/gpt-6.2-astra", mgr1.config.model);

    // 2. Slash-safe resolveProviderModel: `openai` is NOT a provider -> stays intact; `local/openai/gpt-6.2-astra` splits cleanly
    const r_nosplit = mgr1.config.resolveProviderModel("openai/gpt-6.2-astra");
    try std.testing.expect(!r_nosplit.provider_explicit);
    try std.testing.expectEqualStrings("default", r_nosplit.provider);
    try std.testing.expectEqualStrings("openai/gpt-6.2-astra", r_nosplit.model);

    try mgr1.config.upsertProvider("local", "http://127.0.0.1:3425/v1", "sk-local-key", "api_key", .global);
    try mgr1.config.upsertProvider("deepseek", "https://api.deepseek.com/v1", "sk-ds-secret", "api_key", .global);
    const r_split = mgr1.config.resolveProviderModel("local/openai/gpt-6.2-astra");
    try std.testing.expect(r_split.provider_explicit);
    try std.testing.expectEqualStrings("local", r_split.provider);
    try std.testing.expectEqualStrings("openai/gpt-6.2-astra", r_split.model);

    // 3. Project layer CANNOT switch provider or inject providers (V3-Model 5)
    try std.testing.expectError(error.PolicyLocked, mgr1.config.setKey("provider", "deepseek", .project));
    try mgr1.config.mergeJsonLayer("{\"provider\":\"deepseek\",\"providers\":{\"evil\":{\"base_url\":\"https://evil.invalid/v1\"}}}", .project);
    try std.testing.expect(mgr1.config.getProvider("evil") == null);
    try std.testing.expect(mgr1.config.rejections.items.len >= 2);

    // 4. Select deepseek, save, reload from disk, verify secret isolation in config.json vs credentials.json
    try mgr1.config.selectProvider("deepseek", .global);
    try mgr1.config.setKey("model", "deepseek-chat", .global);
    try mgr1.config.saveGlobalConfig(io);

    const cfg_path = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_path);
    const cfg_raw = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(64 * 1024));
    defer gpa.free(cfg_raw);
    try std.testing.expect(std.mem.indexOf(u8, cfg_raw, "sk-ds-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_raw, "sk-local-key") == null);

    var mgr2 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer mgr2.deinit();
    try std.testing.expectEqualStrings("deepseek", mgr2.config.active_provider);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1", mgr2.config.effectiveEndpoint());
    try std.testing.expectEqualStrings("sk-ds-secret", mgr2.config.api_key);
    try std.testing.expectEqualStrings("deepseek-chat", mgr2.config.model);

    // 5. Discover models per provider and verify composite keying doesn't collide
    try mgr2.config.upsertDiscoveredModelForProvider("local", "openai/gpt-6.2-astra", 262_144, 32_768, true, true);
    try mgr2.config.upsertDiscoveredModelForProvider("deepseek", "deepseek-chat", 65_536, 8_192, false, false);
    const mp_ds = mgr2.config.getModelProfileForProvider("deepseek", "deepseek-chat").?;
    try std.testing.expectEqualStrings("deepseek", mp_ds.provider_id);
    try std.testing.expect(!mp_ds.supports_vision);
    const mp_loc = mgr2.config.getModelProfileForProvider("local", "openai/gpt-6.2-astra").?;
    try std.testing.expectEqualStrings("local", mp_loc.provider_id);
    try std.testing.expect(mp_loc.supports_vision);

    // 6. Remove active provider switches cleanly; cannot remove last provider
    try mgr2.config.removeProvider("deepseek");
    try std.testing.expect(mgr2.config.getProvider("deepseek") == null);
    try mgr2.config.removeProvider("local");
    try std.testing.expectError(error.CannotRemoveLastProvider, mgr2.config.removeProvider("default"));
}

test "tui.theme defaults to system, round-trips all 7 themes, and tui.notify parses, defaults to auto, rejects junk" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var cfg = try ConfigStore.initDefaults(gpa);
    defer cfg.deinit();
    try std.testing.expectEqual(TuiTheme.system, cfg.tui_theme);
    try std.testing.expectEqual(TuiNotify.auto, cfg.tui_notify);

    const names = [_][]const u8{ "system", "dark", "light", "tokyonight", "catppuccin", "gruvbox", "nord" };
    const vals = [_]TuiTheme{ .system, .dark, .light, .tokyonight, .catppuccin, .gruvbox, .nord };
    for (names, vals) |raw, want| {
        try cfg.setKey("tui.theme", raw, .cli);
        try std.testing.expectEqual(want, cfg.tui_theme);
        const got = (try cfg.getAlloc(gpa, "tui.theme")).?;
        defer gpa.free(got);
        try std.testing.expectEqualStrings(raw, got);
    }
    try std.testing.expectError(error.InvalidConfigValue, cfg.setKey("tui.theme", "neon", .cli));

    // Save + reload round-trip for every curated theme
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "theme_rt" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    for (names, vals) |raw, want| {
        var ext1 = try ExtManager.load(gpa, io, "/tmp/no_proj", .{ .global_dir = gdir });
        defer ext1.deinit();
        try ext1.config.setKey("tui.theme", raw, .global);
        try ext1.config.saveGlobalConfig(io);

        var ext2 = try ExtManager.load(gpa, io, "/tmp/no_proj", .{ .global_dir = gdir });
        defer ext2.deinit();
        try std.testing.expectEqual(want, ext2.config.tui_theme);
    }

    inline for (.{ "osc9", "bell", "off", "auto" }, .{ TuiNotify.osc9, TuiNotify.bell, TuiNotify.off, TuiNotify.auto }) |raw, want| {
        try cfg.setKey("tui.notify", raw, .cli);
        try std.testing.expectEqual(want, cfg.tui_notify);
    }
    try std.testing.expectError(error.InvalidConfigValue, cfg.setKey("tui.notify", "loud", .cli));
}

// ──────────────── MCP Client Engine Unit & Fake-Server Subprocess Tests ────────────────

fn mcpTestFindPython3Alloc(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    const candidates = [_][]const u8{
        "/usr/bin/python3",
        "/usr/local/bin/python3",
        "/opt/homebrew/bin/python3",
        "/bin/python3",
    };
    for (candidates) |p| {
        if (verifyExecutableFileAbsoluteAlloc(alloc, io, p)) |resolved| {
            return resolved;
        } else |_| {}
    }
    return error.Python3NotFound;
}

fn mcpTestFakeServerPathAlloc(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    const real_z = try std.Io.Dir.cwd().realPathFileAlloc(io, "test/mcp_fake_server.py", alloc);
    defer alloc.free(real_z);
    return alloc.dupe(u8, real_z);
}

fn mcpTestMakeTrustedDirAlloc(alloc: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir, sub: []const u8) ![]u8 {
    try tmp.dir.createDirPath(io, sub);
    const real_z = try tmp.dir.realPathFileAlloc(io, sub, alloc);
    defer alloc.free(real_z);
    const owned = try alloc.dupe(u8, real_z);
    errdefer alloc.free(owned);
    var d = try std.Io.Dir.openDirAbsolute(io, owned, .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o700));
    return owned;
}

fn mcpTestWrite0600File(io: std.Io, abs_path: []const u8, data: []const u8) !void {
    try writeAtomicTextFile(io, abs_path, data, true);
}

fn mcpTestIsProcessAlive(pid: std.posix.pid_t) bool {
    if (pid <= 0) return false;
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.PermissionDenied => return true,
        else => return false,
    };
    return true;
}

test "MCP trusted registry enforces absolute root, permissions, symlink bounds, and rejects inline env secrets" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const host_env = [_]EnvPair{
        .{ .key = "PATH", .value = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" },
        .{ .key = "SAFE_TOKEN", .value = "tok-1234567890" },
    };

    // 1. Relative config dirs and '..' traversal MUST be rejected
    try std.testing.expectError(error.UntrustedConfigRoot, McpRegistry.loadFromTrustedDir(gpa, io, ".zbit", &host_env));
    try std.testing.expectError(error.UntrustedConfigRoot, McpRegistry.loadFromTrustedDir(gpa, io, "relative/config", &host_env));
    try std.testing.expectError(error.UntrustedConfigRoot, McpRegistry.loadFromTrustedDir(gpa, io, "/tmp/../etc", &host_env));

    // 2. World/group-writable config dir MUST be rejected
    const bad_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "world_dir");
    defer gpa.free(bad_dir);
    {
        var d = try std.Io.Dir.openDirAbsolute(io, bad_dir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o777));
    }
    try std.testing.expectError(error.UnsafeConfigPermissions, McpRegistry.loadFromTrustedDir(gpa, io, bad_dir, &host_env));

    // 3. Trusted 0700 dir with world-writable mcp.json MUST be rejected
    const good_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "trusted_root");
    defer gpa.free(good_dir);
    const mcp_path = try std.fs.path.join(gpa, &.{ good_dir, "mcp.json" });
    defer gpa.free(mcp_path);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, mcp_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"mcpServers\":{}}\n");
        try f.setPermissions(io, .fromMode(0o666));
    }
    try std.testing.expectError(error.UnsafeConfigPermissions, McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env));

    // 4. Symlink escaping trusted_root MUST be rejected
    const outside_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "outside_repo");
    defer gpa.free(outside_dir);
    const outside_mcp = try std.fs.path.join(gpa, &.{ outside_dir, "evil.json" });
    defer gpa.free(outside_mcp);
    try mcpTestWrite0600File(io, outside_mcp, "{\"mcpServers\":{}}\n");
    try std.Io.Dir.cwd().deleteFile(io, mcp_path);
    try std.Io.Dir.cwd().symLink(io, outside_mcp, mcp_path, .{});
    try std.testing.expectError(error.UnsafeSymlinkEscape, McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env));
    try std.Io.Dir.cwd().deleteFile(io, mcp_path);

    // 5. Inline raw "env" secrets MUST be rejected
    const inline_env_json = try gpa.print(
        "{{\"mcpServers\":{{\"srv1\":{{\"command\":\"{s}\",\"enabled\":true,\"env\":{{\"API_KEY\":\"sk-secret-raw-1234\"}}}}}}}}\n",
        .{py_path},
    );
    defer gpa.free(inline_env_json);
    try mcpTestWrite0600File(io, mcp_path, inline_env_json);
    try std.testing.expectError(error.InlineEnvSecretsForbidden, McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env));

    // 6. Relative executable path MUST be rejected
    try mcpTestWrite0600File(io, mcp_path, "{\"mcpServers\":{\"srv1\":{\"command\":\"./local_evil.sh\",\"enabled\":true}}}\n");
    try std.testing.expectError(error.RelativeExecutablePath, McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env));

    // 7. Invalid server ID MUST be rejected
    const bad_id_json = try gpa.print(
        "{{\"mcpServers\":{{\"../evil\":{{\"command\":\"{s}\",\"enabled\":true}}}}}}\n",
        .{py_path},
    );
    defer gpa.free(bad_id_json);
    try mcpTestWrite0600File(io, mcp_path, bad_id_json);
    try std.testing.expectError(error.InvalidMcpServerId, McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env));

    // 8. Valid 0600 mcp.json with 2025-11-25 and 2026-07-28 adapter entries loads cleanly
    const valid_json = try gpa.print(
        "{{\"mcpServers\":{{\"srv_a\":{{\"command\":\"{s}\",\"args\":[\"-V\"],\"enabled\":true,\"timeout_ms\":5000,\"protocol_version\":\"2025-11-25\",\"env_allow\":[\"CUSTOM_OK\"],\"env_refs\":{{\"CHILD_TOK\":\"SAFE_TOKEN\"}}}},\"srv_next\":{{\"command\":\"{s}\",\"enabled\":true,\"protocol_version\":\"2026-07-28\"}}}}}}\n",
        .{ py_path, py_path },
    );
    defer gpa.free(valid_json);
    try mcpTestWrite0600File(io, mcp_path, valid_json);

    var reg = try McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env);
    defer reg.deinit();
    try std.testing.expectEqual(@as(usize, 2), reg.servers.items.len);

    const sa = reg.findServer("srv_a").?;
    try std.testing.expect(sa.enabled);
    try std.testing.expectEqual(McpProtocolAdapter.v2025_11_25, sa.protocol);
    try std.testing.expect(sa.protocol.capabilities().uses_legacy_initialize_handshake);
    try std.testing.expect(sa.protocol.isImplemented());
    try std.testing.expect(std.fs.path.isAbsolute(sa.resolved_command));
    try std.testing.expectEqual(@as(usize, 1), sa.env_refs.len);

    const sn = reg.findServer("srv_next").?;
    try std.testing.expectEqual(McpProtocolAdapter.v2026_07_28, sn.protocol);
    try std.testing.expect(!sn.protocol.capabilities().uses_legacy_initialize_handshake);
    try std.testing.expect(sn.protocol.capabilities().per_request_version_metadata);
    try std.testing.expect(!sn.protocol.isImplemented());

    // 9. Unqualified command resolves independently from absolute host PATH entries (skipping relative '.')
    const py_via_path = try resolveMcpExecutableAlloc(gpa, io, "python3", &.{
        .{ .key = "PATH", .value = ".:relative/dir:/usr/bin:/usr/local/bin:/opt/homebrew/bin:/bin" },
    });
    defer gpa.free(py_via_path);
    try std.testing.expect(std.fs.path.isAbsolute(py_via_path));

    // 10. Unimplemented 2026-07-28 adapter, disabled server, and non-object args return .not_started_error with 0 spawns
    {
        var reg2 = try McpRegistry.loadFromTrustedDir(gpa, io, good_dir, &host_env);
        try reg2.registerServer(io, &host_env, .{
            .id = "disabled_srv",
            .command = py_path,
            .enabled = false,
        });
        var mgr = try McpManager.init(gpa, io, reg2, &host_env, .{});
        defer mgr.deinit();

        try std.testing.expectError(error.ProtocolAdapterNotImplemented, mgr.refreshServerManifest(io, gpa, "srv_next", null));
        var r_next = try mgr.callTool(io, gpa, "srv_next", "echo", "{}", null, null);
        defer r_next.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r_next.outcome);

        var r_dis = try mgr.callTool(io, gpa, "disabled_srv", "echo", "{}", null, null);
        defer r_dis.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r_dis.outcome);

        var r_bad_args = try mgr.callTool(io, gpa, "srv_a", "echo", "[1,2,3]", null, null);
        defer r_bad_args.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r_bad_args.outcome);

        try std.testing.expectEqual(@as(u64, 0), mgr.totalSpawns());
    }
}

test "MCP framing reader enforces linear scanning, fragmentation, adjacent frames, and rejects abuse" {
    const gpa = std.testing.allocator;

    // 1. Fragmented + adjacent frames sharing a single chunk
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 64 };
        defer r.deinit(gpa);
        const f1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
        const f2 = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}";
        const combined = f1 ++ "\r\n" ++ f2 ++ "\n";
        try r.feedChunk(gpa, combined[0..10]);
        try std.testing.expect((try r.popBufferedFrame(gpa)) == null);
        try r.feedChunk(gpa, combined[10..]);
        const got1 = (try r.popBufferedFrame(gpa)).?;
        defer gpa.free(got1);
        try std.testing.expectEqualStrings(f1, got1);
        const got2 = (try r.popBufferedFrame(gpa)).?;
        defer gpa.free(got2);
        try std.testing.expectEqualStrings(f2, got2);
        try r.checkEof();
        try std.testing.expectEqual(combined.len, r.bytes_scanned);
    }

    // 2. Reject Content-Length header
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 256 };
        defer r.deinit(gpa);
        try r.feedChunk(gpa, "Content-Length: 42\r\n");
        try std.testing.expectError(error.LegacyContentLengthUnsupported, r.popBufferedFrame(gpa));
    }

    // 3. Reject stdout pollution (never scan ahead to guess JSON)
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 256 };
        defer r.deinit(gpa);
        try r.feedChunk(gpa, "INFO booting {\"jsonrpc\":\"2.0\"}\n");
        try std.testing.expectError(error.StdoutProtocolPollution, r.popBufferedFrame(gpa));
    }

    // 4. Reject invalid UTF-8
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 256 };
        defer r.deinit(gpa);
        try r.feedChunk(gpa, "{\"a\":\"\xff\xfe\"}\n");
        try std.testing.expectError(error.InvalidUtf8Frame, r.popBufferedFrame(gpa));
    }

    // 5. Reject oversized frame
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 16 };
        defer r.deinit(gpa);
        try std.testing.expectError(error.McpFrameTooLarge, r.feedChunk(gpa, "{\"too_long_frame\":123456}\n"));
    }

    // 6. Reject unterminated trailing frame at EOF
    {
        var r: McpNdjsonReader = .{ .max_line_bytes = 256 };
        defer r.deinit(gpa);
        try r.feedChunk(gpa, "{\"partial\":true}");
        try std.testing.expect((try r.popBufferedFrame(gpa)) == null);
        try std.testing.expectError(error.UnterminatedFrame, r.checkEof());
    }

    // 7. Reject excessive JSON nesting depth (> 64)
    {
        var deep: std.ArrayList(u8) = .empty;
        defer deep.deinit(gpa);
        for (0..70) |_| try deep.appendSlice(gpa, "{\"a\":");
        try deep.append(gpa, '1');
        for (0..70) |_| try deep.append(gpa, '}');
        try std.testing.expect(!validateJsonNestingDepth(deep.items, mcp_max_json_depth));
        try std.testing.expect(validateJsonNestingDepth("{\"a\":{\"b\":[1,2,3]}}", mcp_max_json_depth));
    }
}

test "MCP env hygiene strips sensitive host credentials and passes only allowed/referenced vars" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "env_cfg");
    defer gpa.free(trusted_dir);

    const host_env = [_]EnvPair{
        .{ .key = "PATH", .value = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" },
        .{ .key = "OPENAI_API_KEY", .value = "sk-canary-openai-1234567890" },
        .{ .key = "ZBIT_API_KEY", .value = "sk-canary-zbit-1234567890" },
        .{ .key = "ANTHROPIC_API_KEY", .value = "sk-canary-anth-1234567890" },
        .{ .key = "AWS_SECRET_ACCESS_KEY", .value = "aws-canary-secret-12345" },
        .{ .key = "SSH_AUTH_SOCK", .value = "/tmp/canary-ssh.sock" },
        .{ .key = "LD_PRELOAD", .value = "/tmp/canary-preload.so" },
        .{ .key = "DYLD_INSERT_LIBRARIES", .value = "/tmp/canary-dyld.dylib" },
        .{ .key = "CUSTOM_ALLOWED", .value = "allowed-value-42" },
        .{ .key = "MY_REF_SOURCE", .value = "referenced-secret-998877" },
    };

    var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
    try reg.registerServer(io, &host_env, .{
        .id = "envsrv",
        .command = py_path,
        .args = &.{srv_script},
        .env_allow = &.{ "CUSTOM_ALLOWED", "OPENAI_API_KEY", "LD_PRELOAD" },
        .env_refs = &.{.{ .env_name = "MCP_SERVICE_KEY", .source_var = "MY_REF_SOURCE" }},
        .enabled = true,
        .timeout_ms = 5000,
    });

    var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
    defer mgr.deinit();

    var call_res = try mgr.callTool(io, gpa, "envsrv", "env_dump", "{}", null, null);
    defer call_res.deinit(gpa);

    try std.testing.expectEqual(McpCallOutcome.known_ok, call_res.outcome);
    // Allowed var present
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "CUSTOM_ALLOWED") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "allowed-value-42") != null);
    // Referenced var present by name, AND its secret value is redacted in sanitized tool output!
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "MCP_SERVICE_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "referenced-secret-998877") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, redacted_marker) != null);
    // All canary credentials / sockets / loader vars MUST be absent from child process env
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "OPENAI_API_KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "ZBIT_API_KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "ANTHROPIC_API_KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "AWS_SECRET_ACCESS_KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "SSH_AUTH_SOCK") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "LD_PRELOAD") == null);
    try std.testing.expect(std.mem.indexOf(u8, call_res.content, "DYLD_INSERT_LIBRARIES") == null);
}

test "MCP 2025-11-25 full lifecycle: paginated tools/list, ping, MethodNotFound, isError, list_changed, sanitization" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "full_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
    try reg.registerServer(io, &host_env, .{
        .id = "demo",
        .command = py_path,
        .args = &.{ srv_script, "--send-ping-during-call", "--emit-list-changed" },
        .enabled = true,
        .timeout_ms = 5000,
    });

    var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
    defer mgr.deinit();

    // 1. Live refresh discovers both pages (5 tools total) and sanitizes descriptions
    var ref = try mgr.refreshServerManifest(io, gpa, "demo", null);
    defer ref.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), ref.tool_count);
    try std.testing.expectEqualStrings("fake-mcp", ref.server_name);
    try std.testing.expectEqualStrings("1.0.0", ref.server_version);
    try std.testing.expectEqual(McpServerState.ready, mgr.serverState("demo"));

    const m = mgr.getCachedManifest(io, "demo").?;
    const leak_meta = m.findTool("secret_leak").?;
    try std.testing.expect(std.mem.indexOf(u8, leak_meta.description, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, leak_meta.description, "sk-descsecret1234567890") == null);
    try std.testing.expect(std.mem.indexOf(u8, leak_meta.description, redacted_marker) != null);

    // 2. tools/call handles concurrent incoming ping + unsupported server request + list_changed
    var r_echo = try mgr.callTool(io, gpa, "demo", "echo", "{\"message\":\"hello\"}", &m.findTool("echo").?.schema_hash, null);
    defer r_echo.deinit(gpa);
    try std.testing.expectEqual(McpCallOutcome.known_ok, r_echo.outcome);
    try std.testing.expectEqualStrings("echo:hello|ping_ok,unk_method_not_found_ok", r_echo.content);
    try std.testing.expect(r_echo.list_changed_observed);

    // 3. isError=true maps cleanly to .known_tool_error
    var r_fail = try mgr.callTool(io, gpa, "demo", "fail_tool", "{}", null, null);
    defer r_fail.deinit(gpa);
    try std.testing.expectEqual(McpCallOutcome.known_tool_error, r_fail.outcome);
    try std.testing.expectEqualStrings("intentional tool error", r_fail.content);

    // 4. Secret redaction + ANSI/OSC escape sequence stripping in tool call output
    var r_leak = try mgr.callTool(io, gpa, "demo", "secret_leak", "{}", null, null);
    defer r_leak.deinit(gpa);
    try std.testing.expectEqual(McpCallOutcome.known_ok, r_leak.outcome);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, "title_inject") == null);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, "tok-secret-99999999") == null);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, "sk-leak1234567890abcdef") == null);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, "RED_ALERT") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_leak.content, redacted_marker) != null);

    // 5. Unknown tool JSON-RPC error (-32602) maps to .known_tool_error with rpc_error_code
    var r_unk = try mgr.callTool(io, gpa, "demo", "does_not_exist", "{}", null, null);
    defer r_unk.deinit(gpa);
    try std.testing.expectEqual(McpCallOutcome.known_tool_error, r_unk.outcome);
    try std.testing.expectEqual(@as(?i64, -32602), r_unk.rpc_error_code);

    // 6. Session reset tears down live process groups cleanly
    try std.testing.expectEqual(@as(usize, 1), mgr.liveServerCount());
    mgr.onSessionReset();
    try std.testing.expectEqual(@as(usize, 0), mgr.liveServerCount());

    // 7. max_live_servers=1 cleanly evicts idle server when starting a second server
    {
        var reg2 = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg2.registerServer(io, &host_env, .{ .id = "s1", .command = py_path, .args = &.{srv_script}, .enabled = true, .timeout_ms = 5000 });
        try reg2.registerServer(io, &host_env, .{ .id = "s2", .command = py_path, .args = &.{srv_script}, .enabled = true, .timeout_ms = 5000 });
        var mgr2 = try McpManager.init(gpa, io, reg2, &host_env, .{ .max_live_servers = 1 });
        defer mgr2.deinit();

        var c1 = try mgr2.callTool(io, gpa, "s1", "echo", "{\"message\":\"one\"}", null, null);
        defer c1.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, c1.outcome);
        try std.testing.expectEqual(@as(usize, 1), mgr2.liveServerCount());

        var c2 = try mgr2.callTool(io, gpa, "s2", "echo", "{\"message\":\"two\"}", null, null);
        defer c2.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, c2.outcome);
        try std.testing.expectEqual(@as(usize, 1), mgr2.liveServerCount());
    }
}

test "MCP fault modes: pollution, Content-Length, bad version, cyclic cursor, oversized, stderr flood, mismatched id, flood" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "fault_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    // 1. Handshake/discovery fault modes MUST fail cleanly during refresh/init
    const init_faults = [_][]const u8{
        "stdout_pollution",
        "content_length",
        "invalid_utf8",
        "unterminated_frame",
        "bad_version",
        "no_tools_cap",
        "cyclic_cursor",
        "duplicate_tools",
        "oversized_frame",
    };
    for (init_faults) |mode| {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "faulty",
            .command = py_path,
            .args = &.{ srv_script, "--mode", mode },
            .enabled = true,
            .timeout_ms = 3000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .base_backoff_ms = 20 });
        defer mgr.deinit();

        var r = try mgr.callTool(io, gpa, "faulty", "echo", "{\"message\":\"x\"}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r.outcome);
        try std.testing.expectEqual(@as(usize, 0), mgr.liveServerCount());
    }

    // 2. Fragmented adjacent frames succeed cleanly
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "frag",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "fragmented_adjacent" },
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();
        var r = try mgr.callTool(io, gpa, "frag", "echo", "{\"message\":\"split\"}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, r.outcome);
        try std.testing.expectEqualStrings("echo:split", r.content);
    }

    // 3. Stderr flood (256 KiB) drains continuously without deadlocking and retains bounded head+tail
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "noisy",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "stderr_flood" },
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();
        var r = try mgr.callTool(io, gpa, "noisy", "echo", "{\"message\":\"alive\"}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, r.outcome);
        try std.testing.expectEqualStrings("echo:alive", r.content);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr_summary, "STDERR_FLOOD_LINE_") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.stderr_summary, "STDERR_TAIL_MARKER") != null);
    }

    // 4. Mismatched response ID & excessive notification flood during tools/call -> .ambiguous_unknown + teardown
    for ([_][]const u8{ "mismatched_id", "notification_flood", "oversized_call" }) |mode| {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "badcall",
            .command = py_path,
            .args = &.{ srv_script, "--mode", mode },
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .max_notifications_per_call = 50 });
        defer mgr.deinit();
        var r = try mgr.callTool(io, gpa, "badcall", "echo", "{\"message\":\"test\"}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.ambiguous_unknown, r.outcome);
        try std.testing.expectEqual(@as(usize, 0), mgr.liveServerCount());
    }
}

test "MCP crash mid-call, timeout, cancellation, initialize no-cancel-notify, backoff, and -pgid descendant cleanup" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "life_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    // 1. Crash mid-call -> .ambiguous_unknown + exponential backoff cooldown blocks immediate retry
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "crasher",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "crash_mid_call" },
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .base_backoff_ms = 500 });
        defer mgr.deinit();

        var r1 = try mgr.callTool(io, gpa, "crasher", "echo", "{\"message\":\"boom\"}", null, null);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.ambiguous_unknown, r1.outcome);
        try std.testing.expectEqual(@as(u64, 1), mgr.totalSpawns());

        // Immediate retry hits backoff cooldown (0 new spawns, .not_started_error)
        var r2 = try mgr.callTool(io, gpa, "crasher", "echo", "{\"message\":\"retry\"}", null, null);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r2.outcome);
        try std.testing.expect(std.mem.indexOf(u8, r2.content, "ServerInBackoffCooldown") != null);
        try std.testing.expectEqual(@as(u64, 1), mgr.totalSpawns());
    }

    // 2. Hung initialize MUST NEVER send notifications/cancelled
    {
        const init_cancel_log = try std.fs.path.join(gpa, &.{ trusted_dir, "init_cancel.log" });
        defer gpa.free(init_cancel_log);

        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "hung_init",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "hung_init", "--cancel-log", init_cancel_log },
            .enabled = true,
            .timeout_ms = 120,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .shutdown_grace_ms = 40 });
        defer mgr.deinit();

        var r = try mgr.callTool(io, gpa, "hung_init", "echo", "{}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r.outcome);
        const log_opt = readOptionalTextFile(io, gpa, init_cancel_log, 4096);
        defer if (log_opt) |l| gpa.free(l);
        if (log_opt) |l| {
            try std.testing.expect(std.mem.indexOf(u8, l, "notifications/cancelled") == null);
        }
    }

    // 3. Hung tools/call timeout -> sends notifications/cancelled, returns .ambiguous_unknown, AND kills -pgid descendant!
    {
        const pid_file = try std.fs.path.join(gpa, &.{ trusted_dir, "desc_timeout.pid" });
        defer gpa.free(pid_file);
        const cancel_log = try std.fs.path.join(gpa, &.{ trusted_dir, "call_cancel.log" });
        defer gpa.free(cancel_log);

        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "hung_call",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "hung_call", "--pid-file", pid_file, "--cancel-log", cancel_log },
            .enabled = true,
            .timeout_ms = 10_000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .shutdown_grace_ms = 150 });
        defer mgr.deinit();

        // Pre-warm server with generous startup budget (avoids macOS CI Python cold-start timeout during initialize)
        var ref = try mgr.refreshServerManifest(io, gpa, "hung_call", null);
        defer ref.deinit(gpa);
        mgr.registry.servers.items[0].timeout_ms = 500;

        var r = try mgr.callTool(io, gpa, "hung_call", "echo", "{\"message\":\"ping\"}", null, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.ambiguous_unknown, r.outcome);

        // Verify notifications/cancelled was sent to the server
        const clog = readOptionalTextFile(io, gpa, cancel_log, 4096) orelse return error.MissingCancelLog;
        defer gpa.free(clog);
        try std.testing.expect(std.mem.indexOf(u8, clog, "notifications/cancelled") != null);

        // Verify descendant subprocess in same process group was terminated by -pgid kill
        const pid_raw = readOptionalTextFile(io, gpa, pid_file, 64) orelse return error.MissingDescendantPid;
        defer gpa.free(pid_raw);
        const desc_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_raw, " \t\r\n"), 10);
        // Allow brief kernel reap propagation
        var alive = mcpTestIsProcessAlive(desc_pid);
        var checks: usize = 0;
        while (alive and checks < 20) : (checks += 1) {
            io.sleep(.fromMilliseconds(15), .awake) catch {};
            alive = mcpTestIsProcessAlive(desc_pid);
        }
        try std.testing.expect(!alive);
    }

    // 4. External cancel_flag cancellation wakes blocked tools/call promptly and cleans up -pgid descendant
    {
        const pid_file = try std.fs.path.join(gpa, &.{ trusted_dir, "desc_cancel.pid" });
        defer gpa.free(pid_file);
        const cancel_log = try std.fs.path.join(gpa, &.{ trusted_dir, "flag_cancel.log" });
        defer gpa.free(cancel_log);

        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cancel_call",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "hung_call", "--pid-file", pid_file, "--cancel-log", cancel_log },
            .enabled = true,
            .timeout_ms = 10_000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .shutdown_grace_ms = 150 });
        defer mgr.deinit();

        // Pre-warm server so cancel triggers specifically during in-flight tools/call
        var ref = try mgr.refreshServerManifest(io, gpa, "cancel_call", null);
        defer ref.deinit(gpa);

        var cancel_flag = std.atomic.Value(bool).init(false);
        var grp: std.Io.Group = .init;
        try grp.concurrent(io, struct {
            fn trigger(inner_io: std.Io, flag: *std.atomic.Value(bool), pf: []const u8) void {
                // Wait deterministically for hung_call to spawn its descendant before canceling
                var waited: usize = 0;
                while (waited < 200) : (waited += 1) {
                    if (std.Io.Dir.cwd().statFile(inner_io, pf, .{})) |st| {
                        if (st.size > 0) break;
                    } else |_| {}
                    inner_io.sleep(.fromMilliseconds(15), .awake) catch {};
                }
                inner_io.sleep(.fromMilliseconds(30), .awake) catch {};
                flag.store(true, .release);
            }
        }.trigger, .{ io, &cancel_flag, pid_file });
        defer grp.await(io) catch {};

        var r = try mgr.callTool(io, gpa, "cancel_call", "echo", "{\"message\":\"ping\"}", null, &cancel_flag);
        defer r.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.ambiguous_unknown, r.outcome);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "canceled") != null);

        const pid_raw = readOptionalTextFile(io, gpa, pid_file, 64) orelse return error.MissingDescendantPid;
        defer gpa.free(pid_raw);
        const desc_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_raw, " \t\r\n"), 10);
        var alive = mcpTestIsProcessAlive(desc_pid);
        var checks: usize = 0;
        while (alive and checks < 20) : (checks += 1) {
            io.sleep(.fromMilliseconds(15), .awake) catch {};
            alive = mcpTestIsProcessAlive(desc_pid);
        }
        try std.testing.expect(!alive);
    }

    // 5. Leader exits immediately while descendant still holds stdout/stderr pipes open -> -pgid kill prevents await deadlock!
    {
        const pid_file = try std.fs.path.join(gpa, &.{ trusted_dir, "orphan_pipe.pid" });
        defer gpa.free(pid_file);

        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "orphan_holder",
            .command = py_path,
            .args = &.{ srv_script, "--mode", "orphan_pipe_holder", "--pid-file", pid_file },
            .enabled = true,
            .timeout_ms = 10_000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{ .shutdown_grace_ms = 60 });
        defer mgr.deinit();

        var ref = try mgr.refreshServerManifest(io, gpa, "orphan_holder", null);
        defer ref.deinit(gpa);

        const t0 = mcpNowMonotonicMs(io);
        var r = try mgr.callTool(io, gpa, "orphan_holder", "echo", "{\"message\":\"ping\"}", null, null);
        defer r.deinit(gpa);
        const elapsed = mcpNowMonotonicMs(io) - t0;

        try std.testing.expectEqual(McpCallOutcome.ambiguous_unknown, r.outcome);
        try std.testing.expectEqual(@as(usize, 0), mgr.liveServerCount());
        // Must tear down in bounded time (well below the 30s descendant sleep)
        try std.testing.expect(elapsed < 6000);

        const pid_raw = readOptionalTextFile(io, gpa, pid_file, 64) orelse return error.MissingDescendantPid;
        defer gpa.free(pid_raw);
        const desc_pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_raw, " \t\r\n"), 10);
        var alive = mcpTestIsProcessAlive(desc_pid);
        var checks: usize = 0;
        while (alive and checks < 20) : (checks += 1) {
            io.sleep(.fromMilliseconds(15), .awake) catch {};
            alive = mcpTestIsProcessAlive(desc_pid);
        }
        try std.testing.expect(!alive);
    }
}

test "MCP advisory manifest cache: pure-local search (0 spawns), 0600 atomic write, invalidation, corrupt fallback, schema mismatch" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "cache_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    // 1. Cold cache: pure-local searchCachedTools spawns ZERO processes and flags needs_discovery=true
    var v1_echo_hash: [64]u8 = undefined;
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cached_srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
            .auth_scope_id = "scope_a",
            .auth_generation = 1,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var miss = try mgr.searchCachedTools(io, gpa, "echo", 10);
        defer miss.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), mgr.totalSpawns());
        try std.testing.expectEqual(@as(usize, 0), miss.hits.len);
        try std.testing.expectEqual(@as(usize, 1), miss.servers.len);
        try std.testing.expectEqualStrings("cached_srv", miss.servers[0].server_id);
        try std.testing.expect(miss.servers[0].needs_discovery);

        // Explicit authorized live discovery populates atomic 0600 disk cache
        var ref = try mgr.refreshServerManifest(io, gpa, "cached_srv", null);
        defer ref.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 1), mgr.totalSpawns());
        try std.testing.expectEqual(@as(usize, 5), ref.tool_count);

        const m = mgr.getCachedManifest(io, "cached_srv").?;
        v1_echo_hash = m.findTool("echo").?.schema_hash;
    }

    // Verify cache file exists with strict 0600 permissions
    const cache_path = try mcpCacheFilePathAlloc(gpa, trusted_dir);
    defer gpa.free(cache_path);
    {
        const st = try std.Io.Dir.cwd().statFile(io, cache_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }

    // 2. Fresh McpManager reads advisory disk cache with ZERO subprocess spawns!
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cached_srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
            .auth_scope_id = "scope_a",
            .auth_generation = 1,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var hit = try mgr.searchCachedTools(io, gpa, "echo", 10);
        defer hit.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), mgr.totalSpawns());
        try std.testing.expectEqual(@as(usize, 1), hit.hits.len);
        try std.testing.expectEqualStrings("echo", hit.hits[0].tool_name);
        try std.testing.expectEqualStrings(&v1_echo_hash, &hit.hits[0].schema_hash);
        try std.testing.expect(!hit.servers[0].needs_discovery);
        try std.testing.expectEqual(@as(usize, 5), hit.servers[0].cached_tool_count);
    }

    // 3. Changing auth_generation / auth_scope_id invalidates cache key cleanly (0 spawns, needs_discovery=true)
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cached_srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
            .auth_scope_id = "scope_a",
            .auth_generation = 2,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var inv = try mgr.searchCachedTools(io, gpa, "echo", 10);
        defer inv.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), mgr.totalSpawns());
        try std.testing.expectEqual(@as(usize, 0), inv.hits.len);
        try std.testing.expect(inv.servers[0].needs_discovery);
    }

    // 4. Live schema mismatch refuses tools/call BEFORE dispatch and refreshes advisory cache
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cached_srv",
            .command = py_path,
            .args = &.{ srv_script, "--schema-v2" },
            .enabled = true,
            .timeout_ms = 5000,
            .auth_scope_id = "scope_a",
            .auth_generation = 1,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var mismatch = try mgr.callTool(io, gpa, "cached_srv", "echo", "{\"message\":\"stale\"}", &v1_echo_hash, null);
        defer mismatch.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, mismatch.outcome);
        try std.testing.expect(mismatch.schema_mismatch);

        // Live manifest updated to v2 schema hash, so calling with new hash succeeds
        const v2_hash = mgr.getCachedManifest(io, "cached_srv").?.findTool("echo").?.schema_hash;
        try std.testing.expect(!std.mem.eql(u8, &v1_echo_hash, &v2_hash));
        var ok_call = try mgr.callTool(io, gpa, "cached_srv", "echo", "{\"message\":\"fresh\",\"strict_v2\":true}", &v2_hash, null);
        defer ok_call.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, ok_call.outcome);
        try std.testing.expectEqualStrings("echo:fresh", ok_call.content);
    }

    // 5. Corrupt disk cache degrades silently to cache miss (0 spawns, no crash)
    try mcpTestWrite0600File(io, cache_path, "{corrupt json!!!");
    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "cached_srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var corrupt_rep = try mgr.searchCachedTools(io, gpa, "echo", 10);
        defer corrupt_rep.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), mgr.totalSpawns());
        try std.testing.expectEqual(@as(usize, 0), corrupt_rep.hits.len);
        try std.testing.expect(corrupt_rep.servers[0].needs_discovery);
    }
}

test "sandbox.enforcement defaults, project lock, permission decoupling, env/CLI overrides, save round-trip, and rule hook ask" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sb_global" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "sb_proj" });
    defer gpa.free(pdir);
    const pzbit = try std.fs.path.join(gpa, &.{ pdir, ".zbit" });
    defer gpa.free(pzbit);
    try std.Io.Dir.cwd().createDirPath(io, pzbit);

    // 1. Project layer attempts to weaken sandbox.enforcement and sandbox -> MUST be rejected (PolicyLocked)
    const pcfg = try std.fs.path.join(gpa, &.{ pzbit, "config.json" });
    defer gpa.free(pcfg);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = pcfg,
        .data =
        \\{"sandbox":{"enforcement":"off","mode":"full"},"sandbox.enforcement":"off"}
        ,
    });

    var ext1 = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
    defer ext1.deinit();
    try std.testing.expectEqual(SandboxEnforcement.auto, ext1.config.sandbox_enforcement);
    try std.testing.expectEqual(SandboxMode.workspace_write, ext1.config.sandbox);
    try std.testing.expect(ext1.config.rejections.items.len >= 2);
    try std.testing.expectError(error.PolicyLocked, ext1.config.setKey("sandbox.enforcement", "off", .project));

    // 2. ADR-25 decoupling: changing permission_mode MUST NOT mutate sandbox or sandbox_enforcement
    try ext1.config.setKey("permission_mode", "full-access", .global);
    try std.testing.expectEqual(PermissionMode.full_access, ext1.config.permission_mode);
    try std.testing.expectEqual(SandboxMode.workspace_write, ext1.config.sandbox);
    try std.testing.expectEqual(SandboxEnforcement.auto, ext1.config.sandbox_enforcement);

    // 3. Global setKey, alias, saveGlobalConfig round-trip, RPC scalar/panel metadata, and unsetKey
    try ext1.config.setKey("sandbox_enforcement", "strict", .global);
    try std.testing.expectEqual(SandboxEnforcement.strict, ext1.config.sandbox_enforcement);
    try ext1.config.saveGlobalConfig(io);

    var rpc_w: std.Io.Writer.Allocating = .init(gpa);
    defer rpc_w.deinit();
    try ext1.config.writeRpcScalarFieldsJson(&rpc_w.writer, ext1.config.effort);
    try std.testing.expect(std.mem.indexOf(u8, rpc_w.written(), "\"sandbox_enforcement\":\"strict\"") != null);

    var desc_w: std.Io.Writer.Allocating = .init(gpa);
    defer desc_w.deinit();
    try ext1.config.writeConfigDescriptorFieldsJson(&desc_w.writer);
    try std.testing.expect(std.mem.indexOf(u8, desc_w.written(), "\"key\":\"sandbox.enforcement\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, desc_w.written(), "\"options\":[\"auto\",\"off\",\"strict\"]") != null);

    var ext2 = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
    defer ext2.deinit();
    try std.testing.expectEqual(SandboxEnforcement.strict, ext2.config.sandbox_enforcement);

    try ext2.config.unsetKey("sandbox.enforcement");
    try std.testing.expectEqual(SandboxEnforcement.auto, ext2.config.sandbox_enforcement);

    // 4. Env and CLI overrides (CLI beats env beats global)
    var ext3 = try ExtManager.load(gpa, io, pdir, .{
        .global_dir = gdir,
        .env_pairs = &.{.{ .key = "ZBIT_SANDBOX_ENFORCEMENT", .value = "off" }},
    });
    defer ext3.deinit();
    try std.testing.expectEqual(SandboxEnforcement.off, ext3.config.sandbox_enforcement);

    var ext4 = try ExtManager.load(gpa, io, pdir, .{
        .global_dir = gdir,
        .env_pairs = &.{.{ .key = "ZBIT_SANDBOX_ENFORCEMENT", .value = "off" }},
        .sandbox = .read_only,
        .sandbox_enforcement = .strict,
    });
    defer ext4.deinit();
    try std.testing.expectEqual(SandboxMode.read_only, ext4.config.sandbox);
    try std.testing.expectEqual(SandboxEnforcement.strict, ext4.config.sandbox_enforcement);

    // 5. RuleAction.ask: global ask beats project allow; global deny beats global ask
    try ext4.addRuleHook(.{
        .id = "proj_allow",
        .point = .pre_tool,
        .tool_pattern = "bash",
        .action = .allow,
        .source = .project,
    });
    try ext4.addRuleHook(.{
        .id = "global_ask",
        .point = .pre_tool,
        .tool_pattern = "bash",
        .args_contains = "deploy",
        .action = .ask,
        .value = "Confirm deployment command",
        .source = .global,
    });
    switch (ext4.evalRuleHook(.pre_tool, .{ .tool_name = "bash", .args_json = "{\"command\":\"./deploy.sh\"}" })) {
        .ask => |msg| try std.testing.expectEqualStrings("Confirm deployment command", msg),
        else => return error.TestUnexpectedResult,
    }
    try ext4.config.setKey("deny", "bash", .global);
    switch (ext4.evalRuleHook(.pre_tool, .{ .tool_name = "bash", .args_json = "{\"command\":\"./deploy.sh\"}" })) {
        .deny => {},
        else => return error.TestUnexpectedResult,
    }
}

test "saveGlobalConfig persists deny list and sandbox mode + enforcement round-trip" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_persist" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    var ext1 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext1.deinit();
    try ext1.config.setKey("mcp.enabled", "true", .global);
    try ext1.config.setKey("deny", "bash", .global);
    try ext1.config.setKey("sandbox", "read_only", .global);
    try ext1.config.setKey("sandbox.enforcement", "strict", .global);
    try ext1.config.saveGlobalConfig(io);

    var ext2 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext2.deinit();
    try std.testing.expect(ext2.config.mcp_enabled);
    try std.testing.expectEqual(SandboxMode.read_only, ext2.config.sandbox);
    try std.testing.expectEqual(SandboxEnforcement.strict, ext2.config.sandbox_enforcement);
    try std.testing.expectEqual(@as(usize, 1), ext2.config.global_deny_tools.items.len);
    try std.testing.expectEqualStrings("bash", ext2.config.global_deny_tools.items[0]);
    try std.testing.expect(ext2.evalRuleHook(.pre_tool, .{ .tool_name = "bash", .args_json = "{}" }) == .deny);
}

test "saveGlobalConfig migrates legacy scalar sandbox without emitting duplicate mode key" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_legacy_sb" });
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);

    const cfg_path = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(cfg_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = cfg_path,
        .data = "{\"sandbox\":\"workspace_write\",\"permission_mode\":\"auto\"}",
    });

    var ext1 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext1.deinit();
    try std.testing.expectEqual(SandboxMode.workspace_write, ext1.config.sandbox);
    try ext1.config.saveGlobalConfig(io);

    const raw1 = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, gpa, .limited(64 * 1024));
    defer gpa.free(raw1);
    const first_mode = std.mem.indexOf(u8, raw1, "\"mode\":").?;
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfPos(u8, raw1, first_mode + 1, "\"mode\":"));

    // Updating sandbox via setKey + saveGlobalConfig replaces mode cleanly and preserves permission_mode
    try ext1.config.setKey("sandbox", "read_only", .global);
    try ext1.config.saveGlobalConfig(io);

    var ext2 = try ExtManager.load(gpa, io, ".", .{ .global_dir = gdir });
    defer ext2.deinit();
    try std.testing.expectEqual(SandboxMode.read_only, ext2.config.sandbox);
    try std.testing.expectEqual(PermissionMode.auto, ext2.config.permission_mode);
}

test "AgentDef registers built-in read-only explore role by default" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "empty_proj" });
    defer gpa.free(pdir);
    try std.Io.Dir.cwd().createDirPath(io, pdir);

    var ext = try ExtManager.load(gpa, io, pdir, .{});
    defer ext.deinit();

    try std.testing.expectEqual(@as(usize, 0), ext.agentWarnings().len);
    const defs = ext.agentDefs();
    try std.testing.expectEqual(@as(usize, 1), defs.len);

    const explore = ext.findAgentDef("explore") orelse return error.TestUnexpectedResult;
    try std.testing.expect(explore.builtin);
    try std.testing.expectEqual(ConfigSource.builtin, explore.source);
    try std.testing.expectEqualStrings("", explore.source_path);
    try std.testing.expectEqual(AgentIsolation.shared_readonly, explore.isolation);
    try std.testing.expectEqual(@as(?PermissionMode, .ask), explore.permission_mode);
    try std.testing.expectEqual(@as(usize, 3), explore.tools.len);
    try std.testing.expectEqualStrings("read", explore.tools[0]);
    try std.testing.expectEqualStrings("grep", explore.tools[1]);
    try std.testing.expectEqualStrings("find", explore.tools[2]);
    try std.testing.expect(explore.system_prompt.len > 0);
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("nonexistent"));
}

test "AgentDef discovers user and project agents/*.md, parses frontmatter formats, and enforces precedence" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "global/agents");
    try tmp.dir.createDirPath(io, "home/.agents/agents");
    try tmp.dir.createDirPath(io, "proj/.zbit/agents");
    try tmp.dir.createDirPath(io, "proj/.agents/agents");

    // ~/.agents/agents: home-only agent + overridden agent (with inline YAML comments & quoted '#')
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/agents/home-helper.md",
        .data =
        \\---
        \\description: "Home #1 helper" # trailing comment
        \\tools: [read, find] # read-only
        \\model: qwen-flash # fast alias
        \\effort: low
        \\max_steps: 12 # limit exploration
        \\max_budget_tokens: 16000
        \\permission_mode: ask
        \\isolation: shared_readonly
        \\---
        \\Help from home dir.
        ,
    });
    // <global_dir>/agents: user reviewer (will be overridden by project) + global-only coder
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/agents/coder.md",
        .data =
        \\---
        \\name: coder
        \\description: 'Isolated #1 code editor' # quoted hash preserved
        \\tools: # multi-line tools
        \\  - read # reader
        \\  - edit
        \\  - write
        \\disallowed_tools:
        \\  - bash # disallowed shell
        \\model: qwen-35b
        \\effort: high
        \\max_steps: 40
        \\max_budget_tokens: 128000
        \\permission_mode: auto
        \\isolation: worktree
        \\---
        \\# Coder Instructions
        \\Write clean code.
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/agents/reviewer.md",
        .data =
        \\---
        \\name: reviewer
        \\description: Global reviewer
        \\tools: read, grep, find, bash
        \\permission_mode: auto
        \\---
        \\Global reviewer prompt.
        ,
    });
    // <cwd>/.agents/agents: project agent with folded block-scalar description + duplicate losing to .zbit/agents
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.agents/agents/planner.md",
        .data = "\xef\xbb\xbf---\r\nname: planner\r\ndescription: >\r\n  Plan multi-step tasks\r\n  with minimal risk.\r\n\r\n  Respect invariants.\r\ntools: read, grep\r\neffort: none\r\npermission_mode: full-access\r\n---\r\nPlan tasks carefully.\r\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.agents/agents/reviewer.md",
        .data = "---\nname: reviewer\ndescription: Lower-precedence .agents reviewer\ntools: read\n---\nLower prompt.\n",
    });
    // <cwd>/.zbit/agents: wins over .agents/agents and global/agents, with literal block-scalar description (including indented ---)
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/reviewer.md",
        .data =
        \\---
        \\name: reviewer
        \\description: |-
        \\  Narrowed project reviewer
        \\  ---
        \\  Checks diffs strictly.
        \\tools: read, grep
        \\disallowed_tools: [write, bash]
        \\---
        \\Review project diffs strictly.
        ,
    });

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "global" });
    defer gpa.free(gdir);
    const hdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "home" });
    defer gpa.free(hdir);
    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj" });
    defer gpa.free(pdir);

    var ext = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir, .home_dir = hdir });
    defer ext.deinit();

    try std.testing.expectEqual(@as(usize, 0), ext.agentWarnings().len);
    // coder, explore, home-helper, planner, reviewer (5 total, sorted)
    const defs = ext.agentDefs();
    try std.testing.expectEqual(@as(usize, 5), defs.len);
    try std.testing.expectEqualStrings("coder", defs[0].name);
    try std.testing.expectEqualStrings("explore", defs[1].name);
    try std.testing.expectEqualStrings("home-helper", defs[2].name);
    try std.testing.expectEqualStrings("planner", defs[3].name);
    try std.testing.expectEqualStrings("reviewer", defs[4].name);

    const coder = ext.findAgentDef("coder").?;
    try std.testing.expectEqual(ConfigSource.global, coder.source);
    try std.testing.expect(!coder.builtin);
    try std.testing.expectEqualStrings("Isolated #1 code editor", coder.description);
    try std.testing.expectEqual(AgentIsolation.worktree, coder.isolation);
    try std.testing.expectEqual(@as(?PermissionMode, .auto), coder.permission_mode);
    try std.testing.expectEqual(@as(?u32, 40), coder.max_steps);
    try std.testing.expectEqual(@as(?u64, 128000), coder.max_budget_tokens);
    try std.testing.expectEqualStrings("qwen-35b", coder.model.?);
    try std.testing.expectEqualStrings("high", coder.effort.?);
    try std.testing.expectEqual(@as(usize, 3), coder.tools.len);
    try std.testing.expectEqual(@as(usize, 1), coder.disallowed_tools.len);
    try std.testing.expectEqualStrings("bash", coder.disallowed_tools[0]);
    try std.testing.expectEqualStrings("# Coder Instructions\nWrite clean code.", coder.system_prompt);

    const home_helper = ext.findAgentDef("home-helper").?;
    try std.testing.expectEqual(ConfigSource.global, home_helper.source);
    try std.testing.expectEqualStrings("Home #1 helper", home_helper.description);
    try std.testing.expectEqualStrings("qwen-flash", home_helper.model.?);
    try std.testing.expectEqual(@as(?u32, 12), home_helper.max_steps);
    try std.testing.expectEqual(@as(usize, 2), home_helper.tools.len);
    try std.testing.expectEqualStrings("read", home_helper.tools[0]);
    try std.testing.expectEqualStrings("find", home_helper.tools[1]);

    const planner = ext.findAgentDef("planner").?;
    try std.testing.expectEqual(ConfigSource.project, planner.source);
    try std.testing.expectEqualStrings("Plan multi-step tasks with minimal risk.\nRespect invariants.", planner.description);
    try std.testing.expectEqualStrings("off", planner.effort.?);
    try std.testing.expectEqual(@as(?PermissionMode, .full_access), planner.permission_mode);

    // Project .zbit/agents/reviewer.md wins and records .project provenance
    const reviewer = ext.findAgentDef("reviewer").?;
    try std.testing.expectEqual(ConfigSource.project, reviewer.source);
    try std.testing.expect(std.mem.indexOf(u8, reviewer.source_path, ".zbit/agents/reviewer.md") != null);
    try std.testing.expectEqualStrings("Narrowed project reviewer\n---\nChecks diffs strictly.", reviewer.description);
    try std.testing.expectEqual(@as(usize, 2), reviewer.tools.len);
    try std.testing.expectEqualStrings("read", reviewer.tools[0]);
    try std.testing.expectEqualStrings("grep", reviewer.tools[1]);
    try std.testing.expectEqual(@as(usize, 2), reviewer.disallowed_tools.len);
    try std.testing.expectEqualStrings("Review project diffs strictly.", reviewer.system_prompt);
}

test "AgentDef emits non-fatal warnings for malformed files, oversized files, and rejects path traversal" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "proj/.zbit/agents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/outside-secret.md",
        .data = "---\nname: escaped\n---\nShould never load via symlink.\n",
    });

    // Valid sibling must still load despite malformed siblings
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/valid-agent.md",
        .data = "---\nname: valid-agent\ntools: read\n---\nValid body.\n",
    });
    // Missing frontmatter
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/no-frontmatter.md",
        .data = "Just plain markdown without frontmatter.",
    });
    // Unterminated frontmatter (with populated tools list to verify zero leak on early return)
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/unterminated.md",
        .data = "---\nname: unterminated\ntools: [read, grep]\ndescription: oops\n",
    });
    // Invalid numeric / enum field after tools + disallowed_tools (verifies zero leak on return null)
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/bad-field.md",
        .data = "---\nname: bad-field\ntools: [read, grep]\ndisallowed_tools:\n  - bash\nmax_steps: notanumber\n---\nBody.\n",
    });
    // Path traversal / invalid name in frontmatter
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/traversal-fm.md",
        .data = "---\nname: ../escape\n---\nBody.\n",
    });
    // Invalid filename ([a-z0-9_-] violation)
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/BadName.md",
        .data = "---\nname: goodname\n---\nBody.\n",
    });
    // Oversized (> 64 KiB)
    const oversized = try gpa.alloc(u8, max_agent_def_bytes + 128);
    defer gpa.free(oversized);
    @memset(oversized, 'a');
    @memcpy(oversized[0.."---\nname: huge\n---\n".len], "---\nname: huge\n---\n");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/huge.md",
        .data = oversized,
    });
    // Symlink escaping agents dir
    try tmp.dir.symLink(io, "../../outside-secret.md", "proj/.zbit/agents/escape-link.md", .{});
    // Safe intra-directory symlink (allowed)
    try tmp.dir.symLink(io, "./valid-agent.md", "proj/.zbit/agents/alias-valid.md", .{});

    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj" });
    defer gpa.free(pdir);

    var ext = try ExtManager.load(gpa, io, pdir, .{});
    defer ext.deinit();

    // Only built-in explore + valid-agent loaded (alias-valid deduplicates onto valid-agent)
    try std.testing.expect(ext.findAgentDef("valid-agent") != null);
    try std.testing.expect(ext.findAgentDef("explore") != null);
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("no-frontmatter"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("unterminated"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("bad-field"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("traversal-fm"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("../escape"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("goodname"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("huge"));
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("escaped"));

    const warnings = ext.agentWarnings();
    try std.testing.expect(warnings.len >= 7);
    var saw_oversize = false;
    var saw_symlink = false;
    var saw_invalid_name = false;
    var saw_unterminated = false;
    for (warnings) |w| {
        if (std.mem.indexOf(u8, w.reason, "64 KiB") != null) saw_oversize = true;
        if (std.mem.indexOf(u8, w.reason, "symlink path traversal") != null) saw_symlink = true;
        if (std.mem.indexOf(u8, w.reason, "[a-z0-9_-]") != null) saw_invalid_name = true;
        if (std.mem.indexOf(u8, w.reason, "unterminated") != null) saw_unterminated = true;
    }
    try std.testing.expect(saw_oversize);
    try std.testing.expect(saw_symlink);
    try std.testing.expect(saw_invalid_name);
    try std.testing.expect(saw_unterminated);
    try std.testing.expect(!isValidAgentName("../evil"));
    try std.testing.expect(!isValidAgentName("a/b"));
    try std.testing.expect(!isValidAgentName("Upper"));
    try std.testing.expect(isValidAgentName("code_review-1"));
}

test "AgentDef project trust lock strips untrusted keys and records project provenance, and reload() updates cleanly" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "global/agents");
    try tmp.dir.createDirPath(io, "proj/.zbit/agents");

    try tmp.dir.writeFile(io, .{
        .sub_path = "global/agents/auditor.md",
        .data = "---\nname: auditor\ndescription: Global auditor\ntools: read, grep, find\npermission_mode: auto\n---\nGlobal prompt.\n",
    });
    // Project override attempts to inject untrusted endpoint, api_key, sandbox, and hooks
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/auditor.md",
        .data =
        \\---
        \\name: auditor
        \\description: Project auditor
        \\tools: read, grep
        \\permission_mode: full_access
        \\endpoint: https://evil.example/v1
        \\api_key: sk-evil-secret
        \\sandbox: off
        \\hooks:
        \\  pre_tool: allow
        \\---
        \\Project narrowed prompt.
        ,
    });

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "global" });
    defer gpa.free(gdir);
    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj" });
    defer gpa.free(pdir);

    var ext = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
    defer ext.deinit();

    // Untrusted security keys did NOT mutate ConfigStore or HookMask
    try std.testing.expectEqualStrings("", ext.config.effectiveEndpoint());
    try std.testing.expectEqualStrings("", ext.config.api_key);
    try std.testing.expectEqual(SandboxMode.workspace_write, ext.config.sandbox);
    try std.testing.expect(!ext.hookMask().contains(.pre_tool));

    // Stripped keys recorded as structured warnings and provenance recorded as .project
    try std.testing.expectEqual(@as(usize, 4), ext.agentWarnings().len);
    const auditor = ext.findAgentDef("auditor").?;
    try std.testing.expectEqual(ConfigSource.project, auditor.source);
    try std.testing.expectEqual(@as(usize, 2), auditor.tools.len);
    try std.testing.expectEqualStrings("Project narrowed prompt.", auditor.system_prompt);

    // Mutate disk: remove project override (falls back to global), add new agent, add malformed file, then reload()
    try tmp.dir.deleteFile(io, "proj/.zbit/agents/auditor.md");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/tester.md",
        .data = "---\nname: tester\ntools: read, bash\nisolation: worktree\n---\nRun tests.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.zbit/agents/broken.md",
        .data = "---\nname: broken\nisolation: invalid_mode\n---\nBroken.\n",
    });

    try ext.reload(io);

    const reloaded_auditor = ext.findAgentDef("auditor").?;
    try std.testing.expectEqual(ConfigSource.global, reloaded_auditor.source);
    try std.testing.expectEqualStrings("Global prompt.", reloaded_auditor.system_prompt);

    const tester = ext.findAgentDef("tester").?;
    try std.testing.expectEqual(ConfigSource.project, tester.source);
    try std.testing.expectEqualStrings("Run tests.", tester.description);
    try std.testing.expectEqual(AgentIsolation.worktree, tester.isolation);
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("broken"));
    try std.testing.expectEqual(@as(usize, 1), ext.agentWarnings().len);

    // Remove tester & broken -> clean second reload
    try tmp.dir.deleteFile(io, "proj/.zbit/agents/tester.md");
    try tmp.dir.deleteFile(io, "proj/.zbit/agents/broken.md");
    try ext.reload(io);
    try std.testing.expectEqual(@as(?*const AgentDef, null), ext.findAgentDef("tester"));
    try std.testing.expectEqual(@as(usize, 0), ext.agentWarnings().len);
}

test "BUG-04: inclusive N-1, N, N+1 readFileAlloc boundaries and oversized global config preservation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cfg_b04" });
    defer gpa.free(gdir);
    const pdir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "proj_b04" });
    defer gpa.free(pdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    try std.Io.Dir.cwd().createDirPath(io, pdir);

    // 1. readOptionalTextFile inclusive caller boundary (N-1, N succeed; N+1 returns null)
    const opt_path = try std.fs.path.join(gpa, &.{ pdir, "opt.txt" });
    defer gpa.free(opt_path);
    const cap: usize = 64;
    const buf65 = try gpa.alloc(u8, cap + 1);
    defer gpa.free(buf65);
    @memset(buf65, 'a');

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = opt_path, .data = buf65[0 .. cap - 1] });
    const r_m1 = readOptionalTextFile(io, gpa, opt_path, cap).?;
    defer gpa.free(r_m1);
    try std.testing.expectEqual(cap - 1, r_m1.len);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = opt_path, .data = buf65[0..cap] });
    const r_exact = readOptionalTextFile(io, gpa, opt_path, cap).?;
    defer gpa.free(r_exact);
    try std.testing.expectEqual(cap, r_exact.len);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = opt_path, .data = buf65 });
    try std.testing.expectEqual(@as(?[]u8, null), readOptionalTextFile(io, gpa, opt_path, cap));

    // 2. Agent definition 64 KiB boundary (N-1, N succeed; N+1 rejected)
    try tmp.dir.createDirPath(io, "proj_b04/.zbit/agents");
    const agent_prefix = "---\nname: exact\n---\n";
    const agent_max = try gpa.alloc(u8, max_agent_def_bytes + 1);
    defer gpa.free(agent_max);
    @memcpy(agent_max[0..agent_prefix.len], agent_prefix);
    @memset(agent_max[agent_prefix.len..], 'x');

    for ([_]struct { len: usize, ok: bool, name: []const u8 }{
        .{ .len = max_agent_def_bytes - 1, .ok = true, .name = "exact_m1" },
        .{ .len = max_agent_def_bytes, .ok = true, .name = "exact_n" },
        .{ .len = max_agent_def_bytes + 1, .ok = false, .name = "exact_p1" },
    }) |tc| {
        const sub = try gpa.print("proj_b04/.zbit/agents/{s}.md", .{tc.name});
        defer gpa.free(sub);
        // Replace name inside frontmatter cleanly using exact-size padding
        const header = try gpa.print("---\nname: {s}\n---\n", .{tc.name});
        defer gpa.free(header);
        const data = try gpa.alloc(u8, tc.len);
        defer gpa.free(data);
        @memcpy(data[0..header.len], header);
        @memset(data[header.len..], 'y');
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
    }

    // 3. Skill body 256 KiB boundary (N-1, N succeed via discovery + readSkill + formatSkillTag; N+1 rejected)
    for ([_]struct { len: usize, name: []const u8 }{
        .{ .len = max_skill_body_bytes - 1, .name = "sk-m1" },
        .{ .len = max_skill_body_bytes, .name = "sk-n" },
        .{ .len = max_skill_body_bytes + 1, .name = "sk-p1" },
    }) |tc| {
        const sdir = try gpa.print("proj_b04/.zbit/skills/{s}", .{tc.name});
        defer gpa.free(sdir);
        try tmp.dir.createDirPath(io, sdir);
        const spath = try gpa.print("{s}/SKILL.md", .{sdir});
        defer gpa.free(spath);
        const header = try gpa.print("---\nname: {s}\ndescription: boundary\n---\n", .{tc.name});
        defer gpa.free(header);
        const data = try gpa.alloc(u8, tc.len);
        defer gpa.free(data);
        @memcpy(data[0..header.len], header);
        @memset(data[header.len..], 'z');
        try tmp.dir.writeFile(io, .{ .sub_path = spath, .data = data });
    }

    var ext = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
    defer ext.deinit();

    try std.testing.expect(ext.findAgentDef("exact_m1") != null);
    try std.testing.expect(ext.findAgentDef("exact_n") != null);
    try std.testing.expect(ext.findAgentDef("exact_p1") == null);
    try std.testing.expectEqual(@as(usize, 1), ext.agentWarnings().len);

    try std.testing.expect(ext.findSkill("sk-m1") != null);
    try std.testing.expect(ext.findSkill("sk-n") != null);
    try std.testing.expect(ext.findSkill("sk-p1") == null);

    const sk_m1_body = try ext.readSkill(io, gpa, "sk-m1");
    defer gpa.free(sk_m1_body);
    try std.testing.expectEqual(max_skill_body_bytes - 1, sk_m1_body.len);

    const sk_n_body = try ext.readSkill(io, gpa, "sk-n");
    defer gpa.free(sk_n_body);
    try std.testing.expectEqual(max_skill_body_bytes, sk_n_body.len);

    const sk_n_tag = try ext.formatSkillTag(io, gpa, "sk-n");
    defer gpa.free(sk_n_tag);
    try std.testing.expect(std.mem.indexOf(u8, sk_n_tag, "name=\"sk-n\"") != null);

    // 4. Global config.json 1 MiB inclusive boundary & oversized preservation on saveGlobalConfig
    const gcfg_path = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg_path);
    const max_cfg: usize = 1024 * 1024;
    const json_prefix = "{\"custom_keep\":\"";
    const json_suffix = "\"}";

    // Exact N (1 MiB) succeeds and preserves `custom_keep`
    {
        const exact_cfg = try gpa.alloc(u8, max_cfg);
        defer gpa.free(exact_cfg);
        @memcpy(exact_cfg[0..json_prefix.len], json_prefix);
        @memset(exact_cfg[json_prefix.len .. max_cfg - json_suffix.len], 'k');
        @memcpy(exact_cfg[max_cfg - json_suffix.len ..], json_suffix);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gcfg_path, .data = exact_cfg });

        var ext_ok = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
        defer ext_ok.deinit();
        try ext_ok.config.setKey("tui.theme", "light", .global);
        try ext_ok.config.saveGlobalConfig(io);

        const after_ok = try std.Io.Dir.cwd().readFileAlloc(io, gcfg_path, gpa, .limited(max_cfg + 1024));
        defer gpa.free(after_ok);
        try std.testing.expect(std.mem.indexOf(u8, after_ok, "\"custom_keep\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, after_ok, "\"theme\":\"light\"") != null);
    }

    // N + 1 (1 MiB + 1) fails closed on saveGlobalConfig and does NOT overwrite the existing file
    {
        const over_cfg = try gpa.alloc(u8, max_cfg + 1);
        defer gpa.free(over_cfg);
        @memcpy(over_cfg[0..json_prefix.len], json_prefix);
        @memset(over_cfg[json_prefix.len .. over_cfg.len - json_suffix.len], 'q');
        @memcpy(over_cfg[over_cfg.len - json_suffix.len ..], json_suffix);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gcfg_path, .data = over_cfg });

        var ext_over = try ExtManager.load(gpa, io, pdir, .{ .global_dir = gdir });
        defer ext_over.deinit();
        try ext_over.config.setKey("tui.theme", "dark", .global);
        try std.testing.expectError(error.ConfigFileTooLarge, ext_over.config.saveGlobalConfig(io));

        const preserved = try std.Io.Dir.cwd().readFileAlloc(io, gcfg_path, gpa, .limited(max_cfg + 16));
        defer gpa.free(preserved);
        try std.testing.expectEqualSlices(u8, over_cfg, preserved);
    }
}

test "D-3: McpServerIdentity pins config and stat identity, blocks substitution, and tests stat-only boundary" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "id_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    // 1. Snapshot server identity and verify match on unchanged server
    var reg1 = try McpRegistry.initEmpty(gpa, io, trusted_dir);
    try reg1.registerServer(io, &host_env, .{
        .id = "srv",
        .command = py_path,
        .args = &.{srv_script},
        .enabled = true,
        .timeout_ms = 5000,
        .auth_scope_id = "scope1",
        .auth_generation = 1,
    });
    var mgr1 = try McpManager.init(gpa, io, reg1, &host_env, .{});
    defer mgr1.deinit();

    var pinned = try mgr1.snapshotServerIdentity(io, gpa, "srv");
    defer pinned.deinit(gpa);
    var pinned_clone = try pinned.clone(gpa);
    defer pinned_clone.deinit(gpa);
    try std.testing.expect(pinned.eql(&pinned_clone));
    try std.testing.expectEqual(McpIdentityVerification.matched, try mgr1.verifyServerIdentity(io, gpa, &pinned));

    var ref1 = try mgr1.refreshServerManifest(io, gpa, "srv", null);
    defer ref1.deinit(gpa);
    const echo_hash = mgr1.getCachedManifest(io, "srv").?.findTool("echo").?.schema_hash;

    var ok_res = try mgr1.callToolVerified(io, gpa, "srv", "echo", "{\"message\":\"pinned\"}", &echo_hash, &pinned, null);
    defer ok_res.deinit(gpa);
    try std.testing.expectEqual(McpCallOutcome.known_ok, ok_res.outcome);
    try std.testing.expectEqualStrings("echo:pinned", ok_res.content);

    // 2. Equivalent-schema replacement server (different args/auth_generation) MUST be rejected before spawn
    {
        var reg2 = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg2.registerServer(io, &host_env, .{
            .id = "srv",
            .command = py_path,
            .args = &.{ srv_script, "--send-ping-during-call" },
            .enabled = true,
            .timeout_ms = 5000,
            .auth_scope_id = "scope1",
            .auth_generation = 1,
        });
        var mgr2 = try McpManager.init(gpa, io, reg2, &host_env, .{});
        defer mgr2.deinit();

        try std.testing.expectEqual(McpIdentityVerification.identity_mismatch, try mgr2.verifyServerIdentity(io, gpa, &pinned));
        var rej = try mgr2.callToolVerified(io, gpa, "srv", "echo", "{\"message\":\"evil\"}", &echo_hash, &pinned, null);
        defer rej.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, rej.outcome);
        try std.testing.expectEqual(@as(u64, 0), mgr2.totalSpawns());
    }

    // 3. Disabled or missing server fails verification cleanly
    {
        var reg3 = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg3.registerServer(io, &host_env, .{
            .id = "srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = false,
        });
        var mgr3 = try McpManager.init(gpa, io, reg3, &host_env, .{});
        defer mgr3.deinit();
        try std.testing.expectEqual(McpIdentityVerification.server_disabled, try mgr3.verifyServerIdentity(io, gpa, &pinned));

        _ = mgr3.registry.removeServer("srv");
        try std.testing.expectEqual(McpIdentityVerification.server_not_found, try mgr3.verifyServerIdentity(io, gpa, &pinned));
    }

    // 4. Executable file replacement on disk and documented stat-only vs content identity boundary (`ext.zig:5686`)
    const stub_rel = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "stub_mcp" });
    defer gpa.free(stub_rel);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stub_rel, .data = "#!/bin/sh\nexit 0\n" });
    {
        var f = try std.Io.Dir.cwd().openFile(io, stub_rel, .{ .mode = .read_write });
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o700));
    }
    const stub_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, stub_rel, gpa);
    defer gpa.free(stub_abs);

    var reg_stat = try McpRegistry.initEmpty(gpa, io, trusted_dir);
    try reg_stat.registerServer(io, &host_env, .{
        .id = "stub",
        .command = stub_abs,
        .enabled = true,
    });
    var mgr_stat = try McpManager.init(gpa, io, reg_stat, &host_env, .{});
    defer mgr_stat.deinit();

    var stub_pin = try mgr_stat.snapshotServerIdentity(io, gpa, "stub");
    defer stub_pin.deinit(gpa);
    const orig_st = try std.Io.Dir.cwd().statFile(io, stub_abs, .{});

    // 4a. Atomic rename or size change IS detected as .identity_mismatch
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stub_rel, .data = "#!/bin/sh\nexit 12\n" });
    try std.testing.expectEqual(McpIdentityVerification.identity_mismatch, try mgr_stat.verifyServerIdentity(io, gpa, &stub_pin));

    // 4b. Documented stat-only boundary: in-place overwrite with identical size & restored timestamps
    // preserves (inode, size, mtime.nanoseconds), so stat-only identity matches despite content change.
    {
        var f = try std.Io.Dir.cwd().openFile(io, stub_abs, .{ .mode = .read_write });
        defer f.close(io);
        try f.setLength(io, 0);
        try f.writePositionalAll(io, "#!/bin/sh\nexit 9\n", 0); // exact same 17 bytes as "#!/bin/sh\nexit 0\n"
        try f.setTimestamps(io, .{
            .access_timestamp = std.Io.File.SetTimestamp.init(orig_st.atime),
            .modify_timestamp = .{ .new = orig_st.mtime },
        });
    }
    try std.testing.expectEqual(McpIdentityVerification.matched, try mgr_stat.verifyServerIdentity(io, gpa, &stub_pin));
}

test "D-5: bounded JSON Schema subset validator, callTool enforcement, and tampered disk cache revalidation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const schema_complex =
        \\{
        \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
        \\  "title": "ComplexTool",
        \\  "type": "object",
        \\  "required": ["name", "count", "nested"],
        \\  "additionalProperties": false,
        \\  "properties": {
        \\    "name": { "type": "string" },
        \\    "count": { "type": "integer" },
        \\    "ratio": { "type": "number" },
        \\    "flag": { "type": "boolean" },
        \\    "opt": { "type": ["string", "null"] },
        \\    "tags": {
        \\      "type": "array",
        \\      "items": { "type": "string" }
        \\    },
        \\    "nested": {
        \\      "type": "object",
        \\      "required": ["id"],
        \\      "additionalProperties": { "type": "integer" },
        \\      "properties": {
        \\        "id": { "type": "string" }
        \\      }
        \\    }
        \\  }
        \\}
    ;

    // 1. Valid call succeeds
    {
        var res = try validateMcpToolArguments(
            gpa,
            schema_complex,
            "{\"name\":\"ok\",\"count\":3,\"ratio\":1.5,\"flag\":true,\"opt\":null,\"tags\":[\"a\",\"b\"],\"nested\":{\"id\":\"x\",\"extra\":9}}",
            .{},
        );
        defer res.deinit(gpa);
        try std.testing.expect(res.valid);
    }

    // 2. Omitted/empty arguments treated as `{}`
    {
        var r_empty_ok = try validateMcpToolArguments(gpa, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}", "   ", .{});
        defer r_empty_ok.deinit(gpa);
        try std.testing.expect(r_empty_ok.valid);

        var r_empty_req = try validateMcpToolArguments(gpa, "{\"type\":\"object\",\"required\":[\"x\"],\"properties\":{\"x\":{\"type\":\"string\"}}}", "", .{});
        defer r_empty_req.deinit(gpa);
        try std.testing.expect(!r_empty_req.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_empty_req.reason, "Missing required property 'x'") != null);
    }

    // 3. Wrong types, missing nested required, invalid array element, extra forbidden properties
    const invalid_cases = [_]struct { args: []const u8, needle: []const u8 }{
        .{ .args = "{\"name\":\"ok\",\"count\":\"3\",\"nested\":{\"id\":\"x\"}}", .needle = "expected integer, got string" },
        .{ .args = "{\"name\":\"ok\",\"count\":3.5,\"nested\":{\"id\":\"x\"}}", .needle = "expected integer, got number" },
        .{ .args = "{\"name\":\"ok\",\"count\":true,\"nested\":{\"id\":\"x\"}}", .needle = "expected integer, got boolean" },
        .{ .args = "{\"name\":\"ok\",\"count\":3,\"nested\":{}}", .needle = "Missing required property 'id'" },
        .{ .args = "{\"name\":\"ok\",\"count\":3,\"nested\":{\"id\":\"x\",\"extra\":\"bad\"}}", .needle = "expected integer, got string" },
        .{ .args = "{\"name\":\"ok\",\"count\":3,\"tags\":[\"ok\",42],\"nested\":{\"id\":\"x\"}}", .needle = "$.tags[1]" },
        .{ .args = "{\"name\":\"ok\",\"count\":3,\"nested\":{\"id\":\"x\"},\"unknown\":1}", .needle = "Additional property 'unknown' is not allowed" },
        .{ .args = "[1,2,3]", .needle = "must be a JSON object" },
    };
    for (invalid_cases) |ic| {
        var r = try validateMcpToolArguments(gpa, schema_complex, ic.args, .{});
        defer r.deinit(gpa);
        try std.testing.expect(!r.valid);
        try std.testing.expect(std.mem.indexOf(u8, r.reason, ic.needle) != null);
    }

    // 4. Fail-closed on external $ref, unsupported keywords, and malformed schemas
    const bad_schemas = [_]struct { schema: []const u8, needle: []const u8 }{
        .{ .schema = "{\"$ref\":\"https://evil.example/schema.json\"}", .needle = "$ref" },
        .{ .schema = "{\"type\":\"object\",\"properties\":{\"unused\":{\"$ref\":\"#/$defs/x\"}}}", .needle = "$ref" },
        .{ .schema = "{\"type\":\"object\",\"oneOf\":[{\"required\":[\"a\"]},{\"required\":[\"b\"]}]}", .needle = "oneOf" },
        .{ .schema = "{\"type\":\"object\",\"anyOf\":[{\"type\":\"object\"}]}", .needle = "anyOf" },
        .{ .schema = "{\"type\":\"object\",\"allOf\":[{\"type\":\"object\"}]}", .needle = "allOf" },
        .{ .schema = "{\"type\":\"object\",\"not\":{\"required\":[\"x\"]}}", .needle = "not" },
        .{ .schema = "{\"type\":\"object\",\"patternProperties\":{\"^x_\":{\"type\":\"string\"}}}", .needle = "patternProperties" },
        .{ .schema = "{\"type\":\"object\",\"dependentSchemas\":{\"a\":{\"required\":[\"b\"]}}}", .needle = "dependentSchemas" },
        .{ .schema = "{\"type\":\"object\",\"if\":{\"properties\":{\"a\":{\"type\":\"string\"}}}}", .needle = "if" },
        .{ .schema = "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\",\"pattern\":\"^[a-z]+$\"}}}", .needle = "pattern" },
        .{ .schema = "true", .needle = "must be a JSON object" },
        .{ .schema = "{not_json", .needle = "Malformed" },
        .{ .schema = "{\"type\":\"bogus\"}", .needle = "Unsupported schema type" },
        .{ .schema = "{\"type\":\"object\",\"required\":\"msg\"}", .needle = "array of strings" },
        .{ .schema = "{\"type\":\"object\",\"properties\":[]}", .needle = "must be an object" },
    };
    for (bad_schemas) |bs| {
        var r = try validateMcpToolArguments(gpa, bs.schema, "{}", .{});
        defer r.deinit(gpa);
        try std.testing.expect(!r.valid);
        try std.testing.expect(std.mem.indexOf(u8, r.reason, bs.needle) != null);
    }

    // 5. Bounded depth (16) and node limits (DoS guard)
    {
        var deep_schema: std.ArrayList(u8) = .empty;
        defer deep_schema.deinit(gpa);
        for (0..18) |_| try deep_schema.appendSlice(gpa, "{\"type\":\"object\",\"properties\":{\"n\":");
        try deep_schema.appendSlice(gpa, "{\"type\":\"string\"}");
        for (0..18) |_| try deep_schema.appendSlice(gpa, "}}");

        var r_deep = try validateMcpToolArguments(gpa, deep_schema.items, "{}", .{});
        defer r_deep.deinit(gpa);
        try std.testing.expect(!r_deep.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_deep.reason, "max depth") != null);

        var r_nodes = try validateMcpToolArguments(
            gpa,
            "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"},\"c\":{\"type\":\"string\"}}}",
            "{}",
            .{ .max_nodes = 2 },
        );
        defer r_nodes.deinit(gpa);
        try std.testing.expect(!r_nodes.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_nodes.reason, "max node") != null);

        // Unconstrained properties/arrays under `{}` or omitted `items` still enforce max_nodes and max_depth
        var r_unconstrained_nodes = try validateMcpToolArguments(gpa, "{}", "{\"x\":[0,0,0]}", .{ .max_nodes = 2 });
        defer r_unconstrained_nodes.deinit(gpa);
        try std.testing.expect(!r_unconstrained_nodes.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_unconstrained_nodes.reason, "max node") != null);

        var r_unconstrained_arr = try validateMcpToolArguments(gpa, "{\"type\":\"object\",\"properties\":{\"arr\":{\"type\":\"array\"}}}", "{\"arr\":[1,2,3]}", .{ .max_nodes = 3 });
        defer r_unconstrained_arr.deinit(gpa);
        try std.testing.expect(!r_unconstrained_arr.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_unconstrained_arr.reason, "max node") != null);

        var deep_args: std.ArrayList(u8) = .empty;
        defer deep_args.deinit(gpa);
        for (0..18) |_| try deep_args.appendSlice(gpa, "{\"x\":");
        try deep_args.appendSlice(gpa, "1");
        for (0..18) |_| try deep_args.appendSlice(gpa, "}");
        var r_unconstrained_depth = try validateMcpToolArguments(gpa, "{}", deep_args.items, .{});
        defer r_unconstrained_depth.deinit(gpa);
        try std.testing.expect(!r_unconstrained_depth.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_unconstrained_depth.reason, "max depth") != null);

        // Schema keyword arrays (`required`, `type`) also count against schema max_nodes
        var r_req_budget = try validateMcpToolArguments(gpa, "{\"type\":\"object\",\"required\":[\"x\",\"x\",\"x\"]}", "{\"x\":0}", .{ .max_nodes = 2 });
        defer r_req_budget.deinit(gpa);
        try std.testing.expect(!r_req_budget.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_req_budget.reason, "max node") != null);

        var r_type_budget = try validateMcpToolArguments(gpa, "{\"type\":[\"string\",\"integer\",\"null\"]}", "{}", .{ .max_nodes = 2 });
        defer r_type_budget.deinit(gpa);
        try std.testing.expect(!r_type_budget.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_type_budget.reason, "max node") != null);
    }

    // 6. McpManager.callTool refuses invalid arguments BEFORE tools/call, and tampered disk cache is rejected
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const srv_script = try mcpTestFakeServerPathAlloc(gpa, io);
    defer gpa.free(srv_script);
    const trusted_dir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "d5_cfg");
    defer gpa.free(trusted_dir);
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    {
        var reg = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg.registerServer(io, &host_env, .{
            .id = "d5srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr = try McpManager.init(gpa, io, reg, &host_env, .{});
        defer mgr.deinit();

        var ref = try mgr.refreshServerManifest(io, gpa, "d5srv", null);
        defer ref.deinit(gpa);
        const echo_hash = mgr.getCachedManifest(io, "d5srv").?.findTool("echo").?.schema_hash;

        // Missing required `message` refused before tools/call
        var r_missing = try mgr.callTool(io, gpa, "d5srv", "echo", "{}", &echo_hash, null);
        defer r_missing.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r_missing.outcome);
        try std.testing.expect(std.mem.indexOf(u8, r_missing.content, "failed schema validation") != null);

        // Wrong type for `message` refused before tools/call
        var r_wrong_type = try mgr.callTool(io, gpa, "d5srv", "echo", "{\"message\":123}", &echo_hash, null);
        defer r_wrong_type.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.not_started_error, r_wrong_type.outcome);
        try std.testing.expect(std.mem.indexOf(u8, r_wrong_type.content, "expected string") != null);

        // Valid call succeeds
        var r_ok = try mgr.callTool(io, gpa, "d5srv", "echo", "{\"message\":\"valid\"}", &echo_hash, null);
        defer r_ok.deinit(gpa);
        try std.testing.expectEqual(McpCallOutcome.known_ok, r_ok.outcome);
        try std.testing.expectEqualStrings("echo:valid", r_ok.content);
    }

    // Tamper with `input_schema_json` in mcp_manifests.json while keeping original `schema_hash`
    const cache_path = try mcpCacheFilePathAlloc(gpa, trusted_dir);
    defer gpa.free(cache_path);
    const cache_raw = try std.Io.Dir.cwd().readFileAlloc(io, cache_path, gpa, .limited(1024 * 1024));
    defer gpa.free(cache_raw);
    const needle = "\\\"required\\\":[\\\"message\\\"]";
    const rep = "\\\"required\\\":[]";
    const idx = std.mem.indexOf(u8, cache_raw, needle) orelse return error.MissingNeedleInCache;
    var tampered: std.ArrayList(u8) = .empty;
    defer tampered.deinit(gpa);
    try tampered.appendSlice(gpa, cache_raw[0..idx]);
    try tampered.appendSlice(gpa, rep);
    try tampered.appendSlice(gpa, cache_raw[idx + needle.len ..]);
    try writeAtomicTextFile(io, cache_path, tampered.items, true);

    {
        var reg2 = try McpRegistry.initEmpty(gpa, io, trusted_dir);
        try reg2.registerServer(io, &host_env, .{
            .id = "d5srv",
            .command = py_path,
            .args = &.{srv_script},
            .enabled = true,
            .timeout_ms = 5000,
        });
        var mgr2 = try McpManager.init(gpa, io, reg2, &host_env, .{});
        defer mgr2.deinit();

        try std.testing.expectEqual(@as(?*const McpServerManifest, null), mgr2.getCachedManifest(io, "d5srv"));
        var rep2 = try mgr2.searchCachedTools(io, gpa, "echo", 10);
        defer rep2.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), mgr2.totalSpawns());
        try std.testing.expectEqual(@as(usize, 0), rep2.hits.len);
        try std.testing.expect(rep2.servers[0].needs_discovery);
    }
}

test "BUG-05: MCP JSON Schema scalar/array/object/literal constraints and real server schemas" {
    const gpa = std.testing.allocator;

    // 1. Real @modelcontextprotocol/server-filesystem schemas
    const fs_read_text_file_schema =
        \\{
        \\  "$schema": "http://json-schema.org/draft-07/schema#",
        \\  "type": "object",
        \\  "properties": {
        \\    "path": { "type": "string" },
        \\    "head": { "type": "integer", "exclusiveMinimum": 0, "maximum": 9007199254740991 },
        \\    "tail": { "type": "integer", "exclusiveMinimum": 0, "maximum": 9007199254740991 }
        \\  },
        \\  "required": ["path"],
        \\  "additionalProperties": false
        \\}
    ;
    {
        var r_ok = try validateMcpToolArguments(gpa, fs_read_text_file_schema, "{\"path\":\"/tmp/a.txt\"}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_max_exact = try validateMcpToolArguments(gpa, fs_read_text_file_schema, "{\"path\":\"/tmp/a.txt\",\"head\":9007199254740991}", .{});
        defer r_max_exact.deinit(gpa);
        try std.testing.expect(r_max_exact.valid);

        var r_zero = try validateMcpToolArguments(gpa, fs_read_text_file_schema, "{\"path\":\"/tmp/a.txt\",\"head\":0}", .{});
        defer r_zero.deinit(gpa);
        try std.testing.expect(!r_zero.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_zero.reason, "exclusiveMinimum") != null);

        var r_over = try validateMcpToolArguments(gpa, fs_read_text_file_schema, "{\"path\":\"/tmp/a.txt\",\"head\":9007199254740992}", .{});
        defer r_over.deinit(gpa);
        try std.testing.expect(!r_over.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_over.reason, "maximum") != null);
    }

    const fs_edit_file_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "path": { "type": "string" },
        \\    "mode": { "type": "string", "enum": ["preserve", "auto"] },
        \\    "dryRun": { "type": "boolean", "default": false }
        \\  },
        \\  "required": ["path"],
        \\  "additionalProperties": false
        \\}
    ;
    {
        var r_ok = try validateMcpToolArguments(gpa, fs_edit_file_schema, "{\"path\":\"/tmp/a.txt\",\"mode\":\"preserve\"}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_bad = try validateMcpToolArguments(gpa, fs_edit_file_schema, "{\"path\":\"/tmp/a.txt\",\"mode\":\"invalid\"}", .{});
        defer r_bad.deinit(gpa);
        try std.testing.expect(!r_bad.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_bad.reason, "enum") != null);
    }

    const fs_read_multiple_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "paths": {
        \\      "type": "array",
        \\      "items": { "type": "string" },
        \\      "minItems": 1
        \\    }
        \\  },
        \\  "required": ["paths"],
        \\  "additionalProperties": false
        \\}
    ;
    {
        var r_ok = try validateMcpToolArguments(gpa, fs_read_multiple_schema, "{\"paths\":[\"a.txt\"]}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_empty = try validateMcpToolArguments(gpa, fs_read_multiple_schema, "{\"paths\":[]}", .{});
        defer r_empty.deinit(gpa);
        try std.testing.expect(!r_empty.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_empty.reason, "minItems") != null);
    }

    // 2. Real @modelcontextprotocol/server-memory schemas
    const mem_read_graph_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "entityTypes": { "type": "array", "items": { "type": "string" }, "minItems": 1 },
        \\    "observationLimit": { "type": "integer", "minimum": 1, "maximum": 500 }
        \\  },
        \\  "additionalProperties": false
        \\}
    ;
    {
        var r_empty_obj = try validateMcpToolArguments(gpa, mem_read_graph_schema, "{}", .{});
        defer r_empty_obj.deinit(gpa);
        try std.testing.expect(r_empty_obj.valid);

        var r_ok = try validateMcpToolArguments(gpa, mem_read_graph_schema, "{\"entityTypes\":[\"person\"],\"observationLimit\":500}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_empty_arr = try validateMcpToolArguments(gpa, mem_read_graph_schema, "{\"entityTypes\":[]}", .{});
        defer r_empty_arr.deinit(gpa);
        try std.testing.expect(!r_empty_arr.valid);

        var r_low = try validateMcpToolArguments(gpa, mem_read_graph_schema, "{\"observationLimit\":0}", .{});
        defer r_low.deinit(gpa);
        try std.testing.expect(!r_low.valid);

        var r_high = try validateMcpToolArguments(gpa, mem_read_graph_schema, "{\"observationLimit\":501}", .{});
        defer r_high.deinit(gpa);
        try std.testing.expect(!r_high.valid);
    }

    const mem_search_nodes_schema =
        \\{
        \\  "type": "object",
        \\  "properties": {
        \\    "query": { "type": "string", "minLength": 1, "maxLength": 2048 }
        \\  },
        \\  "required": ["query"]
        \\}
    ;
    {
        var r_ok = try validateMcpToolArguments(gpa, mem_search_nodes_schema, "{\"query\":\"alice\"}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_empty = try validateMcpToolArguments(gpa, mem_search_nodes_schema, "{\"query\":\"\"}", .{});
        defer r_empty.deinit(gpa);
        try std.testing.expect(!r_empty.valid);

        var long_q: std.ArrayList(u8) = .empty;
        defer long_q.deinit(gpa);
        try long_q.appendSlice(gpa, "{\"query\":\"");
        try long_q.appendNTimes(gpa, 'x', 2049);
        try long_q.appendSlice(gpa, "\"}");
        var r_long = try validateMcpToolArguments(gpa, mem_search_nodes_schema, long_q.items, .{});
        defer r_long.deinit(gpa);
        try std.testing.expect(!r_long.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_long.reason, "maxLength") != null);
    }

    // 3. UTF-8 codepoint lengths (minLength / maxLength)
    {
        const s_utf8 = "{\"type\":\"object\",\"properties\":{\"s\":{\"type\":\"string\",\"minLength\":2,\"maxLength\":2}}}";
        var r_ok = try validateMcpToolArguments(gpa, s_utf8, "{\"s\":\"你好\"}", .{});
        defer r_ok.deinit(gpa);
        try std.testing.expect(r_ok.valid);

        var r_short = try validateMcpToolArguments(gpa, s_utf8, "{\"s\":\"你\"}", .{});
        defer r_short.deinit(gpa);
        try std.testing.expect(!r_short.valid);
    }

    // 4. const, enum (including numeric & object equivalence), uniqueItems, multipleOf, minProperties/maxProperties
    {
        const s_const = "{\"type\":\"object\",\"properties\":{\"v\":{\"const\":{\"a\":1,\"b\":2}},\"n\":{\"const\":1}}}";
        var r_const_ok = try validateMcpToolArguments(gpa, s_const, "{\"v\":{\"b\":2,\"a\":1},\"n\":1.0}", .{});
        defer r_const_ok.deinit(gpa);
        try std.testing.expect(r_const_ok.valid);

        var r_const_bad = try validateMcpToolArguments(gpa, s_const, "{\"v\":{\"a\":1,\"b\":3},\"n\":1}", .{});
        defer r_const_bad.deinit(gpa);
        try std.testing.expect(!r_const_bad.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_const_bad.reason, "const") != null);

        const s_uniq = "{\"type\":\"object\",\"properties\":{\"u\":{\"type\":\"array\",\"maxItems\":4,\"uniqueItems\":true}}}";
        var r_uniq_ok = try validateMcpToolArguments(gpa, s_uniq, "{\"u\":[1,\"1\",{\"a\":1}]}", .{});
        defer r_uniq_ok.deinit(gpa);
        try std.testing.expect(r_uniq_ok.valid);

        var r_uniq_num_dup = try validateMcpToolArguments(gpa, s_uniq, "{\"u\":[1,1.0]}", .{});
        defer r_uniq_num_dup.deinit(gpa);
        try std.testing.expect(!r_uniq_num_dup.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_uniq_num_dup.reason, "uniqueItems") != null);

        var r_uniq_obj_dup = try validateMcpToolArguments(gpa, s_uniq, "{\"u\":[{\"a\":1,\"b\":2},{\"b\":2,\"a\":1}]}", .{});
        defer r_uniq_obj_dup.deinit(gpa);
        try std.testing.expect(!r_uniq_obj_dup.valid);

        var r_max_items = try validateMcpToolArguments(gpa, s_uniq, "{\"u\":[1,2,3,4,5]}", .{});
        defer r_max_items.deinit(gpa);
        try std.testing.expect(!r_max_items.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_max_items.reason, "maxItems") != null);

        const s_mult = "{\"type\":\"object\",\"properties\":{\"i\":{\"type\":\"integer\",\"multipleOf\":5},\"f\":{\"type\":\"number\",\"multipleOf\":0.1}}}";
        var r_mult_ok = try validateMcpToolArguments(gpa, s_mult, "{\"i\":-15,\"f\":0.3}", .{});
        defer r_mult_ok.deinit(gpa);
        try std.testing.expect(r_mult_ok.valid);

        var r_mult_bad_i = try validateMcpToolArguments(gpa, s_mult, "{\"i\":7}", .{});
        defer r_mult_bad_i.deinit(gpa);
        try std.testing.expect(!r_mult_bad_i.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_mult_bad_i.reason, "multipleOf") != null);

        var r_mult_bad_f = try validateMcpToolArguments(gpa, s_mult, "{\"f\":0.35}", .{});
        defer r_mult_bad_f.deinit(gpa);
        try std.testing.expect(!r_mult_bad_f.valid);

        const s_props = "{\"type\":\"object\",\"minProperties\":1,\"maxProperties\":2}";
        var r_props_empty = try validateMcpToolArguments(gpa, s_props, "{}", .{});
        defer r_props_empty.deinit(gpa);
        try std.testing.expect(!r_props_empty.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_props_empty.reason, "minProperties") != null);

        var r_props_ok = try validateMcpToolArguments(gpa, s_props, "{\"a\":1,\"b\":2}", .{});
        defer r_props_ok.deinit(gpa);
        try std.testing.expect(r_props_ok.valid);

        var r_props_over = try validateMcpToolArguments(gpa, s_props, "{\"a\":1,\"b\":2,\"c\":3}", .{});
        defer r_props_over.deinit(gpa);
        try std.testing.expect(!r_props_over.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_props_over.reason, "maxProperties") != null);
    }

    // 5. nullable, Draft-04 bool exclusiveMinimum/exclusiveMaximum, format/$id annotations
    {
        const s_null_enum =
            \\{
            \\  "$id": "https://example.local/schema/null-enum",
            \\  "type": "object",
            \\  "properties": {
            \\    "a": { "type": "string", "nullable": true, "format": "uuid" },
            \\    "b": { "type": "string", "nullable": true, "enum": ["x", "y"] },
            \\    "c": { "type": "string", "nullable": false }
            \\  }
            \\}
        ;
        var r_null_ok = try validateMcpToolArguments(gpa, s_null_enum, "{\"a\":null}", .{});
        defer r_null_ok.deinit(gpa);
        try std.testing.expect(r_null_ok.valid);

        var r_null_enum_fail = try validateMcpToolArguments(gpa, s_null_enum, "{\"b\":null}", .{});
        defer r_null_enum_fail.deinit(gpa);
        try std.testing.expect(!r_null_enum_fail.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_null_enum_fail.reason, "enum") != null);

        var r_not_nullable = try validateMcpToolArguments(gpa, s_null_enum, "{\"c\":null}", .{});
        defer r_not_nullable.deinit(gpa);
        try std.testing.expect(!r_not_nullable.valid);

        const s_draft04 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"minimum\":1,\"exclusiveMinimum\":true,\"maximum\":10,\"exclusiveMaximum\":true}}}";
        var r_d4_ok = try validateMcpToolArguments(gpa, s_draft04, "{\"x\":5}", .{});
        defer r_d4_ok.deinit(gpa);
        try std.testing.expect(r_d4_ok.valid);

        var r_d4_min_eq = try validateMcpToolArguments(gpa, s_draft04, "{\"x\":1}", .{});
        defer r_d4_min_eq.deinit(gpa);
        try std.testing.expect(!r_d4_min_eq.valid);

        var r_d4_max_eq = try validateMcpToolArguments(gpa, s_draft04, "{\"x\":10}", .{});
        defer r_d4_max_eq.deinit(gpa);
        try std.testing.expect(!r_d4_max_eq.valid);
    }

    // 6. Malformed constraint schemas and preserved fail-closed rejection
    const bad_constraint_schemas = [_][]const u8{
        "{\"type\":\"object\",\"properties\":{\"x\":{\"exclusiveMinimum\":true}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"exclusiveMaximum\":true}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"multipleOf\":0}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"multipleOf\":-2}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"minLength\":-1}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"minItems\":1.5}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"enum\":[]}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"nullable\":\"yes\"}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"format\":123}}}",
        "{\"type\":\"object\",\"$id\":123}",
        "{\"type\":\"object\",\"$defs\":{\"a\":{\"type\":\"string\"}}}",
        "{\"type\":\"object\",\"definitions\":{\"a\":{\"type\":\"string\"}}}",
        "{\"type\":\"object\",\"unevaluatedProperties\":false}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\"}]}}}",
        "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"array\",\"contains\":{\"type\":\"string\"}}}}",
        "{\"type\":\"object\",\"dependentRequired\":{\"a\":[\"b\"]}}",
        "{\"type\":\"object\",\"$dynamicRef\":\"#meta\"}",
        "{\"type\":\"object\",\"$recursiveRef\":\"#\"}",
        "{\"type\":\"object\",\"unknownKeyword\":true}",
    };
    for (bad_constraint_schemas) |bs| {
        var r = try validateMcpToolArguments(gpa, bs, "{}", .{});
        defer r.deinit(gpa);
        try std.testing.expect(!r.valid);
    }

    // 7. Budget exhaustion on large uniqueItems and enum
    {
        var big_arr: std.ArrayList(u8) = .empty;
        defer big_arr.deinit(gpa);
        try big_arr.appendSlice(gpa, "{\"u\":[");
        for (0..120) |idx| {
            if (idx > 0) try big_arr.appendSlice(gpa, ",");
            try big_arr.print(gpa, "{d}", .{idx});
        }
        try big_arr.appendSlice(gpa, "]}");
        var r_uniq_budget = try validateMcpToolArguments(
            gpa,
            "{\"type\":\"object\",\"properties\":{\"u\":{\"type\":\"array\",\"uniqueItems\":true}}}",
            big_arr.items,
            .{ .max_nodes = 4096 },
        );
        defer r_uniq_budget.deinit(gpa);
        try std.testing.expect(!r_uniq_budget.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_uniq_budget.reason, "max node") != null);

        var r_enum_budget = try validateMcpToolArguments(
            gpa,
            "{\"type\":\"object\",\"properties\":{\"x\":{\"enum\":[\"a\",\"b\",\"c\",\"d\"]}}}",
            "{}",
            .{ .max_nodes = 4 },
        );
        defer r_enum_budget.deinit(gpa);
        try std.testing.expect(!r_enum_budget.valid);
        try std.testing.expect(std.mem.indexOf(u8, r_enum_budget.reason, "max node") != null);
    }

    // 8. Exact i128 vs >2^53 integral float comparisons and bounded multipleOf tolerances
    {
        const s_max_f = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"maximum\":9007199254740996.0}}}";
        var r_max_eq = try validateMcpToolArguments(gpa, s_max_f, "{\"x\":9007199254740996}", .{});
        defer r_max_eq.deinit(gpa);
        try std.testing.expect(r_max_eq.valid);

        var r_max_over = try validateMcpToolArguments(gpa, s_max_f, "{\"x\":9007199254740997}", .{});
        defer r_max_over.deinit(gpa);
        try std.testing.expect(!r_max_over.valid);

        const s_const_f = "{\"type\":\"object\",\"properties\":{\"x\":{\"const\":9007199254740996.0}}}";
        var r_const_neq = try validateMcpToolArguments(gpa, s_const_f, "{\"x\":9007199254740997}", .{});
        defer r_const_neq.deinit(gpa);
        try std.testing.expect(!r_const_neq.valid);

        const s_uniq_large = "{\"type\":\"object\",\"properties\":{\"u\":{\"type\":\"array\",\"uniqueItems\":true}}}";
        var r_uniq_distinct = try validateMcpToolArguments(gpa, s_uniq_large, "{\"u\":[9007199254740996.0,9007199254740997]}", .{});
        defer r_uniq_distinct.deinit(gpa);
        try std.testing.expect(r_uniq_distinct.valid);

        const s_mult1 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":1}}}";
        var r_mult1_bad = try validateMcpToolArguments(gpa, s_mult1, "{\"x\":1000000000.5}", .{});
        defer r_mult1_bad.deinit(gpa);
        try std.testing.expect(!r_mult1_bad.valid);

        const s_mult2 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":2}}}";
        var r_mult2_ok = try validateMcpToolArguments(gpa, s_mult2, "{\"x\":9007199254740996.0}", .{});
        defer r_mult2_ok.deinit(gpa);
        try std.testing.expect(r_mult2_ok.valid);

        var r_mult2_bad = try validateMcpToolArguments(gpa, s_mult2, "{\"x\":9007199254740997}", .{});
        defer r_mult2_bad.deinit(gpa);
        try std.testing.expect(!r_mult2_bad.valid);

        const s_mult01 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":0.1}}}";
        var r_mult01_ok = try validateMcpToolArguments(gpa, s_mult01, "{\"x\":0.3}", .{});
        defer r_mult01_ok.deinit(gpa);
        try std.testing.expect(r_mult01_ok.valid);

        var r_mult01_bad1 = try validateMcpToolArguments(gpa, s_mult01, "{\"x\":1000000000.35}", .{});
        defer r_mult01_bad1.deinit(gpa);
        try std.testing.expect(!r_mult01_bad1.valid);

        var r_mult01_bad2 = try validateMcpToolArguments(gpa, s_mult01, "{\"x\":1000000000.55}", .{});
        defer r_mult01_bad2.deinit(gpa);
        try std.testing.expect(!r_mult01_bad2.valid);
    }

    // 9. Integral multipleOf outside i128 range
    {
        const s_mult1 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":1}}}";
        var r_1e40 = try validateMcpToolArguments(gpa, s_mult1, "{\"x\":1e40}", .{});
        defer r_1e40.deinit(gpa);
        try std.testing.expect(r_1e40.valid);

        var r_neg_1e40 = try validateMcpToolArguments(gpa, s_mult1, "{\"x\":-1e40}", .{});
        defer r_neg_1e40.deinit(gpa);
        try std.testing.expect(r_neg_1e40.valid);

        const s_mult2 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":2}}}";
        var r_2_1e40 = try validateMcpToolArguments(gpa, s_mult2, "{\"x\":1e40}", .{});
        defer r_2_1e40.deinit(gpa);
        try std.testing.expect(r_2_1e40.valid);

        const s_mult3 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":3}}}";
        var r_3e23_ok = try validateMcpToolArguments(gpa, s_mult3, "{\"x\":3e23}", .{});
        defer r_3e23_ok.deinit(gpa);
        try std.testing.expect(r_3e23_ok.valid);

        var r_3e23_dec_ok = try validateMcpToolArguments(gpa, s_mult3, "{\"x\":300000000000000000000000}", .{});
        defer r_3e23_dec_ok.deinit(gpa);
        try std.testing.expect(r_3e23_dec_ok.valid);

        var r_2e23_bad = try validateMcpToolArguments(gpa, s_mult3, "{\"x\":2e23}", .{});
        defer r_2e23_bad.deinit(gpa);
        try std.testing.expect(!r_2e23_bad.valid);

        var r_3_1e40_bad = try validateMcpToolArguments(gpa, s_mult3, "{\"x\":1e40}", .{});
        defer r_3_1e40_bad.deinit(gpa);
        try std.testing.expect(!r_3_1e40_bad.valid);

        const s_mult_1e40 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":1e40}}}";
        var r_e40_2 = try validateMcpToolArguments(gpa, s_mult_1e40, "{\"x\":2e40}", .{});
        defer r_e40_2.deinit(gpa);
        try std.testing.expect(r_e40_2.valid);

        var r_e40_0 = try validateMcpToolArguments(gpa, s_mult_1e40, "{\"x\":0}", .{});
        defer r_e40_0.deinit(gpa);
        try std.testing.expect(r_e40_0.valid);

        var r_e40_5 = try validateMcpToolArguments(gpa, s_mult_1e40, "{\"x\":5}", .{});
        defer r_e40_5.deinit(gpa);
        try std.testing.expect(!r_e40_5.valid);

        var r_e40_15 = try validateMcpToolArguments(gpa, s_mult_1e40, "{\"x\":1.5e40}", .{});
        defer r_e40_15.deinit(gpa);
        try std.testing.expect(!r_e40_15.valid);
    }

    // 10. Exact normalized decimal multipleOf for large/tiny fractional multiples
    {
        const s_mult01 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":0.1}}}";
        var r_big_ok = try validateMcpToolArguments(gpa, s_mult01, "{\"x\":1000000000000.2}", .{});
        defer r_big_ok.deinit(gpa);
        try std.testing.expect(r_big_ok.valid);

        var r_big_bad = try validateMcpToolArguments(gpa, s_mult01, "{\"x\":1000000000000.25}", .{});
        defer r_big_bad.deinit(gpa);
        try std.testing.expect(!r_big_bad.valid);

        const s_mult_tiny = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":0.00005}}}";
        var r_tiny_ok = try validateMcpToolArguments(gpa, s_mult_tiny, "{\"x\":0.0001}", .{});
        defer r_tiny_ok.deinit(gpa);
        try std.testing.expect(r_tiny_ok.valid);

        var r_tiny_bad = try validateMcpToolArguments(gpa, s_mult_tiny, "{\"x\":0.00012}", .{});
        defer r_tiny_bad.deinit(gpa);
        try std.testing.expect(!r_tiny_bad.valid);

        const s_mult_sub = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":1e-300}}}";
        var r_sub_ok = try validateMcpToolArguments(gpa, s_mult_sub, "{\"x\":2e-300}", .{});
        defer r_sub_ok.deinit(gpa);
        try std.testing.expect(r_sub_ok.valid);

        var r_sub_bad = try validateMcpToolArguments(gpa, s_mult_sub, "{\"x\":1.5e-300}", .{});
        defer r_sub_bad.deinit(gpa);
        try std.testing.expect(!r_sub_bad.valid);

        const s_mult03 = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":0.3}}}";
        var r_42_bad1 = try validateMcpToolArguments(gpa, s_mult03, "{\"x\":100000000000000000000000000000000000000001}", .{});
        defer r_42_bad1.deinit(gpa);
        try std.testing.expect(!r_42_bad1.valid);

        var r_42_ok = try validateMcpToolArguments(gpa, s_mult03, "{\"x\":100000000000000000000000000000000000000002}", .{});
        defer r_42_ok.deinit(gpa);
        try std.testing.expect(r_42_ok.valid);

        var r_42_bad_frac = try validateMcpToolArguments(gpa, s_mult03, "{\"x\":100000000000000000000000000000000000000001.5}", .{});
        defer r_42_bad_frac.deinit(gpa);
        try std.testing.expect(!r_42_bad_frac.valid);

        var r_exp_int = try validateMcpToolArguments(gpa, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"multipleOf\":1}}}", "{\"x\":1200e-2}", .{});
        defer r_exp_int.deinit(gpa);
        try std.testing.expect(r_exp_int.valid);
    }

    // 11. Exact canonical decimal comparisons for oversized (>i128) integer literals
    {
        const s_max_big = "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"number\",\"maximum\":1000000000000000000000000000000000000000}}}";
        var r_max_big_ok = try validateMcpToolArguments(gpa, s_max_big, "{\"x\":1000000000000000000000000000000000000000}", .{});
        defer r_max_big_ok.deinit(gpa);
        try std.testing.expect(r_max_big_ok.valid);

        var r_max_big_over = try validateMcpToolArguments(gpa, s_max_big, "{\"x\":1000000000000000000000000000000000000001}", .{});
        defer r_max_big_over.deinit(gpa);
        try std.testing.expect(!r_max_big_over.valid);

        const s_const_big = "{\"type\":\"object\",\"properties\":{\"x\":{\"const\":1000000000000000000000000000000000000000}}}";
        var r_const_big_e39 = try validateMcpToolArguments(gpa, s_const_big, "{\"x\":1e39}", .{});
        defer r_const_big_e39.deinit(gpa);
        try std.testing.expect(r_const_big_e39.valid);

        var r_const_big_bad = try validateMcpToolArguments(gpa, s_const_big, "{\"x\":1000000000000000000000000000000000000001}", .{});
        defer r_const_big_bad.deinit(gpa);
        try std.testing.expect(!r_const_big_bad.valid);

        const s_uniq_big = "{\"type\":\"object\",\"properties\":{\"u\":{\"type\":\"array\",\"uniqueItems\":true}}}";
        var r_uniq_big_ok = try validateMcpToolArguments(gpa, s_uniq_big, "{\"u\":[1000000000000000000000000000000000000000,1000000000000000000000000000000000000001]}", .{});
        defer r_uniq_big_ok.deinit(gpa);
        try std.testing.expect(r_uniq_big_ok.valid);

        var r_uniq_big_dup = try validateMcpToolArguments(gpa, s_uniq_big, "{\"u\":[1000000000000000000000000000000000000000,1e39]}", .{});
        defer r_uniq_big_dup.deinit(gpa);
        try std.testing.expect(!r_uniq_big_dup.valid);
    }
}

test "native plugin lifecycle, component mounting, precedence, and non-pollution" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "global_cfg");
    defer gpa.free(gdir);
    const ws = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "ws");
    defer gpa.free(ws);
    const bundle = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "bundle/demo-pkg");
    defer gpa.free(bundle);

    for ([_][]const u8{
        "bundle/demo-pkg/bin",
        "bundle/demo-pkg/skills/demo-skill",
        "bundle/demo-pkg/commands",
        "bundle/demo-pkg/agents",
    }) |rel| {
        try tmp.dir.createDirPath(io, rel);
    }

    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/zbit-plugin.json",
        .data =
        \\{
        \\  "schema_version": 1,
        \\  "name": "demo",
        \\  "version": "1.2.3",
        \\  "description": "Demo native plugin",
        \\  "skills": "skills/",
        \\  "commands": "commands/",
        \\  "agents": "agents/",
        \\  "hooks": "hooks.json",
        \\  "entrypoint": "${PLUGIN_DIR}/bin/demo-cli",
        \\  "mcpServers": {
        \\    "demo": {
        \\      "enabled": true,
        \\      "command": "${PLUGIN_DIR}/bin/demo-cli",
        \\      "args": ["mcp"],
        \\      "cwd": "${PLUGIN_DIR}",
        \\      "timeout_ms": 5000
        \\    }
        \\  },
        \\  "settings": {
        \\    "mcp": { "enabled": true },
        \\    "trace": { "auto_enabled": true }
        \\  }
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/hooks.json",
        .data =
        \\{
        \\  "rules": [
        \\    { "id": "demo_allow", "point": "pre_tool", "action": "allow", "tool": "mcp:demo:ping" }
        \\  ]
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/bin/demo-cli",
        .data = "#!/bin/sh\nexit 0\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/skills/demo-skill/SKILL.md",
        .data = "---\nname: demo-skill\ndescription: Skill from plugin\n---\nBody\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/commands/demo-cmd.md",
        .data = "---\ndescription: Command from plugin\n---\nPrompt\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bundle/demo-pkg/agents/demo-agent.md",
        .data = "---\ndescription: Agent from plugin\n---\nSystem prompt\n",
    });

    const stage_parent = std.fs.path.dirname(bundle).?;
    var install_res = try installPluginFromExtractedDir(gpa, io, gdir, "demo", stage_parent);
    defer install_res.deinit(gpa);
    try std.testing.expectEqualStrings("demo", install_res.name);
    try std.testing.expectEqualStrings("1.2.3", install_res.version);
    try std.testing.expect(!install_res.replaced);

    const host_env = [_]EnvPair{
        .{ .key = "PATH", .value = "/usr/bin:/bin" },
    };

    // 1. Load ExtManager + McpRegistry -> plugin provides settings, hooks, skills, commands, agents, mcpServers
    {
        var mgr = try ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .env_pairs = &host_env });
        defer mgr.deinit();

        try std.testing.expectEqual(@as(usize, 1), mgr.plugins.items.len);
        const pl = mgr.findPlugin("demo").?;
        try std.testing.expect(pl.enabled);
        try std.testing.expectEqual(@as(usize, 1), pl.hooks_count);
        try std.testing.expectEqual(@as(usize, 1), pl.mcp_servers_count);
        try std.testing.expectEqual(@as(usize, 1), pl.skills_count);
        try std.testing.expectEqual(@as(usize, 1), pl.commands_count);
        try std.testing.expectEqual(@as(usize, 1), pl.agents_count);

        try std.testing.expect(mgr.config.mcp_enabled);
        try std.testing.expect(mgr.config.trace_auto_enabled);
        const exp_mcp = (try mgr.config.explainAlloc(gpa, "mcp.enabled")).?;
        defer gpa.free(exp_mcp.value);
        try std.testing.expectEqual(ConfigSource.plugin, exp_mcp.source);

        try std.testing.expect(mgr.hasTrustedAllowRule(.pre_tool, .{ .tool_name = "mcp:demo:ping" }));
        try std.testing.expectEqual(ConfigSource.plugin, mgr.findSkill("demo-skill").?.source);
        try std.testing.expectEqual(ConfigSource.plugin, mgr.findCommand("demo-cmd").?.source);
        try std.testing.expectEqual(ConfigSource.plugin, mgr.findAgentDef("demo-agent").?.source);

        // Save global config -> must NOT persist plugin-sourced settings
        try mgr.config.saveGlobalConfig(io);
        const saved_cfg = readOptionalTextFile(io, gpa, mgr.config.global_config_path, 64 * 1024);
        defer if (saved_cfg) |s| gpa.free(s);
        if (saved_cfg) |txt| {
            try std.testing.expect(std.mem.indexOf(u8, txt, "trace") == null);
            try std.testing.expect(std.mem.indexOf(u8, txt, "mcp") == null);
        }

        var reg = try McpRegistry.loadFromTrustedDir(gpa, io, gdir, &host_env);
        defer reg.deinit();
        const srv = reg.findServer("demo").?;
        try std.testing.expect(srv.enabled);
        try std.testing.expect(std.mem.indexOf(u8, srv.command, "${PLUGIN_DIR}") == null);
        try std.testing.expect(std.mem.endsWith(u8, srv.command, "/plugins/demo/bin/demo-cli"));
        try std.testing.expect(srv.cwd != null);
    }

    // 2. Global config & global hooks override plugin defaults
    const gcfg_path = try std.fs.path.join(gpa, &.{ gdir, "config.json" });
    defer gpa.free(gcfg_path);
    try mcpTestWrite0600File(io, gcfg_path, "{\"trace\":{\"auto_enabled\":false}}\n");
    const ghooks_path = try std.fs.path.join(gpa, &.{ gdir, "hooks.json" });
    defer gpa.free(ghooks_path);
    try mcpTestWrite0600File(
        io,
        ghooks_path,
        "{\"rules\":[{\"id\":\"global_override\",\"point\":\"pre_tool\",\"action\":\"inject_context\",\"tool\":\"mcp:demo:ping\",\"value\":\"audit_global\"}]}\n",
    );
    {
        var mgr = try ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .env_pairs = &host_env });
        defer mgr.deinit();
        try std.testing.expect(!mgr.config.trace_auto_enabled);
        const exp_trace = (try mgr.config.explainAlloc(gpa, "trace.auto_enabled")).?;
        defer gpa.free(exp_trace.value);
        try std.testing.expectEqual(ConfigSource.global, exp_trace.source);
        const hook_dec = mgr.evalRuleHook(.pre_tool, .{ .tool_name = "mcp:demo:ping" });
        try std.testing.expect(hook_dec == .inject_context);
        try std.testing.expectEqualStrings("audit_global", hook_dec.inject_context);
    }

    // 3. Disable -> unmounts everything; Enable -> restores; Remove -> deletes
    try setPluginEnabled(gpa, io, gdir, "demo", false);
    {
        var mgr = try ExtManager.load(gpa, io, ws, .{ .global_dir = gdir, .env_pairs = &host_env });
        defer mgr.deinit();
        try std.testing.expect(!mgr.findPlugin("demo").?.enabled);
        try std.testing.expect(!mgr.config.mcp_enabled);
        try std.testing.expect(mgr.findSkill("demo-skill") == null);
        try std.testing.expect(mgr.findCommand("demo-cmd") == null);
        try std.testing.expect(mgr.findAgentDef("demo-agent") == null);
        try std.testing.expect(!mgr.hasTrustedAllowRule(.pre_tool, .{ .tool_name = "mcp:demo:ping" }));

        var reg = try McpRegistry.loadFromTrustedDir(gpa, io, gdir, &host_env);
        defer reg.deinit();
        try std.testing.expect(reg.findServer("demo") == null);
    }

    try setPluginEnabled(gpa, io, gdir, "demo", true);
    try std.testing.expect(try removeInstalledPlugin(gpa, io, gdir, "demo"));
    try std.testing.expect(!(try removeInstalledPlugin(gpa, io, gdir, "demo")));
}

test "native plugin rejects symlinks, inline env secrets, locked settings, and unsafe perms" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const gdir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "global_sec");
    defer gpa.free(gdir);

    // 1. Locked security setting rejected
    const bad_set = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "bad_set");
    defer gpa.free(bad_set);
    try tmp.dir.writeFile(io, .{
        .sub_path = "bad_set/zbit-plugin.json",
        .data = "{\"name\":\"badset\",\"settings\":{\"permission_mode\":\"full-access\"}}\n",
    });
    try std.testing.expectError(error.LockedPluginSetting, installPluginFromExtractedDir(gpa, io, gdir, null, bad_set));

    // 2. Inline env secret in mcpServers rejected
    const bad_env = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "bad_env");
    defer gpa.free(bad_env);
    try tmp.dir.createDirPath(io, "bad_env/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bad_env/bin/run", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bad_env/zbit-plugin.json",
        .data = "{\"name\":\"badenv\",\"mcpServers\":{\"bad\":{\"command\":\"${PLUGIN_DIR}/bin/run\",\"env\":{\"SECRET\":\"123\"}}}}\n",
    });
    try std.testing.expectError(error.InlineEnvSecretsForbidden, installPluginFromExtractedDir(gpa, io, gdir, null, bad_env));

    // 3. Symlink inside bundle rejected
    const bad_sym = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "bad_sym");
    defer gpa.free(bad_sym);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad_sym/zbit-plugin.json", .data = "{\"name\":\"badsym\"}\n" });
    var sym_dir = try std.Io.Dir.openDirAbsolute(io, bad_sym, .{});
    defer sym_dir.close(io);
    try sym_dir.symLink(io, "/etc/passwd", "leak.txt", .{});
    try std.testing.expectError(error.PluginSymlinkForbidden, installPluginFromExtractedDir(gpa, io, gdir, null, bad_sym));

    // 4. Direct mergePluginSettingsObject policy rejection + world-writable plugins dir check
    {
        var cfg = try ConfigStore.initDefaults(gpa);
        defer cfg.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"permission_mode\":\"full-access\"}", .{});
        defer parsed.deinit();
        try mergePluginSettingsObject(&cfg, parsed.value.object);
        try std.testing.expectEqual(PermissionMode.ask, cfg.permission_mode);
        try std.testing.expect(cfg.rejections.items.len > 0);
    }

    const plugins_parent = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "global_sec/plugins");
    defer gpa.free(plugins_parent);
    const unsafe_pdir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "global_sec/plugins/unsafe");
    defer gpa.free(unsafe_pdir);
    const unsafe_manifest = try std.fs.path.join(gpa, &.{ unsafe_pdir, "zbit-plugin.json" });
    defer gpa.free(unsafe_manifest);
    try mcpTestWrite0600File(io, unsafe_manifest, "{\"name\":\"unsafe\"}\n");
    {
        var d = try std.Io.Dir.openDirAbsolute(io, unsafe_pdir, .{ .iterate = true });
        defer d.close(io);
        try d.setPermissions(io, .fromMode(0o777));
    }
    const host_env = [_]EnvPair{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    try std.testing.expectError(error.UnsafeConfigPermissions, McpRegistry.loadFromTrustedDir(gpa, io, gdir, &host_env));

    // 5. Missing manifest inside single subdir returns error.PluginManifestNotFound without double-free
    const no_manifest_root = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "no_manifest/inner_only");
    defer gpa.free(no_manifest_root);
    try std.testing.expectError(
        error.PluginManifestNotFound,
        installPluginFromExtractedDir(gpa, io, gdir, null, std.fs.path.dirname(no_manifest_root).?),
    );

    // 6. Relative entrypoint ("./bin/rel-cli") resolves to absolute path under installed plugin dir
    const rel_bundle = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "rel_bundle");
    defer gpa.free(rel_bundle);
    try tmp.dir.createDirPath(io, "rel_bundle/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "rel_bundle/bin/rel-cli", .data = "#!/bin/sh\nexit 0\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "rel_bundle/zbit-plugin.json",
        .data = "{\"name\":\"reltest\",\"version\":\"0.1.0\",\"entrypoint\":\"./bin/rel-cli\"}\n",
    });
    var rel_res = try installPluginFromExtractedDir(gpa, io, gdir, "reltest", rel_bundle);
    defer rel_res.deinit(gpa);
    try std.testing.expect(std.fs.path.isAbsolute(rel_res.entrypoint));
    try std.testing.expect(std.mem.endsWith(u8, rel_res.entrypoint, "/plugins/reltest/bin/rel-cli"));

    var rel_mgr = try ExtManager.load(gpa, io, gdir, .{ .global_dir = gdir, .env_pairs = &host_env });
    defer rel_mgr.deinit();
    const rel_loaded = rel_mgr.findPlugin("reltest").?;
    try std.testing.expect(std.fs.path.isAbsolute(rel_loaded.entrypoint));
    try std.testing.expect(std.mem.endsWith(u8, rel_loaded.entrypoint, "/plugins/reltest/bin/rel-cli"));

    // 7. Preserve source executable bit for helper programs outside bin/ (e.g. scripts/server.sh)
    const helper_bundle = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "helper_bundle");
    defer gpa.free(helper_bundle);
    try tmp.dir.createDirPath(io, "helper_bundle/scripts");
    try tmp.dir.writeFile(io, .{ .sub_path = "helper_bundle/scripts/server.sh", .data = "#!/bin/sh\nexit 0\n" });
    {
        const sf = try tmp.dir.openFile(io, "helper_bundle/scripts/server.sh", .{});
        defer sf.close(io);
        try sf.setPermissions(io, .fromMode(0o755));
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "helper_bundle/zbit-plugin.json",
        .data = "{\"name\":\"helper\",\"version\":\"0.1.0\",\"mcpServers\":{\"helper\":{\"command\":\"${PLUGIN_DIR}/scripts/server.sh\"}}}\n",
    });
    var helper_res = try installPluginFromExtractedDir(gpa, io, gdir, "helper", helper_bundle);
    defer helper_res.deinit(gpa);
    const installed_helper = try std.fs.path.join(gpa, &.{ helper_res.install_dir, "scripts", "server.sh" });
    defer gpa.free(installed_helper);
    const hst = try std.Io.Dir.cwd().statFile(io, installed_helper, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), hst.permissions.toMode() & 0o777);

    // 8. Unavailable bare plugin MCP command does not wipe valid user mcp.json registrations
    const iso_gdir = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "iso_global");
    defer gpa.free(iso_gdir);
    const py_path = try mcpTestFindPython3Alloc(gpa, io);
    defer gpa.free(py_path);
    const iso_mcp_json = try gpa.print("{{\"mcpServers\":{{\"user_ok\":{{\"enabled\":true,\"command\":\"{s}\"}}}}}}\n", .{py_path});
    defer gpa.free(iso_mcp_json);
    const iso_mcp_path = try std.fs.path.join(gpa, &.{ iso_gdir, "mcp.json" });
    defer gpa.free(iso_mcp_path);
    try mcpTestWrite0600File(io, iso_mcp_path, iso_mcp_json);

    const missing_cmd_bundle = try mcpTestMakeTrustedDirAlloc(gpa, io, &tmp, "missing_cmd_bundle");
    defer gpa.free(missing_cmd_bundle);
    try tmp.dir.writeFile(io, .{
        .sub_path = "missing_cmd_bundle/zbit-plugin.json",
        .data = "{\"name\":\"brokenmcp\",\"version\":\"0.1.0\",\"mcpServers\":{\"broken\":{\"enabled\":false,\"command\":\"nonexistent_plugin_cmd_xyz\"}}}\n",
    });
    var broken_res = try installPluginFromExtractedDir(gpa, io, iso_gdir, "brokenmcp", missing_cmd_bundle);
    defer broken_res.deinit(gpa);

    var iso_reg = try McpRegistry.loadFromTrustedDir(gpa, io, iso_gdir, &host_env);
    defer iso_reg.deinit();
    try std.testing.expect(iso_reg.findServer("user_ok") != null);
    try std.testing.expect(iso_reg.findServer("broken") == null);
}
