//
// ziggy.core.App: how an app registers itself with Ziggy's core. The app lists its message handlers by name and its task handlers by
// task type, and App checks every one when the app is built. Each message handler takes one of the forms handlers.zig describes and
// each task handler the form task-runner.zig describes.
//

const std = @import("std");
const logging = @import("log");
const build_options = @import("build_options");
const types = @import("types.zig");
const handlers = @import("handlers.zig");
const task_runner = @import("task-runner.zig");
const worker_lib = @import("worker.zig");
const menu_lib = @import("menu.zig");
const action_lib = @import("action.zig");
const shortcuts_lib = @import("shortcuts.zig");
const ui_files = @import("ui-files.zig");
const services_lib = @import("services.zig");
const timers_lib = @import("timers.zig");
const theme_lib = @import("theme.zig");

const HandlerServices = services_lib.HandlerServices;
const Timers = timers_lib.Timers;

//
// An app as App registered it: what the app adds to the core. An app makes it with App and never writes one itself.
//
pub const RegisteredApp = struct {
    // The app's message handlers by message name, each wrapped by App. Only app messages reach them, never a system message. A
    // handler that fails returns an error, which becomes an error message response (or a core-error event for a message with no
    // id).
    messages: []const handlers.MessageEntry,
    // The app's task types.
    tasks: []const task_runner.TaskHandlerEntry,
    // The desktop menu's entries, which App makes from the app's `.menu` (see menuEntries in menu.zig) and a desktop native app reads
    // through ziggy_menu. None for an app with no menu. See "Menus" in the architecture document.
    menu_entries: []const menu_lib.MenuEntry,
    // What the core does for each menu item a native app posts as menu-action, by the item's name, which App makes from the app's
    // `.menu` (see menuTargets in menu.zig).
    menu_targets: menu_lib.MenuTargets,
    // The app's actions, from its `.actions`, or none for an app that leaves the field out. See action.zig.
    actions: []const action_lib.Action = &.{},
    // The shortcuts of the app's actions that have no menu item, which a desktop native app reads through
    // ziggy_standalone_action_shortcuts (see standaloneActionShortcuts in action.zig). None for an app with none.
    standalone_action_shortcuts: []const action_lib.StandaloneActionShortcut = &.{},
    // Every `.standard` item of the menu (see standardMenuItems in menu.zig), which list-actions lists and runAction checks a standard
    // action's name against.
    standard_menu_items: []const menu_lib.StandardMenuItem = &.{},
    // Every shortcut the inject script runs, which list-shortcuts gives the frontend (see shortcut_list in shortcuts.zig). None for
    // an app with none.
    shortcuts: []const shortcuts_lib.BrowserShortcut = &.{},
    // The files of the app's bundled frontend, embedded in the app's library, for a native app that serves the frontend by
    // calling the core for each file (the MacOS, iOS and Android native apps). Empty for an app whose native app embeds the
    // frontend itself.
    ui_files: []const ui_files.UiFile,
    // Called on the main thread when a task has ended, after the frontend has been told. The values are valid only during the call.
    on_task_end: ?OnTaskEnd = null,
    // Called on the main thread when a task has sent an event, after the frontend has been told. The values are valid only during
    // the call.
    on_task_event: ?OnTaskEvent = null,
    // Called with every line the main thread's log writes, including the lines workers and the frontend send it, before the line is
    // written. The line is valid only during the call.
    on_log: ?*const fn (line: logging.ILogLine) void = null,
    // Gives the query text the native app appends to the address of the frontend, after the question mark, so the frontend's
    // first render already holds what the app tells it at start-up. Null for an app whose frontend needs no query. See `UiQuery`.
    ui_query: ?UiQuery = null,
    // Called on each worker's thread as that thread ends, with the worker's own allocator, so the app can free data it kept in
    // thread-local state before the allocator reports what the thread never freed. Null for an app with none.
    on_worker_end: ?worker_lib.OnWorkerEnd = null,
    // The window background colours for each theme, so the window matches the page before the page draws. White and black by
    // default.
    backgrounds: theme_lib.Backgrounds = .{},
    // Called once on the main thread when it starts, before any message or task can reach the app, so the app can make what its
    // handlers and tasks need, and configure its log (`HandlerServices.configureLog`) from its command line. An error stops the main
    // thread, after it has released what it made, and the core's start fails with that error. Null for an app with nothing to do then.
    // The counterpart of `on_destroy`.
    on_create: ?OnCreate = null,
    // Called twice on the main thread while it stops: with `.before_tasks_stop` while tasks can still be queued, so the app can stop
    // its own threads, and with `.after_tasks_stopped` once every task has ended, so the app can free its own resources. The main
    // thread stops whenever the native app ends the backend, which is not only when the app quits (an Android activity's onDestroy,
    // for one), and in tests. Null for an app with nothing to do then. See `DestroyPhase`.
    on_destroy: ?OnDestroy = null,
    // The app's name, from its app.zon (see `dependency` in Ziggy's build.zig), which names its log files: the main thread
    // writes them from before `on_create` until every task has ended, before `on_destroy`'s `.after_tasks_stopped`. Null for a core built
    // for no app (Ziggy's own tests), which keeps no log files.
    name: ?[]const u8,
    // The app's name as people read it, from its app.zon, which heads its log files. Null for a core built for no app.
    title: ?[]const u8,
    // The app's version, from its app.zon, which its log files' header gives. Null for a core built for no app, or an app.zon
    // that gives none.
    version: ?[]const u8,
    // The limit on child tasks in flight for any one parent task, from its `.child_tasks_max`.
    child_tasks_max: ChildTaskLimits = .{},
};

