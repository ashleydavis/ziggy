const std = @import("std");
const ziggy = @import("ziggy");

const test_tasks = @import("test-tasks.zig");

const MessageQueue = ziggy.message_queue.MessageQueue;
const WorkerPool = ziggy.worker_pool.WorkerPool;
const TaskContext = ziggy.task_runner.TaskContext;
const TaskServices = ziggy.task_runner.TaskServices;
const Timers = ziggy.timers.Timers;
const TimerList = ziggy.timers.TimerList;
const utils = ziggy.utils;
const logging = ziggy.log;

//
// Returns the task's data as its result, after sending the event {"type":"note"}.
//
fn echoTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    try services.sendEvent(io, allocator, .{ .type = "note" });
    return try std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false });
}

//
// Waits, looking for a cancel every millisecond, until its task is cancelled.
//
fn waitForCancelTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = payload;
    while (true) {
        services.handleMessages(io, allocator, null);
        try services.checkCancelled();
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

//
// Queues waitForCancelTask as a child and waits for it, and then fails as cancelled when it has been.
//
fn parentOfWaiterTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const child = try services.queueChild(io, allocator, timers, "wait-for-cancel", .{}, null);
    const completion = try services.awaitTask(io, allocator, timers, child);
    defer if (completion.result_json) |text| allocator.free(text);
    defer if (completion.error_message) |text| allocator.free(text);
    services.handleMessages(io, allocator, null);
    try services.checkCancelled();
    return try std.json.Stringify.valueAlloc(allocator, @tagName(completion.status), .{ .emit_null_optional_fields = false });
}

//
// Queues echoTask as a child, waits for it and returns its result.
//
fn parentOfEchoTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const child = try services.queueChild(io, allocator, timers, "echo", .{ .from = "child" }, null);
    const completion = try services.awaitTask(io, allocator, timers, child);
    defer if (completion.result_json) |text| allocator.free(text);
    defer if (completion.error_message) |text| allocator.free(text);
    return try std.json.Stringify.valueAlloc(allocator, ziggy.json.Raw{
        .text = completion.result_json.?,
    }, .{ .emit_null_optional_fields = false });
}

//
// Queues echoTask as a child and handles its end first with no timers, which holds it, and then with them, which acts on it.
//
fn holdEchoTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const child = try services.queueChild(io, allocator, timers, "echo", .{ .from = "child" }, null);
    while (services.task.worker.held_task_ends.items.len == 0) {
        try io.sleep(.fromMilliseconds(1), .awake);
        services.handleMessages(io, allocator, null);
    }
    const ended_while_held = services.task.hasEndedChild(child);
    services.handleMessages(io, allocator, timers);
    return try std.json.Stringify.valueAlloc(allocator, .{
        .ended_while_held = ended_while_held,
        .ended = services.task.hasEndedChild(child),
        .held = services.task.worker.held_task_ends.items.len,
    }, .{ .emit_null_optional_fields = false });
}

//
// Writes a line to its worker's log and one to its worker's console, which reach the main thread's output.
//
fn logTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = payload;
    services.log.info("logged on a worker");
    logging.console.@"error"("written to a worker's console");
    return null;
}

//
// Logs an error with its cause on its worker's log.
//
fn logExceptionTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = payload;
    services.log.exception("failed on a worker", error.Boom);
    return null;
}

//
// Logs a verbose line and the output of a tool on its worker's log.
//
fn logDetailTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = io;
    _ = allocator;
    _ = context;
    _ = payload;
    services.log.verbose("verbose on a worker");
    services.log.tool("magick", .{
        .stdout = "tool output on a worker",
        .stderr = null,
    });
    return null;
}

//
// Reads the operating system's version through the native app.
//
fn osVersionTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const version = try services.osVersion(io, allocator, timers);
    defer allocator.free(version);
    return try std.json.Stringify.valueAlloc(allocator, ziggy.json.Raw{
        .text = version,
    }, .{ .emit_null_optional_fields = false });
}

//
// Shows a file dialog through the native app.
//
fn pickTask(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, payload: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = payload;
    const picked = try services.pickPaths(io, allocator, timers, .open_files, null, null);
    defer allocator.free(picked);
    return try std.json.Stringify.valueAlloc(allocator, ziggy.json.Raw{
        .text = picked,
    }, .{ .emit_null_optional_fields = false });
}

//
// The task types of these tests: their own, and the core tests' (test-tasks.zig), among them "sleep", which sleeps for the
// milliseconds its data gives.
//
const tasks = [_]ziggy.task_runner.TaskHandlerEntry{
    .{ .name = "echo", .handler = echoTask },
    .{ .name = "wait-for-cancel", .handler = waitForCancelTask },
    .{ .name = "parent-of-waiter", .handler = parentOfWaiterTask },
    .{ .name = "parent-of-echo", .handler = parentOfEchoTask },
    .{ .name = "hold-echo", .handler = holdEchoTask },
    .{ .name = "log", .handler = logTask },
    .{ .name = "log-exception", .handler = logExceptionTask },
    .{ .name = "log-detail", .handler = logDetailTask },
    .{ .name = "os-version", .handler = osVersionTask },
    .{ .name = "pick", .handler = pickTask },
} ++ test_tasks.task_handlers;

