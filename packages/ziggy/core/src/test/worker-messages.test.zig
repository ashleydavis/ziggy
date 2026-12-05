const std = @import("std");
const ziggy = @import("ziggy");

const messages = ziggy.worker_messages;
const task_queue_types = ziggy.task_queue.types;

//
// Fails unless the JSON text the message encodes to holds the same JSON as what the TypeScript sends, key order aside (a JSON object
// has none).
//
fn expectSameJson(allocator: std.mem.Allocator, typescript_sends: []const u8, message: anytype) !void {
    const encoded = try messages.encode(allocator, message);
    defer allocator.free(encoded);
    var expected_parsed = try std.json.parseFromSlice(std.json.Value, allocator, typescript_sends, .{});
    defer expected_parsed.deinit();
    var actual_parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer actual_parsed.deinit();
    const expected = expected_parsed.value;
    const actual = actual_parsed.value;
    if (!jsonEqual(expected, actual)) {
        std.debug.print("expected {s}\nencoded  {s}\n", .{ typescript_sends, encoded });
        return error.NotTheSameJson;
    }
}

//
// Whether two JSON values are the same, key order aside.
//
fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .null => return b == .null,
        .bool => |value| return b == .bool and b.bool == value,
        .integer => |value| return b == .integer and b.integer == value,
        .float => |value| return b == .float and b.float == value,
        .number_string => |value| return b == .number_string and std.mem.eql(u8, value, b.number_string),
        .string => |value| return b == .string and std.mem.eql(u8, value, b.string),
        .array => |items| {
            if (b != .array or b.array.items.len != items.items.len) {
                return false;
            }
            for (items.items, b.array.items) |left, right| {
                if (!jsonEqual(left, right)) {
                    return false;
                }
            }
            return true;
        },
        .object => |object| {
            if (b != .object or b.object.count() != object.count()) {
                return false;
            }
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse {
                    return false;
                };
                if (!jsonEqual(entry.value_ptr.*, other)) {
                    return false;
                }
            }
            return true;
        },
    }
}

test "execute encodes to the IWorkerMessage the TypeScript sends" {
    const allocator = std.testing.allocator;
    var data_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"path\":\"a.jpg\"}", .{});
    defer data_parsed.deinit();
    try expectSameJson(allocator, "{\"type\":\"execute\",\"taskId\":\"t1\",\"taskType\":\"hash\",\"data\":{\"path\":\"a.jpg\"},\"source\":\"db\"}", messages.IWorkerMessage{
        .taskId = "t1",
        .taskType = "hash",
        .data = data_parsed.value,
        .source = "db",
    });
}

test "cancel-tasks, shutdown and worker-ready encode to the messages the TypeScript sends" {
    const allocator = std.testing.allocator;
    try expectSameJson(allocator, "{\"type\":\"cancel-tasks\",\"source\":\"db\"}", messages.IWorkerCancelTasksMessage{
        .source = "db",
    });
    try expectSameJson(allocator, "{\"type\":\"shutdown\"}", messages.IWorkerShutdownMessage{});
    try expectSameJson(allocator, "{\"type\":\"worker-ready\"}", messages.IWorkerReadyMessage{});
}

test "task-completed encodes to the IWorkerTaskCompletedMessage the TypeScript sends, for a task that succeeded and one that failed" {
    const allocator = std.testing.allocator;
    var inputs_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"n\":1}", .{});
    defer inputs_parsed.deinit();
    try expectSameJson(allocator, "{\"type\":\"task-completed\",\"taskId\":\"t1\",\"result\":{\"taskId\":\"t1\",\"type\":\"hash\",\"inputs\":{\"n\":1},\"status\":\"succeeded\",\"outputs\":\"abc\"}}", messages.IWorkerTaskCompletedMessage{
        .taskId = "t1",
        .result = .{
            .taskId = "t1",
            .status = .Succeeded,
            .outputs = .{ .string = "abc" },
            .type = "hash",
            .inputs = inputs_parsed.value,
        },
    });
    try expectSameJson(allocator, "{\"type\":\"task-completed\",\"taskId\":\"t2\",\"result\":{\"taskId\":\"t2\",\"type\":\"hash\",\"inputs\":null,\"status\":\"failed\",\"error\":{\"name\":\"Error\",\"message\":\"boom\"},\"errorMessage\":\"boom\"}}", messages.IWorkerTaskCompletedMessage{
        .taskId = "t2",
        .result = .{
            .taskId = "t2",
            .status = .Failed,
            .@"error" = .{
                .name = "Error",
                .message = "boom",
            },
            .errorMessage = "boom",
            .type = "hash",
            .inputs = .null,
        },
    });
}

test "task-message encodes to the IWorkerTaskMessage the TypeScript sends" {
    const allocator = std.testing.allocator;
    var message_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"type\":\"progress\",\"done\":3}", .{});
    defer message_parsed.deinit();
    try expectSameJson(allocator, "{\"type\":\"task-message\",\"taskId\":\"t1\",\"message\":{\"type\":\"progress\",\"done\":3}}", messages.IWorkerTaskMessage{
        .taskId = "t1",
        .message = message_parsed.value,
    });
}

