//
// The core: the main thread, separate from the native app's UI thread, and the calls the native app's thread makes to reach it. The
// main thread's function keeps each piece of its state (the worker pool and its tasks, the timers, the dropped files, the messages
// whose handlers send their response later and the remote control state) as a variable of its own, and gives a piece only to the
// functions that use it. Every call from the native app and every response a handler sends later is posted to the main thread's queue
// as a message, and the main thread routes every message from the frontend: a system message (Ziggy's own) to Ziggy's function for its
// name and an app message to the app's handler for its name. Threads talk only by JSON messages (see message-queue.zig).
//
// The app's code reaches the main thread only through the handler services (see services.zig), which every handler, menu item
// function and callback is given with the timers, the Io and an allocator.
//

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const json = @import("json.zig");
const task_runner = @import("task-runner.zig");
const utils = @import("utils");
const environment_variable = @import("environment-variable.zig");
const remote_control = @import("remote-control.zig");
const new_instance = @import("new_instance.zig");
const test_commands = @import("test-commands.zig");
const dropped_files = @import("dropped-files.zig");
const system_messages = @import("system-messages.zig");
const app_lib = @import("app.zig");
const handlers_lib = @import("handlers.zig");
const menu_lib = @import("menu.zig");
const action_lib = @import("action.zig");
const shortcuts_lib = @import("shortcuts.zig");
const message_queue = @import("message-queue.zig");
const worker_pool = @import("worker-pool.zig");
const worker_lib = @import("worker.zig");
const worker_messages = @import("worker-messages.zig");
const timers_lib = @import("timers.zig");
const services_lib = @import("services.zig");
const config_state = @import("config_state");
const config_path = @import("config-path.zig");
const state_path = @import("state-path.zig");
const ThreadAllocator = utils.thread_allocator.ThreadAllocator;
const native_app = @import("native-app.zig");
const native_message = @import("native-message.zig");
const theme_lib = @import("theme.zig");
const NativeApp = native_app.NativeApp;
const native_side_lib = @import("native-side.zig");
const NativeSide = native_side_lib.NativeSide;

const ZiggyConfig = types.ZiggyConfig;
const QueueMessage = message_queue.Message;
const TimerList = timers_lib.TimerList;
const TestCommands = test_commands.TestCommands;
const logging = @import("log");

pub const MessageQueue = message_queue.MessageQueue;

//
// Registers an app with the core: see app.zig.
//
pub const App = app_lib.App;

//
// An app as App registered it: see app.zig.
//
pub const RegisteredApp = app_lib.RegisteredApp;

//
// The point of the main thread's stop at which the app's on_destroy is called: see app.zig.
//
pub const DestroyPhase = app_lib.DestroyPhase;

//
// An app's function for the query of the frontend's address: see app.zig.
//
pub const UiQuery = app_lib.UiQuery;

//
// One app message, unparsed, for a handler whose payload is ziggy.core.Message: see handlers.zig.
//
pub const Message = handlers_lib.Message;

//
// What a handler that takes ziggy.core.Message returns: see handlers.zig.
//
pub const MessageResult = handlers_lib.MessageResult;

//
// What a message handler returns when its response comes from a task or later: see handlers.zig.
//
pub const Response = handlers_lib.Response;

//
// The task whose result is a message's response: see handlers.zig.
//
pub const ResponseTask = handlers_lib.ResponseTask;

//
// The handle a message handler that sends its response later takes: see handlers.zig.
//
pub const Reply = handlers_lib.Reply;

//
// Where a handler that sends its response later posts it: see handlers.zig.
//
pub const ReplyTarget = handlers_lib.ReplyTarget;

//
// What a message handler returns to the main thread: the response, the text of an error for data that did not fit, or neither.
//
pub const HandlerOutcome = handlers_lib.HandlerOutcome;

//
// Parses a message's data into the handler's payload type, or gives the text of the error response for data that did not fit.
//
pub const parsePayload = handlers_lib.parsePayload;

//
// What handlers reach the main thread through: see services.zig.
//
pub const HandlerServices = services_lib.HandlerServices;

//
// The native app's callbacks a thread of the app's own may call itself: see services.zig.
//
pub const NativeCallbacks = services_lib.NativeCallbacks;

//
// The handler services a timer's callback on the main thread is given: see services.zig.
//
pub const handlerServicesOf = services_lib.handlerServicesOf;

//
// Identifies a timer, for clearing it: see timers.zig.
//
pub const TimerId = timers_lib.TimerId;

//
// The number the frontend's messages, which the native app passes on with ziggy_send_message, reach the main thread's queue under.
//
const from_frontend: u32 = 0xFFFF_FFF0;

//
// The number the core's own messages (a stop, a drop, a response a handler sends later) reach the main thread's queue under.
//
const from_core = handlers_lib.from_core;

//
// How the main thread sends the frontend its messages: through the native app's queue (see native-app.zig).
//
pub const Frontend = struct {
    // The native app's queue and how to wake its UI thread.
    native: NativeApp,

    //
    // Sends a JSON message to the native app, and so to the frontend, with the main thread's Io.
    //
    pub fn deliver(self: Frontend, io: std.Io, message: []const u8) void {
        self.native.deliver(io, message) catch @panic("out of memory delivering a message");
    }

    //
    // Sends the successful response to a message.
    //
    fn sendResponse(self: Frontend, io: std.Io, message_arena: std.mem.Allocator, id: std.json.Value, data_json: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, message_arena, data_json, .{});
        defer parsed.deinit();
        self.deliver(io, try std.json.Stringify.valueAlloc(message_arena, .{ //todo: Unecesary parse and subsequent stringify.
            .id = id,
            .ok = true,
            .data = parsed.value,
        }, .{ .emit_null_optional_fields = false }));
    }

    //
    // Sends a message an error response, or, when there is nothing to respond to, a core-error event.
    //
    fn reportError(self: Frontend, io: std.Io, allocator: std.mem.Allocator, id: ?std.json.Value, error_name: []const u8) void {
        if (id) |id_value| {
            const message = std.json.Stringify.valueAlloc(allocator, .{
                .id = id_value,
                .ok = false,
                .@"error" = error_name,
            }, .{ .emit_null_optional_fields = false }) catch @panic("out of memory building an error message");
            defer allocator.free(message);
            self.deliver(io, message);
            return;
        }
        const message = std.json.Stringify.valueAlloc(allocator, .{
            .kind = "system",
            .name = "core-error",
            .data = .{
                .@"error" = error_name,
            },
        }, .{ .emit_null_optional_fields = false }) catch @panic("out of memory building an error message");
        defer allocator.free(message);
        self.deliver(io, message);
    }

    //
    // Reports the error a handler returned: the text the handler set with fail_with, or else the error's own text (see
    // types.failureText).
    //
    fn reportHandlerError(self: Frontend, io: std.Io, arena: std.mem.Allocator, failure: ?[]const u8, id: ?std.json.Value, err: anyerror) void {
        self.reportError(io, arena, id, types.failureText(failure, err));
    }
};

//
// A message whose handler took a Reply, as the main thread keeps it until the response comes.
//
const LaterReply = struct {
    // The JSON text of the message's id, or null for a message with no id.
    id_json: ?[]u8,
    // The message's name, which a message that never gets its response is reported by.
    name: []u8,
};