//
// A pool run by the test's thread, as its main thread, with what it tells the frontend and its observer recorded.
//
const Fixture = struct {
    // The queue the workers send their messages to.
    queue: MessageQueue,
    // The pool.
    pool: WorkerPool,
    // Every message the pool sent the frontend, and every line the observer was given, in order.
    seen: std.ArrayList([]u8),
    // The log the test gives the pool as the main thread's, where the workers' lines are written.
    log: logging.ILog,

    fn init(self: *Fixture, workers: u32, native: bool, log: logging.ILog) void {
        self.log = log;
        self.queue = MessageQueue.init();
        self.seen = .empty;
        self.pool = WorkerPool.init(&self.queue, .{
            .max_workers = workers,
            .tasks = &tasks,
            .worker_options = .{
                .workerId = 0,
                .sessionId = "pool-test",
                .maxConcurrentChildTasks = 4,
                .hasOsVersion = true,
            },
            .sink = .{
                .user_data = self,
                .emit = emit,
            },
            .observe = true,
            .native_request = if (native) .{
                .user_data = self,
                .handle = respondNative,
            } else null,
        });
    }

    fn deinit(self: *Fixture, timers: Timers) void {
        self.pool.shutdown(std.testing.io, std.testing.allocator, timers, self.log, null);
        self.queue.deinit();
        for (self.seen.items) |text| {
            std.testing.allocator.free(text);
        }
        self.seen.deinit(std.testing.allocator);
    }

    fn record(self: *Fixture, text: []const u8) void {
        self.seen.append(std.testing.allocator, std.testing.allocator.dupe(u8, text) catch @panic("out of memory")) catch @panic("out of memory");
    }

    fn emit(user_data: ?*anyopaque, io: std.Io, message: []const u8) void {
        _ = io;
        const self: *Fixture = @ptrCast(@alignCast(user_data.?));
        self.record(message);
    }

    //
    // Hands a message from the queue to the pool, as the main thread does, then records the notices it kept. Returns false when no
    // worker of the pool sent it.
    //
    fn receive(self: *Fixture, timers: Timers, message: ziggy.message_queue.Message) bool {
        const received = self.pool.receive(std.testing.io, std.testing.allocator, timers, self.log, message);
        self.takeNotices();
        return received;
    }

    //
    // Records the notices the pool kept of tasks that ended and events tasks sent, as the main thread hands them to the app.
    //
    fn takeNotices(self: *Fixture) void {
        while (self.pool.takeNotice()) |notice| {
            defer notice.deinit(std.testing.allocator);
            switch (notice) {
                .task_end => |end| self.observeEnd(end),
                .task_event => |sent| self.observeEvent(sent),
            }
        }
    }

    fn observeEnd(self: *Fixture, end: ziggy.types.TaskEnd) void {
        var buffer: [512]u8 = undefined;
        self.record(std.fmt.bufPrint(&buffer, "end|{s}|{s}|{s}|started={}", .{ end.task_id, end.task_type, @tagName(end.status), end.started }) catch unreachable);
    }

    fn observeEvent(self: *Fixture, sent: ziggy.types.TaskSentEvent) void {
        var buffer: [512]u8 = undefined;
        self.record(std.fmt.bufPrint(&buffer, "event|{s}|{s}", .{ sent.task_id, sent.event_json }) catch unreachable);
    }

    //
    // Responds to a native app request as a native app would: the operating system's version, or "[]" for a dialog.
    //
    fn respondNative(user_data: ?*anyopaque, io: std.Io, _: std.mem.Allocator, worker: *ziggy.worker.Worker, request_json: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(user_data.?));
        self.record(request_json);
        var request_parsed = ziggy.worker_messages.decode(ziggy.worker_messages.INativeAppRequestMessage, std.testing.allocator, request_json) catch @panic("bad request");
        defer request_parsed.deinit();
        const request = request_parsed.value;
        const result = if (std.mem.eql(u8, request.function, "os-version")) "\"Test OS 2\"" else "[]";
        const response = ziggy.json.stringify(std.testing.allocator, .{
            .type = "native-app-response",
            .requestId = request.requestId,
            .result = result,
        }) catch @panic("out of memory");
        defer std.testing.allocator.free(response);
        worker.postMessage(io, response) catch @panic("out of memory");
    }

    //
    // Reads the workers' messages until something the pool sent or the observer was given contains the text. A pool that never gets
    // there fails the test after ten seconds with no message, rather than leaving it running.
    //
    fn waitFor(self: *Fixture, timers: Timers, text: []const u8) !void {
        while (self.indexOf(text) == null) {
            const message = self.queue.take(std.testing.io, std.testing.allocator, .{
                .duration = .{
                    .raw = .fromMilliseconds(10_000),
                    .clock = .awake,
                },
            }) orelse {
                return error.TimedOut;
            };
            defer std.testing.allocator.free(message.text);
            if (!self.receive(timers, message)) {
                @panic("a message came from no worker of the pool");
            }
        }
    }

    fn indexOf(self: *Fixture, text: []const u8) ?usize {
        for (self.seen.items, 0..) |seen, index| {
            if (std.mem.indexOf(u8, seen, text) != null) {
                return index;
            }
        }
        return null;
    }
};

