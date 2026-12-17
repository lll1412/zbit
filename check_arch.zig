const std = @import("std");

const FileRule = struct {
    name: []const u8,
    allowed_imports: []const []const u8,
    require_section_boundary: bool = true,
    ban_mmap: bool = false,
};

const RULES = [_]FileRule{
    .{ .name = "mem.zig", .allowed_imports = &.{ "std", "builtin" } },
    .{ .name = "store.zig", .allowed_imports = &.{ "std", "builtin", "mem.zig" } },
    .{ .name = "net.zig", .allowed_imports = &.{ "std", "builtin", "mem.zig" } },
    .{ .name = "llm.zig", .allowed_imports = &.{ "std", "builtin", "net.zig", "mem.zig" } },
    .{ .name = "tools.zig", .allowed_imports = &.{ "std", "builtin", "store.zig", "mem.zig" }, .ban_mmap = true },
    .{ .name = "ext.zig", .allowed_imports = &.{ "std", "builtin", "net.zig", "mem.zig" } },
    .{ .name = "agent.zig", .allowed_imports = &.{ "std", "builtin", "llm.zig", "tools.zig", "ext.zig", "store.zig", "mem.zig" } },
    .{ .name = "serve.zig", .allowed_imports = &.{ "std", "builtin", "agent.zig", "store.zig", "net.zig", "mem.zig" } },
    .{
        .name = "tui.zig",
        .allowed_imports = &.{
            "std",
            "builtin",
            "mem.zig",
            "serve.zig",
            "vaxis",
            "tui/theme.zig",
            "tui/markdown.zig",
            "tui/composer.zig",
            "tui/chrome_data.zig",
            "tui/state.zig",
            "tui/chrome.zig",
            "tui/rpc.zig",
            "tui/input.zig",
            "tui/layout.zig",
            "tui/render.zig",
            "tui/tests.zig",
            "tui/chrome_tests.zig",
        },
    },
    .{
        .name = "main.zig",
        .allowed_imports = &.{
            "std",
            "builtin",
            "vaxis",
            "tui.zig",
            "serve.zig",
            "agent.zig",
            "ext.zig",
            "tools.zig",
            "llm.zig",
            "store.zig",
            "net.zig",
            "mem.zig",
        },
    },
    .{ .name = "tui/theme.zig", .allowed_imports = &.{ "std", "vaxis" }, .require_section_boundary = false },
    .{ .name = "tui/markdown.zig", .allowed_imports = &.{ "std", "theme.zig" }, .require_section_boundary = false },
    .{ .name = "tui/diff.zig", .allowed_imports = &.{ "std", "vaxis", "theme.zig" }, .require_section_boundary = false },
    .{ .name = "tui/composer.zig", .allowed_imports = &.{ "std", "theme.zig" }, .require_section_boundary = false },
    .{ .name = "tui/chrome_data.zig", .allowed_imports = &.{"std"}, .require_section_boundary = false },
    .{ .name = "tui/fsm.zig", .allowed_imports = &.{"std"}, .require_section_boundary = false },
    .{ .name = "tui/chrome.zig", .allowed_imports = &.{ "std", "vaxis", "theme.zig", "state.zig", "chrome_data.zig" }, .require_section_boundary = false },
    .{ .name = "tui/sidebar.zig", .allowed_imports = &.{ "std", "vaxis", "theme.zig", "state.zig", "chrome_data.zig" }, .require_section_boundary = false },
    .{ .name = "tui/state.zig", .allowed_imports = &.{ "std", "builtin", "vaxis", "theme.zig", "markdown.zig", "composer.zig", "diff.zig", "chrome_data.zig" }, .require_section_boundary = false },
    .{ .name = "tui/rpc.zig", .allowed_imports = &.{ "std", "../serve.zig", "theme.zig", "markdown.zig", "composer.zig", "state.zig", "chrome_data.zig" }, .require_section_boundary = false },
    .{ .name = "tui/input.zig", .allowed_imports = &.{ "std", "vaxis", "../serve.zig", "theme.zig", "markdown.zig", "composer.zig", "state.zig", "rpc.zig", "layout.zig" }, .require_section_boundary = false },
    .{ .name = "tui/layout.zig", .allowed_imports = &.{ "std", "../mem.zig", "theme.zig", "markdown.zig", "composer.zig", "state.zig", "diff.zig" }, .require_section_boundary = false },
    .{ .name = "tui/render.zig", .allowed_imports = &.{ "std", "vaxis", "theme.zig", "markdown.zig", "composer.zig", "state.zig", "layout.zig", "diff.zig", "chrome.zig", "sidebar.zig" }, .require_section_boundary = false },
    .{ .name = "tui/chrome_tests.zig", .allowed_imports = &.{ "std", "vaxis", "../serve.zig", "theme.zig", "state.zig", "rpc.zig", "input.zig", "render.zig", "chrome_data.zig", "chrome.zig", "sidebar.zig" }, .require_section_boundary = false },
    .{ .name = "tui/tests.zig", .allowed_imports = &.{ "std", "builtin", "vaxis", "../mem.zig", "../serve.zig", "fsm.zig", "theme.zig", "markdown.zig", "composer.zig", "state.zig", "rpc.zig", "input.zig", "layout.zig", "render.zig", "diff.zig" }, .require_section_boundary = false },
};

