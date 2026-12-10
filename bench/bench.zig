//! bench/bench.zig — 阶段 1 微基准入口骨架（ReleaseFast 下测量 SSE 零分配与 Arena 稳定度）。

const std = @import("std");
const mem_mod = @import("mem");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var counting = mem_mod.CountingAllocator.init(init.gpa);
    const allocs = mem_mod.Allocators.init(counting.allocator());
    const arena = try allocs.createPinnedArena();
    defer allocs.destroyPinnedArena(arena);

    const l2 = arena.allocator();
    for (0..1000) |i| {
        const slice = try l2.alloc(u8, 4096);
        slice[0] = @truncate(i);
        _ = arena.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
        if (i == 1) counting.resetCounts();
    }

    var buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    try stdout.interface.print("bench skeleton OK: post-warmup arena backing allocs over 998 turns = {d}\n", .{counting.alloc_calls});
    try stdout.interface.flush();
}
