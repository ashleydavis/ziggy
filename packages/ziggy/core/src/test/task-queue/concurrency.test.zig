//
// Tests for the parts of the queue that only show themselves when more than one thing is happening at
// once: a worker taking the next task while another is still busy, a task failing, a task being
// cancelled, and every path that shuts the queue down.
//
// The workers share nothing with the test's thread. What a task did comes back to the test as its result and its events, and a task
// that holds its worker is let go by a cancel of the source `release_source`, which reaches every worker as a message.
//

const std = @import("std");
const task_queue_zig = @import("ziggy").task_queue;
const utils = ziggy.utils;
const logging = ziggy.log;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const types = task_queue_zig.types;
const ITaskResult = types.ITaskResult;
const ITaskContext = types.ITaskContext;
const ITaskEventData = types.ITaskEventData;
const TaskStatus = types.TaskStatus;
const ziggy = @import("ziggy");
const Timers = ziggy.timers.Timers;
const TimerList = ziggy.timers.TimerList;
const setQueueBackend = task_queue_zig.queue_backend.setQueueBackend;
const getQueueBackend = task_queue_zig.queue_backend.getQueueBackend;
const IQueueBackend = task_queue_zig.queue_backend.IQueueBackend;
const WorkerPool = ziggy.worker_pool.WorkerPool;
const errors = utils.errors;

//
// The source whose cancel lets every held task go.
//
const release_source = "concurrency-release";

//
// The task types the pools of these tests run, each with its handler. "concurrency-no-such-handler" is not one of them.
//
const test_task_types = [_]ziggy.task_runner.TaskHandlerEntry{
    .{ .name = "concurrency-task", .handler = recordingTaskHandler },
    .{ .name = "concurrency-failing-task", .handler = failingHandler },
    .{ .name = "concurrency-cancellation-task", .handler = cancellationCheckingHandler },
    .{ .name = "concurrency-event-task", .handler = eventSendingTaskHandler },
};

//
// Makes a pool of the given number of workers, run by the calling thread, with the task types of these tests and the session every
// task of a test runs with.
//
fn createPool(allocator: std.mem.Allocator, workers: usize) !*WorkerPool {
    return try WorkerPool.create(allocator, .{
        .max_workers = @intCast(workers),
        .tasks = &test_task_types,
        .worker_options = .{
            .workerId = 0,
            .sessionId = "test-session",
            .maxConcurrentChildTasks = 2,
        },
    });
}

//
// The types of the tasks still waiting for a worker of the pool, in the order they will be dispatched, copied with the allocator.
//
fn pendingTaskTypes(allocator: std.mem.Allocator, pool: *WorkerPool) ![]const []const u8 {
    const task_types = try allocator.alloc([]const u8, pool.pending_tasks.items.len);
    errdefer allocator.free(task_types);
    for (pool.pending_tasks.items, task_types) |task, *task_type| {
        task_type.* = try allocator.dupe(u8, task.task_type);
    }
    return task_types;
}

//
// Frees the types pendingTaskTypes copied.
//
fn freePendingTaskTypes(allocator: std.mem.Allocator, task_types: []const []const u8) void {
    for (task_types) |task_type| {
        allocator.free(task_type);
    }
    allocator.free(task_types);
}

