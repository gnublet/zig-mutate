const std = @import("std");

pub fn double(x: i32) i32 {
    return x + x;
}

// Weak test: only checks the x==0 case, so `+` -> `-` survives (0-0 == 0+0).
test "double weak" {
    try std.testing.expectEqual(@as(i32, 0), double(0));
}