//
// The messages whose handlers took a Reply and have not sent their response yet, by the serial each Reply carries. A piece of the main
// thread's state, whose copies are allocated with the main thread's allocator, which each function that allocates or frees is given.
//
const LaterReplies = struct {
    // The messages by serial.
    entries: std.AutoHashMapUnmanaged(u64, LaterReply),
    // The serial of the next message recorded.
    next_serial: u64,

    const empty: LaterReplies = .{
        .entries = .empty,
        .next_serial = 0,
    };

    //
    // Releases what is left.
    //
    fn deinit(self: *LaterReplies, allocator: std.mem.Allocator) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |later| {
            free(allocator, later.*);
        }
        self.entries.deinit(allocator);
    }

    //
    // Records a message whose handler takes a Reply, before the handler runs, and returns the serial its Reply carries.
    //
    fn open(self: *LaterReplies, allocator: std.mem.Allocator, message: Message) !u64 {
        const id_json: ?[]u8 = if (message.id) |id| try std.json.Stringify.valueAlloc(allocator, id, .{ .emit_null_optional_fields = false }) else null;
        errdefer if (id_json) |text| allocator.free(text);
        const name = try allocator.dupe(u8, message.name);
        errdefer allocator.free(name);
        const serial = self.next_serial;
        self.next_serial += 1;
        try self.entries.put(allocator, serial, .{
            .id_json = id_json,
            .name = name,
        });
        return serial;
    }

    //
    // Forgets a message whose handler gave its response by what it returned or failed. A message no longer recorded changes nothing.
    //
    fn close(self: *LaterReplies, allocator: std.mem.Allocator, serial: u64) void {
        const entry = self.entries.fetchRemove(serial) orelse {
            return;
        };
        free(allocator, entry.value);
    }

    //
    // Sends the response another thread posted for a recorded message (a "later-reply" message): its data, or its error. A message no
    // longer recorded has had its response, so a second one is reported as a core-error event naming MessageAlreadyAnswered.
    //
    fn deliver(self: *LaterReplies, io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, frontend: Frontend, parsed: std.json.Value) void {
        const serial: u64 = @intCast(json.getInteger(parsed, "serial") orelse 0);
        const entry = self.entries.fetchRemove(serial) orelse {
            frontend.reportError(io, arena, null, "MessageAlreadyAnswered");
            return;
        };
        defer free(allocator, entry.value);
        const later = entry.value;
        var id_parsed: ?std.json.Parsed(std.json.Value) = null;
        defer {
            if (id_parsed) |*id_parsed_value| {
                id_parsed_value.deinit();
            }
        }
        if (later.id_json) |text| {
            id_parsed = std.json.parseFromSlice(std.json.Value, arena, text, .{}) catch @panic("out of memory sending a response");
        }
        const id: ?std.json.Value = if (id_parsed) |id_parsed_value| id_parsed_value.value else null;
        if (json.getString(parsed, "error")) |text| {
            frontend.reportError(io, arena, id, text);
            return;
        }
        const id_value = id orelse {
            return;
        };
        const data = parsed.object.get("data") orelse .null;
        frontend.sendResponse(io, arena, id_value, std.json.Stringify.valueAlloc(arena, data, .{ .emit_null_optional_fields = false }) catch @panic("out of memory sending a response")) catch @panic("out of memory sending a response");
    }

    //
    // Reports every message whose handler chose to send its response later and never did, each as a core-error event naming
    // MessageNotAnswered and the message's name, and forgets them. The main thread calls it when it stops.
    //
    fn reportWithoutResponse(self: *LaterReplies, io: std.Io, allocator: std.mem.Allocator, frontend: Frontend) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |later| {
            const message = std.fmt.allocPrint(allocator, "MessageNotAnswered: {s}", .{later.name}) catch @panic("out of memory reporting a message with no response");
            defer allocator.free(message);
            frontend.reportError(io, allocator, null, message);
            free(allocator, later.*);
        }
        self.entries.clearRetainingCapacity();
    }

    //
    // Releases the copies of a message.
    //
    fn free(allocator: std.mem.Allocator, later: LaterReply) void {
        if (later.id_json) |text| {
            allocator.free(text);
        }
        allocator.free(later.name);
    }
};

//
// The implementation behind the handler services: the pieces of the main thread's state the services reach, on the main thread. It
// keeps no Io or allocator: each function is given the main thread's.
//
const MainServices = struct {
    // The worker pool.
    pool: *worker_pool.WorkerPool,
    // The main thread's queue, which the tasks to add and the sources to cancel are posted to.
    queue: *MessageQueue,
    // Where the app's events go.
    frontend: Frontend,
    // The native app's configuration, with the main thread's copies of its strings.
    config: *const ZiggyConfig,
    // The main thread's log for the whole run: the app's file log, or the console log for an app without one.
    log: logging.ILog,
    // The console log that decides which of the log's lines the console shows: the file log's own, or the log itself for an app
    // without a file log.
    console_log: *logging.ConsoleLog,
    // Whether the app has configured the log, which it does once.
    log_configured: bool,
    // What the core does for each name of the app's menu items and actions, to find an action by its name.
    menu_targets: menu_lib.MenuTargets,
    // Every `.standard` item of the app's menu: the standard actions runAction may run by name.
    standard_menu_items: []const menu_lib.StandardMenuItem,
    // The app's config file path, or null for a core built for no app.
    config_path: ?[]const u8,
    // The app's state file path, or null for a core built for no app.
    state_path: ?[]const u8,
    // The command line the app was started with, after the program's name and without --remote-control: the user's options for
    // the run, which a window it starts gets too.
    arguments: []const []const u8,
    // The text the running message handler set with HandlerServices.fail_with, which runAppMessage sends if the handler returns an
    // error, or null for none. runAppMessage clears it before each handler runs, so text set outside a message handler is never sent.
    failure: ?[]const u8,

    const vtable: services_lib.HandlerServices.VTable = .{
        .sendEvent = sendEvent,
        .addTask = addTask,
        .cancelTasks = cancelTasks,
        .holdKeepAlive = holdKeepAlive,
        .quit = quit,
        .menuAction = menuAction,
        .runAction = runAction,
        .new_window = new_window,
        .dataDir = dataDir,
        .configPath = configPath,
        .statePath = statePath,
        .isMobile = isMobile,
        .nativeCallbacks = nativeCallbacks,
        .configureLog = configureLog,
        .fail_with = fail_with,
    };

    //
    // The interface handlers are given.
    //
    fn interface(self: *MainServices) services_lib.HandlerServices {
        return .{
            .ptr = self,
            .vtable = &vtable,
            .log = self.log,
        };
    }

    fn sendEvent(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, data_json: []const u8) anyerror!void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        const event = try json.stringify(allocator, .{
            .kind = "app",
            .data = json.Raw{
                .text = data_json,
            },
        });
        defer allocator.free(event);
        self.frontend.deliver(io, event);
    }

    //
    // Queues a task. The worker pool keeps its tasks for longer than the handler's allocator lives, so the task is posted to the main
    // thread's queue and added by the main thread with its own allocator once the handler has returned (see addTaskLater).
    //
    fn addTask(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, task_id: []const u8, task_type: []const u8, source: []const u8, data_json: []const u8, priority: task_runner.TaskPriority) anyerror!void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (self.pool.is_shutting_down) {
            return error.ShuttingDown;
        }
        const message = try json.stringify(allocator, AddTaskMessage{
            .type = "add-task",
            .taskId = task_id,
            .taskType = task_type,
            .source = source,
            .data = json.Raw{
                .text = data_json,
            },
            .priority = priority,
        });
        defer allocator.free(message);
        try self.queue.post(io, from_core, message);
    }

    //
    // Cancels the tasks of a source, posted to the main thread's queue as addTask is, so it is carried out after the tasks the handler
    // added before it.
    //
    fn cancelTasks(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, source: []const u8) void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        const message = std.json.Stringify.valueAlloc(allocator, .{
            .type = "cancel-tasks",
            .source = source,
        }, .{ .emit_null_optional_fields = false }) catch @panic("out of memory cancelling tasks");
        defer allocator.free(message);
        self.queue.post(io, from_core, message) catch @panic("out of memory cancelling tasks");
    }

    fn holdKeepAlive(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, keep_running: bool) void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        self.pool.holdKeepAlive(io, allocator, keep_running);
    }

    fn quit(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (!self.config.has_quit) {
            return;
        }
        self.callNative(io, allocator, .quit);
    }

    fn menuAction(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, action: []const u8) void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (!self.config.has_menu_action) {
            return;
        }
        self.callNative(io, allocator, .{
            .menu_action = action,
        });
    }

    //
    // Runs one of the app's actions by its name (see HandlerServices.runAction). An app action is sent to the frontend as the action
    // system event, which calls the handler registered for it. A standard action is run by the native app, but only when it is a
    // `.standard` item of the app's menu, so an app reaches by name only the standard actions its user can already choose.
    //
    fn runAction(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, action: []const u8) anyerror!void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (self.menu_targets.get(action)) |target| {
            if (target == .action) {
                const event = try std.json.Stringify.valueAlloc(allocator, .{
                    .kind = "system",
                    .name = "action",
                    .data = .{
                        .action = action,
                    },
                }, .{ .emit_null_optional_fields = false });
                defer allocator.free(event);
                self.frontend.deliver(io, event);
                return;
            }
        }
        for (self.standard_menu_items) |item| {
            if (std.mem.eql(u8, @tagName(item.action), action)) {
                if (!self.config.has_menu_action or self.config.has_native_call) {
                    return error.StandardActionUnavailable;
                }
                self.callNative(io, allocator, .{
                    .menu_action = action,
                });
                return;
            }
        }
        return error.UnknownAction;
    }

    //
    // Starts another window of the app as a process of its own, through the native app's new-window call. The window gets the
    // command line this one was started with, the user's options for the run, followed by the arguments; a theme option given in
    // both fails its start with ThemeGivenTwice. It inherits this process's environment too. Without the command line a window
    // lost the user's options: the smoke tests' windows started with --theme light took the setting system and read the system
    // theme, which waited 25 seconds on CI's runner. The native app's UI thread starts the process and answers at once, so waiting
    // here for the answer cannot deadlock. Under remote control the window gets the same --remote-control address, and fails with
    // RemoteControlArgument when an argument is that option itself.
    //
    fn new_window(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, arguments: []const []const u8) anyerror!void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (!self.config.has_new_window) {
            return error.NewWindowUnavailable;
        }
        const window_arguments = try std.mem.concat(allocator, []const u8, &.{ self.arguments, arguments });
        defer allocator.free(window_arguments);
        const remote_control_address = if (self.config.remote_control) |address| std.mem.span(address) else null;
        const new_arguments = try new_instance.instance_arguments(allocator, window_arguments, remote_control_address);
        defer allocator.free(new_arguments);
        var replies = MessageQueue.init();
        defer replies.deinit();
        try self.frontend.native.call(io, allocator, .{
            .new_window = new_arguments,
        }, .{
            .queue = &replies,
            .call_id = 0,
        });
        const reply = replies.take(io, allocator, .none) orelse {
            @panic("the queue of a new window's result closed");
        };
        defer allocator.free(reply.text);
        const response_parsed = try std.json.parseFromSlice(worker_messages.INativeAppResponseMessage, allocator, reply.text, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        defer response_parsed.deinit();
        const response = response_parsed.value;
        if (response.@"error") |reason| {
            return utils.errors.throwError("A new window could not start: {s}", .{reason});
        }
        const result = response.result orelse return error.InvalidNativeAppResponse;
        if (result != .string) {
            return error.InvalidNativeAppResponse;
        }
        const process_id = std.fmt.parseInt(u64, result.string, 10) catch {
            return utils.errors.throwError("The native app answered new-window with {s}", .{result.string});
        };
        if (process_id == 0) {
            return utils.errors.throwError("The native app answered new-window with {s}", .{result.string});
        }
        const line = try std.fmt.allocPrint(allocator, "Started a new window, process {d}.", .{process_id});
        defer allocator.free(line);
        self.log.info(line);
    }

    //
    // Has the native app do something that has no result.
    //
    fn callNative(self: *MainServices, io: std.Io, allocator: std.mem.Allocator, call: native_message.Call) void {
        self.frontend.native.call(io, allocator, call, null) catch @panic("out of memory calling the native app");
    }

    fn configureLog(ptr: *anyopaque, options: logging.ILogOptions) anyerror!void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        if (self.log_configured) {
            return error.LogAlreadyConfigured;
        }
        self.log_configured = true;
        self.console_log.configure(options);
    }

    fn dataDir(ptr: *anyopaque) []const u8 {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        return std.mem.span(self.config.data_dir);
    }

    fn configPath(ptr: *anyopaque) []const u8 {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        return self.config_path orelse @panic("the core was built for no app, so it has no config file");
    }

    fn statePath(ptr: *anyopaque) []const u8 {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        return self.state_path orelse @panic("the core was built for no app, so it has no state file");
    }

    fn isMobile(ptr: *anyopaque) bool {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        return self.config.is_mobile;
    }

    fn nativeCallbacks(ptr: *anyopaque) services_lib.NativeCallbacks {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        return .{
            .native = self.frontend.native,
            .has_native_call = self.config.has_native_call,
        };
    }

    //
    // Keeps the text a message handler set, for runAppMessage to send if the handler returns an error.
    //
    fn fail_with(ptr: *anyopaque, text: []const u8) void {
        const self: *MainServices = @ptrCast(@alignCast(ptr));
        self.failure = text;
    }

    //
    // The pool's sink: delivers a message the pool produced to the frontend.
    //
    fn emit(user_data: ?*anyopaque, io: std.Io, message: []const u8) void {
        const self: *MainServices = @ptrCast(@alignCast(user_data.?));
        self.frontend.deliver(io, message);
    }

    //
    // The pool's keep-alive handler: tells the native app whether the app must keep running for tasks.
    //
    fn setKeepAlive(user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, keep_running: bool) void {
        const self: *MainServices = @ptrCast(@alignCast(user_data.?));
        if (!self.config.has_keep_alive) {
            return;
        }
        self.callNative(io, allocator, .{
            .keep_alive = keep_running,
        });
    }
};

