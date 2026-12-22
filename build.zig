const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Use ReleaseSafe for main exe to work around Zig 0.15.2 LLVM Debug mode bug
    const exe_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .safe else optimize;

    // ========== F-6：debug_backtrace 帧栈插桩开关（编译期） ==========
    const debug_frames = b.option(
        bool,
        "debug_frames",
        "Enable debug_backtrace frame tracking in AOT-compiled PHP products (default: off)",
    ) orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "debug_frames", debug_frames);

    // ========== Go 式协程运行时开关（编译期，随 AOT 产物配置写入） ==========
    const coroutine_switch = b.option(
        enum { on, off },
        "coroutine",
        "Enable Go-style coroutine runtime in AOT products (default: on; off = stub fallback per design §7)",
    ) orelse .on;
    const coroutine_backend = b.option(
        enum { @"asm", ucontext },
        "coroutine_backend",
        "Coroutine context-switch backend: asm | ucontext (default: asm)",
    ) orelse .@"asm";
    build_options.addOption(bool, "coroutine", coroutine_switch == .on);
    build_options.addOption([]const u8, "coroutine_backend", @tagName(coroutine_backend));

    // ========== 定义共享模块 ==========

    // 编译器模块
    const compiler_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/mod.zig"),
    });

    // Shared 模块（导出 compiler 的 Parser 等类型）
    const shared_mod = b.createModule(.{
        .root_source_file = b.path("src/shared/mod.zig"),
    });
    shared_mod.addImport("compiler", compiler_mod);

    const nanbox_abi_mod = b.createModule(.{
        .root_source_file = b.path("src/shared/nanbox_abi.zig"),
    });

    // 扩展模块
    const extension_mod = b.createModule(.{
        .root_source_file = b.path("src/extension/mod.zig"),
    });

    // 添加 extension 模块到 compiler
    compiler_mod.addImport("extension", extension_mod);

    // Main executable — AOT 编译器 CLI
    const exe = b.addExecutable(.{
        .name = "php-aot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = exe_optimize,
        }),
    });

    exe.root_module.addImport("compiler", compiler_mod);
    exe.root_module.addImport("extension", extension_mod);
    exe.root_module.addImport("shared", shared_mod);
    exe.root_module.addImport("nanbox_abi", nanbox_abi_mod);
    exe.root_module.addOptions("build_options", build_options);
    exe.root_module.link_libc = true;
    exe.root_module.linkSystemLibrary("pcre2-8", .{});
    if (target.result.os.tag == .macos) {
        exe.root_module.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    }

    b.installArtifact(exe);

    // AOT module tests
    const aot_test_step = b.step("test-aot", "Run AOT module tests");
    const aot_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/aot/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    aot_test.root_module.addImport("compiler", compiler_mod);
    aot_test.root_module.addImport("extension", extension_mod);
    aot_test.root_module.addImport("shared", shared_mod);
    aot_test.root_module.addImport("nanbox_abi", nanbox_abi_mod);
    aot_test.root_module.addOptions("build_options", build_options);
    const run_aot_test = b.addRunArtifact(aot_test);
    aot_test_step.dependOn(&run_aot_test.step);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run the AOT compiler");
    run_step.dependOn(&run_cmd.step);

    // Unit tests
    const test_step = b.step("test", "Run unit tests");

    const test_files = [_][]const u8{
        "src/aot/test_control_flow_ir.zig",
        "src/aot/test_optimizer_metrics.zig",
        "src/aot/test_licm.zig",
        "src/aot/test_loop_unroll.zig",
        "src/aot/test_liveness_analysis.zig",
        "src/aot/test_runtime_arrays.zig",
        "src/aot/test_runtime_cycle_gc.zig",
        "src/aot/test_runtime_comprehensive.zig",
    };

    for (test_files) |test_file| {
        const test_exe = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_exe.root_module.link_libc = true;
        test_exe.root_module.linkSystemLibrary("pcre2-8", .{});
        test_exe.root_module.addImport("compiler", compiler_mod);
        test_exe.root_module.addImport("extension", extension_mod);
        test_exe.root_module.addImport("shared", shared_mod);
        test_exe.root_module.addImport("nanbox_abi", nanbox_abi_mod);

        const run_test = b.addRunArtifact(test_exe);
        test_step.dependOn(&run_test.step);
    }

    // AOT coverage report
    const aot_report_step = b.step("aot-report", "Generate AOT coverage report markdown");
    const aot_report_exe = b.addExecutable(.{
        .name = "aot-coverage-report",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/aot_coverage_report.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_aot_report = b.addRunArtifact(aot_report_exe);
    aot_report_step.dependOn(&run_aot_report.step);

    // AOT benchmark tests
    const aot_bench_step = b.step("bench-aot", "Run AOT benchmark tests");

    const aot_bench_exe = b.addExecutable(.{
        .name = "aot-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark/aot_benchmark.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });
    aot_bench_exe.root_module.link_libc = true;
    aot_bench_exe.root_module.addImport("compiler", compiler_mod);
    aot_bench_exe.root_module.addImport("extension", extension_mod);
    aot_bench_exe.root_module.addImport("shared", shared_mod);

    const aot_bench_cmd = b.addRunArtifact(aot_bench_exe);
    aot_bench_step.dependOn(&aot_bench_cmd.step);

    // String benchmark tests
    const string_bench_step = b.step("bench-string", "Run string benchmark tests");

    const benchmark_module = b.createModule(.{
        .root_source_file = b.path("src/benchmark/string_benchmark.zig"),
        .target = target,
        .optimize = .fast,
    });

    const string_bench_exe = b.addExecutable(.{
        .name = "string-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/benchmarks/run_string_benchmark.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });
    string_bench_exe.root_module.addImport("string_benchmark", benchmark_module);
    string_bench_exe.root_module.link_libc = true;
    string_bench_exe.root_module.addImport("compiler", compiler_mod);
    string_bench_exe.root_module.addImport("extension", extension_mod);
    string_bench_exe.root_module.addImport("shared", shared_mod);

    const string_bench_cmd = b.addRunArtifact(string_bench_exe);
    string_bench_step.dependOn(&string_bench_cmd.step);

    // Array benchmark tests
    const array_bench_step = b.step("bench-array", "Run array benchmark tests");

    const array_benchmark_module = b.createModule(.{
        .root_source_file = b.path("src/benchmark/array_benchmark.zig"),
        .target = target,
        .optimize = .fast,
    });

    const array_bench_exe = b.addExecutable(.{
        .name = "array-benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/benchmarks/run_array_benchmark.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });
    array_bench_exe.root_module.addImport("array_benchmark", array_benchmark_module);
    array_bench_exe.root_module.link_libc = true;
    array_bench_exe.root_module.addImport("compiler", compiler_mod);
    array_bench_exe.root_module.addImport("extension", extension_mod);
    array_bench_exe.root_module.addImport("shared", shared_mod);

    const array_bench_cmd = b.addRunArtifact(array_bench_exe);
    array_bench_step.dependOn(&array_bench_cmd.step);

    // All benchmarks
    const bench_all_step = b.step("bench-all", "Run all benchmarks");
    bench_all_step.dependOn(string_bench_step);
    bench_all_step.dependOn(array_bench_step);
    bench_all_step.dependOn(aot_bench_step);

    // Regression detector tests
    const regression_test_step = b.step("test-regression", "Test regression detector");

    const regression_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark/regression_detector.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_regression_test = b.addRunArtifact(regression_test);
    regression_test_step.dependOn(&run_regression_test.step);
    test_step.dependOn(&run_regression_test.step);

    // CI integration tests
    const ci_test_step = b.step("test-ci", "Test CI integration");

    const ci_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark/ci_integration.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_ci_test = b.addRunArtifact(ci_test);
    ci_test_step.dependOn(&run_ci_test.step);
    test_step.dependOn(&run_ci_test.step);

    // AOT Differential Tests
    const aot_diff_step = b.step("test-aot-diff", "Run AOT differential tests");

    const aot_diff_exe = b.addExecutable(.{
        .name = "aot-diff-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/aot/tools/aot_diff_runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_aot_diff = b.addRunArtifact(aot_diff_exe);
    run_aot_diff.step.dependOn(b.getInstallStep());
    aot_diff_step.dependOn(&run_aot_diff.step);
    aot_test_step.dependOn(&run_aot_diff.step);

    // Clean step
    const clean_step = b.step("clean", "Clean build artifacts");
    const clean_cmd = b.addSystemCommand(&[_][]const u8{ "rm", "-rf", "zig-out", ".zig-cache" });
    clean_step.dependOn(&clean_cmd.step);
}
