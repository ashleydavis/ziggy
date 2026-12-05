const std = @import("std");
const MuteLog = @import("ziggy").log.mute_log.MuteLog;
const task_queue_zig = @import("ziggy").task_queue;
const types = task_queue_zig.types;

test "TaskStatus.toString returns the enum values" {
    try std.testing.expectEqualStrings("pending", types.TaskStatus.Pending.toString());
    try std.testing.expectEqualStrings("running", types.TaskStatus.Running.toString());
    try std.testing.expectEqualStrings("succeeded", types.TaskStatus.Succeeded.toString());
    try std.testing.expectEqualStrings("failed", types.TaskStatus.Failed.toString());
}

test "eventTypeOf returns the string type of an object event" {
    const allocator = std.testing.allocator;
    var typed_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"type\":\"replicate-progress\",\"progress\":\"x\"}", .{});
    defer typed_parsed.deinit();
    const typed = typed_parsed.value;
    try std.testing.expectEqualStrings("replicate-progress", types.eventTypeOf(typed).?);
    var untyped_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"progress\":\"x\"}", .{});
    defer untyped_parsed.deinit();
    const untyped = untyped_parsed.value;
    try std.testing.expect(types.eventTypeOf(untyped) == null);
    var number_type_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"type\":5}", .{});
    defer number_type_parsed.deinit();
    const number_type = number_type_parsed.value;
    try std.testing.expect(types.eventTypeOf(number_type) == null);
    try std.testing.expect(types.eventTypeOf(.{ .string = "type" }) == null);
    try std.testing.expect(types.eventTypeOf(.null) == null);
}

test "ITaskResult round-trips through JSON" {
    const allocator = std.testing.allocator;
    const result: types.ITaskResult = .{
        .taskId = "t1",
        .status = .Failed,
        .@"error" = .{ .name = "Error", .message = "boom" },
        .errorMessage = "boom",
        .outputs = null,
        .type = "verify-file",
        .inputs = .{ .string = "in" },
    };
    const json = try std.json.Stringify.valueAlloc(allocator, result, .{});
    defer allocator.free(json);
    var parsed_result = try std.json.parseFromSlice(types.ITaskResult, allocator, json, .{});
    defer parsed_result.deinit();
    const parsed = parsed_result.value;
    try std.testing.expectEqualStrings("t1", parsed.taskId);
    try std.testing.expectEqual(types.TaskStatus.Failed, parsed.status);
    try std.testing.expectEqualStrings("boom", parsed.@"error".?.message);
    try std.testing.expectEqualStrings("in", parsed.inputs.string);
}

//
// Counts the calls of a callback closure.
//
fn countCall(context: ?*anyopaque, allocator: std.mem.Allocator, log: @import("ziggy").log.ILog, taskId: []const u8) void {
    _ = log;
    _ = allocator;
    _ = taskId;
    const counter: *usize = @ptrCast(@alignCast(context.?));
    counter.* += 1;
}

//
// Counts the calls of an unsubscribe closure and records the key.
//
fn recordUnsubscribe(context: ?*anyopaque, allocator: std.mem.Allocator, key: usize) void {
    _ = allocator;
    const recorded_key: *usize = @ptrCast(@alignCast(context.?));
    recorded_key.* = key;
}

test "callback closures call their function with their context" {
    const console_log = MuteLog.init();
    var counter: usize = 0;
    const callback: types.TaskAddedCallback = .{ .context = &counter, .function = countCall };
    callback.call(std.testing.allocator, console_log, "a");
    callback.call(std.testing.allocator, console_log, "b");
    try std.testing.expectEqual(@as(usize, 2), counter);

    var recorded_key: usize = 0;
    const unsubscribe: types.UnsubscribeFn = .{ .context = &recorded_key, .key = 42, .function = recordUnsubscribe };
    unsubscribe.call(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 42), recorded_key);
}