//
// A task a handler added, as it is posted to the main thread's queue (see MainServices.addTask).
//
const AddTaskMessage = struct {
    // "add-task".
    type: []const u8,
    // The task's id.
    taskId: []const u8,
    // The task type.
    taskType: []const u8,
    // The source the task is cancelled by.
    source: []const u8,
    // The task's input, as JSON text when it is written and as a value when it is read.
    data: json.Raw,
    // How urgent the task is.
    priority: task_runner.TaskPriority,
};

//
// Adds a task a handler posted (see MainServices.addTask), with the main thread's allocator. A task that cannot be added is reported
// as a core-error event, because the handler that added it has returned.
//
fn addTaskLater(io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, log: logging.ILog, frontend: Frontend, pool: *worker_pool.WorkerPool, parsed: std.json.Value) void {
    var added_parsed = std.json.parseFromValue(struct {
        taskId: []const u8,
        taskType: []const u8,
        source: []const u8,
        data: std.json.Value = .null,
        priority: task_runner.TaskPriority,
    }, arena, parsed, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        std.debug.panic("the main thread could not read a task a handler added ({s})", .{@errorName(err)});
    };
    defer added_parsed.deinit();
    const added = added_parsed.value;
    const data_json = std.json.Stringify.valueAlloc(arena, added.data, .{ .emit_null_optional_fields = false }) catch @panic("out of memory adding a task");
    pool.addTask(io, allocator, log, added.taskId, added.taskType, added.source, data_json, added.priority, null) catch |err| {
        frontend.reportError(io, arena, null, @errorName(err));
    };
}

//
// Calls the app's on_task_end and on_task_event for each notice the worker pool kept of a task that ended or an event a task sent
// (see WorkerPool.takeNotice), with the standard arguments of a handler, in the order they happened.
//
fn tellApp(pool: *worker_pool.WorkerPool, app: RegisteredApp, services: services_lib.HandlerServices, timers: timers_lib.Timers, io: std.Io, allocator: std.mem.Allocator) void {
    while (pool.takeNotice()) |notice| {
        defer notice.deinit(allocator);
        switch (notice) {
            .task_end => |end| if (app.on_task_end) |on_task_end| {
                on_task_end(services, timers, io, allocator, end);
            },
            .task_event => |sent| if (app.on_task_event) |on_task_event| {
                on_task_event(services, timers, io, allocator, sent);
            },
        }
    }
}

//
// What the main thread handles a task's `native-app-request` with: the native app's configuration and queue, the test commands (for a
// dialog result a test supplied) and whether the main thread is stopping. It keeps no Io or allocator: each call is given the main
// thread's.
//
const NativeCalls = struct {
    // The native app's configuration.
    config: *const ZiggyConfig,
    // The native app's queue.
    frontend: Frontend,
    // The test commands.
    tests: *TestCommands,
    // Set once the main thread has read the stop, so a request is refused instead of reaching the native app.
    stopping: *const bool,

    //
    // Handles a task's request to the native app: posts the native app a call of the function it names, whose result the native app
    // sends straight to the worker's queue as a `native-app-response`. A request the main thread can respond to itself is handled here:
    // once the main thread is stopping the native app is not called and the request fails with ShuttingDown, a dialog whose result a
    // test supplied gives it, and a function the native app does not have fails with NativeCallMissing.
    //
    fn handle(user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, worker: *worker_lib.Worker, request_json: []const u8) void {
        const self: *NativeCalls = @ptrCast(@alignCast(user_data.?));
        // This request's decoded fields, the call it becomes and the response posted back live here, and are freed when the
        // request has been handled.
        var native_call_arena_state = std.heap.ArenaAllocator.init(allocator);
        defer native_call_arena_state.deinit();
        const native_call_arena = native_call_arena_state.allocator();
        var request_parsed = worker_messages.decode(worker_messages.INativeAppRequestMessage, native_call_arena, request_json) catch |err| {
            std.debug.panic("could not read a native app request ({s}): {s}", .{ @errorName(err), request_json });
        };
        defer request_parsed.deinit();
        const request = request_parsed.value;
        const handled = self.respondHere(allocator, native_call_arena, request) catch |err| worker_lib.NativeResponse{
            .failure = types.failureText(null, err),
        };
        const outcome = handled orelse {
            const call = callOf(native_call_arena, request) catch |err| {
                std.debug.panic("could not read a native app request ({s}): {s}", .{ @errorName(err), request_json });
            };
            self.frontend.native.call(io, native_call_arena, call, .{
                .queue = &worker.queue,
                .call_id = request.requestId,
            }) catch @panic("out of memory calling the native app");
            return;
        };
        const response = switch (outcome) {
            .result => |text| std.json.Stringify.valueAlloc(native_call_arena, .{
                .type = "native-app-response",
                .requestId = request.requestId,
                .result = text,
            }, .{ .emit_null_optional_fields = false }),
            .failure => |text| std.json.Stringify.valueAlloc(native_call_arena, .{
                .type = "native-app-response",
                .requestId = request.requestId,
                .@"error" = text,
            }, .{ .emit_null_optional_fields = false }),
        } catch @panic("out of memory sending a native app response");
        worker.postMessage(io, response) catch @panic("out of memory sending a native app response");
    }

    //
    // The outcome of a request the main thread handles without the native app, or null when the native app is to be called.
    //
    fn respondHere(self: *NativeCalls, allocator: std.mem.Allocator, arena: std.mem.Allocator, request: worker_messages.INativeAppRequestMessage) !?worker_lib.NativeResponse {
        if (self.stopping.*) {
            return .{
                .failure = "ShuttingDown",
            };
        }
        const Function = worker_messages.NativeAppFunction;
        const has_function = if (std.mem.eql(u8, request.function, Function.pick_paths)) blk: {
            if (self.tests.takePickResult()) |picked| {
                defer allocator.free(picked);
                return .{
                    .result = try arena.dupe(u8, picked),
                };
            }
            break :blk self.config.has_pick_paths;
        } else if (std.mem.eql(u8, request.function, Function.native_call))
            self.config.has_native_call
        else if (std.mem.eql(u8, request.function, Function.os_version))
            self.config.has_os_version
        else
            std.debug.panic("a task requested a native app function that does not exist: {s}", .{request.function});
        if (!has_function) {
            return .{
                .failure = "NativeCallMissing",
            };
        }
        return null;
    }
};

