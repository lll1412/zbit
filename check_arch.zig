const std = @import("std");

const FileRule = struct {
    name: []const u8,
    allowed_imports: []const []const u8,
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
    .{ .name = "tui.zig", .allowed_imports = &.{ "std", "builtin", "serve.zig", "mem.zig", "vaxis" } },
    .{ .name = "main.zig", .allowed_imports = &.{ "std", "builtin", "vaxis", "tui.zig", "serve.zig", "agent.zig", "ext.zig", "tools.zig", "llm.zig", "store.zig", "net.zig", "mem.zig" } },
};

const BANNED_APIS = [_][]const u8{
    "Io.Group.async",
    "Threaded.Child.kill",
    "DebugAllocator",
    "fmt.allocPrint",
};

fn isAllowed(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    var escape = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_str) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '"') {
                in_str = false;
            }
            continue;
        }
        if (ch == '"') {
            in_str = true;
            continue;
        }
        if (ch == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

fn checkFile(io: std.Io, gpa: std.mem.Allocator, src_dir: std.Io.Dir, rule: FileRule) !usize {
    const content = try src_dir.readFileAlloc(io, rule.name, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(content);

    var violations: usize = 0;
    var saw_s1 = false;
    var saw_s2 = false;
    var line_no: usize = 0;

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.indexOf(u8, line, "════════════════ § 1") != null) saw_s1 = true;
        if (std.mem.indexOf(u8, line, "════════════════ § 2") != null) saw_s2 = true;

        // Top-level `pub ` declarations are strictly forbidden after § 2 begins.
        if (saw_s2 and std.mem.startsWith(u8, line, "pub ")) {
            std.debug.print("ARCH FAIL {s}:{d}: top-level `pub` after § 2 boundary\n", .{ rule.name, line_no });
            violations += 1;
        }

        const code = stripComment(line);
        const trimmed = std.mem.trimStart(u8, code, " \t");
        if (std.mem.startsWith(u8, trimmed, "\\\\")) continue; // multiline string literal

        // Check `@import("...")` occurrences in code
        var search_pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, search_pos, "@import(\"")) |idx| {
            const start = idx + "@import(\"".len;
            if (std.mem.indexOfScalarPos(u8, code, start, '"')) |end_quote| {
                const mod_name = code[start..end_quote];
                if (!isAllowed(rule.allowed_imports, mod_name)) {
                    std.debug.print("ARCH FAIL {s}:{d}: forbidden @import(\"{s}\")\n", .{ rule.name, line_no, mod_name });
                    violations += 1;
                }
                search_pos = end_quote + 1;
            } else break;
        }

        for (BANNED_APIS) |banned| {
            if (std.mem.indexOf(u8, code, banned) != null) {
                std.debug.print("ARCH FAIL {s}:{d}: banned API `{s}`\n", .{ rule.name, line_no, banned });
                violations += 1;
            }
        }
        if (rule.ban_mmap and std.mem.indexOf(u8, code, ".mmap(") != null) {
            std.debug.print("ARCH FAIL {s}:{d}: banned `.mmap(` in active workspace tools\n", .{ rule.name, line_no });
            violations += 1;
        }
    }

    if (!saw_s1 or !saw_s2) {
        std.debug.print("ARCH FAIL {s}: missing `§ 1` or `§ 2` section banner\n", .{rule.name});
        violations += 1;
    }

    return violations;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const src_path = if (args.len > 1) args[1] else "src";

    var src_dir = try std.Io.Dir.cwd().openDir(io, src_path, .{});
    defer src_dir.close(io);

    var total_violations: usize = 0;
    for (RULES) |rule| {
        total_violations += try checkFile(io, gpa, src_dir, rule);
    }

    if (total_violations > 0) {
        std.debug.print("check-arch failed with {d} violation(s)\n", .{total_violations});
        return error.ArchViolation;
    }

    var buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    try stdout.interface.print("check-arch OK: {d} modules verified (DAG, §1 pub boundary, banned APIs)\n", .{RULES.len});
    try stdout.interface.flush();
}
