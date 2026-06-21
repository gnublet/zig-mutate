const std = @import("std");

/// Code under test. The mutation tool targets functions like these.
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

pub fn isPositive(x: i32) bool {
    return x > 0;
}

pub fn sign(x: i32) i32 {
    if (x > 0) return 1;
    return 0;
}

test "add" {
    try std.testing.expectEqual(@as(i32, 5), add(2, 3));
    try std.testing.expectEqual(@as(i32, 0), add(-3, 3));
}

test "isPositive" {
    try std.testing.expect(isPositive(1));
    try std.testing.expect(!isPositive(0));
    try std.testing.expect(!isPositive(-5));
}

test "sign" {
    try std.testing.expectEqual(@as(i32, 1), sign(7));
    try std.testing.expectEqual(@as(i32, 0), sign(0));
    try std.testing.expectEqual(@as(i32, 0), sign(-3));
}