//
// The call to the native app a task's request is for.
//
fn callOf(arena: std.mem.Allocator, request: worker_messages.INativeAppRequestMessage) !native_message.Call {
    const Function = worker_messages.NativeAppFunction;
    if (std.mem.eql(u8, request.function, Function.pick_paths)) {
        var input_parsed = try std.json.parseFromValue(worker_messages.PickPathsInput, arena, request.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        defer input_parsed.deinit();
        const input = input_parsed.value;
        return .{
            .pick_paths = .{
                .kind = input.kind,
                .title = if (input.title) |title| try arena.dupe(u8, title) else null,
                .initial_name = if (input.initialName) |initial_name| try arena.dupe(u8, initial_name) else null,
            },
        };
    }
    if (std.mem.eql(u8, request.function, Function.native_call)) {
        var input_parsed = try std.json.parseFromValue(worker_messages.NativeCallInput, arena, request.input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        defer input_parsed.deinit();
        const input = input_parsed.value;
        return .{
            .native_call = .{
                .method = try arena.dupe(u8, input.method),
                .request = try arena.dupe(u8, input.request),
            },
        };
    }
    return .os_version;
}

//
// A single threaded Io of the calling thread's own, for a call from the native app's UI thread, which must not use another thread's.
//
fn ownIo(allocator: std.mem.Allocator) std.Io.Threaded {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = allocator;
    return threaded;
}

//
// Starts the main thread, which makes its state on its own thread, posts to and reads from `queue`, starts the app's file log and calls
// the app's `on_create` there, and waits for it to report that it has started. The main thread reaches the native app only by posting to `native_queue`,
// the native app's queue (see native-side.zig), and waking the native app's UI thread with the config's wake. The caller owns both
// queues, which must stay where they are until `stop` has returned, and the returned thread, which it gives to `stop`. An error
// `on_create` returned is returned here, after the main thread has released what it made and ended.
//
pub fn start(allocator: std.mem.Allocator, queue: *MessageQueue, native_queue: *MessageQueue, config: ZiggyConfig, app: RegisteredApp) !std.Thread {
    const wake = config.wake orelse {
        return error.WakeCallbackMissing;
    };
    var started = MessageQueue.init();
    defer started.deinit();
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    const io = threaded.io();
    // The native app's strings are valid only during this call, so they are the first message in the main thread's queue, which it
    // takes copies of with its own allocator. The main thread is given the configuration with no strings.
    const start_message = try startJson(allocator, config);
    defer allocator.free(start_message);
    try queue.post(io, from_core, start_message);
    var given = config;
    given.app_url_prefix = "";
    given.data_dir = "";
    given.remote_control = null;
    const thread = try std.Thread.spawn(.{}, mainThread, .{MainStart{
        .queue = queue,
        .started = &started,
        .native = .{
            .queue = native_queue,
            .wake = wake,
            .wake_data = config.wake_data,
        },
        .config = given,
        .app = app,
    }});
    const report = started.take(io, allocator, .none) orelse {
        @panic("the main thread's start queue closed");
    };
    defer allocator.free(report.text);
    const parsed_result = std.json.parseFromSlice(std.json.Value, allocator, report.text, .{}) catch {
        std.debug.panic("the main thread reported its start with text that is not JSON: {s}", .{report.text});
    };
    defer parsed_result.deinit();
    const parsed = parsed_result.value;
    if (json.getInteger(parsed, "error")) |error_number| {
        // The main thread has released what it made and is ending.
        thread.join();
        // The error the main thread failed with, by its number, which is the same on every thread of the process.
        return @errorFromInt(@as(std.meta.Int(.unsigned, @bitSizeOf(anyerror)), @intCast(error_number)));
    }
    return thread;
}

//
// Has the main thread stop and waits for it to end: it calls the app's `on_destroy` with `.before_tasks_stop`, clears its timers,
// cancels every task, sends every worker "shutdown", stops the remote control connection, waits for all of them to end,
// calls `on_destroy` with `.after_tasks_stopped`, stops the app's file log, tells the native app it has stopped and releases its state. Meanwhile the native app's side
// gives every call the result ShuttingDown (see NativeSide.stop), because the native app's UI thread is the one waiting here, and hands the
// messages for the frontend to `frontend`, or drops them when it is null. The caller frees the queues afterwards.
//
pub fn stop(allocator: std.mem.Allocator, queue: *MessageQueue, native: *NativeSide, frontend: ?native_side_lib.FrontendSink, thread: std.Thread) void {
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    queue.post(threaded.io(), from_core, "{\"type\":\"stop\"}") catch @panic("out of memory stopping the main thread");
    native.stop(threaded.io(), allocator, frontend);
    thread.join();
}

//
// Passes a message from the frontend to the main thread and returns at once. The message's handler runs later, on the main thread, in
// the order the messages were sent. The native app calls it for each message, with the text valid only during the call.
//
pub fn sendMessage(allocator: std.mem.Allocator, queue: *MessageQueue, message: []const u8) void {
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    queue.post(threaded.io(), from_frontend, message) catch @panic("out of memory passing a message to the main thread");
}

//
// Records the files the user dropped on the window, replacing the last drop. The native app calls it when the drop happens, before the
// frontend's own drop event, with the paths as the JSON text of an array of strings. The paths are checked on the calling thread, which
// this returns the result of, and the main thread records the drop: it reads it before any message the frontend sends after this
// returns, such as the frontend's getPathForFile.
//
pub fn filesDropped(allocator: std.mem.Allocator, queue: *MessageQueue, paths_json: []const u8) !void {
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    const files_json = try dropped_files.check(allocator, threaded.io(), paths_json);
    defer allocator.free(files_json);
    const message = try json.stringify(allocator, .{
        .type = "files-dropped",
        .files = json.Raw{
            .text = files_json,
        },
    });
    defer allocator.free(message);
    try queue.post(threaded.io(), from_core, message);
}

//
// Has the main thread call the app's function for the query of the frontend's address, waits for it and returns the text after the
// question mark, empty when the app has none, allocated with the allocator, which the caller frees it with. The native app calls it once
// the core exists, before it loads the frontend.
//
pub fn uiQuery(allocator: std.mem.Allocator, queue: *MessageQueue) ![:0]u8 {
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    const call_io = threaded.io();
    var replies = MessageQueue.init();
    defer replies.deinit();
    try queue.postReplyTo(call_io, from_core, "{\"type\":\"ui-query\"}", &replies);
    const reply = replies.take(call_io, allocator, .none) orelse {
        @panic("the reply queue of ui-query closed");
    };
    defer allocator.free(reply.text);
    const parsed_result = try std.json.parseFromSlice(std.json.Value, allocator, reply.text, .{});
    defer parsed_result.deinit();
    const parsed = parsed_result.value;
    if (json.getString(parsed, "error")) |reason| {
        std.debug.print("the app's ui_query failed: {s}\n", .{reason});
        return error.UiQueryFailed;
    }
    return try allocator.dupeZ(u8, json.getString(parsed, "text") orelse "");
}

//
// Has the main thread give the theme as the JSON text of a "theme" call, waits for it and returns the text allocated with the
// allocator, which the caller frees it with. The native app calls it once the core exists, before it loads the frontend.
//
pub fn theme(allocator: std.mem.Allocator, queue: *MessageQueue) ![:0]u8 {
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    const call_io = threaded.io();
    var replies = MessageQueue.init();
    defer replies.deinit();
    try queue.postReplyTo(call_io, from_core, "{\"type\":\"theme\"}", &replies);
    const reply = replies.take(call_io, allocator, .none) orelse {
        @panic("the reply queue of theme closed");
    };
    defer allocator.free(reply.text);
    return try allocator.dupeZ(u8, reply.text);
}

//
// What the main thread is given when it starts: the queues it talks to the native side through, the native app's configuration with no
// strings, and the app's registration, constants of the app's code. The strings come in the start message (see StartMessage).
//
const MainStart = struct {
    // The main thread's messages, which the caller of `start` owns. Its first message is the start message.
    queue: *MessageQueue,
    // Where the main thread reports that it has started, or why it could not. It is used only until then.
    started: *MessageQueue,
    // The native app's queue and how to wake its UI thread.
    native: NativeApp,
    // The native app's configuration, with its strings empty.
    config: ZiggyConfig,
    // What the app adds to the core.
    app: RegisteredApp,
};

//
// The first message in the main thread's queue: the native app's strings and the environment of the thread that created the core.
//
const StartMessage = struct {
    // The URL prefix of the app's own bundled frontend.
    appUrlPrefix: []const u8,
    // The app's private data directory.
    dataDir: []const u8,
    // The remote control server's address, "host:port", or null when the app was started without --remote-control.
    remoteControl: ?[]const u8 = null,
    // The native app's command-line arguments after the program's name.
    arguments: []const []const u8 = &.{},
    // The environment of the thread that created the core, as a JSON object of names and values, which the main thread sets as its own
    // (see process-env.zig), or null when that thread had none.
    environment: ?std.json.Value = null,
};

//
// The JSON text of the start message, from the native app's configuration and the calling thread's environment, allocated with the
// arena.
//
fn startJson(arena: std.mem.Allocator, config: ZiggyConfig) ![]u8 {
    var environment: ?std.json.Value = if (utils.process_env.getEnvironMap()) |map| try worker_lib.environmentJson(arena, map) else null;
    defer if (environment) |*value| value.object.deinit(arena);
    const arguments = try types.configArguments(arena, config);
    defer if (arguments.len > 0) arena.free(arguments);
    return try std.json.Stringify.valueAlloc(arena, StartMessage{
        .appUrlPrefix = std.mem.span(config.app_url_prefix),
        .arguments = arguments,
        .dataDir = std.mem.span(config.data_dir),
        .remoteControl = if (config.remote_control) |address| std.mem.span(address) else null,
        .environment = environment,
    }, .{ .emit_null_optional_fields = false });
}

//
// Reports on the start queue that the main thread could not start, and why.
//
fn reportStartFailure(main_start: *MainStart, io: std.Io, err: anyerror) void {
    var buffer: [64]u8 = undefined;
    const failure = std.fmt.bufPrint(&buffer, "{{\"error\":{d}}}", .{@intFromError(err)}) catch unreachable;
    main_start.started.post(io, 0, failure) catch @panic("out of memory reporting that the main thread could not start");
}

//
// Starts the app's file log, named after the app and headed with its title and version, which is the main thread's log for the whole run. The files go in the `logs` directory of the
// directory `<NAME>_LOG_DIR` names (the app's name in capitals with each dash as an underscore, such as ZIGGY_TEMPLATE_LOG_DIR) when it is
// set, or else in the `logs` directory of the app's data directory. It is allocated with the main thread's allocator and stopped on the
// main thread.
//
fn startFileLog(allocator: std.mem.Allocator, name: []const u8, title: []const u8, version: ?[]const u8, data_dir: []const u8, io: std.Io) !*logging.file_log.FileLog {
    const variable = try config_state.platform.variableName(allocator, .{ .name = name, .title = name }, "_LOG_DIR");
    defer allocator.free(variable);
    const logs_variable_value = try environment_variable.get(allocator, variable);
    defer if (logs_variable_value) |value| allocator.free(value);
    const logs_parent = logs_variable_value orelse data_dir;
    const logs_dir = try std.fs.path.join(allocator, &.{ logs_parent, "logs" });
    defer allocator.free(logs_dir);
    return try logging.file_log.FileLog.start(allocator, io, .{
        .file_prefix = name,
        .title = title,
        .logs_dir = logs_dir,
        .command = null,
        .version = version,
        .header_lines = &.{},
        .verbose = false,
        .debug = false,
        .tools = false,
    });
}

//
// Reads both of the app's files once as the main thread starts, before on_create, and logs a bad config line, a missing state file and an
// unreadable state file.
//
fn logFileProblems(arena: std.mem.Allocator, io: std.Io, log: logging.ILog, config_file_path: []const u8, state_file_path: []const u8) !void {
    if (try config_state.config.problem(arena, io, config_file_path)) |problem| {
        log.err(try std.fmt.allocPrint(arena, "The config file {s} has an error on line {d}, column {d}: {s}. Every setting is at its default and the file is left as it is.", .{ config_file_path, problem.line, problem.column, problem.reason }));
    }
    const status = try config_state.state.status(arena, io, state_file_path);
    switch (status) {
        .present => {},
        .missing => log.info(try std.fmt.allocPrint(arena, "The state file {s} does not exist yet, so the app starts with an empty state.", .{state_file_path})),
        .unreadable => |problem| log.err(try std.fmt.allocPrint(arena, "The state file {s} could not be read ({s}), so the app starts with an empty state. The first write keeps the file's bytes beside it as {s}.unreadable-<id>.", .{ state_file_path, problem, state_file_path })),
    }
}

//
// The main thread: makes each piece of its state, starts the app's file log, calls the app's on_create, reports that it has started, then reads its messages,
// waiting no longer than until the next timer is due, and runs the timers that are due, until it has done everything a stop requires. Then
// it releases its state.
//
fn mainThread(given: MainStart) void {
    var console_log: logging.ConsoleLog = .{};
    var main_start = given;
    // The main thread's own allocator, which everything on its thread is allocated with.
    var thread_allocator: ThreadAllocator = .init;
    defer thread_allocator.deinit();
    const allocator = thread_allocator.allocator();
    const queue = main_start.queue;
    const app = main_start.app;
    var threaded = ownIo(allocator);
    defer threaded.deinit();
    const io = threaded.io();
    // The main thread's arena: what is allocated here lives as long as the thread and is freed when it ends. It holds the start
    // message, its parsed values and the configuration strings the app points at.
    var main_thread_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer main_thread_arena_state.deinit();
    const main_thread_arena = main_thread_arena_state.allocator();
    const start_message = queue.take(io, main_thread_arena, .none) orelse {
        @panic("the main thread's queue closed before it was sent its start");
    };
    var start_parsed = std.json.parseFromSlice(StartMessage, main_thread_arena, start_message.text, .{}) catch |err| {
        std.debug.panic("the main thread could not read its start message ({s}): {s}", .{ @errorName(err), start_message.text });
    };
    defer start_parsed.deinit();
    const start_data = start_parsed.value;
    var config = main_start.config;
    config.app_url_prefix = (main_thread_arena.dupeZ(u8, start_data.appUrlPrefix) catch @panic("out of memory starting the main thread")).ptr;
    config.data_dir = (main_thread_arena.dupeZ(u8, start_data.dataDir) catch @panic("out of memory starting the main thread")).ptr;
    config.remote_control = if (start_data.remoteControl) |address| (main_thread_arena.dupeZ(u8, address) catch @panic("out of memory starting the main thread")).ptr else null;
    // The native app's argument strings were valid only while it created the core, so the main thread keeps the start message's copies
    // (given to the app's on_create) and its configuration points at none.
    config.arg_count = 0;
    config.args = null;
    var environment: ?std.process.Environ.Map = if (start_data.environment) |value| worker_lib.environmentFromJson(allocator, value) catch |err| {
        std.debug.panic("the main thread could not read its environment: {s}", .{@errorName(err)});
    } else null;
    defer if (environment) |*map| map.deinit();
    utils.process_env.setEnvironMap(if (environment) |*map| map else null);
    defer utils.process_env.setEnvironMap(null);
    const frontend: Frontend = .{
        .native = main_start.native,
    };
    // The main thread's own timers.
    var timer_list = TimerList.init();
    const timers = timer_list.interface();
    var dropped: dropped_files.DroppedFiles = .empty;
    defer dropped.deinit(allocator);
    var later_replies: LaterReplies = .empty;
    defer later_replies.deinit(allocator);
    var tests = TestCommands.init(frontend);
    defer tests.deinit(allocator);
    var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};
    const session_id = uuid_generator.generate(allocator, io) catch |err| {
        reportStartFailure(&main_start, io, err);
        return;
    };
    defer allocator.free(session_id);
    var stopping = false;
    var pool: worker_pool.WorkerPool = undefined;
    // The app's file log, the main thread's log for the whole run, or null for an app without one.
    var file_log: ?*logging.file_log.FileLog = null;
    if (app.name) |name| {
        file_log = startFileLog(allocator, name, app.title orelse name, app.version, std.mem.span(config.data_dir), io) catch |err| {
            reportStartFailure(&main_start, io, err);
            return;
        };
    }
    var main_services: MainServices = .{
        .pool = &pool,
        .queue = queue,
        .frontend = frontend,
        .config = &config,
        .log = if (file_log) |logger| logger.ilog() else console_log.ilog(),
        .console_log = if (file_log) |logger| &logger.console_log else &console_log,
        .log_configured = false,
        .menu_targets = app.menu_targets,
        .standard_menu_items = app.standard_menu_items,
        .config_path = null,
        .state_path = null,
        .arguments = start_data.arguments,
        .failure = null,
    };
    main_services.console_log.on_log = app.on_log;
    if (app.name) |name| {
        const app_names: config_state.platform.AppNames = .{ .name = name, .title = app.title orelse name };
        main_services.config_path = config_path.appConfigPath(main_thread_arena, app_names, std.mem.span(config.data_dir)) catch |err| {
            if (file_log) |logger| {
                logger.stop(allocator, io);
            }
            reportStartFailure(&main_start, io, err);
            return;
        };
        main_services.state_path = state_path.appStatePath(main_thread_arena, app_names, std.mem.span(config.data_dir)) catch |err| {
            if (file_log) |logger| {
                logger.stop(allocator, io);
            }
            reportStartFailure(&main_start, io, err);
            return;
        };
        logFileProblems(main_thread_arena, io, main_services.log, main_services.config_path.?, main_services.state_path.?) catch |err| {
            if (file_log) |logger| {
                logger.stop(allocator, io);
            }
            reportStartFailure(&main_start, io, err);
            return;
        };
    }
    const services = main_services.interface();
    var native_calls: NativeCalls = .{
        .config = &config,
        .frontend = frontend,
        .tests = &tests,
        .stopping = &stopping,
    };
    var child_tasks_max = app.child_tasks_max.desktop;
    if (config.is_mobile) {
        child_tasks_max = app.child_tasks_max.mobile;
    }
    pool = worker_pool.WorkerPool.init(queue, .{
        .max_workers = @max(config.worker_threads, 1),
        .tasks = app.tasks,
        .on_worker_end = app.on_worker_end,
        .worker_options = .{
            .workerId = 0,
            .sessionId = session_id,
            .maxConcurrentChildTasks = child_tasks_max,
            .hasNativeCall = config.has_native_call,
            .hasOsVersion = config.has_os_version,
            .dataDir = std.mem.span(config.data_dir),
            .configPath = main_services.config_path orelse "",
            .statePath = main_services.state_path orelse "",
        },
        .sink = .{
            .user_data = &main_services,
            .emit = MainServices.emit,
        },
        .observe = app.on_task_end != null or app.on_task_event != null,
        .native_request = .{
            .user_data = &native_calls,
            .handle = NativeCalls.handle,
        },
        .keep_alive = .{
            .user_data = &main_services,
            .set = MainServices.setKeepAlive,
        },
    });
    // The run's theme, set inside the start block before on_create and read only once the block has succeeded.
    var theme_state: theme_lib.ThemeState = undefined;
    const start_failure: ?anyerror = failed: {
        const taken_theme = theme_lib.takeArgument(main_thread_arena, start_data.arguments) catch |err| {
            break :failed err;
        };
        const system_theme: theme_lib.Theme = switch (config.system_theme) {
            @intFromEnum(types.Theme.light) => .light,
            @intFromEnum(types.Theme.dark) => .dark,
            else => break :failed error.UnknownSystemTheme,
        };
        // An option on the command line sets the run's setting first, then the environment variable, then the config file. The
        // variable is read through environment_variable, which falls back to the process's own environment: a native app gives
        // the main thread none, so a window started with no theme option (only ZIGGY_THEME, which it inherits) took the setting
        // system and read the system theme, waiting 25 seconds on a bus whose portal never starts.
        const environment_text = environment_variable.get(main_thread_arena, theme_lib.environment_variable) catch |err| {
            break :failed err;
        };
        const environment_setting = theme_lib.environmentSetting(environment_text) catch |err| {
            break :failed err;
        };
        const given_setting: ?theme_lib.Setting = taken_theme.setting orelse environment_setting;
        var setting: theme_lib.Setting = given_setting orelse .system;
        if (main_services.config_path) |theme_config_path| {
            const stored = config_state.config.get(?[]const u8, main_thread_arena, io, theme_config_path, "theme") catch |err| blk: {
                main_services.log.err(std.fmt.allocPrint(main_thread_arena, "The config file's theme could not be read ({s}), so the theme setting is system.", .{@errorName(err)}) catch @panic("out of memory logging the theme"));
                break :blk null;
            };
            if (stored) |value| {
                if (theme_lib.parseSetting(value)) |parsed| {
                    if (given_setting == null) {
                        setting = parsed;
                    }
                } else |_| {
                    main_services.log.err(std.fmt.allocPrint(main_thread_arena, "The config file's theme \"{s}\" is not light, dark or system, so the theme setting is system.", .{value}) catch @panic("out of memory logging the theme"));
                }
            }
        }
        theme_state = .{
            .setting = setting,
            .system = system_theme,
        };
        if (config.remote_control != null) {
            tests.connection = remote_control.RemoteControl.start(allocator, io, config, frontend.native, queue) catch |err| {
                break :failed err;
            };
        }
        if (app.on_create) |on_create| {
            on_create(services, timers, io, allocator, taken_theme.remaining) catch |err| {
                break :failed err;
            };
        }
        break :failed null;
    };
    if (start_failure) |err| {
        tests.stop(io, allocator, queue);
        pool.shutdown(io, allocator, timers, services.log, null);
        if (file_log) |logger| {
            logger.stop(allocator, io);
        }
        reportStartFailure(&main_start, io, err);
        return;
    }
    main_start.started.post(io, 0, "{}") catch @panic("out of memory reporting that the main thread has started");
    var next_request_task: u64 = 0;
    var stopped = false;
    while (!stopped) {
        const taken = queue.take(io, allocator, timer_list.nextTimeout());
        if (taken) |message| {
            defer allocator.free(message.text);
            switch (message.from) {
                from_frontend => {
                    if (!stopping) {
                        handleFrontendMessage(allocator, frontend, app, &theme_state, app.backgrounds, main_services.config_path, main_services.state_path, services, &main_services.failure, timers, io, queue, &later_replies, &pool, &dropped, &tests, &next_request_task, message.text);
                    }
                },
                from_core => {
                    var message_arena_state = std.heap.ArenaAllocator.init(allocator);
                    defer message_arena_state.deinit();
                    const message_arena = message_arena_state.allocator();
                    var parsed_result = std.json.parseFromSlice(std.json.Value, message_arena, message.text, .{}) catch {
                        std.debug.panic("the core sent the main thread a message that is not JSON: {s}", .{message.text});
                    };
                    defer parsed_result.deinit();
                    const parsed = parsed_result.value;
                    const message_type = json.getString(parsed, "type") orelse "";
                    if (std.mem.eql(u8, message_type, "stop")) {
                        stopping = true;
                        if (app.on_destroy) |on_destroy| {
                            on_destroy(services, timers, io, allocator, .before_tasks_stop);
                        }
                        timer_list.clearAll();
                        pool.shutdown(io, allocator, timers, services.log, .{
                            .user_data = null,
                            .handle = refuseWhileStopping,
                        });
                        later_replies.reportWithoutResponse(io, allocator, frontend);
                        tests.refuseWhileStopping(io, allocator);
                        tests.stop(io, allocator, queue);
                        if (app.on_destroy) |on_destroy| {
                            on_destroy(services, timers, io, allocator, .after_tasks_stopped);
                        }
                        // Stopped once every task has ended and the app has made its last call, so every line is written before the
                        // footer.
                        if (file_log) |logger| {
                            logger.stop(allocator, io);
                        }
                        // The last message the native app is sent, which ends its wait for the stop.
                        frontend.native.call(io, message_arena, .stopped, null) catch @panic("out of memory stopping the main thread");
                        stopped = true;
                    } else if (std.mem.eql(u8, message_type, "files-dropped")) {
                        const files = parsed.object.get("files") orelse .null;
                        dropped.record(allocator, std.json.Stringify.valueAlloc(message_arena, files, .{ .emit_null_optional_fields = false }) catch @panic("out of memory recording a drop")) catch |err| {
                            frontend.reportError(io, message_arena, null, @errorName(err));
                        };
                    } else if (std.mem.eql(u8, message_type, "add-task")) {
                        addTaskLater(io, allocator, message_arena, services.log, frontend, &pool, parsed);
                    } else if (std.mem.eql(u8, message_type, "cancel-tasks")) {
                        pool.cancelSource(io, allocator, services.log, json.getString(parsed, "source") orelse "");
                    } else if (std.mem.eql(u8, message_type, "later-reply")) {
                        later_replies.deliver(io, allocator, message_arena, frontend, parsed);
                    } else if (std.mem.eql(u8, message_type, "ui-query")) {
                        const reply_to = message.reply_to orelse {
                            @panic("ui-query was sent with nowhere to reply");
                        };
                        const reply = runUiQuery(allocator, message_arena, app.ui_query, services, timers, io, config.test_mode) catch |err| std.json.Stringify.valueAlloc(message_arena, .{
                            .@"error" = @errorName(err),
                        }, .{ .emit_null_optional_fields = false }) catch @panic("out of memory replying to ui-query");
                        reply_to.post(io, 0, reply) catch @panic("out of memory replying to ui-query");
                    } else if (std.mem.eql(u8, message_type, "theme")) {
                        const reply_to = message.reply_to orelse {
                            @panic("theme was sent with nowhere to reply");
                        };
                        const current_theme = theme_state.theme();
                        const background = theme_lib.backgroundText(message_arena, app.backgrounds, current_theme) catch @panic("out of memory replying to theme");
                        const reply = native_message.encode(message_arena, .{
                            .theme = .{
                                .setting = @tagName(theme_state.setting),
                                .theme = @tagName(current_theme),
                                .background = background,
                            },
                        }, null) catch @panic("out of memory replying to theme");
                        reply_to.post(io, 0, reply) catch @panic("out of memory replying to theme");
                    }
                    else {
                        std.debug.panic("the core sent the main thread a message of an unknown type: {s}", .{message.text});
                    }
                },
                remote_control.from_remote_control => {
                    tests.handleMessage(io, allocator, timers, &dropped, message);
                },
                else => {
                    if (!pool.receive(io, allocator, timers, services.log, message)) {
                        std.debug.panic("the main thread was sent a message by nobody it knows ({d}): {s}", .{ message.from, message.text });
                    }
                },
            }
        }
        if (!stopping) {
            timer_list.runDue(io, allocator, &services);
            tellApp(&pool, app, services, timers, io, allocator);
        }
    }
}

//
// Handles a message that reaches the main thread while the worker pool stops, which no worker sent: a command from the remote control
// connection is refused with ShuttingDown, so the connection stops waiting, and anything else is dropped.
//
fn refuseWhileStopping(user_data: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, message: QueueMessage) void {
    _ = user_data;
    _ = allocator;
    TestCommands.refuse(io, message);
}

//
// Calls the app's function for the query of the frontend's address and returns the reply to ui-query: `{"text": ...}`.
//
fn runUiQuery(allocator: std.mem.Allocator, arena: std.mem.Allocator, ui_query: ?UiQuery, services: services_lib.HandlerServices, timers: timers_lib.Timers, io: std.Io, test_mode: bool) ![]u8 {
    const query = ui_query orelse {
        return try std.json.Stringify.valueAlloc(arena, .{
            .text = "",
        }, .{ .emit_null_optional_fields = false });
    };
    // The reply is built in the message's arena; the app's function is given the main thread's allocator and frees what it
    // allocates.
    const text = try query(services, timers, io, allocator, test_mode);
    defer allocator.free(text);
    return try std.json.Stringify.valueAlloc(arena, .{
        .text = text,
    }, .{ .emit_null_optional_fields = false });
}

//
// Handles one message from the frontend or the native app: the one entry point for both kinds of message. It parses the envelope and
// passes it on by its kind, "app" to runAppMessage and "system" to runSystemMessage, and does nothing else. A message that is not a
// JSON object, or has no kind or any other kind, is refused as InvalidMessage, reported as a core-error system event.
//
fn handleFrontendMessage(allocator: std.mem.Allocator, frontend: Frontend, app: RegisteredApp, theme_state: *theme_lib.ThemeState, backgrounds: theme_lib.Backgrounds, config_file_path: ?[]const u8, state_file_path: ?[]const u8, services: services_lib.HandlerServices, handler_failure: *?[]const u8, timers: timers_lib.Timers, io: std.Io, queue: *MessageQueue, later_replies: *LaterReplies, pool: *worker_pool.WorkerPool, dropped: *dropped_files.DroppedFiles, tests: *TestCommands, next_request_task: *u64, text: []const u8) void {
    // This message's parsed data and whatever its handler allocates live here, and are freed when the message has been handled.
    var message_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer message_arena_state.deinit();
    const message_arena = message_arena_state.allocator();
    var parsed_result = std.json.parseFromSlice(std.json.Value, message_arena, text, .{}) catch {
        frontend.reportError(io, message_arena, null, "InvalidMessage");
        return;
    };
    defer parsed_result.deinit();
    const parsed = parsed_result.value;
    if (parsed != .object) {
        frontend.reportError(io, message_arena, null, "InvalidMessage");
        return;
    }
    const kind = parsed.object.get("kind") orelse .null;
    if (kind == .string and std.mem.eql(u8, kind.string, "app")) {
        runAppMessage(allocator, message_arena, frontend, app, services, handler_failure, timers, io, queue, later_replies, pool, next_request_task, parsed);
        return;
    }
    if (kind == .string and std.mem.eql(u8, kind.string, "system")) {
        runSystemMessage(allocator, message_arena, frontend, app, app.shortcuts, theme_state, backgrounds, config_file_path, state_file_path, services, timers, io, pool, dropped, tests, parsed);
        return;
    }
    frontend.reportError(io, message_arena, null, "InvalidMessage");
}

//
// The name of a message, or null when it has none, an empty one or one that is not a string.
//
fn messageName(parsed: std.json.Value) ?[]const u8 {
    const value = parsed.object.get("name") orelse {
        return null;
    };
    if (value != .string or value.string.len == 0) {
        return null;
    }
    return value.string;
}

//
// The app's handler of a message name, or null when the app has none.
//
fn findMessage(messages: []const handlers_lib.MessageEntry, name: []const u8) ?handlers_lib.MessageEntry {
    for (messages) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return entry;
        }
    }
    return null;
}