test "a task sent to a worker ends, and the frontend and the observer are told how" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "t1", "echo", "s", "{\"a\":1}", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|t1|echo|succeeded|started=true");
    try std.testing.expect(fixture.indexOf("{\"kind\":\"system\",\"name\":\"task-completed\",\"data\":{\"taskId\":\"t1\",\"result\":{\"taskId\":\"t1\",\"status\":\"succeeded\",\"outputs\":{\"a\":1},\"type\":\"echo\",\"inputs\":{\"a\":1}}}}") != null);
}

test "a task's event reaches the frontend, then the observer" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "t1", "echo", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|t1|echo|succeeded");
    const frontend = fixture.indexOf("{\"kind\":\"system\",\"name\":\"task-event\",\"data\":{\"taskId\":\"t1\",\"source\":\"s\",\"data\":{\"type\":\"note\"}}}") orelse return error.NotSeen;
    const observer = fixture.indexOf("event|t1|{\"type\":\"note\"}") orelse return error.NotSeen;
    try std.testing.expect(frontend < observer);
}

test "a task that replies to a message ends as that message's reply" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "r1", "echo", "request", "\"hi\"", .interactive, "7");
    try fixture.waitFor(timer_list.interface(), "end|r1|echo|succeeded");
    try std.testing.expect(fixture.indexOf("{\"id\":7,\"ok\":true,\"data\":\"hi\"}") != null);
    try std.testing.expect(fixture.indexOf("\"name\":\"task-completed\"") == null);
}

test "a worker's log lines and console lines reach the main thread's output" {
    // The test's thread is the pool's main thread, so the workers' log lines are written to this log.
    const memory = try logging.memory_log.MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_capture = std.Io.Writer.fixed(&stdout_buffer);
    var stderr_capture = std.Io.Writer.fixed(&stderr_buffer);
    // The capture of the main thread's console is where the workers' console lines are written.
    logging.console.setCapture(&stdout_capture, &stderr_capture);
    defer logging.console.setCapture(null, null);
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, memory.log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "l1", "log", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|l1|log|succeeded");
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "[Worker 1] logged on a worker\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr_capture.buffered(), "written to a worker's console") != null);
}

test "with a file log on the main thread, a worker's lines reach the log file tagged with the worker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_capture = std.Io.Writer.fixed(&stdout_buffer);
    var stderr_capture = std.Io.Writer.fixed(&stderr_buffer);
    logging.console.setCapture(&stdout_capture, &stderr_capture);
    defer logging.console.setCapture(null, null);
    const allocator = std.testing.allocator;
    const logs_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/logs", .{&tmp.sub_path});
    defer allocator.free(logs_dir);
    const logger = try logging.file_log.FileLog.start(allocator, std.testing.io, .{
        .file_prefix = "pool-test",
        .title = "Pool Test Log",
        .logs_dir = logs_dir,
        .command = null,
        .version = "1.0.0",
        .header_lines = &.{},
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer logger.stop(allocator, std.testing.io);
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, logger.ilog());
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "l1", "log", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|l1|log|succeeded");
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "x1", "log-exception", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|x1|log-exception|succeeded");
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, logger.getLogFilePath(), allocator, .limited(1024 * 1024));
    defer allocator.free(written);
    const errors_written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, logger.getErrorLogFilePath(), allocator, .limited(1024 * 1024));
    defer allocator.free(errors_written);
    try std.testing.expect(std.mem.indexOf(u8, written, "] [INFO] [Worker 1] logged on a worker\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "] [ERROR] [Worker 1] failed on a worker\nError: Boom\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, errors_written, "] [ERROR] [Worker 1] failed on a worker\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.buffered(), "[Worker 1] logged on a worker\n") != null);
}

test "a worker started while the main thread's log passes its lines to a file log sends its verbose and tool lines, which reach the file and not the console" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_capture = std.Io.Writer.fixed(&stdout_buffer);
    var stderr_capture = std.Io.Writer.fixed(&stderr_buffer);
    logging.console.setCapture(&stdout_capture, &stderr_capture);
    defer logging.console.setCapture(null, null);
    const allocator = std.testing.allocator;
    const logs_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/logs", .{&tmp.sub_path});
    defer allocator.free(logs_dir);
    const logger = try logging.file_log.FileLog.start(allocator, std.testing.io, .{
        .file_prefix = "pool-test",
        .title = "Pool Test Log",
        .logs_dir = logs_dir,
        .command = null,
        .version = "1.0.0",
        .header_lines = &.{},
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer logger.stop(allocator, std.testing.io);
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    // The main thread's log is the file log, as Ziggy's main thread's is for an app with a name.
    fixture.init(1, false, logger.ilog());
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "d1", "log-detail", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|d1|log-detail|succeeded");
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, logger.getLogFilePath(), allocator, .limited(1024 * 1024));
    defer allocator.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "] [VERBOSE] [Worker 1] verbose on a worker\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "] [TOOL] == [Worker 1] magick stdout ==\ntool output on a worker\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.buffered(), "verbose on a worker") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.buffered(), "tool output on a worker") == null);
}