//
// How many child tasks one parent task may have queued or running at once, for each kind of device. The main thread gives its workers the
// one for the device it runs on.
//
pub const ChildTaskLimits = struct {
    // The limit on Linux, Windows and macOS.
    desktop: u32 = 10,
    // The limit on Android and iOS, lower by default because a mobile has fewer cores and less memory to share with the rest of the app.
    mobile: u32 = 2,
};

//
// The app's function called when the main thread starts (see `RegisteredApp.on_create`), with the standard arguments of a handler
// and the native app's command-line arguments after the program's name, which are empty on a platform with no command line (Android,
// iOS) and valid only during the call.
//
pub const OnCreate = *const fn (services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, arguments: []const []const u8) anyerror!void;

//
// The app's function called while the main thread stops (see `RegisteredApp.on_destroy`), with the standard arguments of a handler
// and the point of the stop.
//
pub const OnDestroy = *const fn (services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, phase: DestroyPhase) void;

//
// The app's function called when a task has ended (see `RegisteredApp.on_task_end`), with the standard arguments of a handler.
//
pub const OnTaskEnd = *const fn (services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, end: types.TaskEnd) void;

//
// The app's function called when a task has sent an event (see `RegisteredApp.on_task_event`), with the standard arguments of a
// handler.
//
pub const OnTaskEvent = *const fn (services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, sent: types.TaskSentEvent) void;

//
// An app's function for the query of the frontend's address. The main thread calls it, with the standard arguments of a handler, when
// the native app calls ziggy_ui_query (the native app calls it once the core exists, before it loads the frontend), with whether the
// test mode switch is on, which the app puts in the query however it likes. It returns the text after the question mark, such as
// `restApiUrl=...&testMode=1`, or an empty string for no query, allocated with the allocator given. Ziggy passes the text through
// unread, so no native app composes a query and Ziggy names none of its parts.
//
pub const UiQuery = *const fn (services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, test_mode: bool) anyerror![]const u8;

//
// The point of the main thread's stop at which the app's `on_destroy` is called.
//
pub const DestroyPhase = enum {
    // First, before the workers stop: tasks can still be queued and the ones running are still running. For stopping the app's own
    // threads, which may still queue tasks.
    before_tasks_stop,
    // Second, after the workers have stopped: every task has ended and no task can be queued. For freeing what the app's own code
    // allocated, now that no task can use it.
    after_tasks_stopped,
};

//
// The fields App takes, with whether each must be given.
//
const AppField = struct {
    // The field's name.
    name: []const u8,
    // Whether an app must give it.
    required: bool,
};