//
// Handles an app message: runs the app's handler for its name, with the standard arguments, and sends the response when the message
// carries an id: the response, an error response when the handler failed, or the InvalidMessageData text when the data did not fit the
// handler's payload (the handler then did not run). A failure of a message that has no id is reported as a core-error system event,
// never dropped silently. A message must carry a name, a string that is not empty, or it is refused with MissingMessageName, and a name
// the app has no handler for is UnknownMessageName; neither runs a handler. The allocator is the main thread's, which what outlives the
// message is allocated with, and the arena is freed when the message has been handled.
//
fn runAppMessage(allocator: std.mem.Allocator, arena: std.mem.Allocator, frontend: Frontend, app: RegisteredApp, services: services_lib.HandlerServices, handler_failure: *?[]const u8, timers: timers_lib.Timers, io: std.Io, queue: *MessageQueue, later_replies: *LaterReplies, pool: *worker_pool.WorkerPool, next_request_task: *u64, parsed: std.json.Value) void {
    const request_id: ?std.json.Value = parsed.object.get("id");
    const name = messageName(parsed) orelse {
        frontend.reportError(io, arena, request_id, "MissingMessageName");
        return;
    };
    const entry = findMessage(app.messages, name) orelse {
        frontend.reportError(io, arena, request_id, "UnknownMessageName");
        return;
    };
    const message: Message = .{
        .id = request_id,
        .name = name,
        .data = parsed.object.get("data") orelse .null,
    };
    var reply: ?handlers_lib.ReplyTarget = null;
    if (entry.takes_reply) {
        const serial = later_replies.open(allocator, message) catch |err| {
            frontend.reportError(io, arena, request_id, @errorName(err));
            return;
        };
        reply = .{
            .queue = queue,
            .serial = serial,
        };
    }
    handler_failure.* = null;
    // The handler gets the main thread's allocator, not the message's arena: an arena is never given to the app.
    const outcome = entry.handler(services, timers, io, allocator, message, reply) catch |err| {
        if (reply) |target| {
            later_replies.close(allocator, target.serial);
        }
        frontend.reportHandlerError(io, arena, handler_failure.*, request_id, err);
        handler_failure.* = null;
        return;
    };
    handler_failure.* = null;
    const result = switch (outcome) {
        .result => |returned| returned,
        .invalid_data => |text| {
            if (reply) |target| {
                later_replies.close(allocator, target.serial);
            }
            frontend.reportError(io, arena, request_id, text);
            allocator.free(text);
            return;
        },
    };
    if (reply) |target| {
        if (result != .later) {
            later_replies.close(allocator, target.serial);
        }
    }
    switch (result) {
        .response => |text| {
            defer allocator.free(text);
            const id = request_id orelse {
                return;
            };
            frontend.sendResponse(io, arena, id, text) catch |err| {
                frontend.reportError(io, arena, null, @errorName(err));
            };
        },
        .none => {
            const id = request_id orelse {
                return;
            };
            frontend.sendResponse(io, arena, id, "null") catch |err| {
                frontend.reportError(io, arena, null, @errorName(err));
            };
        },
        .task => |task| {
            const id = request_id orelse {
                allocator.free(task.data);
                frontend.reportHandlerError(io, arena, null, null, error.MessageHasNoId);
                return;
            };
            queueResponseTask(io, allocator, arena, services.log, pool, next_request_task, id, task) catch |err| {
                frontend.reportHandlerError(io, arena, null, id, err);
            };
        },
        .later => {},
    }
}

