//
// The task types the core's tests register: small task handlers that finish, fail, sleep, spin, start children or show a dialog, each
// named for what a test needs a task to do.
//

const std = @import("std");
const ziggy = @import("ziggy");

const task_runner = ziggy.task_runner;
const TaskServices = task_runner.TaskServices;
const TaskContext = task_runner.TaskContext;
const Timers = ziggy.timers.Timers;
const Raw = ziggy.json.Raw;

//
// Sleeps for a task, returning error.Cancelled early when the task is cancelled.
//
fn sleepOrCancel(services: TaskServices, io: std.Io, allocator: std.mem.Allocator, milliseconds: i64) !void {
    var remaining = milliseconds;
    while (remaining > 0) : (remaining -= 1) {
        services.handleMessages(io, allocator, null);
        try services.checkCancelled();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    services.handleMessages(io, allocator, null);
    try services.checkCancelled();
}

fn quickTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = payload;
    try services.sendEvent(io, allocator, .{ .text = "hello" });
    return try std.json.Stringify.valueAlloc(allocator, "done", .{ .emit_null_optional_fields = false });
}

fn spinTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = payload;
    var step: u32 = 0;
    while (true) : (step += 1) {
        services.handleMessages(io, allocator, null);
        try services.checkCancelled();
        try services.sendEvent(io, allocator, .{ .step = step });
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

fn failTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = payload;
    return error.TestFailure;
}

//
// Sets its failure text with fail_with, with characters JSON escapes, then fails with error.TestFailure, so a test sees the text in
// place of the error's name.
//
fn failWithTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = payload;
    services.fail_with("the task failed because \"the test\" chose to, at C:\\dir");
    return error.TestFailure;
}

fn sleepTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const milliseconds = ziggy.json.getInteger(payload, "ms") orelse 0;
    const name = ziggy.json.getString(payload, "name") orelse "sleep";
    try services.sendEvent(io, allocator, .{ .start = name });
    try sleepOrCancel(services, io, allocator, milliseconds);
    try services.sendEvent(io, allocator, .{ .end = name });
    return null;
}

fn parentTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    const children = ziggy.json.getInteger(payload, "children") orelse 0;
    const child_ms = ziggy.json.getInteger(payload, "childMs") orelse 5;
    const parent_name = ziggy.json.getString(payload, "name") orelse "parent";
    var index: i64 = 0;
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(allocator);
    while (index < children) : (index += 1) {
        try ids.append(allocator, try services.queueChild(io, allocator, timers, "child", .{ .name = parent_name, .ms = child_ms }, null));
    }
    for (ids.items) |id| {
        const completion = try services.awaitTask(io, allocator, timers, id);
        if (completion.result_json) |text| {
            allocator.free(text);
        }
        if (completion.error_message) |text| {
            allocator.free(text);
        }
    }
    try services.sendEvent(io, allocator, .{ .allChildrenDone = parent_name });
    return null;
}

fn awaitOneTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const first = try services.queueChild(io, allocator, timers, "child-result", .{}, null);
    const second = try services.queueChild(io, allocator, timers, "fail", .{}, null);
    const first_completion = try services.awaitTask(io, allocator, timers, first);
    defer if (first_completion.result_json) |text| allocator.free(text);
    defer if (first_completion.error_message) |text| allocator.free(text);
    const second_completion = try services.awaitTask(io, allocator, timers, second);
    defer if (second_completion.result_json) |text| allocator.free(text);
    defer if (second_completion.error_message) |text| allocator.free(text);
    const text = try ziggy.json.stringify(allocator, .{
        .first = @tagName(first_completion.status),
        .firstResult = Raw{ .text = first_completion.result_json orelse "null" },
        .second = @tagName(second_completion.status),
        .secondError = second_completion.error_message orelse "",
    });
    defer allocator.free(text);
    return try std.json.Stringify.valueAlloc(allocator, Raw{
        .text = text,
    }, .{ .emit_null_optional_fields = false });
}

fn runChildrenInTurnTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const first = try services.runChild(io, allocator, timers, "child-result", .{}, null);
    defer if (first.result_json) |text| allocator.free(text);
    defer if (first.error_message) |text| allocator.free(text);
    const second = try services.runChild(io, allocator, timers, "fail", .{}, null);
    defer if (second.result_json) |text| allocator.free(text);
    defer if (second.error_message) |text| allocator.free(text);
    const third = try services.runChild(io, allocator, timers, "child-result", .{}, null);
    defer if (third.result_json) |text| allocator.free(text);
    defer if (third.error_message) |text| allocator.free(text);
    const text = try ziggy.json.stringify(allocator, .{
        .first = @tagName(first.status),
        .firstResult = Raw{ .text = first.result_json orelse "null" },
        .second = @tagName(second.status),
        .secondError = second.error_message orelse "",
        .third = @tagName(third.status),
        .thirdResult = Raw{ .text = third.result_json orelse "null" },
    });
    defer allocator.free(text);
    return try std.json.Stringify.valueAlloc(allocator, Raw{
        .text = text,
    }, .{ .emit_null_optional_fields = false });
}