test "a worker started with no file log on the main thread sends no verbose or tool lines" {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout_capture = std.Io.Writer.fixed(&stdout_buffer);
    var stderr_capture = std.Io.Writer.fixed(&stderr_buffer);
    logging.console.setCapture(&stdout_capture, &stderr_capture);
    defer logging.console.setCapture(null, null);
    var recording: ErrorRecordingLog = .{};
    defer recording.deinit();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, recording.ilog());
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "d1", "log-detail", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|d1|log-detail|succeeded");
    try std.testing.expectEqual(@as(usize, 0), recording.others);
}

//
// A log that records each error line it is given, for a test to give the pool as the main thread's log.
//
const ErrorRecordingLog = struct {
    // Each error line, in order.
    errors: std.ArrayList([]u8) = .empty,
    // How many verbose and tool lines it was given.
    others: usize = 0,

    fn ilog(self: *ErrorRecordingLog) logging.ILog {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn deinit(self: *ErrorRecordingLog) void {
        for (self.errors.items) |text| {
            std.testing.allocator.free(text);
        }
        self.errors.deinit(std.testing.allocator);
    }

    const vtable: logging.ILog.VTable = .{
        .info = ignore,
        .verbose = countVerbose,
        .err = recordError,
        .exception = recordException,
        .warn = ignore,
        .debug = ignore,
        .tool = countTool,
        .event = ignore,
        .verboseEnabled = verboseEnabled,
        .getLogDetails = getLogDetails,
        .logFilePath = logFilePath,
    };

    fn ignore(ptr: *anyopaque, message: []const u8) void {
        _ = ptr;
        _ = message;
    }

    fn recordError(ptr: *anyopaque, message: []const u8) void {
        const self: *ErrorRecordingLog = @ptrCast(@alignCast(ptr));
        self.errors.append(std.testing.allocator, std.testing.allocator.dupe(u8, message) catch @panic("out of memory")) catch @panic("out of memory");
    }

    fn recordException(ptr: *anyopaque, message: []const u8, err: anyerror) void {
        _ = err catch {};
        recordError(ptr, message);
    }

    fn countVerbose(ptr: *anyopaque, message: []const u8) void {
        _ = message;
        const self: *ErrorRecordingLog = @ptrCast(@alignCast(ptr));
        self.others += 1;
    }

    fn countTool(ptr: *anyopaque, tool_name: []const u8, data: logging.IToolOutput) void {
        _ = tool_name;
        _ = data;
        const self: *ErrorRecordingLog = @ptrCast(@alignCast(ptr));
        self.others += 1;
    }

    fn verboseEnabled(ptr: *anyopaque) bool {
        _ = ptr;
        return false;
    }

    fn getLogDetails(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!logging.ILogDetails {
        _ = ptr;
        _ = allocator;
        _ = io;
        return logging.noLogDetails;
    }

    fn logFilePath(ptr: *anyopaque) ?[]const u8 {
        _ = ptr;
        return null;
    }
};

test "an error a worker logs with its cause reaches the main thread's log as one error line, with the cause under it" {
    var recording: ErrorRecordingLog = .{};
    defer recording.deinit();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, recording.ilog());
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "x1", "log-exception", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|x1|log-exception|succeeded");
    try std.testing.expectEqual(@as(usize, 1), recording.errors.items.len);
    try std.testing.expect(std.mem.startsWith(u8, recording.errors.items[0], "[Worker 1] failed on a worker\n"));
    try std.testing.expect(std.mem.indexOf(u8, recording.errors.items[0], "Boom") != null);
}

test "a task's request to the native app reaches the main thread's handler, and the task gets its response" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, true, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "o1", "os-version", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|o1|os-version|succeeded");
    try std.testing.expect(fixture.indexOf("\"type\":\"native-app-request\",\"requestId\":1,\"function\":\"os-version\"") != null);
    try std.testing.expect(fixture.indexOf("\"outputs\":\"Test OS 2\"") != null);
}

test "with no handler for the native app's requests, a task's request fails as NativeCallMissing" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "p1", "pick", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|p1|pick|failed");
    try std.testing.expect(fixture.indexOf("\"errorMessage\":\"NativeCallMissing\"") != null);
}

test "a child a task queues runs, and its end goes back to the worker of the task that queued it" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(2, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "p1", "parent-of-echo", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|p1|parent-of-echo|succeeded");
    try std.testing.expect(fixture.indexOf("end|p1.c0|echo|succeeded") != null);
    try std.testing.expect(fixture.indexOf("\"taskId\":\"p1\",\"status\":\"succeeded\",\"outputs\":{\"from\":\"child\"}") != null);
}