//
// Parses JSON text into a value the caller frees.
//
fn json(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Where a held task is: let go, or out of time.
//
const Hold = struct {
    // Set by the cancel of `release_source`.
    released: bool,
    // Set when no cancel came in time.
    timed_out: bool,
};

//
// The callback of the cancel of `release_source`: lets the held task go.
//
fn markReleased(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) void {
    _ = io;
    _ = allocator;
    const hold: *Hold = @ptrCast(@alignCast(context.?));
    hold.released = true;
}

//
// The timer that gives up on a cancel that never comes, so a broken test fails instead of hanging the suite.
//
fn holdTimedOut(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, services: ?*const anyopaque) void {
    _ = services;
    _ = io;
    _ = allocator;
    _ = timers;
    const hold: *Hold = @ptrCast(@alignCast(context.?));
    hold.timed_out = true;
}

//
// Holds the task's worker, reading the worker's messages, until the test cancels `release_source`.
//
fn waitForRelease(allocator: std.mem.Allocator, io: std.Io, timers: Timers) !void {
    const console_log = logging.mute_log.MuteLog.init();
    const backend = try getQueueBackend();
    var hold: Hold = .{
        .released = false,
        .timed_out = false,
    };
    const unsubscribe = try backend.onTasksCancelled(allocator, release_source, .{
        .context = &hold,
        .function = markReleased,
    });
    defer unsubscribe.call(allocator);
    const timer = try timers.setTimeout(io, .{
        .context = &hold,
        .function = holdTimedOut,
    }, 30_000);
    defer timers.clearTimeout(timer);
    while (!hold.released and !hold.timed_out) {
        backend.waitForMessage(io, allocator, timers, console_log);
    }
    if (!hold.released) {
        return error.ReleaseNeverCame;
    }
}

//
// A handler that sends an event naming the task when it starts, holds its worker when its data requests it, and returns the name.
//
fn recordingTaskHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    const name = data.object.get("name").?.string;
    var event: std.json.ObjectMap = .empty;
    defer event.deinit(allocator);
    try event.put(allocator, "type", .{ .string = "started" });
    try event.put(allocator, "name", .{ .string = name });
    try services.sendEvent(io, allocator, std.json.Value{ .object = event });
    if (data.object.get("hold") != null) {
        try waitForRelease(allocator, io, timers);
    }
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = name }, .{ .emit_null_optional_fields = false });
}

//
// A handler that sends an event and returns the task's name.
//
fn eventSendingTaskHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const name = data.object.get("name").?.string;
    const event = try json(allocator, "{\"type\":\"note\"}");
    defer event.deinit();
    try services.sendEvent(io, allocator, event.value);
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = name }, .{ .emit_null_optional_fields = false });
}

//
// A handler that waits to be cancelled, for up to 30 seconds, and returns whether it saw the cancel.
//
fn cancellationCheckingHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = data;
    var attempts: usize = 0;
    while (!services.isCancelled() and attempts < 3000) : (attempts += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
        services.handleMessages(io, allocator, null);
    }
    return try std.json.Stringify.valueAlloc(allocator, services.isCancelled(), .{ .emit_null_optional_fields = false });
}

//
// A handler that fails.
//
fn failingHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = data;
    return errors.throwError("task blew up", .{});
}

//
// Records the status, error message and output of every result it is given, in order.
//
const ResultRecorder = struct {
    // The statuses.
    statuses: std.ArrayList(TaskStatus),
    // The error message of each result ("" when there is none).
    errorMessages: std.ArrayList([]const u8),
    // The output of each result as JSON text ("null" when there is none).
    outputs: std.ArrayList([]const u8),

    const empty: ResultRecorder = .{
        .statuses = .empty,
        .errorMessages = .empty,
        .outputs = .empty,
    };

    //
    // The completion callback. The copies are allocated with the test thread's allocator, which it is given.
    //
    fn record(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, _: Timers, log: ziggy.log.ILog, result: ITaskResult) anyerror!void {
        _ = log;
        _ = io;
        const self: *ResultRecorder = @ptrCast(@alignCast(context.?));
        try self.statuses.append(allocator, result.status);
        try self.errorMessages.append(allocator, try allocator.dupe(u8, if (result.@"error") |task_error| task_error.message else ""));
        try self.outputs.append(allocator, try std.json.Stringify.valueAlloc(allocator, result.outputs orelse .null, .{}));
    }

    //
    // Frees the copies the recorder keeps.
    //
    fn deinit(self: *ResultRecorder, allocator: std.mem.Allocator) void {
        self.statuses.deinit(allocator);
        for (self.errorMessages.items) |message| {
            allocator.free(message);
        }
        self.errorMessages.deinit(allocator);
        for (self.outputs.items) |output| {
            allocator.free(output);
        }
        self.outputs.deinit(allocator);
    }
};