//
// Queues the task whose result is a message's response, under the source "request". Its result is sent as the message's response when
// it ends, and a task that fails or is cancelled gives an error response. The number of tasks queued so far names it: a message's own
// id cannot, because the frontend numbers its messages from 1 again when it reloads, while a task of the last page can still be running.
//
fn queueResponseTask(io: std.Io, allocator: std.mem.Allocator, arena: std.mem.Allocator, log: logging.ILog, pool: *worker_pool.WorkerPool, next_request_task: *u64, id: std.json.Value, task: handlers_lib.ResponseTask) !void {
    defer allocator.free(task.data);
    const id_json = try std.json.Stringify.valueAlloc(arena, id, .{ .emit_null_optional_fields = false });
    const task_id = try std.fmt.allocPrint(arena, "request-{d}", .{next_request_task.*});
    next_request_task.* += 1;
    try pool.addTask(io, allocator, log, task_id, task.task_type, "request", task.data, .interactive, id_json);
}

//
// What running a system message came to: its response as JSON text, or the InvalidMessageData text of data that did not fit, or no
// system message of that name.
//
const SystemOutcome = union(enum) {
    // The JSON text of the response.
    response: []const u8,
    // How the data did not fit.
    invalid_data: []const u8,
    // There is no system message of the name.
    unknown,
};