fn childResultTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = io;
    _ = context;
    _ = payload;
    return try std.json.Stringify.valueAlloc(allocator, "child result", .{ .emit_null_optional_fields = false });
}

fn childTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const milliseconds = ziggy.json.getInteger(payload, "ms") orelse 0;
    const name = ziggy.json.getString(payload, "name") orelse "child";
    try services.sendEvent(io, allocator, .{ .childStart = name });
    try sleepOrCancel(services, io, allocator, milliseconds);
    try services.sendEvent(io, allocator, .{ .childEnd = name });
    return null;
}

fn blockedParentTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const first = try services.queueChild(io, allocator, timers, "child", .{ .name = "blocked", .ms = 100000 }, null);
    const second = try services.queueChild(io, allocator, timers, "child", .{ .name = "blocked", .ms = 100000 }, null);
    const first_completion = try services.awaitTask(io, allocator, timers, first);
    if (first_completion.result_json) |text| {
        allocator.free(text);
    }
    if (first_completion.error_message) |text| {
        allocator.free(text);
    }
    const second_completion = try services.awaitTask(io, allocator, timers, second);
    if (second_completion.result_json) |text| {
        allocator.free(text);
    }
    if (second_completion.error_message) |text| {
        allocator.free(text);
    }
    services.handleMessages(io, allocator, null);
    try services.checkCancelled();
    return null;
}

fn flooderTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const count = ziggy.json.getInteger(payload, "count") orelse 0;
    var index: i64 = 0;
    while (index < count) : (index += 1) {
        try services.sendEvent(io, allocator, .{ .seq = index });
    }
    return null;
}

fn pickOpenTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    const title: ?[]const u8 = if (payload == .string) payload.string else null;
    const picked = try services.pickPaths(io, allocator, timers, .open_files, title, null);
    defer allocator.free(picked);
    return try std.json.Stringify.valueAlloc(allocator, Raw{
        .text = picked,
    }, .{ .emit_null_optional_fields = false });
}

fn pickSaveTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    const initial_name: ?[]const u8 = if (payload == .string) payload.string else null;
    const picked = try services.pickPaths(io, allocator, timers, .save_file, null, initial_name);
    defer allocator.free(picked);
    return try std.json.Stringify.valueAlloc(allocator, Raw{
        .text = picked,
    }, .{ .emit_null_optional_fields = false });
}

//
// The app's config and state paths a task is given, so a test can see them in its outputs.
//
const TaskPaths = struct {
    // The path of the app's config file.
    configPath: []const u8,
    // The path of the app's state file.
    statePath: []const u8,
};

fn pathsTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = io;
    _ = payload;
    return try std.json.Stringify.valueAlloc(allocator, TaskPaths{ .configPath = context.config_path, .statePath = context.state_path }, .{ .emit_null_optional_fields = false });
}

//
// The app's config and state paths, read from the context of a task.
//
fn pathsQueueTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = io;
    _ = timers;
    _ = payload;
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(allocator);
    try object.put(allocator, "configPath", .{ .string = context.config_path });
    try object.put(allocator, "statePath", .{ .string = context.state_path });
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = object }, .{ .emit_null_optional_fields = false });
}

//
// The task handlers the tests register.
//
pub const task_handlers = [_]task_runner.TaskHandlerEntry{
    .{ .name = "quick", .handler = quickTask },
    .{ .name = "paths", .handler = pathsTask },
    .{ .name = "paths-queue", .handler = pathsQueueTask },
    .{ .name = "spin", .handler = spinTask },
    .{ .name = "fail", .handler = failTask },
    .{ .name = "fail-with", .handler = failWithTask },
    .{ .name = "sleep", .handler = sleepTask },
    .{ .name = "parent", .handler = parentTask },
    .{ .name = "child", .handler = childTask },
    .{ .name = "child-result", .handler = childResultTask },
    .{ .name = "await-one", .handler = awaitOneTask },
    .{ .name = "run-children-in-turn", .handler = runChildrenInTurnTask },
    .{ .name = "blocked-parent", .handler = blockedParentTask },
    .{ .name = "flooder", .handler = flooderTask },
    .{ .name = "pick-open", .handler = pickOpenTask },
    .{ .name = "pick-save", .handler = pickSaveTask },
    .{ .name = "keep-sleep", .handler = sleepTask, .kind = .keep_alive },
    .{ .name = "keep-parent", .handler = parentTask, .kind = .keep_alive },
};