// Checks that a child's end read with no timers is held and then acted on once, by the next read that has timers.
test "a child's end handled with no timers is acted on by the next handling that has them" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(2, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "h1", "hold-echo", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|h1|hold-echo|succeeded");
    try std.testing.expect(fixture.indexOf("\"outputs\":{\"ended_while_held\":false,\"ended\":true,\"held\":0}") != null);
}

test "cancelling a source ends its waiting tasks as cancelled without starting them, and stops its running ones" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "running", "wait-for-cancel", "gone", "null", .background, null);
    // The worker is started for the first task, which it runs once it reports it is ready.
    while (fixture.pool.pending_tasks.items.len > 0) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .none).?;
        defer std.testing.allocator.free(message.text);
        _ = fixture.receive(timer_list.interface(), message);
    }
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "waiting", "echo", "gone", "null", .background, null);
    fixture.pool.cancelSource(std.testing.io, std.testing.allocator, console_log, "gone");
    fixture.takeNotices();
    try std.testing.expect(fixture.indexOf("end|waiting|echo|cancelled|started=false") != null);
    try fixture.waitFor(timer_list.interface(), "end|running|wait-for-cancel|cancelled|started=true");
}

test "cancelling a task that waits on a child stops the child, and then the task" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(2, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "p1", "parent-of-waiter", "family", "null", .background, null);
    // The child is running once a second worker has been started for it and has taken it.
    while (fixture.pool.pending_tasks.items.len > 0 or fixture.pool.workers.items.len < 2) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .none).?;
        defer std.testing.allocator.free(message.text);
        _ = fixture.receive(timer_list.interface(), message);
    }
    fixture.pool.cancelSource(std.testing.io, std.testing.allocator, console_log, "family");
    fixture.takeNotices();
    try fixture.waitFor(timer_list.interface(), "end|p1|parent-of-waiter|cancelled");
    const child = fixture.indexOf("end|p1.c0|wait-for-cancel|cancelled") orelse return error.NotSeen;
    const parent = fixture.indexOf("end|p1|parent-of-waiter|cancelled") orelse return error.NotSeen;
    try std.testing.expect(child < parent);
}

test "shutting the pool down stops the tasks still running and ends every worker" {
    const console_log = logging.mute_log.MuteLog.init();
    // The testing allocator fails the test if a worker or a task is left unfreed, and shutdown returns only once every worker's
    // thread has ended.
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(3, false, console_log);
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "a", "wait-for-cancel", "a", "null", .background, null);
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "b", "wait-for-cancel", "b", "null", .background, null);
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "c", "echo", "c", "null", .background, null);
    while (fixture.pool.workers.items.len < 2) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .none).?;
        defer std.testing.allocator.free(message.text);
        _ = fixture.receive(timer_list.interface(), message);
    }
    fixture.deinit(timer_list.interface());
}

test "a worker that cannot start reports why and ends, and the pool logs it and lets it go, leaving its task waiting" {
    const memory = try logging.memory_log.MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The test generator of uuids keeps its counter in TEST_TMP_DIR. Below a file that directory cannot be made, so a worker that
    // has to make its own session id cannot start.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "file",
        .data = "x",
    });
    const test_tmp_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/file/tmp", .{&tmp.sub_path});
    defer allocator.free(test_tmp_dir);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("NODE_ENV", "testing");
    try environment.put("TEST_TMP_DIR", test_tmp_dir);
    utils.process_env.setEnvironMap(&environment);
    defer utils.process_env.setEnvironMap(null);

    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, memory.log);
    defer fixture.deinit(timer_list.interface());
    // No session id, so the worker makes its own.
    fixture.pool.options.worker_options.sessionId = "";
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "t1", "echo", "s", "null", .background, null);
    // A worker that cannot start is followed by another for the waiting task, which cannot start either, so messages keep coming and
    // the wait has a deadline of its own.
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromMilliseconds(10_000),
        .clock = .awake,
    });
    while (std.mem.indexOf(u8, memory.stderr(), "Worker 1 could not start: ") == null) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .{ .deadline = deadline }) orelse return error.TimedOut;
        defer std.testing.allocator.free(message.text);
        _ = fixture.receive(timer_list.interface(), message);
    }

    // The worker that could not start, the first started, whose messages came under sender id 1, is gone, and the task has not run.
    // The worker started in its place may be numbered 1 in log lines too, so the worker is told apart by its sender id.
    for (fixture.pool.workers.items) |state| {
        try std.testing.expect(state.sender_id != 1);
    }
    try std.testing.expect(fixture.indexOf("end|t1") == null);
}

