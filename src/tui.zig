//! tui.zig — 基于 libvaxis 的终端客户端视图、ANSI/CSI/OSC 净化过滤器与 TTY 恢复保证。
//! 边界：严禁直接引用 agent.zig / tools.zig / ext.zig / store.zig / net.zig / llm.zig；仅消费 serve.Client。
//! 内存：长期视图配置使用 L0；帧渲染缓冲由 libvaxis 在会话周期内管理。

const std = @import("std");
const mem_mod = @import("mem.zig");
const serve = @import("serve.zig");
const vaxis = @import("vaxis");

// ════════════════ § 1 公共 API ════════════════

pub fn run(l0: std.mem.Allocator, io: std.Io, env_map: *std.process.Environ.Map, client: *serve.Client) !void {
    var tty_buf: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buf);
    defer tty.deinit();

    // 退出时无条件恢复终端默认光标形状（DECSCUSR 0）
    defer {
        tty.writer().writeAll("\x1b[0 q") catch {};
        tty.writer().flush() catch {};
    }

    var vx = try vaxis.init(io, l0, env_map, .{});
    defer vx.deinit(l0, tty.writer());

    var loop: vaxis.Loop(vaxis.Event) = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // 输入框采用硬件闪烁细竖条光标（DECSCUSR 5）
    try tty.writer().writeAll("\x1b[5 q");
    try tty.writer().flush();

    _ = try client.request("initialize", "{}");

    const win = vx.window();
    win.clear();
    _ = win.printSegment(.{ .text = "◆ zbit (Zig 0.17.1 + libvaxis) — 按 Esc 或 q 退出" }, .{});
    try vx.render(tty.writer());

    while (true) {
        const ev = loop.nextEvent() catch {
            _ = client.request("session/close", "{}") catch {};
            break;
        };
        switch (ev) {
            .winsize => |ws| {
                try vx.resize(l0, tty.writer(), ws);
                const w = vx.window();
                w.clear();
                _ = w.printSegment(.{ .text = "◆ zbit (Zig 0.17.1 + libvaxis) — 按 Esc 或 q 退出" }, .{});
                try vx.render(tty.writer());
            },
            .key_press => |key| {
                if (key.matches(vaxis.Key.escape, .{}) or key.matches('q', .{}) or key.matches('c', .{ .ctrl = true })) {
                    _ = client.request("session/close", "{}") catch {};
                    break;
                }
            },
            else => {},
        }
    }
}

/// 净化任意入屏文本：剥离 ESC 注入序列（CSI/OSC/控制符），保留可打印字符与合法换行/制表。
pub fn sanitizeTerminalText(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) {
        const b = input[i];
        if (b == 0x1b) {
            i += 1;
            if (i < input.len) {
                if (input[i] == '[') {
                    // Skip CSI sequence until final byte 0x40..0x7E
                    i += 1;
                    while (i < input.len and (input[i] < 0x40 or input[i] > 0x7E)) : (i += 1) {}
                    if (i < input.len) i += 1;
                } else if (input[i] == ']') {
                    // Skip OSC sequence until BEL (0x07) or ST (ESC \)
                    i += 1;
                    while (i < input.len) {
                        if (input[i] == 0x07) {
                            i += 1;
                            break;
                        }
                        if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if (b < 0x20 and b != '\n' and b != '\t') {
            i += 1;
            continue;
        }
        if (b == 0x7f) {
            i += 1;
            continue;
        }
        try out.append(alloc, b);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

// ════════════════ § 2 内部渲染辅助与测试 ════════════════

test "sanitizeTerminalText strips dangerous CSI and OSC terminal escapes" {
    _ = mem_mod;
    const gpa = std.testing.allocator;
    const dirty = "hello \x1b[31mred\x1b[0m \x1b]0;FAKE_TITLE\x07world\r\n!";
    const clean = try sanitizeTerminalText(gpa, dirty);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("hello red world\n!", clean);
}
