const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Pass only `{ target, optimize }` so downstream packages share one `zio` module instance.
    const zio_mod = b.dependency("zio", .{
        .target = target,
        .optimize = optimize,
    }).module("zio");
    const falcon_mod = b.dependency("falcon", .{
        .target = target,
        .optimize = optimize,
    }).module("falcon");

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "name", @tagName(zon.name));
    build_options.addOption([]const u8, "version", zon.version);
    const build_options_mod = build_options.createModule();

    const wing_mod = b.addModule("wing", .{
        .root_source_file = b.path("src/wing.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "falcon", .module = falcon_mod },
            .{ .name = "zio", .module = zio_mod },
            .{ .name = "wing_build_options", .module = build_options_mod },
        },
    });

    // Unit, end-to-end integration, and steady-state zero-allocation test suites.
    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wing", .module = wing_mod },
            .{ .name = "falcon", .module = falcon_mod },
            .{ .name = "zio", .module = zio_mod },
        },
    });
    const zero_alloc_mod = b.createModule(.{
        .root_source_file = b.path("tests/zero_alloc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wing", .module = wing_mod },
            .{ .name = "falcon", .module = falcon_mod },
            .{ .name = "zio", .module = zio_mod },
        },
    });

    const test_suites = [_]struct {
        name: []const u8,
        module: *std.Build.Module,
    }{
        .{ .name = "unit", .module = wing_mod },
        .{ .name = "integration", .module = integration_mod },
        .{ .name = "zero-alloc", .module = zero_alloc_mod },
    };

    const test_step = b.step("test", "Run all tests (unit, integration, zero-alloc)");
    // Fast semantic analysis check for ZLS build-on-save (`-fno-emit-bin`).
    const check_step = b.step("check", "Check compilation of library, tests, and examples without emitting binaries");
    for (test_suites) |suite| {
        const tests = b.addTest(.{
            .name = suite.name,
            .root_module = suite.module,
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);

        check_step.dependOn(&b.addTest(.{
            .name = suite.name,
            .root_module = suite.module,
        }).step);
    }

    // Formatting across all Zig and ZON sources.
    const fmt_step = b.step("fmt", "Format Zig source files");
    fmt_step.dependOn(&b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "build.zig.zon", "src", "tests", "examples" }),
    }).step);

    // Examples (per-example `run-<name>` steps so the packaged library tarball builds
    // cleanly with `zig build` without bundling `examples/`).
    const examples = [_][]const u8{
        "hello",
        "demo",
    };
    for (examples) |name| {
        const example_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "wing", .module = wing_mod },
                .{ .name = "falcon", .module = falcon_mod },
                .{ .name = "zio", .module = zio_mod },
            },
        });
        const exe_name = b.fmt("wing-{s}", .{name});
        const exe = b.addExecutable(.{
            .name = exe_name,
            .root_module = example_mod,
        });

        check_step.dependOn(&b.addExecutable(.{
            .name = exe_name,
            .root_module = example_mod,
        }).step);

        const run_example = b.addRunArtifact(exe);
        run_example.addPassthruArgs();
        const run_step = b.step(
            b.fmt("run-{s}", .{name}),
            b.fmt("Run the {s} example", .{name}),
        );
        run_step.dependOn(&run_example.step);
    }
}