//
// Every field of the struct given to App.
//
const app_fields = [_]AppField{
    .{
        .name = "messages",
        .required = true,
    },
    .{
        .name = "tasks",
        .required = true,
    },
    .{
        .name = "menu",
        .required = true,
    },
    .{
        .name = "ui_files",
        .required = true,
    },
    .{
        .name = "on_task_end",
        .required = false,
    },
    .{
        .name = "child_tasks_max",
        .required = false,
    },
    .{
        .name = "on_create",
        .required = false,
    },
    .{
        .name = "on_destroy",
        .required = false,
    },
    .{
        .name = "on_task_event",
        .required = false,
    },
    .{
        .name = "on_log",
        .required = false,
    },
    .{
        .name = "ui_query",
        .required = false,
    },
    .{
        .name = "on_worker_end",
        .required = false,
    },
    .{
        .name = "actions",
        .required = false,
    },
    .{
        .name = "backgrounds",
        .required = false,
    },
};

//
// Registers an app with Ziggy's core. `definition` is a struct literal:
//
//   .messages         each field a message name and the handler for it (see MessageEntry in handlers.zig)
//   .tasks            each field a task type and its task handler (see TaskHandler in task-runner.zig), or `.{ .handler = ..., .kind =
//                     .keep_alive }` for a task type the app is kept running for
//   .menu             the desktop menu, a []const ziggy.menu.Menu (see menu.zig), checked when the app is built
//   .actions          optional: the app's actions, a []const ziggy.action.Action (see action.zig), checked when the app is built
//   .ui_files         the files of the app's bundled frontend
//   .backgrounds      optional: the window background colours for each theme (see theme.Backgrounds)
//   .on_task_end, .on_task_event, .on_log, .on_create, .on_destroy, .ui_query, .on_worker_end   optional, as RegisteredApp
//                     describes them
//
// Every field and every handler is checked when the app is built: a field App does not know, a missing one or a handler of the wrong
// type fails the build with a message that names it. Ziggy's build exports the C interface and the Android entry points for the
// `app` declaration of the app's backend source file, so the app declares `pub const app = ziggy.core.App(.{ ... });` and nothing
// else.
//
pub fn App(comptime definition: anytype) RegisteredApp {
    const Definition = @TypeOf(definition);

    //
    // The app's actions: its `.actions`, or none when it leaves the field out.
    //
    const actions: []const action_lib.Action = comptime if (@hasField(Definition, "actions")) definition.actions else &.{};
    comptime {
        if (@typeInfo(Definition) != .@"struct") {
            @compileError("ziggy.core.App takes a struct literal such as .{ .messages = .{ ... }, .tasks = .{ ... }, ... }");
        }
        for (@typeInfo(Definition).@"struct".fields) |field| {
            if (!isAppField(field.name)) {
                @compileError("ziggy.core.App: there is no field \"" ++ field.name ++ "\". The fields are messages, tasks, menu, actions, backgrounds, child_tasks_max, ui_files, on_task_end, on_task_event, on_log, on_create, on_destroy, ui_query, on_worker_end.");
            }
        }
        for (app_fields) |field| {
            if (field.required and !@hasField(Definition, field.name)) {
                @compileError("ziggy.core.App: the field \"" ++ field.name ++ "\" is missing.");
            }
        }
        action_lib.rejectInvalidActions(actions);
        menu_lib.rejectInvalidMenu(definition.menu, actions);
    }
    return .{
        .messages = comptime messageTable(definition.messages),
        .tasks = comptime taskTable(definition.tasks),
        .menu_entries = comptime menu_lib.menuEntries(definition.menu, actions),
        .menu_targets = comptime menu_lib.menuTargets(definition.menu, actions),
        .actions = actions,
        .standalone_action_shortcuts = comptime action_lib.standaloneActionShortcuts(definition.menu, actions),
        .standard_menu_items = comptime menu_lib.standardMenuItems(definition.menu),
        .shortcuts = comptime shortcuts_lib.shortcut_list(definition.menu, actions),
        .ui_files = definition.ui_files,
        .on_task_end = if (@hasField(Definition, "on_task_end")) definition.on_task_end else null,
        .on_task_event = if (@hasField(Definition, "on_task_event")) definition.on_task_event else null,
        .on_log = if (@hasField(Definition, "on_log")) definition.on_log else null,
        .on_create = if (@hasField(Definition, "on_create")) definition.on_create else null,
        .on_destroy = if (@hasField(Definition, "on_destroy")) definition.on_destroy else null,
        .ui_query = if (@hasField(Definition, "ui_query")) definition.ui_query else null,
        .on_worker_end = if (@hasField(Definition, "on_worker_end")) definition.on_worker_end else null,
        .backgrounds = if (@hasField(Definition, "backgrounds")) theme_lib.Backgrounds{
            .light = definition.backgrounds.light,
            .dark = definition.backgrounds.dark,
        } else .{},
        .name = build_options.app_name,
        .title = build_options.app_title,
        .version = build_options.app_version,
        .child_tasks_max = comptime childTaskLimits(definition),
    };
}