fn isAllowed(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn findRule(rel_path: []const u8) ?FileRule {
    for (RULES) |rule| {
        if (std.mem.eql(u8, rule.name, rel_path)) return rule;
    }
    return null;
}

fn tokenLine(tree: *const std.zig.Ast, tok: std.zig.Ast.TokenIndex) usize {
    return tree.tokenLocation(0, tok).line + 1;
}

fn matchBannedSeq(
    tree: *const std.zig.Ast,
    tok_tags: []const std.zig.Token.Tag,
    start: usize,
    pattern: []const struct { tag: std.zig.Token.Tag, text: ?[]const u8 },
) bool {
    if (start + pattern.len > tok_tags.len) return false;
    for (pattern, 0..) |p, offset| {
        const ti = start + offset;
        if (tok_tags[ti] != p.tag) return false;
        if (p.text) |expected| {
            if (!std.mem.eql(u8, tree.tokenSlice(@intCast(ti)), expected)) return false;
        }
    }
    return true;
}

fn declPubToken(tree: *const std.zig.Ast, decl_node: std.zig.Ast.Node.Index) ?std.zig.Ast.TokenIndex {
    if (tree.fullVarDecl(decl_node)) |vd| return vd.visib_token;
    if (tree.nodeTag(decl_node) == .fn_decl) {
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buf, tree.nodeData(decl_node).node_and_node[0])) |fp| {
            return fp.visib_token;
        }
    }
    const first_tok = tree.firstToken(decl_node);
    if (tree.tokens.items(.tag)[first_tok] == .keyword_pub) return first_tok;
    return null;
}

// Color construction, interpolation and terminal inversion belong to the theme.
// Match field writes, not reads or switch arms such as .rgb => |rgb|.
fn componentColor(tree: *const std.zig.Ast, ti: usize) bool {
    const tags = tree.tokens.items(.tag);
    if (tags[ti] != .identifier) return false;
    const id = tree.tokenSlice(@intCast(ti));
    inline for (.{ "rgbFromUint", "rgbFromSpec", "mixRgbColor", "gradientRgb", "breatheColor" }) |name| {
        if (std.mem.eql(u8, id, name)) return true;
    }
    if (ti == 0 or tags[ti - 1] != .period or tags[ti + 1] != .equal) return false;
    if (std.mem.eql(u8, id, "reverse") or std.mem.eql(u8, id, "dim") or std.mem.eql(u8, id, "rgb")) return true;
    // A color index is a single-field union literal. List items and hits also have an index.
    return std.mem.eql(u8, id, "index") and ti >= 2 and tags[ti - 2] == .l_brace and
        ti + 3 < tags.len and tags[ti + 3] == .r_brace;
}