//
// Records the task ID of every event it is given, and the names in the "started" events.
//
const EventRecorder = struct {
    // The task IDs, in order.
    taskIds: std.ArrayList([]const u8),
    // The names of the tasks that sent "started", in order.
    started: std.ArrayList([]const u8),

    const empty: EventRecorder = .{
        .taskIds = .empty,
        .started = .empty,
    };

    //
    // The event callback.
    //
    fn record(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, _: Timers, log: ziggy.log.ILog, data: ITaskEventData) anyerror!void {
        _ = log;
        _ = io;
        const self: *EventRecorder = @ptrCast(@alignCast(context.?));
        // The task ID is valid only during the call, so the recorder keeps a copy.
        try self.taskIds.append(allocator, try allocator.dupe(u8, data.taskId));
        const event_type = ziggy.json.getString(data.event, "type") orelse "";
        if (std.mem.eql(u8, event_type, "started")) {
            try self.started.append(allocator, try allocator.dupe(u8, ziggy.json.getString(data.event, "name") orelse ""));
        }
    }

    //
    // Whether a task of the name has sent "started".
    //
    //
    // Frees the copies the recorder keeps.
    //
    fn deinit(self: *EventRecorder, allocator: std.mem.Allocator) void {
        for (self.taskIds.items) |task_id| {
            allocator.free(task_id);
        }
        self.taskIds.deinit(allocator);
        for (self.started.items) |name| {
            allocator.free(name);
        }
        self.started.deinit(allocator);
    }

    fn sawStart(self: *const EventRecorder, name: []const u8) bool {
        for (self.started.items) |started| {
            if (std.mem.eql(u8, started, name)) {
                return true;
            }
        }
        return false;
    }
};

//
// Waits until the pool has sent every task it has to a worker and the first of them has started, reading the pool's messages meanwhile.
//
fn waitUntilRunning(io: std.Io, allocator: std.mem.Allocator, timers: Timers, pool: *WorkerPool) void {
    const console_log = logging.mute_log.MuteLog.init();
    while (pool.pending_tasks.items.len > 0) {
        pool.waitForMessage(io, allocator, timers, console_log);
    }
}

//
// Completes the "other-source" queue's part in a test: cancels the source named in the context when a task of that queue completes,
// which runs while the test thread waits on its own queue.
//
fn cancelSourceOnComplete(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, _: Timers, log: ziggy.log.ILog, result: ITaskResult) anyerror!void {
    const console_log = logging.mute_log.MuteLog.init();
    _ = log;
    _ = result;
    const target: *SourceCancel = @ptrCast(@alignCast(context.?));
    target.pool.queueBackend().cancelTasks(io, allocator, console_log, target.source);
}

//
// Which pool and source cancelSourceOnComplete cancels.
//
const SourceCancel = struct {
    // The pool.
    pool: *WorkerPool,
    // The source.
    source: []const u8,
};

//
// Shuts a queue down when a task of another queue completes, which runs while the test thread waits on the queue.
//
fn shutDownOnComplete(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, _: Timers, log: ziggy.log.ILog, result: ITaskResult) anyerror!void {
    const console_log = logging.mute_log.MuteLog.init();
    _ = log;
    _ = result;
    const queue: *TaskQueue = @ptrCast(@alignCast(context.?));
    queue.shutdown(io, allocator, console_log);
}

//
// A pool of one worker running the task named "busy" of the queue of "busy-source", which takes the only slot and holds it until the
// test cancels `release_source`, so the next task is left waiting. This is the shape the tests below use to get a task that is running
// while another is queued. `events` records the queue's events.
//
fn withOneWorkerBusy(io: std.Io, allocator: std.mem.Allocator, timers: Timers, uuid_generator: utils.uuid_generator.IUuidGenerator, events: *EventRecorder) !struct { backend: *WorkerPool, queue: *TaskQueue } {
    const console_log = logging.mute_log.MuteLog.init();
    const backend = try createPool(allocator, 1);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator, "busy-source");
    _ = try queue.onAnyTaskEvent(allocator, .{ .context = events, .function = EventRecorder.record });
    var data = try json(allocator, "{\"name\":\"busy\",\"hold\":true}");
    defer data.deinit();
    allocator.free(try queue.addTask(io, allocator, console_log, "concurrency-task", data.value, null, null));
    // Waits until the busy task has taken the slot, so whatever is added next is definitely still waiting.
    while (!events.sawStart("busy")) {
        backend.waitForMessage(io, allocator, timers, console_log);
    }
    return .{ .backend = backend, .queue = queue };
}

