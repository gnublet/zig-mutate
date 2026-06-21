const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/calc.zig"), .target = target, .optimize = optimize,
    }) });
    const test_step = b.step("test", "t");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