test "queue-task encodes to the IWorkerQueueTaskMessage the TypeScript sends, with the priority's string and none left out" {
    const allocator = std.testing.allocator;
    try expectSameJson(allocator, "{\"type\":\"queue-task\",\"taskId\":\"c1\",\"taskType\":\"hash\",\"data\":null,\"source\":\"db\",\"priority\":\"interactive\"}", messages.IWorkerQueueTaskMessage{
        .taskId = "c1",
        .taskType = "hash",
        .data = .null,
        .source = "db",
        .priority = .Interactive,
    });
    // JSON.stringify leaves out an undefined priority.
    try expectSameJson(allocator, "{\"type\":\"queue-task\",\"taskId\":\"c2\",\"taskType\":\"hash\",\"data\":null,\"source\":\"db\"}", messages.IWorkerQueueTaskMessage{
        .taskId = "c2",
        .taskType = "hash",
        .data = .null,
        .source = "db",
    });
}

test "log encodes to the IWorkerLogMessage the TypeScript sends, with the error and the tool's output only when they are given" {
    const allocator = std.testing.allocator;
    try expectSameJson(allocator, "{\"type\":\"log\",\"level\":\"info\",\"message\":\"hello\"}", messages.IWorkerLogMessage{
        .level = .info,
        .message = "hello",
    });
    try expectSameJson(allocator, "{\"type\":\"log\",\"level\":\"exception\",\"message\":\"failed\",\"error\":\"Error: boom\"}", messages.IWorkerLogMessage{
        .level = .exception,
        .message = "failed",
        .@"error" = "Error: boom",
    });
    try expectSameJson(allocator, "{\"type\":\"log\",\"level\":\"tool\",\"message\":\"some-tool\",\"toolData\":{\"stdout\":\"out\"}}", messages.IWorkerLogMessage{
        .level = .tool,
        .message = "some-tool",
        .toolData = .{
            .stdout = "out",
        },
    });
    try expectSameJson(allocator, "{\"type\":\"log\",\"level\":\"error\",\"message\":\"bad\"}", messages.IWorkerLogMessage{
        .level = .@"error",
        .message = "bad",
    });
}

test "native-app-request carries the request's id, the native function and its input, and native-app-response the same id and the result or the reason" {
    const allocator = std.testing.allocator;
    const input_text = try messages.encode(allocator, messages.PickPathsInput{
        .kind = 2,
        .title = "Choose",
    });
    defer allocator.free(input_text);
    var input_parsed = try std.json.parseFromSlice(std.json.Value, allocator, input_text, .{});
    defer input_parsed.deinit();
    try expectSameJson(allocator, "{\"type\":\"native-app-request\",\"requestId\":4,\"function\":\"pick-paths\",\"input\":{\"kind\":2,\"title\":\"Choose\"}}", messages.INativeAppRequestMessage{
        .requestId = 4,
        .function = messages.NativeAppFunction.pick_paths,
        .input = input_parsed.value,
    });
    try expectSameJson(allocator, "{\"type\":\"native-app-response\",\"requestId\":4,\"result\":\"[\\\"/a\\\"]\"}", messages.INativeAppResponseMessage{
        .requestId = 4,
        .result = .{ .string = "[\"/a\"]" },
    });
    try expectSameJson(allocator, "{\"type\":\"native-app-response\",\"requestId\":5,\"error\":\"NativeCallMissing\"}", messages.INativeAppResponseMessage{
        .requestId = 5,
        .@"error" = "NativeCallMissing",
    });
}

test "a message's text decodes back to the struct of its type, and typeOf names the type" {
    const allocator = std.testing.allocator;
    // The text the TypeScript sends, with its own key order and a field the struct does not have.
    const text = "{\"source\":\"db\",\"taskType\":\"hash\",\"data\":[1],\"taskId\":\"c1\",\"priority\":\"background\",\"type\":\"queue-task\",\"extra\":true}";
    var decoded_parsed = try messages.decode(messages.IWorkerQueueTaskMessage, allocator, text);
    defer decoded_parsed.deinit();
    const decoded = decoded_parsed.value;
    try std.testing.expectEqualStrings("c1", decoded.taskId);
    try std.testing.expectEqualStrings("hash", decoded.taskType);
    try std.testing.expectEqualStrings("db", decoded.source);
    try std.testing.expectEqual(task_queue_types.TaskPriority.Background, decoded.priority.?);
    var parsed_result = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed_result.deinit();
    const parsed = parsed_result.value;
    try std.testing.expectEqualStrings("queue-task", messages.typeOf(parsed).?);
    try std.testing.expect(messages.typeOf(.{ .integer = 1 }) == null);
}

test "TaskStatus and TaskPriority are written and read as the TypeScript enums' strings" {
    const allocator = std.testing.allocator;
    const failed_text = try messages.encode(allocator, task_queue_types.TaskStatus.Failed);
    defer allocator.free(failed_text);
    try std.testing.expectEqualStrings("\"failed\"", failed_text);
    const interactive_text = try messages.encode(allocator, task_queue_types.TaskPriority.Interactive);
    defer allocator.free(interactive_text);
    try std.testing.expectEqualStrings("\"interactive\"", interactive_text);
    var status_parsed = try std.json.parseFromSlice(task_queue_types.TaskStatus, allocator, "\"succeeded\"", .{});
    defer status_parsed.deinit();
    try std.testing.expectEqual(task_queue_types.TaskStatus.Succeeded, status_parsed.value);
    var priority_parsed = try std.json.parseFromValue(task_queue_types.TaskPriority, allocator, .{ .string = "background" }, .{});
    defer priority_parsed.deinit();
    try std.testing.expectEqual(task_queue_types.TaskPriority.Background, priority_parsed.value);
    try std.testing.expectError(error.InvalidEnumTag, std.json.parseFromSlice(task_queue_types.TaskStatus, allocator, "\"Succeeded\"", .{}));
}