test "a worker takes the next task as soon as the one it is running finishes" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var events: EventRecorder = .empty;
    defer events.deinit(allocator);
    const busy = try withOneWorkerBusy(io, allocator, timers, uuid_generator.uuidGenerator(), &events);
    defer {
        busy.queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        busy.backend.destroy(io, allocator, timers, console_log);
    }
    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try busy.queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });

    var next_data = try json(allocator, "{\"name\":\"next\"}");
    defer next_data.deinit();
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-task", next_data.value, null, null));

    // The worker is busy, so the second task is waiting rather than running.
    const pendingBefore = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pendingBefore);
    try std.testing.expectEqual(@as(usize, 1), pendingBefore.len);
    try std.testing.expectEqualStrings("concurrency-task", pendingBefore[0]);
    try std.testing.expectEqual(@as(usize, 0), results.statuses.items.len);

    busy.backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);
    try busy.queue.awaitAllTasks(io, allocator, timers, console_log);

    // It ran as soon as the slot was free, which is what a worker pool is for.
    try std.testing.expectEqual(@as(usize, 2), results.outputs.items.len);
    try std.testing.expectEqualStrings("\"busy\"", results.outputs.items[0]);
    try std.testing.expectEqualStrings("\"next\"", results.outputs.items[1]);
    const pending_after_cancel = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pending_after_cancel);
    try std.testing.expectEqual(@as(usize, 0), pending_after_cancel.len);
}

test "a task that fails still hands the slot to the next task" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var events: EventRecorder = .empty;
    defer events.deinit(allocator);
    const busy = try withOneWorkerBusy(io, allocator, timers, uuid_generator.uuidGenerator(), &events);
    defer {
        busy.queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        busy.backend.destroy(io, allocator, timers, console_log);
    }
    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try busy.queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });

    // The failing task is queued behind the busy one, so it fails only once the slot is free.
    var failing_data = try json(allocator, "{\"name\":\"failing\"}");
    defer failing_data.deinit();
    var after_failure_data = try json(allocator, "{\"name\":\"after-failure\"}");
    defer after_failure_data.deinit();
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-failing-task", failing_data.value, null, null));
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-task", after_failure_data.value, null, null));

    busy.backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);
    try busy.queue.awaitAllTasks(io, allocator, timers, console_log);

    // Three results: the busy task, then the failure, then the task queued behind it.
    try std.testing.expectEqual(@as(usize, 3), results.statuses.items.len);
    try std.testing.expectEqual(TaskStatus.Succeeded, results.statuses.items[0]);
    try std.testing.expectEqualStrings("\"busy\"", results.outputs.items[0]);
    try std.testing.expectEqual(TaskStatus.Failed, results.statuses.items[1]);
    try std.testing.expectEqualStrings("task blew up", results.errorMessages.items[1]);
    try std.testing.expectEqual(TaskStatus.Succeeded, results.statuses.items[2]);
    try std.testing.expectEqualStrings("\"after-failure\"", results.outputs.items[2]);
}

test "a running task sees that it has been cancelled" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    const backend = try createPool(allocator, 2);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "cancel-source");
    defer {
        queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        backend.destroy(io, allocator, timers, console_log);
    }
    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });

    allocator.free(try queue.addTask(io, allocator, console_log, "concurrency-cancellation-task", .null, null, null));

    // The task polls isCancelled, so cancelling the source once it runs is what it is waiting for.
    waitUntilRunning(io, allocator, timers, backend);
    backend.queueBackend().cancelTasks(io, allocator, console_log, "cancel-source");

    try queue.awaitAllTasks(io, allocator, timers, console_log);

    // The task saw the cancellation through its own context, which is the only way a handler learns it should stop.
    try std.testing.expectEqual(@as(usize, 1), results.outputs.items.len);
    try std.testing.expectEqualStrings("true", results.outputs.items[0]);
}

