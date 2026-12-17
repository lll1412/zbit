const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from release binaries") orelse (optimize == .fast or optimize == .small);
    const link_libc: ?bool = if (target.result.os.tag.isDarwin()) true else null;

    const vaxis_dep = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_mod = vaxis_dep.module("vaxis");

    // 1. check-arch mechanical architecture gate (always built for host)
    const check_arch_exe = b.addExecutable(.{
        .name = "check-arch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("check_arch.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_check_arch = b.addRunArtifact(check_arch_exe);
    run_check_arch.addArg("src");
    b.step("check-arch", "Verify acyclic DAG, §1 pub boundary, and banned APIs").dependOn(&run_check_arch.step);

    // 2. Main zbit binary
    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });
    const exe = b.addExecutable(.{
        .name = "zbit",
        .root_module = main_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run zbit").dependOn(&run_cmd.step);

    // 3. Standalone mock OpenAI SSE server & benchmark skeleton
    const mock_exe = b.addExecutable(.{
        .name = "zbit-mock",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/mock.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
        }),
    });
    b.installArtifact(mock_exe);
    const run_mock = b.addRunArtifact(mock_exe);
    run_mock.addPassthruArgs();
    b.step("mock", "Run mock OpenAI SSE server").dependOn(&run_mock.step);

    const bench_exe = b.addExecutable(.{
        .name = "zbit-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "zbit", .module = main_mod },
            },
        }),
    });
    b.installArtifact(bench_exe);
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    b.step("bench", "Run zbit microbenchmarks").dependOn(&run_bench.step);

    const run_bench_suite = b.addSystemCommand(&.{ "python3", "bench/run_benchmarks.py" });
    run_bench_suite.addArg("--zbit");
    run_bench_suite.addArtifactArg2(exe, .{});
    run_bench_suite.addArg("--bench");
    run_bench_suite.addArtifactArg2(bench_exe, .{});
    run_bench_suite.addArgs(&.{ "--build-mode", @tagName(optimize) });
    run_bench_suite.addPassthruArgs();
    b.step("bench-suite", "Run full 4-layer objective benchmark suite and update report").dependOn(&run_bench_suite.step);

    // 4. Unit tests across all 10 src/*.zig modules + check-arch gate
    const test_step = b.step("test", "Run check-arch and all 10 module unit tests");
    test_step.dependOn(&run_check_arch.step);

    const module_files = [_][]const u8{
        "src/mem.zig",
        "src/store.zig",
        "src/net.zig",
        "src/llm.zig",
        "src/tools.zig",
        "src/ext.zig",
        "src/agent.zig",
        "src/serve.zig",
        "src/tui.zig",
        "src/main.zig",
    };
    for (module_files) |src_file| {
        const needs_vaxis = std.mem.eql(u8, src_file, "src/tui.zig") or std.mem.eql(u8, src_file, "src/main.zig");
        const mod = b.createModule(.{
            .root_source_file = b.path(src_file),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = if (needs_vaxis) &.{
                .{ .name = "vaxis", .module = vaxis_mod },
            } else &.{},
        });
        const unit_tests = b.addTest(.{ .root_module = mod });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        if (std.mem.eql(u8, src_file, "src/tools.zig") or
            std.mem.eql(u8, src_file, "src/agent.zig") or
            std.mem.eql(u8, src_file, "src/serve.zig") or
            std.mem.eql(u8, src_file, "src/tui.zig") or
            std.mem.eql(u8, src_file, "src/main.zig"))
        {
            // Real Linux Landlock sandbox tests (direct or transitive via agent) invoke zig-out/bin/zbit --internal-sandbox
            run_unit_tests.step.dependOn(b.getInstallStep());
        }
        test_step.dependOn(&run_unit_tests.step);
    }

    // 5. End-to-end Tracer Bullet test
    const store_mod = b.createModule(.{
        .root_source_file = b.path("src/store.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });
    const e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e_tracer.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "store", .module = store_mod },
            },
        }),
    });
    const run_e2e = b.addRunArtifact(e2e_tests);
    run_e2e.step.dependOn(b.getInstallStep());
    b.step("test-e2e", "Run Tracer Bullet end-to-end test").dependOn(&run_e2e.step);

    // 6. Cross-module Deterministic Simulation Tests (DST-1..4)
    const dst_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/dst_suite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "zbit", .module = main_mod },
            },
        }),
    });
    const run_dst = b.addRunArtifact(dst_tests);
    run_dst.step.dependOn(b.getInstallStep());
    b.step("test-dst", "Run cross-module DST suite (V3-Model 1-5)").dependOn(&run_dst.step);

    // 7. Versioned Basalt SSE/WAL Golden + Compaction Probe suite
    const golden_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/golden_suite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "zbit", .module = main_mod },
            },
        }),
    });
    const run_golden = b.addRunArtifact(golden_tests);
    run_golden.step.dependOn(b.getInstallStep());
    b.step("test-golden", "Run golden SSE/WAL and compaction probe suite").dependOn(&run_golden.step);

    // 8. Real 80x24 PTY + Mock OpenAI SSE E2E suite
    const run_pty = b.addSystemCommand(&.{ "python3", "test/tui_pty_e2e.py" });
    run_pty.step.dependOn(b.getInstallStep());
    b.step("test-pty", "Run real PTY + mock OpenAI SSE E2E test suite").dependOn(&run_pty.step);

    // 8a. TUI scenario + FSM transition-coverage E2E (real PTY at 80x24 / 120x40 / 40x20)
    const run_fsm_e2e = b.addSystemCommand(&.{ "python3", "-B", "test/tui_fsm_e2e.py" });
    run_fsm_e2e.addPassthruArgs();
    run_fsm_e2e.step.dependOn(b.getInstallStep());
    b.step("test-fsm-e2e", "Run TUI scenario and FSM transition-coverage PTY suite").dependOn(&run_fsm_e2e.step);

    // Sequenced copy for `test-all` so multi-worker PTY spawning runs after loopback socket unit/DST/golden tests on 3-4 core CI VMs.
    const run_fsm_e2e_all = b.addSystemCommand(&.{ "python3", "-B", "test/tui_fsm_e2e.py" });
    run_fsm_e2e_all.step.dependOn(b.getInstallStep());
    run_fsm_e2e_all.step.dependOn(test_step);
    run_fsm_e2e_all.step.dependOn(&run_e2e.step);
    run_fsm_e2e_all.step.dependOn(&run_dst.step);
    run_fsm_e2e_all.step.dependOn(&run_golden.step);
    run_fsm_e2e_all.step.dependOn(&run_pty.step);

    // 8b. Opt-in serial live local LLM PTY E2E suite (kept separate from offline test-all)
    const run_live_e2e = b.addSystemCommand(&.{ "python3", "-B", "test/tui_live_e2e.py" });
    run_live_e2e.addPassthruArgs();
    run_live_e2e.step.dependOn(b.getInstallStep());
    b.step("test-live", "Run serial live local LLM PTY E2E suite against ZBIT_LIVE_URL").dependOn(&run_live_e2e.step);

    // 8c. Real OS Sandbox E2E suite (Linux Landlock ABI >= 3 / macOS Seatbelt)
    const run_sandbox = b.addSystemCommand(&.{ "python3", "test/sandbox_e2e.py" });
    run_sandbox.step.dependOn(b.getInstallStep());
    b.step("test-sandbox", "Run real OS sandbox security & enforcement E2E suite").dependOn(&run_sandbox.step);

    // Optional browser transport. Keep Bun out of the core build and CI prerequisites.
    const gateway = b.addSystemCommand(&.{ "bun", "--no-env-file", "test", "gateway/gateway.test.ts" });
    gateway.step.dependOn(b.getInstallStep());
    b.step("test-gateway", "Check the optional WebSocket host and terminal attach").dependOn(&gateway.step);

    // Exercise the built CLI over stdio with isolated configuration and loopback SSE.
    const quality_step = b.step("test-quality", "Check CLI, RPC and session recovery across processes");
    for ([_][]const u8{ "test/quality_e2e.py", "test/session_rpc.py", "test/web_rpc.py", "test/session_cli.py", "test/routing_cli.py" }) |script| {
        const check = b.addSystemCommand(&.{ "python3", "-B", script });
        check.addArtifactArg2(exe, .{});
        quality_step.dependOn(&check.step);
    }

    // Opt in to longer runs, e.g. zig build test-soak -- --sessions 100 --turns 20
    const run_soak = b.addSystemCommand(&.{ "python3", "-B", "test/soak.py" });
    run_soak.addArtifactArg2(exe, .{});
    run_soak.addPassthruArgs();
    b.step("test-soak", "Measure repeated mock turns and session switches").dependOn(&run_soak.step);

    // 9. Unified verification entry point
    const test_all = b.step("test-all", "Run check-arch, unit, E2E, DST, golden, sandbox, PTY, FSM E2E, and quality suites");
    test_all.dependOn(&run_check_arch.step);
    test_all.dependOn(test_step);
    test_all.dependOn(&run_e2e.step);
    test_all.dependOn(&run_dst.step);
    test_all.dependOn(&run_golden.step);
    test_all.dependOn(&run_sandbox.step);
    test_all.dependOn(&run_pty.step);
    test_all.dependOn(&run_fsm_e2e_all.step);
    test_all.dependOn(quality_step);
}
