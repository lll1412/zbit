//! ext.zig — §2 全局横切 Policy 门控基线 + §3-5 扩展钩子/SKILL.md/commands/配置宿主。
//! 边界：只依赖 mem.zig 与 net.zig；绝不依赖 agent.zig 或 tools.zig。
//! 内存：已冻结策略、配置与扩展索引在 L0；按需加载的 SKILL.md 正文注入 L1 尾部。

const std = @import("std");
const mem_mod = @import("mem.zig");
const net = @import("net.zig");

// ════════════════ § 1 公共 API ════════════════

pub const max_memory_index_lines: usize = 150;
pub const max_memory_index_bytes: usize = 16 * 1024;
pub const max_skill_body_bytes: usize = 256 * 1024;
pub const max_context_file_bytes: usize = 256 * 1024;
pub const redacted_marker: []const u8 = "sk-***REDACTED***";
pub const default_endpoint_url: []const u8 = "http://127.0.0.1:8083/v1";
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
pub const RunningQueueMode = enum { follow_up, steer };
pub const ZBIT_VERSION: []const u8 = "0.4.0";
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
        .json_leaf = "sandbox",
        .group = .internal,
        .always_project_locked = true,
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
        .json_section = "mcp",
        .json_leaf = "enabled",
        .group = .internal,
        .always_project_locked = true,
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
    compaction_enabled: bool = true,
    compaction_reserve_tokens: u32 = default_reserve_tokens,
    compaction_keep_recent_tokens: u32 = default_keep_recent_tokens,
    running_queue_mode: RunningQueueMode = .follow_up,
    tui_theme: TuiTheme = .system,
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
            .hooks_enabled = true,
            .mcp_enabled = false,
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

    pub fn selectProvider(self: *ConfigStore, raw_id: []const u8, source: ConfigSource) !void {
        const id = std.mem.trim(u8, raw_id, " \t\r\n");
        if (!self.providers.contains(id)) return error.ProviderNotFound;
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
                try self.selectProvider(ids[0], .cli);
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

        // Enforce layer precedence (lower precedence never overwrites higher precedence)
        if (self.provenance.get(key)) |prov| {
            if (@backingInt(source) < @backingInt(prov.source)) {
                return;
            }
        }

        if (std.mem.eql(u8, key, "provider")) {
            try self.selectProvider(value, source);
            return;
        } else if (std.mem.eql(u8, key, "model")) {
            const resolved = self.resolveProviderModel(value);
            if (resolved.provider_explicit and source != .project and !std.mem.eql(u8, resolved.provider, self.active_provider)) {
                try self.selectProvider(resolved.provider, source);
            }
            const model_str = if (resolved.provider_explicit and source != .project) resolved.model else value;
            const dup = try self.l0.dupe(u8, model_str);
            if (self.model.len > 0) self.l0.free(self.model);
            self.model = dup;
            try setProvenance(self, key, source, false);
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
                        if (comptime std.mem.eql(u8, spec.field_name, "permission_mode")) {
                            self.sandbox = if (parsed == .full_access) .full else .workspace_write;
                        }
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
            if (prov.source != .builtin) return true;
        }
        const er = existing_root orelse return false;
        if (er.get(spec.key) != null) return true;
        if (spec.json_section) |sec| {
            if (er.get(sec)) |sv| if (sv == .object) {
                return sv.object.get(spec.json_leaf) != null;
            };
            return false;
        }
        return er.get(spec.json_leaf) != null;
    }

    pub fn saveGlobalConfig(self: *const ConfigStore, io: std.Io) !void {
        if (self.global_config_path.len == 0) return;

        var existing_raw: ?[]u8 = null;
        defer if (existing_raw) |buf| self.l0.free(buf);
        var existing_parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (existing_parsed) |*p| p.deinit();

        if (std.Io.Dir.cwd().readFileAlloc(io, self.global_config_path, self.l0, .limited(1024 * 1024))) |raw| {
            existing_raw = raw;
            existing_parsed = std.json.parseFromSlice(std.json.Value, self.l0, raw, .{ .ignore_unknown_fields = true }) catch null;
        } else |_| {}

        const existing_root: ?std.json.ObjectMap = if (existing_parsed) |ep|
            if (ep.value == .object) ep.value.object else null
        else
            null;

        var w: std.Io.Writer.Allocating = .init(self.l0);
        defer w.deinit();

        // 1. Multi-provider active pointer + providers map (preserve extra non-secret fields per provider)
        try w.writer.writeAll("{\"provider\":");
        try std.json.Stringify.encodeJsonString(self.active_provider, .{}, &w.writer);
        try w.writer.writeAll(",\"model\":");
        try std.json.Stringify.encodeJsonString(self.model, .{}, &w.writer);
        try w.writer.writeAll(",\"providers\":{");
        const prov_ids = try self.listProviderIdsAlloc(self.l0);
        defer self.l0.free(prov_ids);
        for (prov_ids, 0..) |pid, pi| {
            if (pi > 0) try w.writer.writeByte(',');
            const p = self.providers.get(pid).?;
            try std.json.Stringify.encodeJsonString(pid, .{}, &w.writer);
            try w.writer.writeAll(":{\"auth\":");
            try std.json.Stringify.encodeJsonString(p.auth, .{}, &w.writer);
            try w.writer.writeAll(",\"base_url\":");
            try std.json.Stringify.encodeJsonString(p.base_url, .{}, &w.writer);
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
                    var pit = pobj.iterator();
                    while (pit.next()) |pe| {
                        const k = pe.key_ptr.*;
                        if (std.mem.eql(u8, k, "auth") or std.mem.eql(u8, k, "base_url") or std.mem.eql(u8, k, "api_key")) continue;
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

        // 3. Managed sections (`tui`, `input`, `compaction`), preserving unknown keys inside each section without snapshotting untouched defaults
        inline for ([_][]const u8{ "tui", "input", "compaction" }) |sec| {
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
                try w.writer.print(",\"{s}\":{{{s}}}", .{ sec, sec_w.written() });
            }
        }

        // 4. Preserve all non-TUI top-level sections/keys (models, deny, hooks, mcp, net, sandbox, etc.)
        if (existing_root) |er| {
            var rit = er.iterator();
            while (rit.next()) |re| {
                const k = re.key_ptr.*;
                if (std.mem.eql(u8, k, "provider") or
                    std.mem.eql(u8, k, "providers") or
                    std.mem.eql(u8, k, "model") or
                    std.mem.eql(u8, k, "tui") or
                    std.mem.eql(u8, k, "input") or
                    std.mem.eql(u8, k, "compaction"))
                {
                    continue;
                }
                var is_top_scalar = false;
                inline for (SCALAR_CONFIG_SPECS) |spec| {
                    if (spec.save_in_global_json and spec.json_section == null and std.mem.eql(u8, spec.json_leaf, k)) {
                        is_top_scalar = true;
                    }
                }
                if (is_top_scalar) continue;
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
        if (cli_cfg.provider) |prov| {
            try cfg.selectProvider(prov, .cli);
        } else if (cli_cfg.model) |m| {
            const resolved = cfg.resolveProviderModel(m);
            if (resolved.provider_explicit and !std.mem.eql(u8, resolved.provider, cfg.active_provider)) {
                try cfg.selectProvider(resolved.provider, .cli);
            }
        }
        if (cli_cfg.endpoint_override) |ep| try cfg.setKey("llm.endpoint", ep, .cli);
        if (cli_cfg.model) |m| {
            const resolved = cfg.resolveProviderModel(m);
            const m_name = if (resolved.provider_explicit) resolved.model else m;
            try cfg.setKey("model", m_name, .cli);
        }
        if (cli_cfg.effort) |ef| try cfg.setKey("effort", @tagName(ef), .cli);
        if (cli_cfg.permission_mode) |pm| try cfg.setKey("permission_mode", @tagName(pm), .cli);
        if (cli_cfg.sandbox) |sb| try cfg.setKey("sandbox", @tagName(sb), .cli);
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
        };
        errdefer mgr.deinit();

        if (mgr.config.global_deny_tools.items.len > 0) {
            mgr.hooks.insert(.pre_tool);
        }

        // Load global hooks.json and project .zbit/hooks.json when hooks are enabled
        if (mgr.config.hooks_enabled) {
            if (mgr.global_dir.len > 0) {
                const ghooks = try std.fs.path.join(l0, &.{ mgr.global_dir, "hooks.json" });
                defer l0.free(ghooks);
                if (readOptionalTextFile(io, l0, ghooks, max_context_file_bytes)) |raw| {
                    defer l0.free(raw);
                    loadHooksJsonInto(&mgr, raw, .global) catch {};
                }
            }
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

        // 3. Project rules take precedence over global non-deny rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.source != .project) continue;
            if (ruleMatchesPayload(rule, payload)) {
                return ruleToDecision(point, rule);
            }
        }

        // 4. Global / builtin / plugin non-deny rules
        for (self.rule_hooks.items) |rule| {
            if (rule.point != point or rule.source == .project or rule.action == .deny) continue;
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
                return std.Io.Dir.cwd().readFileAlloc(io, s.path, l1, .limited(max_skill_body_bytes));
            }
        }
        return error.SkillNotFound;
    }

    /// Format on-demand skill body for L1 tail injection (`<skill name="..." path="...">...</skill>`, owned_transfer).
    pub fn formatSkillTag(self: *const ExtManager, io: std.Io, l1: std.mem.Allocator, name: []const u8) ![]u8 {
        const entry = self.findSkill(name) orelse return error.SkillNotFound;
        const body = try std.Io.Dir.cwd().readFileAlloc(io, entry.path, l1, .limited(max_skill_body_bytes));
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
        var fresh: std.ArrayList(SkillEntry) = .empty;
        errdefer freeSkillList(self.l0, &fresh);
        try scanSkillsInto(self, io, &fresh);

        var fresh_cmds: std.ArrayList(CommandEntry) = .empty;
        errdefer freeCommandList(self.l0, &fresh_cmds);
        try scanCommandsInto(self, io, &fresh_cmds);

        var added: std.ArrayList([]const u8) = .empty;
        defer added.deinit(alloc);
        var removed: std.ArrayList([]const u8) = .empty;
        defer removed.deinit(alloc);

        for (fresh.items) |f| {
            if (findSkillInSlice(self.skills.items, f.name) == null) {
                try added.append(alloc, f.name);
            }
        }
        for (self.skills.items) |o| {
            if (findSkillInSlice(fresh.items, o.name) == null) {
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

        freeSkillList(self.l0, &self.skills);
        self.skills = fresh;
        freeCommandList(self.l0, &self.commands);
        self.commands = fresh_cmds;
        return out;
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

// ════════════════ § 2 内部实现、策略门控与单元测试 ════════════════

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

    if (store.providers.fetchRemove(id_owned)) |old| {
        freeProviderConfig(store.l0, old.value);
    }
    try store.providers.put(store.l0, id_owned, .{
        .id = id_owned,
        .base_url = url_owned,
        .api_key = key_owned,
        .auth = auth_owned,
        .source = cfg.source,
    });
}

fn freeProviderConfig(l0: std.mem.Allocator, p: ProviderConfig) void {
    l0.free(p.id);
    l0.free(p.base_url);
    l0.free(p.api_key);
    l0.free(p.auth);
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

fn mergeJsonObject(store: *ConfigStore, obj: std.json.ObjectMap, source: ConfigSource) !void {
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
                store.upsertProvider(pid, burl, akey, auth, source) catch {};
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
                store.upsertProvider(default_provider_id, burl, akey, auth, source) catch {};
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
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(max_bytes)) catch null;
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

    std.mem.sort(CommandEntry, out.items, {}, struct {
        fn lt(_: void, a: CommandEntry, b: CommandEntry) bool {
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
    try std.testing.expectEqual(WalFsyncMode.full_barrier, cfg.wal_fsync_mode);
    try std.testing.expect(cfg.rejections.items.len >= 8);

    // Direct setKey from project on always_project_locked keys returns explicit error.PolicyLocked
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("llm.endpoint", "http://evil:9999/v1", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("permission_mode", "full-access", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("sandbox", "full", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("hooks.enabled", "false", .project));
    try std.testing.expectError(error.PolicyLocked, cfg.setKey("mcp.enabled", "true", .project));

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

    try std.testing.expectEqualStrings("http://127.0.0.1:8083/v1", ext.config.effectiveEndpoint());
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