test "cancelTasks drops the waiting tasks of the cancelled source and leaves other sources alone" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var events: EventRecorder = .empty;
    defer events.deinit(allocator);
    const busy = try withOneWorkerBusy(io, allocator, timers, uuid_generator.uuidGenerator(), &events);
    var other_queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "other-source");
    defer {
        busy.queue.deinit(io, allocator, console_log);
        other_queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        busy.backend.destroy(io, allocator, timers, console_log);
    }
    var busy_results: ResultRecorder = .empty;
    defer busy_results.deinit(allocator);
    _ = try busy.queue.onTaskComplete(allocator, .{ .context = &busy_results, .function = ResultRecorder.record });
    var other_results: ResultRecorder = .empty;
    defer other_results.deinit(allocator);
    _ = try other_queue.onTaskComplete(allocator, .{ .context = &other_results, .function = ResultRecorder.record });

    // Three waiting tasks: two of the cancelled source and one of another.
    var cancelled1_data = try json(allocator, "{\"name\":\"cancelled-1\"}");
    defer cancelled1_data.deinit();
    var cancelled2_data = try json(allocator, "{\"name\":\"cancelled-2\"}");
    defer cancelled2_data.deinit();
    var other_data = try json(allocator, "{\"name\":\"other\"}");
    defer other_data.deinit();
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-task", cancelled1_data.value, null, null));
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-task", cancelled2_data.value, null, null));
    allocator.free(try other_queue.addTask(io, allocator, console_log, "concurrency-task", other_data.value, null, null));
    const pending_before_cancel = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pending_before_cancel);
    try std.testing.expectEqual(@as(usize, 3), pending_before_cancel.len);

    busy.backend.queueBackend().cancelTasks(io, allocator, console_log, "busy-source");

    // Only the other source's task is left waiting.
    const pendingAfter = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pendingAfter);
    try std.testing.expectEqual(@as(usize, 1), pendingAfter.len);

    busy.backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);
    try other_queue.awaitAllTasks(io, allocator, timers, console_log);

    // The cancelled source's waiting tasks never ran; its running task and the other source's did.
    try std.testing.expectEqual(@as(usize, 1), busy_results.outputs.items.len);
    try std.testing.expectEqualStrings("\"busy\"", busy_results.outputs.items[0]);
    try std.testing.expectEqual(@as(usize, 1), other_results.outputs.items.len);
    try std.testing.expectEqualStrings("\"other\"", other_results.outputs.items[0]);
    try std.testing.expect(!events.sawStart("cancelled-1"));
    try std.testing.expect(!events.sawStart("cancelled-2"));
}

test "a task cancelled while it runs still reports its result, and its waiter was already given none" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    // Two workers: the busy task holds one, and a task of another queue runs on the other while awaitTask waits.
    const backend = try createPool(allocator, 2);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "cancel-source");
    var other_queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "other-source");
    defer {
        other_queue.deinit(io, allocator, console_log);
        queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        backend.destroy(io, allocator, timers, console_log);
    }

    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });
    var busy_data = try json(allocator, "{\"name\":\"busy\",\"hold\":true}");
    defer busy_data.deinit();
    const taskId = try queue.addTask(io, allocator, console_log, "concurrency-task", busy_data.value, null, null);
    defer allocator.free(taskId);

    // Cancelling resolves the waiter with no result, because the task could still have failed or succeeded and the caller is told
    // nothing came of it. The cancel comes from the completion of the other queue's task, while awaitTask waits.
    var cancel: SourceCancel = .{
        .pool = backend,
        .source = "cancel-source",
    };
    _ = try other_queue.onTaskComplete(allocator, .{ .context = &cancel, .function = cancelSourceOnComplete });
    var other_data = try json(allocator, "{\"name\":\"other\"}");
    defer other_data.deinit();
    allocator.free(try other_queue.addTask(io, allocator, console_log, "concurrency-task", other_data.value, null, null));
    const outcome = try queue.awaitTask(io, allocator, timers, console_log, taskId);
    try std.testing.expect(outcome == null);

    // The task was already running, so cancelling does not stop it: it finishes and reports.
    backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);

    // Nothing is awaiting the result now (the waiter was resolved by the cancel), so the queue's
    // callbacks run when the thread next waits on it.
    var after_cancel_data = try json(allocator, "{\"name\":\"after-cancel\"}");
    defer after_cancel_data.deinit();
    allocator.free(try queue.addTask(io, allocator, console_log, "concurrency-task", after_cancel_data.value, null, null));
    try queue.awaitAllTasks(io, allocator, timers, console_log);

    try std.testing.expectEqual(@as(usize, 2), results.statuses.items.len);
    try std.testing.expectEqual(TaskStatus.Succeeded, results.statuses.items[0]);
    try std.testing.expectEqual(TaskStatus.Succeeded, results.statuses.items[1]);
}

