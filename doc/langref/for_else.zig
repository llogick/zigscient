const expectEqual = @import("std").testing.expectEqual;

test "for else" {
    const items = [_]i32{ 3, 4, 5 };

    const result = for (items) |value| {
        if (value > 10) break value;
    } else 0;

    try expectEqual(0, result);

    const more_items = [_]i32{ 3, 4, 11, 5 };

    const another_result = for (more_items) |value| {
        if (value > 10) break value;
    } else 0;

    try expectEqual(11, another_result);
}

// test