//
// Returns the child task limits the app declares, or the defaults when it leaves the field out. A limit of zero fails the compile, because
// a task that waits on its child tasks would then wait forever.
//
fn childTaskLimits(comptime definition: anytype) ChildTaskLimits {
    if (!@hasField(@TypeOf(definition), "child_tasks_max")) {
        return .{};
    }
    const limits: ChildTaskLimits = .{
        .desktop = definition.child_tasks_max.desktop,
        .mobile = definition.child_tasks_max.mobile,
    };
    if (limits.desktop == 0 or limits.mobile == 0) {
        @compileError("ziggy.core.App: .child_tasks_max gives a limit of 0, which must be at least 1.");
    }
    return limits;
}

//
// Whether App has a field of this name.
//
fn isAppField(comptime name: []const u8) bool {
    for (app_fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return true;
        }
    }
    return false;
}

//
// Makes the list of the app's message handlers, each wrapped, from the fields of `.messages`.
//
fn messageTable(comptime messages: anytype) []const handlers.MessageEntry {
    const Messages = @TypeOf(messages);
    if (@typeInfo(Messages) != .@"struct") {
        @compileError("ziggy.core.App: .messages must be a struct literal whose fields are message names and their handlers, such as .{ .@\"hello-world\" = helloWorldHandler }.");
    }
    const fields = @typeInfo(Messages).@"struct".fields;
    var entries: [fields.len]handlers.MessageEntry = undefined;
    for (fields, 0..) |field, index| {
        entries[index] = .{
            .name = field.name,
            .handler = @field(messages, field.name),
            .takes_reply = true,
        };
    }
    const final_entries = entries;
    return &final_entries;
}

//
// Makes the list of the app's task types from the fields of `.tasks`.
//
pub fn taskTable(comptime tasks: anytype) []const task_runner.TaskHandlerEntry {
    const Tasks = @TypeOf(tasks);
    if (@typeInfo(Tasks) != .@"struct") {
        @compileError("ziggy.core.App: .tasks must be a struct literal whose fields are task types and their handlers, such as .{ .@\"hello-world-task\" = helloWorldTask }.");
    }
    const fields = @typeInfo(Tasks).@"struct".fields;
    var entries: [fields.len]task_runner.TaskHandlerEntry = undefined;
    for (fields, 0..) |field, index| {
        entries[index] = taskEntry("the task type \"" ++ field.name ++ "\"", field.name, @field(tasks, field.name));
    }
    const final_entries = entries;
    return &final_entries;
}

//
// The entry of a task type: `task` is a task handler, or `.{ .handler = ..., .kind = ... }` for a task type of another kind than
// normal.
//
pub fn taskEntry(comptime label: []const u8, name: []const u8, comptime task: anytype) task_runner.TaskHandlerEntry {
    _ = label;
    const Task = @TypeOf(task);
    if (@typeInfo(Task) == .@"struct" and @hasField(Task, "handler") and @hasField(Task, "kind") and @typeInfo(Task).@"struct".fields.len == 2) {
        return .{
            .name = name,
            .handler = task.handler,
            .kind = task.kind,
        };
    }
    return .{
        .name = name,
        .handler = task,
    };
}