//
// A log that keeps the last error line it was given.
//
const LastErrorLog = struct {
    // The last error line, in a buffer of its own.
    buffer: [256]u8 = undefined,
    // How much of the buffer the last error line fills.
    length: usize = 0,

    //
    // Gets the ILog interface for this log.
    //
    fn ilog(self: *LastErrorLog) logging.ILog {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The ILog functions of this log: only an error line is kept.
    //
    const vtable: logging.ILog.VTable = .{
        .info = ignore,
        .verbose = ignore,
        .err = keepError,
        .exception = ignoreException,
        .warn = ignore,
        .debug = ignore,
        .tool = ignoreTool,
        .event = ignore,
        .verboseEnabled = never,
        .getLogDetails = noDetails,
        .logFilePath = noLogFilePath,
    };

    fn ignore(ptr: *anyopaque, message: []const u8) void {
        _ = ptr;
        _ = message;
    }

    fn keepError(ptr: *anyopaque, message: []const u8) void {
        const self: *LastErrorLog = @ptrCast(@alignCast(ptr));
        @memcpy(self.buffer[0..message.len], message);
        self.length = message.len;
    }

    fn ignoreException(ptr: *anyopaque, message: []const u8, err: anyerror) void {
        _ = ptr;
        _ = message;
        _ = err catch {};
    }

    fn ignoreTool(ptr: *anyopaque, tool_name: []const u8, data: logging.IToolOutput) void {
        _ = ptr;
        _ = tool_name;
        _ = data;
    }

    fn never(ptr: *anyopaque) bool {
        _ = ptr;
        return false;
    }

    fn noDetails(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!logging.ILogDetails {
        _ = ptr;
        _ = allocator;
        _ = io;
        return logging.noLogDetails;
    }

    fn noLogFilePath(ptr: *anyopaque) ?[]const u8 {
        _ = ptr;
        return null;
    }
};

test "writeTaggedLine gives a log the line with its source in front, and an exception as one error line with its cause" {
    var last_error: LastErrorLog = .{};
    ziggy.worker_pool.writeTaggedLine(std.testing.allocator, last_error.ilog(), "Worker 4", .{
        .level = .exception,
        .message = "failed",
        .error_text = "Error: Boom",
        .tool_output = null,
    });
    try std.testing.expectEqualStrings("[Worker 4] failed\nError: Boom", last_error.buffer[0..last_error.length]);
}

//
// Goal: each worker is numbered in log lines with the lowest number not in use, and a message reaches the state of the worker that
// sent it.
// Method: run two tasks that wait to be cancelled on a pool of two workers, check the workers are numbered 1 and 2, have different
// sender ids and run the first and second task, then cancel the first task and check only the first worker counts a finished task.
//
test "two workers get display ids 1 and 2 and their messages reach the right state" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(2, false, console_log);
    defer fixture.deinit(timer_list.interface());
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "a", "wait-for-cancel", "first", "null", .background, null);
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "b", "wait-for-cancel", "second", "null", .background, null);
    while (fixture.pool.pending_tasks.items.len > 0) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .none).?;
        defer std.testing.allocator.free(message.text);
        try std.testing.expect(fixture.receive(timer_list.interface(), message));
    }
    try std.testing.expectEqual(@as(usize, 2), fixture.pool.workers.items.len);
    const first = fixture.pool.workers.items[0];
    const second = fixture.pool.workers.items[1];
    try std.testing.expectEqual(@as(u32, 1), first.workerId);
    try std.testing.expectEqual(@as(u32, 2), second.workerId);
    try std.testing.expect(first.sender_id != second.sender_id);
    try std.testing.expectEqualStrings("a", first.currentTask.?.id);
    try std.testing.expectEqualStrings("b", second.currentTask.?.id);
    fixture.pool.cancelSource(std.testing.io, std.testing.allocator, console_log, "first");
    fixture.takeNotices();
    try fixture.waitFor(timer_list.interface(), "end|a|wait-for-cancel|cancelled");
    try std.testing.expectEqual(@as(u64, 1), first.tasksProcessed);
    try std.testing.expectEqual(@as(u64, 0), second.tasksProcessed);
}

//
// What a timeout test saw end, from the notices the pool kept: how many tasks ended, how many failed, and the result of the last that
// succeeded.
//
const Ends = struct {
    // How many tasks ended.
    ended: usize = 0,
    // How many of them failed.
    failed: usize = 0,
    // The JSON text of the result of the last task that succeeded, in a buffer of its own.
    result_buffer: [256]u8 = undefined,
    // How much of the buffer the last result fills.
    result_length: usize = 0,

    //
    // Takes the notices the pool kept, freeing each with the pool's allocator.
    //
    fn take(self: *Ends, pool: *WorkerPool, allocator: std.mem.Allocator) void {
        while (pool.takeNotice()) |notice| {
            defer notice.deinit(allocator);
            switch (notice) {
                .task_end => |end| {
                    self.ended += 1;
                    if (end.status == .failed) {
                        self.failed += 1;
                    }
                    else {
                        if (end.result_json) |text| {
                            @memcpy(self.result_buffer[0..text.len], text);
                            self.result_length = text.len;
                        }
                    }
                },
                .task_event => {},
            }
        }
    }

    //
    // The JSON text of the result of the last task that succeeded.
    //
    fn lastResult(self: *const Ends) []const u8 {
        return self.result_buffer[0..self.result_length];
    }
};

