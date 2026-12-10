//! ext.zig — §2 全局横切 Trust & Policy 门控基线 + §3-5 扩展钩子/SKILL.md/MCP 宿主。
//! 边界：只依赖 mem.zig 与 net.zig；绝不依赖 agent.zig 或 tools.zig。
//! 内存：已冻结信任策略与索引在 L0；动态加载的 SKILL.md 正文注入 L1 尾部。

const std = @import("std");
const mem_mod = @import("mem.zig");
const net = @import("net.zig");

// ════════════════ § 1 公共 API ════════════════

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
};

pub const CliOverrides = struct {
    explicit_trust: ?bool = null,
    endpoint_override: ?[]const u8 = null,
};

pub const SkillEntry = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
};

pub const ExtManager = struct {
    l0: std.mem.Allocator,
    trusted: bool,
    cwd: []const u8,
    hooks: HookMask = .{},
    skills: std.ArrayList(SkillEntry) = .empty,

    /// 必须在最小握手与目录信任判定完成后调用；未信任工作区严格禁用仓库扩展与危险钩子。
    pub fn load(l0: std.mem.Allocator, io: std.Io, cwd: []const u8, trusted: bool, cli_cfg: CliOverrides) !ExtManager {
        _ = io;
        const eff_trust = cli_cfg.explicit_trust orelse trusted;
        const owned_cwd = try l0.dupe(u8, cwd);
        return .{
            .l0 = l0,
            .trusted = eff_trust,
            .cwd = owned_cwd,
        };
    }

    pub fn deinit(self: *ExtManager) void {
        self.l0.free(self.cwd);
        for (self.skills.items) |s| {
            self.l0.free(s.name);
            self.l0.free(s.description);
            self.l0.free(s.path);
        }
        self.skills.deinit(self.l0);
    }

    pub fn hookMask(self: *const ExtManager) HookMask {
        return self.hooks;
    }

    /// § 2 全局横切安全门控（先于普通扩展）：未信任工作区默认拦截 danger 写入类操作。
    pub fn evalRuleHook(self: *const ExtManager, point: HookPoint, payload: HookPayload) HookDecision {
        if (!self.trusted and point == .pre_tool) {
            if (std.mem.eql(u8, payload.tool_name, "bash") or
                std.mem.eql(u8, payload.tool_name, "edit") or
                std.mem.eql(u8, payload.tool_name, "write"))
            {
                return .{ .deny = "Untrusted workspace: mutating tools disabled until approved." };
            }
        }
        return .allow;
    }

    /// 按需读取技能全文写入 L1（owned_transfer）
    pub fn readSkill(self: *const ExtManager, io: std.Io, l1: std.mem.Allocator, name: []const u8) ![]const u8 {
        for (self.skills.items) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                return std.Io.Dir.cwd().readFileAlloc(io, s.path, l1, .limited(256 * 1024));
            }
        }
        return error.SkillNotFound;
    }
};

// ════════════════ § 2 内部辅助与测试 ════════════════

test "ExtManager enforces untrusted workspace gate cleanly" {
    _ = mem_mod;
    _ = net;
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var ext = try ExtManager.load(gpa, io, "/tmp/untrusted", false, .{});
    defer ext.deinit();

    const d_bash = ext.evalRuleHook(.pre_tool, .{ .tool_name = "bash" });
    switch (d_bash) {
        .deny => {},
        else => return error.TestUnexpectedResult,
    }
    const d_read = ext.evalRuleHook(.pre_tool, .{ .tool_name = "read" });
    try std.testing.expectEqual(HookDecision.allow, d_read);
}