test "shutdown drops the tasks still waiting for a slot" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var events: EventRecorder = .empty;
    defer events.deinit(allocator);
    const busy = try withOneWorkerBusy(io, allocator, timers, uuid_generator.uuidGenerator(), &events);
    defer {
        busy.queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        busy.backend.destroy(io, allocator, timers, console_log);
    }
    // Every result the pool gives, whichever queue it is for.
    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try busy.backend.queueBackend().onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });
    var dropped_data = try json(allocator, "{\"name\":\"dropped\"}");
    defer dropped_data.deinit();
    allocator.free(try busy.queue.addTask(io, allocator, console_log, "concurrency-task", dropped_data.value, null, null));
    const pending_before_shutdown = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pending_before_shutdown);
    try std.testing.expectEqual(@as(usize, 1), pending_before_shutdown.len);

    // Shutting the queue down cancels the backend's tasks of its source, which takes the waiting one
    // with it and leaves the running one to finish on its own.
    busy.queue.shutdown(io, allocator, console_log);
    const pending_after_shutdown = try pendingTaskTypes(allocator, busy.backend);
    defer freePendingTaskTypes(allocator, pending_after_shutdown);
    try std.testing.expectEqual(@as(usize, 0), pending_after_shutdown.len);

    busy.backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);
    while (busy.backend.isBusy()) {
        busy.backend.waitForMessage(io, allocator, timers, console_log);
    }
    try std.testing.expectEqual(@as(usize, 1), results.outputs.items.len);
    try std.testing.expectEqualStrings("\"busy\"", results.outputs.items[0]);
}

//
// A backend that counts how many times each of the calls that shut a queue down is made, so that the
// tests can tell a second cancel apart from a first one.
//
const CountingBackend = struct {
    // How many times cancelTasks has been called.
    cancelTasksCalls: u32,

    // The sources cancelTasks was called with, in order (copied, because the queue frees its own
    // copy of its source when it is freed).
    cancelledSources: [4][32]u8,

    // The number of bytes of each recorded source that are valid.
    cancelledSourceLengths: [4]usize,

    // How many entries of cancelledSources are valid.
    cancelledCount: usize,

    // How many times shutdown has been called.
    shutdownCalls: u32,

    //
    // Gets the IQueueBackend interface for this backend.
    //
    fn queueBackend(self: *CountingBackend) IQueueBackend {
        return .{ .ptr = self, .vtable = &vtable };
    }

    //
    // The IQueueBackend functions of this backend.
    //
    const vtable: IQueueBackend.VTable = .{
        .addTask = addTask,
        .onTaskAdded = onTaskAdded,
        .onTaskComplete = onTaskComplete,
        .onTaskEvent = onTaskEvent,
        .onAnyTaskEvent = onAnyTaskEvent,
        .cancelTasks = cancelTasks,
        .onTasksCancelled = onTasksCancelled,
        .shutdown = shutdown,
        .waitForMessage = waitForMessage,
    };

    //
    // Returns the task ID it was given.
    //
    fn addTask(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ziggy.log.ILog, @"type": []const u8, data: std.json.Value, source: []const u8, taskId: ?[]const u8, priority: ?types.TaskPriority) anyerror![]const u8 {
        _ = log;
        _ = ptr;
        _ = io;
        _ = @"type";
        _ = data;
        _ = source;
        _ = priority;
        return try allocator.dupe(u8, taskId orelse "task-id");
    }

    //
    // Does nothing.
    //
    fn noUnsubscribe(context: ?*anyopaque, allocator: std.mem.Allocator, key: usize) void {
        _ = context;
        _ = allocator;
        _ = key;
    }

    //
    // An unsubscribe function that does nothing.
    //
    const no_unsubscribe: types.UnsubscribeFn = .{ .context = null, .key = 0, .function = noUnsubscribe };

    //
    // Returns a no-op unsubscribe function.
    //
    fn onTaskAdded(ptr: *anyopaque, allocator: std.mem.Allocator, source: []const u8, callback: types.TaskAddedCallback) anyerror!types.UnsubscribeFn {
        _ = ptr;
        _ = allocator;
        _ = source;
        _ = callback;
        return no_unsubscribe;
    }

    //
    // Returns a no-op unsubscribe function.
    //
    fn onTaskComplete(ptr: *anyopaque, allocator: std.mem.Allocator, callback: types.WorkerTaskCompletionCallback) anyerror!types.UnsubscribeFn {
        _ = ptr;
        _ = allocator;
        _ = callback;
        return no_unsubscribe;
    }

    //
    // Returns a no-op unsubscribe function.
    //
    fn onTaskEvent(ptr: *anyopaque, allocator: std.mem.Allocator, eventType: []const u8, callback: types.TaskEventCallback) anyerror!types.UnsubscribeFn {
        _ = ptr;
        _ = allocator;
        _ = eventType;
        _ = callback;
        return no_unsubscribe;
    }

    //
    // Returns a no-op unsubscribe function.
    //
    fn onAnyTaskEvent(ptr: *anyopaque, allocator: std.mem.Allocator, callback: types.TaskEventCallback) anyerror!types.UnsubscribeFn {
        _ = ptr;
        _ = allocator;
        _ = callback;
        return no_unsubscribe;
    }

    //
    // Records the source.
    //
    fn cancelTasks(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, log: ziggy.log.ILog, source: []const u8) void {
        _ = log;
        _ = io;
        _ = allocator;
        const self: *CountingBackend = @ptrCast(@alignCast(ptr));
        self.cancelTasksCalls += 1;
        if (self.cancelledCount < self.cancelledSources.len) {
            @memcpy(self.cancelledSources[self.cancelledCount][0..source.len], source);
            self.cancelledSourceLengths[self.cancelledCount] = source.len;
            self.cancelledCount += 1;
        }
    }

    //
    // Returns a no-op unsubscribe function.
    //
    fn onTasksCancelled(ptr: *anyopaque, allocator: std.mem.Allocator, source: []const u8, callback: types.TasksCancelledCallback) anyerror!types.UnsubscribeFn {
        _ = ptr;
        _ = allocator;
        _ = source;
        _ = callback;
        return no_unsubscribe;
    }

    //
    // Counts the call.
    //
    fn shutdown(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) void {
        _ = io;
        _ = allocator;
        const self: *CountingBackend = @ptrCast(@alignCast(ptr));
        self.shutdownCalls += 1;
    }

    //
    // Has no messages, because nothing it is given ever completes.
    //
    fn waitForMessage(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, log: ziggy.log.ILog) void {
        _ = log;
        _ = ptr;
        _ = io;
        _ = allocator;
        _ = timers;
        @panic("the counting backend has no messages to wait for");
    }
};