//
// Reads the pool's messages as an owner with a task timeout does, failing the tasks that run past it after each wait of up to 10 ms,
// until the given number of tasks have ended. A pool that never gets there fails the test after a thousand waits.
//
fn readUntilEnded(pool: *WorkerPool, queue: *MessageQueue, allocator: std.mem.Allocator, timers: Timers, log: logging.ILog, ends: *Ends, count: usize) !void {
    var turns: u32 = 0;
    while (ends.ended < count) : (turns += 1) {
        if (turns == 1000) {
            return error.TimedOut;
        }
        if (queue.take(std.testing.io, allocator, .{
            .duration = .{
                .raw = .fromMilliseconds(10),
                .clock = .awake,
            },
        })) |message| {
            defer allocator.free(message.text);
            try std.testing.expect(pool.receive(std.testing.io, allocator, timers, log, message));
        }
        pool.failTimedOutTasks(std.testing.io, allocator, timers, log);
        ends.take(pool, allocator);
    }
}

//
// Makes a pool of one worker with a 50 ms task timeout on the queue, which keeps a notice of every task that ends.
//
fn timeoutPool(queue: *MessageQueue) WorkerPool {
    return WorkerPool.init(queue, .{
        .max_workers = 1,
        .tasks = &tasks,
        .worker_options = .{
            .workerId = 0,
            .sessionId = "pool-test",
            .maxConcurrentChildTasks = 4,
        },
        .observe = true,
        .task_timeout_ms = 50,
    });
}

//
// Goal: a task that runs past the pool's timeout is failed and logged, its worker is replaced under the same number, and the tasks
// waiting run on the replacement.
// Method: on a pool of one worker with a 50 ms timeout, queue a task that sleeps for 300 ms and then one that returns its input, read
// the pool's messages until both have ended, and look at how they ended, what was logged and the workers the pool has.
//
test "times out a task, reports it failed and replaces the worker" {
    const memory = try logging.memory_log.MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    // The pool abandons the timed out worker, whose memory is never freed and which its thread goes on using, so the pool is made
    // with an allocator that is never freed and does not count leaks, and its queue is closed rather than freed.
    const allocator = std.heap.smp_allocator;
    var timer_list = TimerList.init();
    const queue = try allocator.create(MessageQueue);
    queue.* = MessageQueue.init();
    defer queue.close(std.testing.io);
    var pool = timeoutPool(queue);
    defer pool.shutdown(std.testing.io, allocator, timer_list.interface(), memory.log, null);
    try pool.addTask(std.testing.io, allocator, memory.log, "slow-task", "sleep", "source", "{\"ms\":300}", .background, null);
    try pool.addTask(std.testing.io, allocator, memory.log, "echo-task", "echo", "source", "\"after\"", .background, null);
    var ends: Ends = .{};
    try readUntilEnded(&pool, queue, allocator, timer_list.interface(), memory.log, &ends, 2);
    try std.testing.expectEqual(@as(usize, 1), ends.failed);
    try std.testing.expectEqualStrings("\"after\"", ends.lastResult());
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "[Task Queue] Task slow-task timed out after 50ms\n") != null);
    try std.testing.expectEqual(@as(usize, 1), pool.workers.items.len);
    try std.testing.expectEqual(@as(u32, 1), pool.workers.items[0].workerId);
}

//
// Goal: what a worker abandoned at its task's timeout sends afterwards is dropped, not taken for its replacement's.
// Method: time out a task that sleeps for 300 ms, then read the pool's messages until the abandoned worker's end of that task
// arrives, checking the pool takes each message, and that no second end of the task is reported.
//
test "a message an abandoned worker sends after its timeout is dropped" {
    const console_log = logging.mute_log.MuteLog.init();
    // The pool abandons the timed out worker, so it is made with an allocator that is never freed and does not count leaks (see the
    // test above).
    const allocator = std.heap.smp_allocator;
    var timer_list = TimerList.init();
    const queue = try allocator.create(MessageQueue);
    queue.* = MessageQueue.init();
    defer queue.close(std.testing.io);
    var pool = timeoutPool(queue);
    defer pool.shutdown(std.testing.io, allocator, timer_list.interface(), console_log, null);
    try pool.addTask(std.testing.io, allocator, console_log, "slow-task", "sleep", "source", "{\"ms\":300}", .background, null);
    var ends: Ends = .{};
    try readUntilEnded(&pool, queue, allocator, timer_list.interface(), console_log, &ends, 1);
    try std.testing.expect(pool.hasAbandonedWorkers());
    const abandoned = pool.abandoned_sender_ids.items[0];
    var turns: u32 = 0;
    var late_end_seen = false;
    while (!late_end_seen) : (turns += 1) {
        if (turns == 1000) {
            return error.TimedOut;
        }
        const message = queue.take(std.testing.io, allocator, .{
            .duration = .{
                .raw = .fromMilliseconds(10),
                .clock = .awake,
            },
        }) orelse {
            continue;
        };
        defer allocator.free(message.text);
        try std.testing.expect(pool.receive(std.testing.io, allocator, timer_list.interface(), console_log, message));
        if (message.from == abandoned and std.mem.indexOf(u8, message.text, "\"type\":\"task-completed\"") != null) {
            late_end_seen = true;
        }
    }
    ends.take(&pool, allocator);
    try std.testing.expectEqual(@as(usize, 1), ends.ended);
    try std.testing.expectEqual(@as(usize, 1), ends.failed);
}

