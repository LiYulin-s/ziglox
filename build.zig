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

    const mir_lib, const mir_mod = buildMir(b, target, optimize);
    _ = mir_mod;

    const mir_step = b.step("mir", "Build the MIR JIT library");
    mir_step.dependOn(&mir_lib.step);
}

/// Builds the upstream MIR C library and its translated Zig module, returning
/// `{ lib, module }` so consumers only need `.imports = &.{.{ .name = "mir", .module = mir_mod }}`.
fn buildMir(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) struct { *std.Build.Step.Compile, *std.Build.Module } {
    const upstream = b.dependency("mir", .{});
    const upstream_root = upstream.path("");

    const lib_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addIncludePath(upstream_root);
    lib_mod.addCSourceFiles(.{
        .root = upstream_root,
        .files = &.{
            "mir.c",
            "mir-gen.c",
            "c2mir/c2mir.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-fsigned-char",
            "-O3",
            "-DNDEBUG=1",
            // Upstream MIR contains constructs flagged by UBSan in Debug builds.
            "-fno-sanitize=undefined",
        },
    });
    if (target.result.os.tag == .windows) {
        lib_mod.linkSystemLibrary("kernel32", .{});
        lib_mod.linkSystemLibrary("psapi", .{});
    } else {
        lib_mod.linkSystemLibrary("m", .{});
        lib_mod.linkSystemLibrary("dl", .{});
    }

    const lib = b.addLibrary(.{
        .name = "mir",
        .linkage = .static,
        .root_module = lib_mod,
    });

    const headers = b.addWriteFiles();
    const wrapper_h = headers.add("mir_all.h",
        \\#include "mir.h"
        \\#include "mir-gen.h"
        \\#include "c2mir/c2mir.h"
        \\
    );

    const translate = b.addTranslateC(.{
        .root_source_file = wrapper_h,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(upstream_root);

    const module = translate.createModule();
    module.linkLibrary(lib);

    return .{ lib, module };
}
