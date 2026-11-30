const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("ziglox", .{
        .root_source_file = b.path("lib/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "ziglox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ziglox", .module = mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const lox_suite = b.addExecutable(.{
        .name = "lox_suite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/lox_suite.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ziglox", .module = mod },
            },
        }),
    });
    const run_lox_suite = b.addRunArtifact(lox_suite);
    run_lox_suite.addPassthruArgs();
    const lox_step = b.step("test-lox", "Run official Crafting Interpreters Lox test suite");
    lox_step.dependOn(&run_lox_suite.step);

    const run_bench = b.addRunArtifact(lox_suite);
    run_bench.addArg("--bench");
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run Lox benchmarks under both GC backends");
    bench_step.dependOn(&run_bench.step);

    const run_pressure = b.addRunArtifact(lox_suite);
    run_pressure.addArg("--pressure");
    run_pressure.addPassthruArgs();
    const pressure_step = b.step("pressure", "Run Lox pressure suite for optimization & JIT benchmarking");
    pressure_step.dependOn(&run_pressure.step);
}