//
// A log handler that keeps where its last line came from: the worker's number and the id of the task it ran.
//
const LineOrigins = struct {
    // How many lines it was given.
    count: usize = 0,
    // The number of the worker that sent the last line.
    worker_id: u32 = 0,
    // The id of the task the worker ran when it sent the last line, in a buffer of its own.
    task_id_buffer: [64]u8 = undefined,
    // How much of the buffer the task id fills, or null when the worker ran no task.
    task_id_length: ?usize = null,

    //
    // The handler's write: keeps the worker's number and the task's id.
    //
    fn write(user_data: ?*anyopaque, _: std.mem.Allocator, worker_id: u32, task_id: ?[]const u8, message_json: []const u8) void {
        _ = message_json;
        const self: *LineOrigins = @ptrCast(@alignCast(user_data.?));
        self.count += 1;
        self.worker_id = worker_id;
        self.task_id_length = null;
        if (task_id) |id| {
            @memcpy(self.task_id_buffer[0..id.len], id);
            self.task_id_length = id.len;
        }
    }
};

//
// Goal: a pool's log handler is told which worker sent a line and which task it was running, or that it was running none.
// Method: run a task that logs a line, then post a log line under the worker's sender id while it is idle, as it sends one between
// tasks, and look at what the handler was given for each.
//
test "a log handler receives the worker id and the task id of the running task, and null between tasks" {
    const console_log = logging.mute_log.MuteLog.init();
    var timer_list = TimerList.init();
    var fixture: Fixture = undefined;
    fixture.init(1, false, console_log);
    defer fixture.deinit(timer_list.interface());
    var origins: LineOrigins = .{};
    fixture.pool.options.on_log = .{
        .user_data = &origins,
        .write = LineOrigins.write,
    };
    try fixture.pool.addTask(std.testing.io, std.testing.allocator, fixture.log, "l1", "log", "s", "null", .background, null);
    try fixture.waitFor(timer_list.interface(), "end|l1|log|succeeded");
    try std.testing.expectEqual(@as(usize, 1), origins.count);
    try std.testing.expectEqual(@as(u32, 1), origins.worker_id);
    try std.testing.expectEqualStrings("l1", origins.task_id_buffer[0..origins.task_id_length.?]);
    const state = fixture.pool.workers.items[0];
    try fixture.queue.post(std.testing.io, state.sender_id, "{\"type\":\"log\",\"level\":\"info\",\"message\":\"between tasks\"}");
    while (origins.count < 2) {
        const message = fixture.queue.take(std.testing.io, std.testing.allocator, .none).?;
        defer std.testing.allocator.free(message.text);
        try std.testing.expect(fixture.receive(timer_list.interface(), message));
    }
    try std.testing.expectEqual(@as(u32, 1), origins.worker_id);
    try std.testing.expect(origins.task_id_length == null);
}

//
// Goal: stopWorkers tells the running task to cancel and returns only once every worker's thread has ended.
// Method: run a task that waits to be cancelled, call stopWorkers, then read what is left in the queue: the worker's thread has ended,
// so the end of its task, cancelled, is already there. The pool is made with an arena, because stopWorkers frees nothing.
//
test "stopWorkers cancels the running task and returns once every worker thread has ended" {
    const console_log = logging.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    var queue = MessageQueue.init();
    defer queue.deinit();
    var pool = WorkerPool.init(&queue, .{
        .max_workers = 1,
        .tasks = &tasks,
        .worker_options = .{
            .workerId = 0,
            .sessionId = "pool-test",
            .maxConcurrentChildTasks = 4,
        },
    });
    try pool.addTask(std.testing.io, allocator, console_log, "w1", "wait-for-cancel", "held", "null", .background, null);
    while (pool.pending_tasks.items.len > 0) {
        const message = queue.take(std.testing.io, allocator, .none).?;
        defer allocator.free(message.text);
        try std.testing.expect(pool.receive(std.testing.io, allocator, timer_list.interface(), console_log, message));
    }
    pool.stopWorkers(std.testing.io, allocator);
    try std.testing.expectEqual(@as(usize, 0), pool.workers.items.len);
    var cancelled_end_seen = false;
    while (queue.tryTake(std.testing.io, allocator)) |message| {
        defer allocator.free(message.text);
        if (std.mem.indexOf(u8, message.text, "\"type\":\"task-completed\"") != null and std.mem.indexOf(u8, message.text, "\"Cancelled\"") != null) {
            cancelled_end_seen = true;
        }
    }
    try std.testing.expect(cancelled_end_seen);
}