test "deinit after an explicit shutdown does not cancel the source a second time" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var backend: CountingBackend = .{
        .cancelTasksCalls = 0,
        .cancelledSources = undefined,
        .cancelledSourceLengths = undefined,
        .cancelledCount = 0,
        .shutdownCalls = 0,
    };
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "counted-source");

    queue.shutdown(io, allocator, console_log);
    queue.shutdown(io, allocator, console_log);
    queue.deinit(io, allocator, console_log);

    // Repeated shutdowns and the deinit that follows them are two cancels of the source, not three:
    // the deinit must not signal every running task a second time.
    try std.testing.expectEqual(@as(u32, 2), backend.cancelTasksCalls);

    // The queue never shuts the backend down itself: that is the process's call, not a queue's.
    try std.testing.expectEqual(@as(u32, 0), backend.shutdownCalls);

    setQueueBackend(null);
}

test "deinit on a queue that was never shut down cancels the source once" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    var backend: CountingBackend = .{
        .cancelTasksCalls = 0,
        .cancelledSources = undefined,
        .cancelledSourceLengths = undefined,
        .cancelledCount = 0,
        .shutdownCalls = 0,
    };
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "counted-source");

    queue.deinit(io, allocator, console_log);

    // Nothing else shut it down, so deinit is what cancels the source. Without that, freeing a queue
    // would leave its tasks running with nobody waiting for them.
    try std.testing.expectEqual(@as(u32, 1), backend.cancelTasksCalls);
    try std.testing.expectEqual(@as(usize, 1), backend.cancelledCount);
    try std.testing.expectEqualStrings("counted-source", backend.cancelledSources[0][0..backend.cancelledSourceLengths[0]]);
    try std.testing.expectEqual(@as(u32, 0), backend.shutdownCalls);

    setQueueBackend(null);
}

