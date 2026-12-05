const std = @import("std");
const task_queue_zig = @import("ziggy").task_queue;
const cloneJsonValue = task_queue_zig.json_value.cloneJsonValue;

//
// Frees a JSON value cloneJsonValue made.
//
fn freeJsonValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    switch (value) {
        .null, .bool, .integer, .float => {},
        .number_string, .string => |text| allocator.free(text),
        .array => |array| {
            for (array.items) |item| {
                freeJsonValue(allocator, item);
            }
            var owned = array;
            owned.deinit();
        },
        .object => |object| {
            var owned = object;
            var iterator = owned.iterator();
            while (iterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeJsonValue(allocator, entry.value_ptr.*);
            }
            owned.deinit(allocator);
        },
    }
}

test "cloneJsonValue makes a deep copy that outlives the original" {
    const text = "{\"nested\":{\"array\":[1,2.5,\"three\",null,true,{\"key\":\"value\"}]},\"big\":123456789012345678901234567890,\"empty\":{}}";

    var copy: std.json.Value = undefined;
    {
        var original_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
        defer original_parsed.deinit();
        copy = try cloneJsonValue(std.testing.allocator, original_parsed.value);
    }
    defer freeJsonValue(std.testing.allocator, copy);

    const serialized = try std.json.Stringify.valueAlloc(std.testing.allocator, copy, .{});
    defer std.testing.allocator.free(serialized);
    try std.testing.expectEqualStrings(text, serialized);
}