//
// Handles a system message: runs Ziggy's function for its name (see system-messages.zig) and sends the response when it carries an id.
// It never reaches the app's handlers. A message with no name is InvalidMessage, and a name Ziggy has no system message of is
// UnknownSystemMessage.
//
fn runSystemMessage(allocator: std.mem.Allocator, arena: std.mem.Allocator, frontend: Frontend, app: RegisteredApp, shortcuts: []const shortcuts_lib.BrowserShortcut, theme_state: *theme_lib.ThemeState, backgrounds: theme_lib.Backgrounds, config_file_path: ?[]const u8, state_file_path: ?[]const u8, services: services_lib.HandlerServices, timers: timers_lib.Timers, io: std.Io, pool: *worker_pool.WorkerPool, dropped: *dropped_files.DroppedFiles, tests: *TestCommands, parsed: std.json.Value) void {
    const request_id: ?std.json.Value = parsed.object.get("id");
    const name = messageName(parsed) orelse {
        frontend.reportError(io, arena, request_id, "InvalidMessage");
        return;
    };
    const data = parsed.object.get("data") orelse .null;
    const outcome = runSystem(allocator, arena, frontend, name, data, theme_state, backgrounds, app.menu_targets, app.actions, app.standard_menu_items, shortcuts, config_file_path, state_file_path, services, timers, io, pool, dropped, tests) catch |err| {
        frontend.reportHandlerError(io, arena, null, request_id, err);
        return;
    };
    switch (outcome) {
        .response => |text| {
            const id = request_id orelse {
                return;
            };
            frontend.sendResponse(io, arena, id, text) catch |err| {
                frontend.reportError(io, arena, null, @errorName(err));
            };
        },
        .invalid_data => |text| frontend.reportError(io, arena, request_id, text),
        .unknown => frontend.reportError(io, arena, request_id, "UnknownSystemMessage"),
    }
}

