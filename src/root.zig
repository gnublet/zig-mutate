//! zig-mutate public library API.
//!
//! Consumers that want to drive mutation testing programmatically (rather than
//! via the CLI) import this module:
//!
//!     const zm = @import("zig_mutate");
//!     var summary = try zm.runner.run(gpa, io, .{ .project_dir = ".", .target_rel = "src" });
//!     defer summary.deinit(gpa);
//!
//! Most users instead consume the installed `zig-mutate` binary in a build step.

pub const mutate = @import("mutate.zig");
pub const runner = @import("runner.zig");
pub const report = @import("report.zig");
pub const config = @import("config.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