fn checkFileAst(io: std.Io, gpa: std.mem.Allocator, src_dir: std.Io.Dir, rule: FileRule) !usize {
    const raw = try src_dir.readFileAlloc(io, rule.name, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(raw);
    const src_z = try gpa.allocSentinel(u8, raw.len, 0);
    @memcpy(src_z, raw);
    defer gpa.free(src_z);

    var tree = try std.zig.Ast.parse(gpa, src_z, .{ .mode = .zig });
    defer tree.deinit(gpa);

    var violations: usize = 0;
    if (tree.errors.len > 0) {
        for (tree.errors) |perr| {
            std.debug.print("ARCH FAIL {s}:{d}: AST parse error ({s})\n", .{
                rule.name,
                tokenLine(&tree, perr.token),
                @tagName(perr.tag),
            });
        }
        violations += tree.errors.len;
        return violations;
    }

    // 1. AST-level @import("...") whitelist verification (immune to comments and string literals)
    for (0..tree.nodes.len) |idx| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(idx));
        switch (tree.nodeTag(node)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const builtin_tok = tree.nodeMainToken(node);
                if (!std.mem.eql(u8, tree.tokenSlice(builtin_tok), "@import")) continue;
                var buf: [2]std.zig.Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buf, node) orelse continue;
                if (params.len == 0 or tree.nodeTag(params[0]) != .string_literal) continue;
                const arg_tok = tree.nodeMainToken(params[0]);
                const lit = tree.tokenSlice(arg_tok);
                if (lit.len < 2 or lit[0] != '"' or lit[lit.len - 1] != '"') continue;
                const mod_name = lit[1 .. lit.len - 1];
                if (!isAllowed(rule.allowed_imports, mod_name)) {
                    std.debug.print("ARCH FAIL {s}:{d}: forbidden @import(\"{s}\")\n", .{
                        rule.name,
                        tokenLine(&tree, arg_tok),
                        mod_name,
                    });
                    violations += 1;
                }
            },
            else => {},
        }
    }

    // 2. AST-level § 1 / § 2 top-level `pub` boundary verification
    if (rule.require_section_boundary) {
        const s1_off = std.mem.indexOf(u8, src_z, "════════════════ § 1");
        const s2_off = std.mem.indexOf(u8, src_z, "════════════════ § 2");
        if (s1_off == null or s2_off == null or s1_off.? >= s2_off.?) {
            std.debug.print("ARCH FAIL {s}: missing or misordered `§ 1` / `§ 2` section banner\n", .{rule.name});
            violations += 1;
        } else {
            for (tree.rootDecls()) |decl_node| {
                if (declPubToken(&tree, decl_node)) |pub_tok| {
                    if (tree.tokenStart(pub_tok) >= s2_off.?) {
                        std.debug.print("ARCH FAIL {s}:{d}: top-level `pub` after § 2 boundary\n", .{
                            rule.name,
                            tokenLine(&tree, pub_tok),
                        });
                        violations += 1;
                    }
                }
            }
        }
    }

    // 3. Token-stream banned API scan (immune to comments and string literals)
    const tok_tags = tree.tokens.items(.tag);
    const component = (std.mem.startsWith(u8, rule.name, "tui/") or std.mem.eql(u8, rule.name, "tui.zig")) and
        !std.mem.eql(u8, rule.name, "tui/theme.zig") and !std.mem.endsWith(u8, rule.name, "tests.zig");
    for (0..tok_tags.len) |ti| {
        const tok: std.zig.Ast.TokenIndex = @intCast(ti);
        if (component and componentColor(&tree, ti)) {
            std.debug.print("ARCH FAIL {s}:{d}: use a theme role instead of `{s}`\n", .{ rule.name, tokenLine(&tree, tok), tree.tokenSlice(tok) });
            violations += 1;
        }
        if (matchBannedSeq(&tree, tok_tags, ti, &.{
            .{ .tag = .identifier, .text = "DebugAllocator" },
        })) {
            std.debug.print("ARCH FAIL {s}:{d}: banned API `DebugAllocator`\n", .{ rule.name, tokenLine(&tree, tok) });
            violations += 1;
        } else if (matchBannedSeq(&tree, tok_tags, ti, &.{
            .{ .tag = .identifier, .text = "Io" },
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "Group" },
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "async" },
        })) {
            std.debug.print("ARCH FAIL {s}:{d}: banned API `Io.Group.async`\n", .{ rule.name, tokenLine(&tree, tok) });
            violations += 1;
        } else if (matchBannedSeq(&tree, tok_tags, ti, &.{
            .{ .tag = .identifier, .text = "Threaded" },
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "Child" },
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "kill" },
        })) {
            std.debug.print("ARCH FAIL {s}:{d}: banned API `Threaded.Child.kill`\n", .{ rule.name, tokenLine(&tree, tok) });
            violations += 1;
        } else if (matchBannedSeq(&tree, tok_tags, ti, &.{
            .{ .tag = .identifier, .text = "fmt" },
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "allocPrint" },
        })) {
            std.debug.print("ARCH FAIL {s}:{d}: banned API `fmt.allocPrint`\n", .{ rule.name, tokenLine(&tree, tok) });
            violations += 1;
        } else if (rule.ban_mmap and matchBannedSeq(&tree, tok_tags, ti, &.{
            .{ .tag = .period, .text = null },
            .{ .tag = .identifier, .text = "mmap" },
            .{ .tag = .l_paren, .text = null },
        })) {
            std.debug.print("ARCH FAIL {s}:{d}: banned `.mmap(` in active workspace tools\n", .{ rule.name, tokenLine(&tree, tok) });
            violations += 1;
        }
    }

    return violations;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const src_path = if (args.len > 1) args[1] else "src";

    var src_dir = try std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true });
    defer src_dir.close(io);

    var total_violations: usize = 0;

    // Verify all discovered .zig files under src/ are registered in RULES
    var walker = try src_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (findRule(entry.path) == null) {
            std.debug.print("ARCH FAIL {s}: unregistered .zig source file under {s}/\n", .{ entry.path, src_path });
            total_violations += 1;
        }
    }

    for (RULES) |rule| {
        total_violations += try checkFileAst(io, gpa, src_dir, rule);
    }

    if (total_violations > 0) {
        std.debug.print("check-arch failed with {d} violation(s)\n", .{total_violations});
        return error.ArchViolation;
    }

    var buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    try stdout.interface.print("check-arch OK: {d} modules verified (AST DAG, §1 pub boundary, banned APIs, full src/ coverage)\n", .{RULES.len});
    try stdout.interface.flush();
}