test "an event sent by a task of another source is not delivered" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    const backend = try createPool(allocator, 2);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "event-source");
    var other_queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "other-source");
    defer {
        queue.deinit(io, allocator, console_log);
        other_queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        backend.destroy(io, allocator, timers, console_log);
    }

    var events: EventRecorder = .empty;
    defer events.deinit(allocator);
    _ = try queue.onAnyTaskEvent(allocator, .{ .context = &events, .function = EventRecorder.record });
    var other_results: ResultRecorder = .empty;
    defer other_results.deinit(allocator);
    _ = try other_queue.onTaskComplete(allocator, .{ .context = &other_results, .function = ResultRecorder.record });

    var other_data = try json(allocator, "{\"name\":\"other\"}");
    defer other_data.deinit();
    allocator.free(try other_queue.addTask(io, allocator, console_log, "concurrency-event-task", other_data.value, null, null));
    try other_queue.awaitAllTasks(io, allocator, timers, console_log);
    try queue.awaitAllTasks(io, allocator, timers, console_log);

    // The task ran, but it belongs to a queue that did not add it, so its events are not this
    // queue's business.
    try std.testing.expectEqual(@as(usize, 1), other_results.outputs.items.len);
    try std.testing.expectEqualStrings("\"other\"", other_results.outputs.items[0]);
    try std.testing.expectEqual(@as(usize, 0), events.taskIds.items.len);

    // The queue's own task does deliver.
    var own_data = try json(allocator, "{\"name\":\"own\"}");
    defer own_data.deinit();
    const ownTaskId = try queue.addTask(io, allocator, console_log, "concurrency-event-task", own_data.value, null, null);
    defer allocator.free(ownTaskId);
    if (try queue.awaitTask(io, allocator, timers, console_log, ownTaskId)) |awaited| {
        awaited.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), events.taskIds.items.len);
    try std.testing.expectEqualStrings(ownTaskId, events.taskIds.items[0]);
}

test "a task with no registered handler fails with the worker's message" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    const backend = try createPool(allocator, 2);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "unhandled-source");
    defer {
        queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        backend.destroy(io, allocator, timers, console_log);
    }

    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });

    // The pool's task types do not include this one, which is what a task queued for a feature that is not
    // wired up looks like. It must be reported as a failed task, not swallowed, with the worker's message for a task type it has no
    // handler for.
    allocator.free(try queue.addTask(io, allocator, console_log, "concurrency-no-such-handler", .null, null, null));
    try queue.awaitAllTasks(io, allocator, timers, console_log);

    try std.testing.expectEqual(@as(usize, 1), results.statuses.items.len);
    try std.testing.expectEqual(TaskStatus.Failed, results.statuses.items[0]);
    try std.testing.expectEqualStrings("UnknownTaskType", results.errorMessages.items[0]);
}

test "shutdown while a task is running resolves a waiter and the task still finishes" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    // Two workers: the busy task holds one, and a task of another queue runs on the other while awaitAllTasks waits.
    const backend = try createPool(allocator, 2);
    setQueueBackend(backend.queueBackend());
    const queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "shutdown-source");
    var other_queue = try TaskQueue.init(allocator, uuid_generator.uuidGenerator(), "other-source");
    defer {
        other_queue.deinit(io, allocator, console_log);
        queue.deinit(io, allocator, console_log);
        setQueueBackend(null);
        backend.destroy(io, allocator, timers, console_log);
    }

    var results: ResultRecorder = .empty;
    defer results.deinit(allocator);
    _ = try queue.onTaskComplete(allocator, .{ .context = &results, .function = ResultRecorder.record });
    // Every result the pool gives, whichever queue it is for, to see the busy task finish.
    var all_results: ResultRecorder = .empty;
    defer all_results.deinit(allocator);
    _ = try backend.queueBackend().onTaskComplete(allocator, .{ .context = &all_results, .function = ResultRecorder.record });
    var busy_data = try json(allocator, "{\"name\":\"busy\",\"hold\":true}");
    defer busy_data.deinit();
    allocator.free(try queue.addTask(io, allocator, console_log, "concurrency-task", busy_data.value, null, null));

    // The queue is shut down by the completion of the other queue's task, while awaitAllTasks waits, which then returns.
    _ = try other_queue.onTaskComplete(allocator, .{ .context = queue, .function = shutDownOnComplete });
    var other_data = try json(allocator, "{\"name\":\"other\"}");
    defer other_data.deinit();
    allocator.free(try other_queue.addTask(io, allocator, console_log, "concurrency-task", other_data.value, null, null));
    try queue.awaitAllTasks(io, allocator, timers, console_log);
    backend.queueBackend().cancelTasks(io, allocator, console_log, release_source);
    // Waits for the busy task to finish, so its result has arrived before the recorders are read.
    while (backend.isBusy()) {
        backend.waitForMessage(io, allocator, timers, console_log);
    }

    // The task kept running and finished, but its result reaches nobody: the queue unsubscribed from
    // the backend before the result arrived.
    try std.testing.expectEqual(@as(usize, 0), results.statuses.items.len);
    try std.testing.expectEqual(@as(usize, 2), all_results.outputs.items.len);
    try std.testing.expectEqualStrings("\"busy\"", all_results.outputs.items[1]);
}
