const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Public library module, so dependents can `@import("zig_mutate")` and drive
    // mutation testing programmatically:
    //   const dep = b.dependency("zig_mutate", .{ .target = target, .optimize = optimize });
    //   exe.root_module.addImport("zig_mutate", dep.module("zig_mutate"));
    _ = b.addModule("zig_mutate", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "zig-mutate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // Installed and exposed to dependents via `dep.artifact("zig-mutate")`, which
    // is the usual way to add a `zig build mutate` step to a downstream project.
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    const run_step = b.step("run", "Run zig-mutate");
    run_step.dependOn(&run.step);

    const test_step = b.step("test", "Run unit tests");
    for ([_][]const u8{ "src/mutate.zig", "src/report.zig", "src/config.zig", "src/root.zig" }) |root| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // `zig build mutate` — runs mutation testing on a target project.
    // A consumer would point these args at their own project + sources; here we
    // demo it against the bundled sample. Override with:
    //   zig build mutate -- <project_dir> <target_rel>
    const mutate_run = b.addRunArtifact(exe);
    mutate_run.addArgs(&.{ "run", "sample", "src" });
    if (b.args) |args| mutate_run.addArgs(args);
    const mutate_step = b.step("mutate", "Run mutation testing (demo: the sample project)");
    mutate_step.dependOn(&mutate_run.step);
}