//
// Runs the system message of the name with its data, giving its function only the piece of the main thread's state it uses.
//
fn runSystem(allocator: std.mem.Allocator, arena: std.mem.Allocator, frontend: Frontend, name: []const u8, data: std.json.Value, theme_state: *theme_lib.ThemeState, backgrounds: theme_lib.Backgrounds, menu_targets: menu_lib.MenuTargets, app_actions: []const action_lib.Action, standard_menu_items: []const menu_lib.StandardMenuItem, shortcuts: []const shortcuts_lib.BrowserShortcut, config_file_path: ?[]const u8, state_file_path: ?[]const u8, services: services_lib.HandlerServices, timers: timers_lib.Timers, io: std.Io, pool: *worker_pool.WorkerPool, dropped: *dropped_files.DroppedFiles, tests: *TestCommands) !SystemOutcome {
    if (std.mem.eql(u8, name, "add-task")) {
        const parsed = try handlers_lib.parsePayload(system_messages.tasks.AddTaskRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.tasks.addTask(pool, io, allocator, services.log, payload));
    }
    if (std.mem.eql(u8, name, "cancel-tasks")) {
        const parsed = try handlers_lib.parsePayload([]const u8, arena, data);
        defer parsed.deinit();
        const source = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, system_messages.tasks.cancelTasks(pool, io, allocator, services.log, source));
    }
    if (std.mem.eql(u8, name, "get-platform")) {
        return try respond(arena, system_messages.platform.getPlatform());
    }
    if (std.mem.eql(u8, name, "menu-action")) {
        const parsed = try handlers_lib.parsePayload(system_messages.menu.MenuActionRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.menu.menuAction(menu_targets, services, timers, io, allocator, arena, payload));
    }
    if (std.mem.eql(u8, name, "run-action")) {
        const parsed = try handlers_lib.parsePayload(system_messages.action.RunActionRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.action.runAction(services, io, allocator, payload));
    }
    if (std.mem.eql(u8, name, "list-actions")) {
        return try respond(arena, try system_messages.action.listActions(app_actions, standard_menu_items, services, arena));
    }
    if (std.mem.eql(u8, name, "list-shortcuts")) {
        return try respond(arena, system_messages.action.list_shortcuts(shortcuts, services));
    }
    if (std.mem.eql(u8, name, "new-window")) {
        const parsed = try handlers_lib.parsePayload(system_messages.window.NewWindowRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.window.new_window(services, io, arena, payload));
    }
    if (std.mem.eql(u8, name, "get-dropped-paths")) {
        return try respond(arena, try system_messages.dropped_files.getDroppedPaths(dropped, arena));
    }
    if (std.mem.eql(u8, name, "log")) {
        const parsed = try handlers_lib.parsePayload(system_messages.log.LogRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.log.log(arena, services.log, payload));
    }
    if (std.mem.eql(u8, name, "test-result")) {
        const parsed = try handlers_lib.parsePayload(system_messages.remote_control.TestResultRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.remote_control.testResult(tests, io, allocator, timers, payload));
    }
    if (std.mem.eql(u8, name, "test-ui-ready")) {
        return try respond(arena, try system_messages.remote_control.testUiReady(tests, io, allocator, timers));
    }
    if (std.mem.eql(u8, name, "frontend-ready")) {
        try frontend.native.call(io, allocator, .frontend_ready, null);
        return try respond(arena, {});
    }
    if (std.mem.eql(u8, name, "splash-fading")) {
        const parsed = try handlers_lib.parsePayload(u32, arena, data);
        defer parsed.deinit();
        const duration = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        try frontend.native.call(io, allocator, .{
            .splash_fading = duration,
        }, null);
        return try respond(arena, {});
    }
    if (std.mem.eql(u8, name, "get-config")) {
        const parsed = try handlers_lib.parsePayload([]const u8, arena, data);
        defer parsed.deinit();
        const path = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        // The theme setting is the run's setting, which --theme may override, rather than only what the config file holds.
        if (std.mem.eql(u8, path, "theme")) {
            return try respond(arena, @tagName(theme_state.setting));
        }
        return try respond(arena, try system_messages.config.getConfig(arena, io, config_file_path, path));
    }
    if (std.mem.eql(u8, name, "get-system-theme")) {
        return try respond(arena, system_messages.theme.getSystemTheme(theme_state.*));
    }
    if (std.mem.eql(u8, name, "set-config")) {
        const parsed = try handlers_lib.parsePayload(system_messages.config.SetValueRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        try system_messages.config.setConfig(arena, io, services.log, config_file_path, payload);
        frontend.deliver(io, try std.json.Stringify.valueAlloc(arena, .{
            .kind = "system",
            .name = "config-changed",
            .data = .{
                .path = payload.path,
                .value = payload.value,
            },
        }, .{ .emit_null_optional_fields = false }));
        if (std.mem.eql(u8, payload.path, "theme")) {
            try applyThemeSetting(arena, frontend, io, theme_state, backgrounds, payload.value, services.log);
        }
        return try respond(arena, null);
    }
    if (std.mem.eql(u8, name, "get-state")) {
        const parsed = try handlers_lib.parsePayload([]const u8, arena, data);
        defer parsed.deinit();
        const path = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.state.getState(arena, io, state_file_path, path));
    }
    if (std.mem.eql(u8, name, "set-state")) {
        const parsed = try handlers_lib.parsePayload(system_messages.state.SetValueRequest, arena, data);
        defer parsed.deinit();
        const payload = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        return try respond(arena, try system_messages.state.setState(arena, io, state_file_path, payload));
    }
    if (std.mem.eql(u8, name, "get-config-problem")) {
        return try respond(arena, try system_messages.config.getConfigProblem(arena, io, config_file_path));
    }
    if (std.mem.eql(u8, name, "system-theme")) {
        const parsed = try handlers_lib.parsePayload([]const u8, arena, data);
        defer parsed.deinit();
        const system_text = switch (parsed) {
            .parsed => |value| value.value,
            .invalid => |text| return .{
                .invalid_data = text,
            },
        };
        const changed = try system_messages.theme.systemTheme(theme_state, system_text);
        if (changed) {
            try sendThemeToNative(arena, frontend, io, theme_state.*, backgrounds);
            // The system's theme changed what the theme setting resolves to, so the page hears it through the config system's
            // config-changed message and reads the new value with getSystemTheme.
            frontend.deliver(io, try std.json.Stringify.valueAlloc(arena, .{
                .kind = "system",
                .name = "config-changed",
                .data = .{
                    .path = "theme",
                    .value = @tagName(theme_state.setting),
                },
            }, .{ .emit_null_optional_fields = false }));
        }
        return try respond(arena, null);
    }
    return .unknown;
}

//
// Applies a value written to the config file's theme key. A string that is not a setting, or a value that is not a string, is logged
// and leaves the setting system.
//
fn applyThemeSetting(arena: std.mem.Allocator, frontend: Frontend, io: std.Io, state: *theme_lib.ThemeState, backgrounds: theme_lib.Backgrounds, value: std.json.Value, log: logging.ILog) !void {
    var setting: theme_lib.Setting = .system;
    if (value == .string) {
        if (theme_lib.parseSetting(value.string)) |parsed| {
            setting = parsed;
        } else |_| {
            log.err(std.fmt.allocPrint(arena, "The config file's theme \"{s}\" is not light, dark or system, so the theme setting is system.", .{value.string}) catch @panic("out of memory logging the theme"));
        }
    } else if (value != .null) {
        log.err(std.fmt.allocPrint(arena, "The config file's theme is not a string, so the theme setting is system.", .{}) catch @panic("out of memory logging the theme"));
    }
    if (state.applySetting(setting)) {
        try sendThemeToNative(arena, frontend, io, state.*, backgrounds);
    }
}

//
// Tells the native app the theme, which sets the web view's colour scheme and background.
//
fn sendThemeToNative(arena: std.mem.Allocator, frontend: Frontend, io: std.Io, state: theme_lib.ThemeState, backgrounds: theme_lib.Backgrounds) !void {
    const current_theme = state.theme();
    const background = try theme_lib.backgroundText(arena, backgrounds, current_theme);
    try frontend.native.call(io, arena, .{
        .theme = .{
            .setting = @tagName(state.setting),
            .theme = @tagName(current_theme),
            .background = background,
        },
    }, null);
}

//
// The outcome of a system message that gave the value as its response.
//
fn respond(arena: std.mem.Allocator, value: anytype) !SystemOutcome {
    if (@TypeOf(value) == void) {
        return .{
            .response = "null",
        };
    }
    return .{
        .response = try std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }),
    };
}
