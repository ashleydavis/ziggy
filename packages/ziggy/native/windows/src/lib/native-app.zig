//
// Ziggy's Windows native app. It creates the window, hosts WebView2, injects window.ziggy, loads the app's bundled
// frontend, calls the core through the C interface and moves messages between the frontend and the core.
//
// Only the UI thread touches the native app's state. The core posts its messages for the native app to the native app's queue and
// wakes the UI thread with a window message, and the UI thread takes them (see native-message.zig in the core): it passes each message
// for the frontend to the web view and does each call, giving the core the result of each call that has one.
//
// WebView2 is used through its native COM interface, with the declarations translated from the SDK's own WebView2.h.
// The WebView2 loader is linked into the executable from the SDK's static library, so no DLL is needed beside it.
//

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const geometry_lib = @import("geometry.zig");
const accelerator_lib = @import("accelerator.zig");
const press_key_events = @import("press-key-events.zig");
const actions_lib = @import("actions.zig");
const menu_lib = @import("menu.zig");
const pickers_lib = @import("pickers.zig");
const native_message = @import("native-message");
const no_gpu_argument = @import("no-gpu-argument");
const remote_control_arguments = @import("remote-control-arguments");
const system_theme = @import("system-theme.zig");
const splash = @import("splash");
const splash_windows = @import("splash-windows.zig");
const splash_fade = @import("splash-fade");

//
// The URL prefix the bundled frontend is served under, with a trailing slash. The host name is under .invalid, which can
// never be looked up, so a request to it can only ever be served by the native app. It is what the core allows the web view to navigate to.
const app_url_prefix = "https://ziggy-app.invalid/";

//
// What an app tells the native app about itself.
//
pub const AppConfig = struct {
    // The application id, which also names the app's private data directory.
    app_id: [:0]const u8,
    // The window title.
    title: [:0]const u8,
    // The window's width when the command line does not give one.
    default_width: c_int,
    // The window's height when the command line does not give one.
    default_height: c_int,
    // The number of the icon resource in the executable (the `1 ICON` of a resource script) the window shows, or null when the app has none.
    icon_resource: ?u16,
};

//
// The window message the core's wake posts to the UI thread when the core has posted messages for the native app.
//
const WM_ZIGGY_NATIVE: c.UINT = c.WM_APP + 1;
// The timer that steps the fade of the splash colour on the menu bar.
const menu_cover_timer: c.UINT_PTR = 1;

//
// The name of the window class the native app registers.
//
const window_class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZiggyNativeAppWindow");
// The class of the child window that shows the splash picture over the web view.
const splash_picture_class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZiggySplashPicture");
// The class of the window that covers the menu bar while the splash shows.
const menu_cover_class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZiggyMenuCover");

//
// The window style: a normal top level window with a title bar, borders and the sizing and minimize and maximize buttons. It
// clips its children, so erasing its background never paints over the splash picture or the web view: without it a recording
// showed one frame of the window's background over the whole splash while the splash held.
//
const window_style: c.DWORD = c.WS_OVERLAPPEDWINDOW | c.WS_CLIPCHILDREN;

//
// Implements the parts of IUnknown that every handler object shares. A handler lives inside the NativeApp, which outlives
// every call WebView2 can make to it, so it counts no references and reports it always has one.
//
fn ComHandler(comptime Interface: type, comptime interface_id: c.IID) type {
    return struct {
        // The COM object WebView2 is given: a pointer to its table of functions.
        interface: Interface,
        // The native app the handler works for.
        native_app: *NativeApp,

        //
        // COM calls this to check whether the object has an interface: it has IUnknown and the handler interface.
        //
        fn queryInterface(this: [*c]Interface, requested: [*c]const c.IID, result: [*c]?*anyopaque) callconv(.c) c.HRESULT {
            if (result == null) {
                return c.E_POINTER;
            }
            result.* = null;
            if (requested == null) {
                return c.E_POINTER;
            }
            if (guidEquals(requested, &c.IID_IUnknown) or guidEquals(requested, &interface_id)) {
                result.* = this;
                return c.S_OK;
            }
            return c.E_NOINTERFACE;
        }

        //
        // COM adds a reference. The object lives in the native app, which outlasts the web view, so it is not counted.
        //
        fn addRef(this: [*c]Interface) callconv(.c) c.ULONG {
            _ = this;
            return 1;
        }

        //
        // COM drops a reference. The object lives in the native app, which outlasts the web view, so it is not counted.
        //
        fn release(this: [*c]Interface) callconv(.c) c.ULONG {
            _ = this;
            return 1;
        }

        //
        // Gives the handler that holds a COM object WebView2 calls back with.
        //
        fn fromInterface(this: [*c]Interface) *@This() {
            return @fieldParentPtr("interface", @as(*Interface, @ptrCast(this)));
        }
    };
}

//
// The handler object for the Environment callback, which WebView2 calls on the UI thread.
//
const EnvironmentHandler = ComHandler(c.ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, c.IID_ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler);
//
// The handler object for the Controller callback, which WebView2 calls on the UI thread.
//
const ControllerHandler = ComHandler(c.ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, c.IID_ICoreWebView2CreateCoreWebView2ControllerCompletedHandler);
//
// The handler object for the WebMessage callback, which WebView2 calls on the UI thread.
//
const WebMessageHandler = ComHandler(c.ICoreWebView2WebMessageReceivedEventHandler, c.IID_ICoreWebView2WebMessageReceivedEventHandler);
//
// The handler object for the Navigation callback, which WebView2 calls on the UI thread.
//
const NavigationHandler = ComHandler(c.ICoreWebView2NavigationStartingEventHandler, c.IID_ICoreWebView2NavigationStartingEventHandler);
//
// The handler object for the NewWindow callback, which WebView2 calls on the UI thread.
//
const NewWindowHandler = ComHandler(c.ICoreWebView2NewWindowRequestedEventHandler, c.IID_ICoreWebView2NewWindowRequestedEventHandler);
//
// The handler object for the WebResourceRequested callback, which WebView2 calls on the UI thread for each request to the bundled
// frontend.
//
const ResourceHandler = ComHandler(c.ICoreWebView2WebResourceRequestedEventHandler, c.IID_ICoreWebView2WebResourceRequestedEventHandler);
//
// The handler object for the ScriptAdded callback, which WebView2 calls on the UI thread.
//
const ScriptAddedHandler = ComHandler(c.ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler, c.IID_ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler);
//
// The handler object for the ScriptExecuted callback, which WebView2 calls on the UI thread.
//
const ScriptExecutedHandler = ComHandler(c.ICoreWebView2ExecuteScriptCompletedHandler, c.IID_ICoreWebView2ExecuteScriptCompletedHandler);
//
// The handler object for the DevToolsCall callback, which WebView2 calls on the UI thread when a DevTools protocol call ends.
//
const DevToolsCallHandler = ComHandler(c.ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, c.IID_ICoreWebView2CallDevToolsProtocolMethodCompletedHandler);
//
// The handler object for the AcceleratorKey callback, which WebView2 calls on the UI thread before a key press reaches the
// frontend.
//
const AcceleratorHandler = ComHandler(c.ICoreWebView2AcceleratorKeyPressedEventHandler, c.IID_ICoreWebView2AcceleratorKeyPressedEventHandler);
//
// The handler object for the CapturePreview callback, which WebView2 calls on the UI thread when a capture of the window ends.
//
const CapturePreviewHandler = ComHandler(c.ICoreWebView2CapturePreviewCompletedHandler, c.IID_ICoreWebView2CapturePreviewCompletedHandler);
//
// The handler object for the NavigationCompleted callback, which WebView2 calls on the UI thread when a page has loaded.
//
const NavigationCompletedHandler = ComHandler(c.ICoreWebView2NavigationCompletedEventHandler, c.IID_ICoreWebView2NavigationCompletedEventHandler);

//
// The first command id given to a menu item. An item's id is this plus its place in the native app's list of menu actions.
//
const first_command_id: usize = 1000;

//
// The ziggy.h modifier bits are the ones accelerator.zig uses.
//
comptime {
    std.debug.assert(c.ZIGGY_MOD_CTRL == accelerator_lib.modifier_control);
    std.debug.assert(c.ZIGGY_MOD_SHIFT == accelerator_lib.modifier_shift);
    std.debug.assert(c.ZIGGY_MOD_ALT == accelerator_lib.modifier_alt);
    std.debug.assert(c.ZIGGY_MOD_META == accelerator_lib.modifier_windows);
    std.debug.assert(c.ZIGGY_PICK_OPEN_FILES == @intFromEnum(pickers_lib.PickKind.open_files));
    std.debug.assert(c.ZIGGY_PICK_SAVE_FILE == @intFromEnum(pickers_lib.PickKind.save_file));
    std.debug.assert(c.ZIGGY_PICK_FOLDER == @intFromEnum(pickers_lib.PickKind.folder));
    std.debug.assert(c.FOS_ALLOWMULTISELECT == pickers_lib.option_allow_multiselect);
    std.debug.assert(c.FOS_PICKFOLDERS == pickers_lib.option_pick_folders);
    std.debug.assert(c.FOS_FORCEFILESYSTEM == pickers_lib.option_force_file_system);
    std.debug.assert(c.FOS_PATHMUSTEXIST == pickers_lib.option_path_must_exist);
    std.debug.assert(c.FOS_FILEMUSTEXIST == pickers_lib.option_file_must_exist);
    std.debug.assert(c.FOS_OVERWRITEPROMPT == pickers_lib.option_overwrite_prompt);
}

//
// One menu item that does something: what it does and the shortcut that does it.
//
const MenuAction = struct {
    // The action name from the menu. Owned.
    action: []u8,
    // The keyboard shortcut, or null for none.
    binding: ?accelerator_lib.Binding,
};

//
// A file dialog the core requested that is queued until the one showing closes.
//
const QueuedPick = struct {
    // The number the result of the core's call is sent with.
    reply: u64,
    // Which dialog to show.
    pick_kind: pickers_lib.PickKind,
    // The dialog's title as UTF-16. Owned.
    title: [:0]u16,
    // The suggested file name as UTF-16, or null for none. Owned.
    initial_name: ?[:0]u16,
};

//
// Everything one running native app owns. It lives on the stack of run and every callback is given its address. Only the UI thread
// touches it.
//
const NativeApp = struct {
    // The configuration the app passed in.
    app_config: AppConfig,
    // The command line, the program's name first, for the geometry option and the app.
    args: []const [:0]const u8,
    // The top level window.
    window: c.HWND,
    // The WebView2 controller, once it exists. Owned.
    controller: ?*c.ICoreWebView2Controller,
    // The web view, once it exists. Owned.
    web_view: ?*c.ICoreWebView2,
    // The core's handle, until it is destroyed.
    core: ?*anyopaque,
    // The file dialog that is showing, or null.
    open_dialog: ?*c.IFileDialog,
    // The file dialogs the core requested while one was showing, oldest first.
    queued_picks: std.ArrayList(QueuedPick),
    // Set on the UI thread when the window starts closing, so the creation callbacks still to come do nothing.
    closing: bool,
    // The frontend's address as UTF-16, including the query the app supplies. Made once the core exists. Owned.
    ui_url: [:0]u16,
    // The script that exposes window.ziggy, as UTF-16. Owned.
    inject_script: [:0]u16,
    // The directory of the app's private data. Owned.
    data_directory: [:0]u8,
    // The remote control server's address from --remote-control, or null when the app was started without it. Test mode is on
    // exactly when it is set.
    remote_control: ?[:0]const u8,
    // Receives the WebView2 environment.
    environment_handler: EnvironmentHandler,
    // Receives the WebView2 controller.
    controller_handler: ControllerHandler,
    // Receives messages posted by the frontend.
    web_message_handler: WebMessageHandler,
    // Receives the start of every navigation.
    navigation_handler: NavigationHandler,
    // Receives every request to open a new window.
    new_window_handler: NewWindowHandler,
    // Receives every request to the bundled frontend, which is served from the files the core holds.
    resource_handler: ResourceHandler,
    // The WebView2 environment, which makes the responses to those requests. Null until it exists.
    environment: ?*c.ICoreWebView2Environment,
    // Receives the result of adding the injected script.
    script_added_handler: ScriptAddedHandler,
    // The menu items that do something, in command id order. Every action is owned.
    menu_actions: std.ArrayList(MenuAction),
    // The menu bar, or null when the app has no menu. Windows destroys it with the window.
    menu_bar: c.HMENU,
    // True while the window paints its menu bar in the menu cover's colour itself, from its first frame until the menu cover is over it.
    menu_bar_covered: bool,
    // The brush of the menu cover's colour, which the window paints its menu bar in. Lives as long as the window.
    menu_cover_brush: c.HBRUSH,
    // With a splash, the window that covers the menu bar until the end of the splash's fade, or null when there is none. Windows
    // destroys it with the window, which owns it.
    menu_cover: c.HWND,
    // When the fade of the menu cover started and how long it takes, in milliseconds of GetTickCount64.
    menu_cover_fade_started: u64,
    menu_cover_fade_duration: u64,
    // The shortcuts of the menu as a table for the message loop, or null for none. Owned.
    accelerator_table: c.HACCEL,
    // True while the window is full screen.
    fullscreen: bool,
    // Where the window was before it went full screen.
    saved_placement: c.WINDOWPLACEMENT,
    // Receives the keys pressed inside the web view before the frontend sees them.
    accelerator_handler: AcceleratorHandler,
    // Receives the selected text the copy's script read from the frontend.
    copy_handler: ScriptExecutedHandler,
    // Receives the selected text the cut's script read from the frontend.
    cut_handler: ScriptExecutedHandler,
    // Receives the end of a paste, which is a DevTools protocol call.
    paste_handler: DevToolsCallHandler,
    // Receives the result of running a script that delivers a message.
    script_executed_handler: ScriptExecutedHandler,
    // Receives the end of a window capture.
    capture_handler: CapturePreviewHandler,
    // The number the core's call for the capture being made is sent with, or null when none is being made.
    screenshot_reply: ?u64,
    // The file the capture being made is written to, as UTF-16, or null when none is being made. Owned.
    screenshot_path: ?[:0]u16,
    // The stream the capture in progress is written to, or null when none is.
    screenshot_stream: ?*c.IStream,
    // The reply of the key press under way, or null when none is.
    key_press_reply: ?u64,
    // The Input.dispatchKeyEvent parameters of a key press, each UTF-16 and NUL terminated.
    key_press_events: [3][256]u16,
    // How many of key_press_events the press has.
    key_press_event_count: u32,
    // The index of the next event to send.
    key_press_next_event: u32,
    // Receives the end of each Input.dispatchKeyEvent the press makes.
    key_press_handler: DevToolsCallHandler,
    // The brush the window procedure paints the background with, or null before the theme is applied.
    background_brush: ?c.HBRUSH,
    // Receives the end of the app's own page's navigation.
    main_navigation_completed_handler: NavigationCompletedHandler,
    // The BMP of the splash image the window paints, while the splash is showing.
    splash_bitmap: ?splash_windows.Bitmap,
    // The brush the window's background is painted with before the splash web view shows.
    splash_background_brush: c.HBRUSH,
    // The child window that shows the splash picture over the web view until the frontend's overlay starts to fade, or null.
    splash_picture: c.HWND,
    // Whether the app follows the system's theme, which it starts to do the first time the theme setting is system. Until then it
    // never reads the system's theme, so a start with light or dark reads nothing from the system.
    follows_system_theme: bool,
};

//
// Makes the web view draw without the graphics card, by adding --disable-gpu to the browser arguments WebView2 reads from the
// environment when it starts. Arguments the user has already set there are kept.
//
fn turnOffGpu(allocator: std.mem.Allocator) !void {
    const name = std.unicode.utf8ToUtf16LeStringLiteral("WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS");
    const disable_gpu = std.unicode.utf8ToUtf16LeStringLiteral("--disable-gpu");
    var buffer: [4096]u16 = undefined;
    const length = c.GetEnvironmentVariableW(name.ptr, &buffer, buffer.len);
    if (length >= buffer.len) {
        return error.BrowserArgumentsTooLong;
    }
    const given = buffer[0..length];
    if (std.mem.indexOf(u16, given, disable_gpu) != null) {
        return;
    }
    const arguments = try std.mem.concatWithSentinel(allocator, u16, &.{ given, std.unicode.utf8ToUtf16LeStringLiteral(" "), disable_gpu }, 0);
    defer allocator.free(arguments);
    if (c.SetEnvironmentVariableW(name.ptr, arguments.ptr) == 0) {
        return error.EnvironmentFailed;
    }
}

//
// Runs the app and returns the process's exit code.
//
pub fn run(app_config: AppConfig, args: []const [:0]const u8) !u8 {
    const allocator = std.heap.c_allocator;
    const remote_control = try remote_control_arguments.remoteControlAddress(args);
    if (no_gpu_argument.hasNoGpuArgument(args)) {
        try turnOffGpu(allocator);
    }
    var native_app: NativeApp = .{
        .app_config = app_config,
        .args = args,
        .window = null,
        .controller = null,
        .web_view = null,
        .core = null,
        .open_dialog = null,
        .queued_picks = .empty,
        .closing = false,
        .ui_url = undefined,
        .inject_script = undefined,
        .data_directory = undefined,
        .remote_control = remote_control,
        .menu_actions = .empty,
        .menu_bar = null,
        .menu_cover = null,
        .menu_bar_covered = false,
        .menu_cover_brush = c.CreateSolidBrush(colourRef(parseBackground(splash.menu_cover))),
        .menu_cover_fade_started = 0,
        .menu_cover_fade_duration = 0,
        .accelerator_table = null,
        .fullscreen = false,
        .saved_placement = std.mem.zeroes(c.WINDOWPLACEMENT),
        .accelerator_handler = undefined,
        .copy_handler = undefined,
        .cut_handler = undefined,
        .paste_handler = undefined,
        .environment_handler = undefined,
        .controller_handler = undefined,
        .web_message_handler = undefined,
        .navigation_handler = undefined,
        .new_window_handler = undefined,
        .resource_handler = undefined,
        .environment = null,
        .script_added_handler = undefined,
        .script_executed_handler = undefined,
        .capture_handler = undefined,
        .screenshot_reply = null,
        .screenshot_path = null,
        .screenshot_stream = null,
        .key_press_reply = null,
        .key_press_events = undefined,
        .key_press_event_count = 0,
        .key_press_next_event = 0,
        .key_press_handler = undefined,
        .background_brush = null,
        .main_navigation_completed_handler = undefined,
        .splash_bitmap = null,
        .splash_background_brush = null,
        .splash_picture = null,
        .follows_system_theme = false,
    };
    initHandlers(&native_app);
    const exit_code = try start(&native_app, allocator);
    destroyCore(&native_app);
    if (native_app.background_brush) |brush| {
        _ = c.DeleteObject(brush);
    }
    if (native_app.splash_background_brush) |brush| {
        _ = c.DeleteObject(brush);
    }
    for (native_app.menu_actions.items) |menu_action| {
        allocator.free(menu_action.action);
    }
    native_app.menu_actions.deinit(allocator);
    if (native_app.accelerator_table != null) {
        _ = c.DestroyAcceleratorTable(native_app.accelerator_table);
    }
    native_app.queued_picks.deinit(allocator);
    return exit_code;
}

//
// Prints the reason and ends the process with a failure code.
//
fn fatal(comptime format: []const u8, arguments: anytype) noreturn {
    std.debug.print("ziggy native app: " ++ format ++ "\n", arguments);
    std.process.exit(1);
}

//
// Stops the process when a WebView2 or Win32 call failed.
//
fn check(what: []const u8, result: c.HRESULT) void {
    if (result < 0) {
        fatal("{s} failed with HRESULT 0x{X:0>8}", .{ what, @as(u32, @bitCast(result)) });
    }
}

//
// Whether two COM interface ids are the same.
//
fn guidEquals(left: *const c.GUID, right: *const c.GUID) bool {
    return std.mem.eql(u8, std.mem.asBytes(left), std.mem.asBytes(right));
}

//
// Points every handler's COM object at its table of functions and at the native app.
//
fn initHandlers(native_app: *NativeApp) void {
    native_app.environment_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&environment_vtable),
        },
        .native_app = native_app,
    };
    native_app.controller_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&controller_vtable),
        },
        .native_app = native_app,
    };
    native_app.web_message_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&web_message_vtable),
        },
        .native_app = native_app,
    };
    native_app.navigation_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&navigation_vtable),
        },
        .native_app = native_app,
    };
    native_app.new_window_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&new_window_vtable),
        },
        .native_app = native_app,
    };
    native_app.resource_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&resource_vtable),
        },
        .native_app = native_app,
    };
    native_app.script_added_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&script_added_vtable),
        },
        .native_app = native_app,
    };
    native_app.accelerator_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&accelerator_vtable),
        },
        .native_app = native_app,
    };
    native_app.copy_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&copy_vtable),
        },
        .native_app = native_app,
    };
    native_app.cut_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&cut_vtable),
        },
        .native_app = native_app,
    };
    native_app.paste_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&paste_vtable),
        },
        .native_app = native_app,
    };
    native_app.key_press_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&press_key_vtable),
        },
        .native_app = native_app,
    };
    native_app.script_executed_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&script_executed_vtable),
        },
        .native_app = native_app,
    };
    native_app.capture_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&capture_vtable),
        },
        .native_app = native_app,
    };
    native_app.main_navigation_completed_handler = .{
        .interface = .{
            .lpVtbl = @constCast(&main_navigation_completed_vtable),
        },
        .native_app = native_app,
    };
}

//
// Reads an environment variable as UTF-8, or null when it is not set. The caller owns the result.
//
fn readEnvironment(allocator: std.mem.Allocator, comptime name: []const u8) !?[:0]u8 {
    const wide_name = comptime std.unicode.utf8ToUtf16LeStringLiteral(name);
    var buffer: [4096]u16 = undefined;
    const length = c.GetEnvironmentVariableW(wide_name.ptr, &buffer, buffer.len);
    if (length == 0) {
        if (c.GetLastError() == c.ERROR_ENVVAR_NOT_FOUND) {
            return null;
        }
        return error.EnvironmentReadFailed;
    }
    if (length >= buffer.len) {
        return error.EnvironmentValueTooLong;
    }
    return try std.unicode.utf16LeToUtf8AllocZ(allocator, buffer[0..length]);
}

//

//
// Creates the window, starts WebView2 and runs the message loop until the window closes.
//
fn start(native_app: *NativeApp, allocator: std.mem.Allocator) !u8 {
    var inject_script_length: usize = 0;
    const inject_script = c.ziggy_inject_script(&inject_script_length);
    native_app.inject_script = try std.unicode.utf8ToUtf16LeAllocZ(allocator, inject_script[0..inject_script_length]);

    const local_app_data = try readEnvironment(allocator, "LOCALAPPDATA") orelse {
        return error.LocalAppDataMissing;
    };
    defer allocator.free(local_app_data);
    native_app.data_directory = try std.fmt.allocPrintSentinel(allocator, "{s}\\{s}", .{ local_app_data, native_app.app_config.app_id }, 0);
    const wide_data_directory = try std.unicode.utf8ToUtf16LeAllocZ(allocator, native_app.data_directory);
    defer allocator.free(wide_data_directory);
    const created = c.SHCreateDirectoryExW(null, wide_data_directory.ptr, null);
    if (created != c.ERROR_SUCCESS and created != c.ERROR_ALREADY_EXISTS) {
        return error.DataDirectoryFailed;
    }
    const user_data_folder = try std.fs.path.join(allocator, &.{ native_app.data_directory, "WebView2" });
    defer allocator.free(user_data_folder);
    const wide_user_data_folder = try std.unicode.utf8ToUtf16LeAllocZ(allocator, user_data_folder);
    defer allocator.free(wide_user_data_folder);

    var width = native_app.app_config.default_width;
    var height = native_app.app_config.default_height;
    var left: c_int = std.math.minInt(c_int);
    var top: c_int = std.math.minInt(c_int);
    for (native_app.args) |argument| {
        if (std.mem.startsWith(u8, argument, "-geometry=")) {
            const geometry = geometry_lib.parseGeometry(argument["-geometry=".len..]) orelse {
                return error.InvalidGeometry;
            };
            width = geometry.width;
            height = geometry.height;
            if (geometry.x) |x| {
                left = x;
            }
            if (geometry.y) |y| {
                top = y;
            }
        }
    }

    if (splash.configured) {
        const colour = splash_windows.parseColor(splash.background) catch {
            fatal("the splash background {s} is not a #RRGGBB colour", .{splash.background});
        };
        native_app.splash_background_brush = c.CreateSolidBrush(@as(u32, colour.red) | (@as(u32, colour.green) << 8) | (@as(u32, colour.blue) << 16));
        const bmp = if (width < height) splash.portrait_bmp else splash.landscape_bmp;
        native_app.splash_bitmap = splash_windows.bitmap(bmp) catch |err| {
            fatal("the splash image cannot be read: {s}", .{@errorName(err)});
        };
    }

    // Without this Windows scales the window as a bitmap on a high resolution screen and the frontend looks blurred.
    if (c.SetProcessDpiAwarenessContext(c.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) == 0) {
        std.debug.print("ziggy native app: could not set per monitor DPI awareness, error {d}\n", .{c.GetLastError()});
    }

    const hr_init = c.CoInitializeEx(null, c.COINIT_APARTMENTTHREADED);
    check("CoInitializeEx", hr_init);
    defer c.CoUninitialize();

    const instance = c.GetModuleHandleW(null);
    var window_class = std.mem.zeroes(c.WNDCLASSEXW);
    window_class.cbSize = @sizeOf(c.WNDCLASSEXW);
    window_class.lpfnWndProc = windowProc;
    window_class.hInstance = instance;
    // IDC_ARROW, the standard arrow, which the resource macro MAKEINTRESOURCE would write as 32512.
    window_class.hCursor = c.LoadCursorW(null, @ptrFromInt(32512));
    if (native_app.app_config.icon_resource) |icon_resource| {
        window_class.hIcon = c.LoadIconW(instance, @ptrFromInt(icon_resource));
        window_class.hIconSm = window_class.hIcon;
    }
    window_class.lpszClassName = window_class_name.ptr;
    // The app's window background colour, else the splash background.
    window_class.hbrBackground = if (splash.window_background) |colour| c.CreateSolidBrush(colourRef(parseBackground(colour))) else native_app.splash_background_brush;
    if (c.RegisterClassExW(&window_class) == 0) {
        return error.WindowClassFailed;
    }
    var picture_class = std.mem.zeroes(c.WNDCLASSEXW);
    picture_class.cbSize = @sizeOf(c.WNDCLASSEXW);
    picture_class.lpfnWndProc = splashPictureProc;
    picture_class.hInstance = instance;
    picture_class.lpszClassName = splash_picture_class_name.ptr;
    if (c.RegisterClassExW(&picture_class) == 0) {
        return error.WindowClassFailed;
    }
    var cover_class = std.mem.zeroes(c.WNDCLASSEXW);
    cover_class.cbSize = @sizeOf(c.WNDCLASSEXW);
    cover_class.lpfnWndProc = c.DefWindowProcW;
    cover_class.hInstance = instance;
    cover_class.hbrBackground = c.CreateSolidBrush(colourRef(parseBackground(splash.menu_cover)));
    cover_class.lpszClassName = menu_cover_class_name.ptr;
    if (c.RegisterClassExW(&cover_class) == 0) {
        return error.WindowClassFailed;
    }

    // The size the command line gives is the size of the frontend, and a pixel here is a pixel at 96 DPI.
    const dpi = c.GetDpiForSystem();
    var frame = c.RECT{
        .left = 0,
        .top = 0,
        .right = @divTrunc(width * @as(c_int, @intCast(dpi)), 96),
        .bottom = @divTrunc(height * @as(c_int, @intCast(dpi)), 96),
    };
    if (c.AdjustWindowRectExForDpi(&frame, window_style, 0, 0, dpi) == 0) {
        return error.WindowSizeFailed;
    }
    // A window with no position of its own opens in the centre of the monitor the mouse pointer is on, which is the screen that has
    // the focus.
    if (left == std.math.minInt(c_int) or top == std.math.minInt(c_int)) {
        var cursor: c.POINT = undefined;
        if (c.GetCursorPos(&cursor) != 0) {
            const monitor = c.MonitorFromPoint(cursor, c.MONITOR_DEFAULTTONEAREST);
            var monitor_info: c.MONITORINFO = undefined;
            monitor_info.cbSize = @sizeOf(c.MONITORINFO);
            if (c.GetMonitorInfoW(monitor, &monitor_info) != 0) {
                const work_width = monitor_info.rcWork.right - monitor_info.rcWork.left;
                const work_height = monitor_info.rcWork.bottom - monitor_info.rcWork.top;
                left = monitor_info.rcWork.left + @divTrunc(work_width - (frame.right - frame.left), 2);
                top = monitor_info.rcWork.top + @divTrunc(work_height - (frame.bottom - frame.top), 2);
            }
        }
    }
    const wide_title = try std.unicode.utf8ToUtf16LeAllocZ(allocator, native_app.app_config.title);
    defer allocator.free(wide_title);
    native_app.window = c.CreateWindowExW(
        0,
        window_class_name.ptr,
        wide_title.ptr,
        window_style,
        left,
        top,
        frame.right - frame.left,
        frame.bottom - frame.top,
        null,
        null,
        instance,
        native_app,
    ) orelse {
        return error.WindowCreateFailed;
    };
    check("CreateCoreWebView2EnvironmentWithOptions", c.CreateCoreWebView2EnvironmentWithOptions(null, wide_user_data_folder.ptr, null, &native_app.environment_handler.interface));

    var message: c.MSG = undefined;
    while (true) {
        const result = c.GetMessageW(&message, null, 0, 0);
        if (result == 0) {
            break;
        }
        if (result < 0) {
            return error.MessageLoopFailed;
        }
        _ = c.TranslateMessage(&message);
        _ = c.DispatchMessageW(&message);
    }
    return @intCast(message.wParam & 0xFF);
}

//
// Finds the native app a window belongs to, or null before the native app has attached itself.
//
fn nativeAppOf(window: c.HWND) ?*NativeApp {
    const value = c.GetWindowLongPtrW(window, c.GWLP_USERDATA);
    if (value == 0) {
        return null;
    }
    return @ptrFromInt(@as(usize, @intCast(value)));
}

//
// The window procedure: sizes the web view with the window, delivers queued messages and closes everything in order.
//
fn windowProc(window: c.HWND, message: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    if (message == c.WM_NCCREATE) {
        const create: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
        _ = c.SetWindowLongPtrW(window, c.GWLP_USERDATA, @intCast(@intFromPtr(create.lpCreateParams)));
        return c.DefWindowProcW(window, message, wparam, lparam);
    }
    const native_app = nativeAppOf(window) orelse {
        return c.DefWindowProcW(window, message, wparam, lparam);
    };
    switch (message) {
        WM_UAHDRAWMENU => {
            if (paintMenuBarCovered(native_app, lparam)) {
                return 1;
            }
            return c.DefWindowProcW(window, message, wparam, lparam);
        },
        WM_UAHDRAWMENUITEM => {
            if (paintMenuItemCovered(native_app, lparam)) {
                return 1;
            }
            return c.DefWindowProcW(window, message, wparam, lparam);
        },
        c.WM_NCPAINT, c.WM_NCACTIVATE => {
            const result = c.DefWindowProcW(window, message, wparam, lparam);
            paintMenuBarLineCovered(native_app);
            return result;
        },
        c.WM_SIZE => {
            resizeWebView(native_app);
            placeMenuCover(native_app);
            return 0;
        },
        c.WM_MOVE => {
            placeMenuCover(native_app);
            if (native_app.controller) |controller| {
                check("NotifyParentWindowPositionChanged", controller.lpVtbl.*.NotifyParentWindowPositionChanged.?(controller));
            }
            return 0;
        },
        c.WM_SETFOCUS => {
            if (native_app.controller) |controller| {
                check("MoveFocus", controller.lpVtbl.*.MoveFocus.?(controller, c.COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC));
            }
            return 0;
        },
        c.WM_DPICHANGED => {
            const suggested: *const c.RECT = @ptrFromInt(@as(usize, @intCast(lparam)));
            if (c.SetWindowPos(window, null, suggested.left, suggested.top, suggested.right - suggested.left, suggested.bottom - suggested.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE) == 0) {
                fatal("SetWindowPos failed after a DPI change, error {d}", .{c.GetLastError()});
            }
            return 0;
        },
        c.WM_ERASEBKGND => {
            if (native_app.background_brush) |brush| {
                var rect: c.RECT = undefined;
                _ = c.GetClientRect(window, &rect);
                // The device context is a handle, not a pointer, so its value need not be a multiple of 4. Cast to c.HDC, a pointer
                // to a 4-byte aligned struct, an unaligned one panicked with "incorrect alignment" in every test but the first of CI's
                // smoke-tests-windows, so it goes to FillRect untyped.
                _ = FillRect(@ptrFromInt(@as(usize, @intCast(wparam))), &rect, brush);
                return 1;
            }
            return c.DefWindowProcW(window, message, wparam, lparam);
        },
        c.WM_SETTINGCHANGE => {
            if (lparam != 0) {
                const text: [*:0]const u16 = @ptrFromInt(@as(usize, @intCast(lparam)));
                // The system's theme is read only once the app follows it, which it does once the theme setting is system, so a
                // change while the setting is light or dark reads nothing from the system.
                if (native_app.follows_system_theme and std.mem.eql(u16, std.mem.span(text), std.unicode.utf8ToUtf16LeStringLiteral("ImmersiveColorSet")[0..])) {
                    sendSystemTheme(native_app, readSystemTheme());
                }
            }
            return 0;
        },
        c.WM_COMMAND => {
            const command_id: usize = wparam & 0xFFFF;
            if (command_id < first_command_id or command_id - first_command_id >= native_app.menu_actions.items.len) {
                return c.DefWindowProcW(window, message, wparam, lparam);
            }
            runAction(native_app, native_app.menu_actions.items[command_id - first_command_id].action);
            return 0;
        },
        c.WM_TIMER => {
            if (wparam != menu_cover_timer) {
                return c.DefWindowProcW(window, message, wparam, lparam);
            }
            stepMenuCoverFade(native_app);
            return 0;
        },
        WM_ZIGGY_NATIVE => {
            takeCoreMessages(native_app);
            return 0;
        },
        c.WM_CLOSE => {
            native_app.closing = true;
            destroyCore(native_app);
            closeWebView(native_app);
            if (c.DestroyWindow(window) == 0) {
                fatal("DestroyWindow failed, error {d}", .{c.GetLastError()});
            }
            return 0;
        },
        c.WM_DESTROY => {
            c.PostQuitMessage(0);
            return 0;
        },
        else => {
            return c.DefWindowProcW(window, message, wparam, lparam);
        },
    }
}

//
// Paints the splash background and image over the window, which is what the user sees until the splash web view is shown.
//
fn paintSplash(native_app: *NativeApp, window: c.HWND) void {
    var paint: c.PAINTSTRUCT = undefined;
    const device_context = c.BeginPaint(window, &paint);
    defer _ = c.EndPaint(window, &paint);
    var rect: c.RECT = undefined;
    if (c.GetClientRect(window, &rect) == 0) {
        return;
    }
    if (native_app.splash_background_brush) |brush| {
        _ = c.FillRect(device_context, &rect, brush);
    }
    if (native_app.splash_bitmap) |bitmap| {
        // The image covers the area and is centred in it, cropped at the sides or at the top and bottom, as the frontend's overlay
        // draws it with the CSS object-fit: cover, so the art does not move when the overlay replaces the picture.
        const width = rect.right - rect.left;
        const height = rect.bottom - rect.top;
        const image_width: c_int = @intCast(@abs(bitmap.width));
        const image_height: c_int = @intCast(@abs(bitmap.height));
        if (width <= 0 or height <= 0 or image_width <= 0 or image_height <= 0) {
            return;
        }
        const scale = @max(
            @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(image_width)),
            @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(image_height)),
        );
        const source_width: c_int = @intFromFloat(@round(@as(f64, @floatFromInt(width)) / scale));
        const source_height: c_int = @intFromFloat(@round(@as(f64, @floatFromInt(height)) / scale));
        _ = c.SetStretchBltMode(device_context, c.HALFTONE);
        _ = StretchDIBits(
            device_context,
            0,
            0,
            width,
            height,
            @divTrunc(image_width - source_width, 2),
            @divTrunc(image_height - source_height, 2),
            source_width,
            source_height,
            @ptrCast(bitmap.bytes.ptr + bitmap.pixel_offset),
            @ptrCast(bitmap.bytes.ptr + splash_windows.file_header_size),
            c.DIB_RGB_COLORS,
            c.SRCCOPY,
        );
    }
}

//
// StretchDIBits with untyped pointers: the embedded BMP's bytes are not aligned to the BITMAPINFO the translated header
// expects, and its pixels and info header are slices of the same embedded bytes.
//
//
// FillRect with an untyped device context, for a handle that arrives as an integer and may not be aligned to c.HDC's struct.
//
extern "user32" fn FillRect(device_context: ?*anyopaque, rect: *const c.RECT, brush: c.HBRUSH) callconv(.winapi) c_int;

//
// MENUBARINFO, which C's translation leaves opaque because it ends in bit fields: fBarFocused and fFocused share the last DWORD.
//
const MenuBarInfo = extern struct {
    cbSize: c.DWORD,
    rcBar: c.RECT,
    hMenu: c.HMENU,
    hwndMenu: c.HWND,
    focus_bits: c.DWORD,
};

extern "user32" fn GetMenuBarInfo(window: c.HWND, object: c.LONG, item: c.LONG, info: *MenuBarInfo) callconv(.winapi) c.BOOL;

extern "gdi32" fn StretchDIBits(device_context: c.HDC, x_dest: c_int, y_dest: c_int, dest_width: c_int, dest_height: c_int, x_src: c_int, y_src: c_int, src_width: c_int, src_height: c_int, bits: ?*const anyopaque, info: ?*const anyopaque, usage: c.UINT, rop: c.DWORD) callconv(.winapi) c_int;

//
// Makes the web view fill the window's client area.
//
fn resizeWebView(native_app: *NativeApp) void {
    var bounds: c.RECT = undefined;
    if (c.GetClientRect(native_app.window, &bounds) == 0) {
        fatal("GetClientRect failed, error {d}", .{c.GetLastError()});
    }
    if (native_app.splash_picture) |picture| {
        if (c.MoveWindow(picture, 0, 0, bounds.right - bounds.left, bounds.bottom - bounds.top, 1) == 0) {
            fatal("MoveWindow failed for the splash picture, error {d}", .{c.GetLastError()});
        }
    }
    const controller = native_app.controller orelse {
        return;
    };
    check("put_Bounds", controller.lpVtbl.*.put_Bounds.?(controller, bounds));
}

//
// Closes the web view and lets go of it.
//
fn closeWebView(native_app: *NativeApp) void {
    if (native_app.splash_background_brush) |brush| {
        _ = c.DeleteObject(brush);
        native_app.splash_background_brush = null;
    }
    if (native_app.web_view) |web_view| {
        _ = web_view.lpVtbl.*.Release.?(web_view);
        native_app.web_view = null;
    }
    if (native_app.controller) |controller| {
        check("Close", controller.lpVtbl.*.Close.?(controller));
        _ = controller.lpVtbl.*.Release.?(controller);
        native_app.controller = null;
    }
    if (native_app.environment) |environment| {
        _ = environment.lpVtbl.*.Release.?(environment);
        native_app.environment = null;
    }
}

//
// Destroys the core once. After it nothing more is delivered to the frontend and no result is sent: ziggy_destroy gives every
// call taken and not finished yet its result, so the file dialog that is showing is closed, and the queued ones are dropped, with no result.
//
fn destroyCore(native_app: *NativeApp) void {
    const core = native_app.core orelse {
        return;
    };
    native_app.core = null;
    for (native_app.queued_picks.items) |queued| {
        freeQueuedPick(queued);
    }
    native_app.queued_picks.clearRetainingCapacity();
    if (native_app.open_dialog) |dialog| {
        _ = dialog.lpVtbl.*.Close.?(dialog, hresult_cancelled);
    }
    c.ziggy_destroy(core);
}

//
// The core's wake. It runs on any thread of the core or the app, and only posts a window message to the window, the wake data, which
// the UI thread handles.
//
fn wake(wake_data: ?*anyopaque) callconv(.c) void {
    if (PostMessageW(wake_data, WM_ZIGGY_NATIVE, 0, 0) == 0) {
        fatal("could not wake the UI thread, error {d}", .{c.GetLastError()});
    }
}

//
// PostMessageW, taking the window as the untyped pointer the wake data is. The translated c.HWND points to a struct holding a c_int,
// so casting the wake data to it checks for 4-byte alignment, but a window handle is only 2-byte aligned: the cast panicked with
// "incorrect alignment" on the core's thread whenever the handle was not a multiple of 4, which crashed the app at its first message in
// 9 of the 23 Windows smoke scenarios. Passed through untyped, the handle reaches Windows as it came.
//
extern "user32" fn PostMessageW(window: ?*anyopaque, message: c_uint, wparam: usize, lparam: isize) callconv(.winapi) c_int;

//
// Runs on the UI thread: takes every message the core has posted for the native app, passing each message for the frontend to the web
// view and doing each call.
//
fn takeCoreMessages(native_app: *NativeApp) void {
    const allocator = std.heap.c_allocator;
    while (true) {
        const core = native_app.core orelse {
            return;
        };
        var length: usize = 0;
        var kind: i32 = 0;
        var reply: u64 = 0;
        const text_pointer = c.ziggy_take_native_message(core, &length, &kind, &reply) orelse {
            return;
        };
        // The text is valid only until the next take, which a dialog's own message loop may make, so it is copied.
        const text = allocator.dupe(u8, text_pointer[0..length]) catch @panic("out of memory taking a message from the core");
        defer allocator.free(text);
        if (kind == c.ZIGGY_NATIVE_DELIVER) {
            deliverToWebView(native_app, text);
            continue;
        }
        doCall(native_app, text, reply) catch |err| {
            fatal("could not do the core's call {s}: {s}", .{ text, @errorName(err) });
        };
    }
}

//
// Sends a message from the core to the frontend.
//
fn deliverToWebView(native_app: *NativeApp, text: []const u8) void {
    const allocator = std.heap.c_allocator;
    const web_view = native_app.web_view orelse {
        fatal("a message arrived from the core before the web view existed", .{});
    };
    const script = std.mem.concat(allocator, u8, &.{ "window.__ziggyReceive(", text, ");" }) catch @panic("out of memory delivering a message");
    defer allocator.free(script);
    const wide_script = std.unicode.utf8ToUtf16LeAllocZ(allocator, script) catch {
        fatal("a message from the core is not valid UTF-8", .{});
    };
    defer allocator.free(wide_script);
    check("ExecuteScript", web_view.lpVtbl.*.ExecuteScript.?(web_view, wide_script.ptr, &native_app.script_executed_handler.interface));
}

//
// Does one call of the core's, and sends the core its result when it has one: at once, or, for a dialog or a screenshot, once it is done.
//
fn doCall(native_app: *NativeApp, text: []const u8, reply: u64) !void {
    const call = try native_message.parse(std.heap.c_allocator, text);
    defer native_message.freeCall(std.heap.c_allocator, call);
    switch (call) {
        // The window is closed the same way the user closing it does, once this message has been handled.
        .quit => if (c.PostMessageW(native_app.window, c.WM_CLOSE, 0, 0) == 0) {
            fatal("could not post a close to the UI thread, error {d}", .{c.GetLastError()});
        },
        .menu_action => |action| runAction(native_app, action),
        .os_version => {
            var buffer: [256]u8 = undefined;
            const version = osVersion(&buffer) catch |err| {
                sendResult(native_app, reply, false, @errorName(err));
                return;
            };
            sendResult(native_app, reply, true, version);
        },
        .pick_paths => |pick| try askForPick(native_app, reply, pick),
        .screenshot => |output_path| startScreenshot(native_app, reply, output_path),
        .key_press => |key| press_key(native_app, reply, key),
        .new_window => |arguments| start_new_window(native_app, reply, arguments),
        .theme => |theme_call| {
            applyTheme(native_app, theme_call);
            // A theme setting changed to system starts the app following the system's theme, which it has not read until now.
            if (std.mem.eql(u8, theme_call.setting, "system")) {
                followSystemTheme(native_app);
            }
        },
        .frontend_ready => revealAppView(native_app),
        .splash_fading => |duration| startMenuCoverFade(native_app, duration),
        .keep_alive, .native_call, .stopped => fatal("the core sent a call the native app does not do: {s}", .{text}),
    }
}

//
// Starts the app again as a process of its own with the arguments, which is another window of the app, and sends the core its
// process id. Windows has no zombies, and start_instance closed the process and thread handles, so no process needs reaping here.
//
fn start_new_window(native_app: *NativeApp, reply: u64, arguments: []const []const u8) void {
    const allocator = std.heap.c_allocator;
    const pointers = allocator.alloc([*:0]const u8, arguments.len) catch @panic("out of memory starting a new window");
    defer allocator.free(pointers);
    var copied: usize = 0;
    defer {
        for (pointers[0..copied]) |pointer| {
            allocator.free(std.mem.span(pointer));
        }
    }
    for (arguments, pointers) |argument, *pointer| {
        const argument_z = allocator.dupeZ(u8, argument) catch @panic("out of memory starting a new window");
        pointer.* = argument_z.ptr;
        copied += 1;
    }
    var process_id: i64 = 0;
    if (!c.ziggy_start_instance(@ptrCast(pointers.ptr), pointers.len, &process_id)) {
        sendResult(native_app, reply, false, "StartFailed");
        return;
    }
    var text_buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buffer, "{d}", .{process_id}) catch unreachable;
    sendResult(native_app, reply, true, text);
}

//
// Sends the core the result of its call taken under the number `reply`, unless the core has been destroyed, which gave it its result already.
//
fn sendResult(native_app: *NativeApp, reply: u64, ok: bool, text: []const u8) void {
    const core = native_app.core orelse {
        return;
    };
    c.ziggy_native_result(core, reply, ok, text.ptr, text.len);
}

//
// The operating system's version, as the JSON text of a string written into the buffer.
//
fn osVersion(buffer: []u8) ![]u8 {
    var info = std.mem.zeroes(std.os.windows.RTL_OSVERSIONINFOW);
    info.dwOSVersionInfoSize = @sizeOf(std.os.windows.RTL_OSVERSIONINFOW);
    if (std.os.windows.ntdll.RtlGetVersion(&info) != .SUCCESS) {
        return error.VersionUnavailable;
    }
    return try std.fmt.bufPrint(buffer, "\"Windows {d}.{d}.{d} {s}\"", .{
        info.dwMajorVersion,
        info.dwMinorVersion,
        info.dwBuildNumber,
        @tagName(builtin.cpu.arch),
    });
}

//
// Opens an address in the system browser (or the mail program, for a mailto address).
//
fn openExternally(address: [*:0]const u16) void {
    const result = c.ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), address, null, null, c.SW_SHOWNORMAL);
    if (@intFromPtr(result) <= 32) {
        fatal("could not open an external link, ShellExecute returned {d}", .{@intFromPtr(result)});
    }
}

//
// Converts an address WebView2 gave out to UTF-8 and frees the WebView2 string. The caller owns the result.
//
fn takeAddress(wide: [*c]c.WCHAR) []u8 {
    defer c.CoTaskMemFree(wide);
    const length = std.mem.len(@as([*:0]const u16, @ptrCast(wide)));
    return std.unicode.utf16LeToUtf8Alloc(std.heap.c_allocator, wide[0..length]) catch {
        fatal("the web view gave an address that cannot be converted to UTF-8", .{});
    };
}

//
// Has the core decide what to do with an address. An address is blocked once the core is gone.
//
fn checkAddress(native_app: *NativeApp, address: []const u8) i32 {
    const core = native_app.core orelse {
        return c.ZIGGY_URL_BLOCK;
    };
    return c.ziggy_check_url(core, address.ptr, address.len);
}

//
// Starts the core, registers for the web view's events and adds the injected script. Runs once the web view exists.
//
fn onControllerCreated(native_app: *NativeApp, controller: *c.ICoreWebView2Controller) void {
    _ = controller.lpVtbl.*.AddRef.?(controller);
    native_app.controller = controller;
    var web_view: ?*c.ICoreWebView2 = null;
    check("get_CoreWebView2", controller.lpVtbl.*.get_CoreWebView2.?(controller, @ptrCast(&web_view)));
    const created_web_view = web_view orelse {
        fatal("the web view controller gave no web view", .{});
    };
    native_app.web_view = created_web_view;
    resizeWebView(native_app);

    var config = std.mem.zeroes(c.ziggy_config);
    config.wake_data = native_app.window;
    config.wake = wake;
    config.has_os_version = true;
    config.has_quit = true;
    config.has_pick_paths = true;
    config.has_menu_action = true;
    config.has_screenshot = true;
    config.has_key_press = true;
    config.has_new_window = true;
    var system_info: c.SYSTEM_INFO = undefined;
    c.GetSystemInfo(&system_info);
    // Five is the floor: a task that waits on the child tasks it queued keeps its worker, so a smaller pool can stop when several wait.
    config.worker_threads = @max(system_info.dwNumberOfProcessors, 5);
    config.app_url_prefix = app_url_prefix;
    config.data_dir = native_app.data_directory.ptr;
    if (native_app.remote_control) |address| {
        config.test_mode = true;
        config.remote_control = address.ptr;
    }
    // The command-line arguments after the program's name, which the core copies, for the app to read its own options from.
    const app_args = native_app.args[@min(native_app.args.len, 1)..];
    const argument_pointers = std.heap.c_allocator.alloc([*:0]const u8, app_args.len) catch @panic("out of memory creating the core");
    defer std.heap.c_allocator.free(argument_pointers);
    for (app_args, argument_pointers) |argument, *pointer| {
        pointer.* = argument.ptr;
    }
    config.arg_count = @intCast(argument_pointers.len);
    config.args = @ptrCast(argument_pointers.ptr);
    // The system's theme is read only once the setting is system (see followSystemTheme), so the core starts with light until then.
    config.system_theme = @intFromEnum(system_theme.SystemTheme.light);
    native_app.core = c.ziggy_create(&config) orelse {
        fatal("the core could not be created", .{});
    };

    // The page is loaded hidden and shown when its navigation completes, so the window shows the splash until then.
    check("put_IsVisible", controller.lpVtbl.*.put_IsVisible.?(controller, 0));
    var navigation_token: c.EventRegistrationToken = undefined;
    check("add_NavigationCompleted", created_web_view.lpVtbl.*.add_NavigationCompleted.?(created_web_view, &native_app.main_navigation_completed_handler.interface, &navigation_token));

    var theme_call = queryTheme(native_app, std.heap.c_allocator);
    if (std.mem.eql(u8, theme_call.setting, "system")) {
        // The core takes the system's theme before it answers the next query, which goes to it on the same queue, so the theme
        // applied is the system's.
        followSystemTheme(native_app);
        std.heap.c_allocator.free(theme_call.setting);
        std.heap.c_allocator.free(theme_call.theme);
        std.heap.c_allocator.free(theme_call.background);
        theme_call = queryTheme(native_app, std.heap.c_allocator);
    }
    applyTheme(native_app, theme_call);
    std.heap.c_allocator.free(theme_call.setting);
    std.heap.c_allocator.free(theme_call.theme);
    std.heap.c_allocator.free(theme_call.background);

    // The app supplies the query unread, and the core names none of its parts.
    var query_length: usize = 0;
    const query_pointer = c.ziggy_ui_query(native_app.core, &query_length) orelse {
        fatal("the app could not make the UI's query", .{});
    };
    const query = query_pointer[0..query_length];
    const query_separator: []const u8 = if (query.len > 0) "?" else "";
    const ui_url_utf8 = std.mem.concat(std.heap.c_allocator, u8, &.{ app_url_prefix, "index.html", query_separator, query }) catch |err| {
        fatal("could not make the UI's address: {s}", .{@errorName(err)});
    };
    defer std.heap.c_allocator.free(ui_url_utf8);
    native_app.ui_url = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, ui_url_utf8) catch |err| {
        fatal("could not make the UI's address: {s}", .{@errorName(err)});
    };

    var settings: ?*c.ICoreWebView2Settings = null;
    check("get_Settings", created_web_view.lpVtbl.*.get_Settings.?(created_web_view, @ptrCast(&settings)));
    const web_view_settings = settings orelse {
        fatal("the web view gave no settings", .{});
    };
    // Developer tools are part of a normal desktop app, so they are on in a release build too.
    check("put_AreDevToolsEnabled", web_view_settings.lpVtbl.*.put_AreDevToolsEnabled.?(web_view_settings, 1));
    // The web view's own reload, zoom, find, print and developer tools keys would act beside the app's shortcuts, so the app's menu is
    // the only source of them. The movement and editing keys keep working.
    var browser_keys_settings: ?*c.ICoreWebView2Settings3 = null;
    check("QueryInterface", web_view_settings.lpVtbl.*.QueryInterface.?(web_view_settings, &c.IID_ICoreWebView2Settings3, @ptrCast(&browser_keys_settings)));
    const browser_keys = browser_keys_settings orelse {
        fatal("the web view's settings have no browser accelerator keys setting", .{});
    };
    check("put_AreBrowserAcceleratorKeysEnabled", browser_keys.lpVtbl.*.put_AreBrowserAcceleratorKeysEnabled.?(browser_keys, 0));
    _ = browser_keys.lpVtbl.*.Release.?(browser_keys);
    _ = web_view_settings.lpVtbl.*.Release.?(web_view_settings);
    buildMenu(native_app, native_app.core.?) catch |err| {
        fatal("could not build the menu: {s}", .{@errorName(err)});
    };

    var token: c.EventRegistrationToken = undefined;
    check("add_AcceleratorKeyPressed", controller.lpVtbl.*.add_AcceleratorKeyPressed.?(controller, &native_app.accelerator_handler.interface, &token));
    check("add_WebMessageReceived", created_web_view.lpVtbl.*.add_WebMessageReceived.?(created_web_view, &native_app.web_message_handler.interface, &token));
    check("AddWebResourceRequestedFilter", created_web_view.lpVtbl.*.AddWebResourceRequestedFilter.?(created_web_view, std.unicode.utf8ToUtf16LeStringLiteral(app_url_prefix ++ "*"), c.COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL));
    check("add_WebResourceRequested", created_web_view.lpVtbl.*.add_WebResourceRequested.?(created_web_view, &native_app.resource_handler.interface, &token));
    check("add_NavigationStarting", created_web_view.lpVtbl.*.add_NavigationStarting.?(created_web_view, &native_app.navigation_handler.interface, &token));
    check("add_NewWindowRequested", created_web_view.lpVtbl.*.add_NewWindowRequested.?(created_web_view, &native_app.new_window_handler.interface, &token));
    check("AddScriptToExecuteOnDocumentCreated", created_web_view.lpVtbl.*.AddScriptToExecuteOnDocumentCreated.?(created_web_view, native_app.inject_script.ptr, &native_app.script_added_handler.interface));
    addSplashPicture(native_app);
    startMenuBarCovered(native_app);
    // The window is cloaked while it is shown and painted, so the first frame the desktop composes is the painted splash picture,
    // not the erase colour before it.
    const cloaked: c.BOOL = 1;
    _ = c.DwmSetWindowAttribute(native_app.window, c.DWMWA_CLOAK, &cloaked, @sizeOf(c.BOOL));
    _ = c.ShowWindow(native_app.window, c.SW_SHOW);
    if (c.RedrawWindow(native_app.window, null, null, c.RDW_INVALIDATE | c.RDW_ERASE | c.RDW_UPDATENOW | c.RDW_ALLCHILDREN | c.RDW_FRAME) == 0) {
        fatal("RedrawWindow failed", .{});
    }
    const uncloaked: c.BOOL = 0;
    _ = c.DwmSetWindowAttribute(native_app.window, c.DWMWA_CLOAK, &uncloaked, @sizeOf(c.BOOL));
}

//
// Reads which of Control, Shift, Alt and the Windows key are held, as accelerator modifier bits.
//
fn heldModifiers() u32 {
    var held: u32 = 0;
    if (c.GetKeyState(c.VK_CONTROL) < 0) {
        held |= accelerator_lib.modifier_control;
    }
    if (c.GetKeyState(c.VK_SHIFT) < 0) {
        held |= accelerator_lib.modifier_shift;
    }
    if (c.GetKeyState(c.VK_MENU) < 0) {
        held |= accelerator_lib.modifier_alt;
    }
    if (c.GetKeyState(c.VK_LWIN) < 0 or c.GetKeyState(c.VK_RWIN) < 0) {
        held |= accelerator_lib.modifier_windows;
    }
    return held;
}

//
//
// Adds a menu item that runs something to a Win32 menu, recording it in the native app's list of menu actions. Its label is shown
// with the shortcut after a tab, as Windows menus do.
//
fn appendMenuItem(native_app: *NativeApp, allocator: std.mem.Allocator, win32_menu: c.HMENU, label: []const u8, entry: c.ziggy_menu_entry) !void {
    if (entry.action == null) {
        return error.MenuItemHasNoAction;
    }
    const escaped = try menu_lib.escapeLabel(allocator, label);
    defer allocator.free(escaped);
    var text = try allocator.dupe(u8, escaped);
    defer allocator.free(text);
    // The core gives the shortcut as Windows shows it, such as "Ctrl++", which the core's parser cannot read, so it is shown as it
    // is. Parsing it stopped the app building its menu ("Zoom In" has a shortcut that is not valid: Ctrl++) and failed every test
    // of CI's smoke-tests-windows.
    if (entry.shortcut != null) {
        allocator.free(text);
        text = try std.mem.concat(allocator, u8, &.{ escaped, "\t", std.mem.span(entry.shortcut) });
    }
    const wide_text = try std.unicode.utf8ToUtf16LeAllocZ(allocator, text);
    defer allocator.free(wide_text);
    const command_id = first_command_id + native_app.menu_actions.items.len;
    try native_app.menu_actions.append(allocator, .{
        .action = try allocator.dupe(u8, std.mem.span(entry.action)),
        .binding = null,
    });
    if (c.AppendMenuW(win32_menu, c.MF_STRING, command_id, wide_text.ptr) == 0) {
        return error.MenuBuildFailed;
    }
}

//
// Reads a shortcut's text, as the menu and the action shortcuts carry it, with the core's parser. Text that does not parse fails,
// naming the menu item or action it belongs to.
//
fn parseShortcut(owner: []const u8, text: []const u8) !c.ziggy_accelerator {
    var parsed: c.ziggy_accelerator = undefined;
    if (!c.ziggy_parse_accelerator(text.ptr, text.len, &parsed)) {
        std.debug.print("ziggy native app: \"{s}\" has a shortcut that is not valid: {s}\n", .{ owner, text });
        return error.InvalidShortcut;
    }
    return parsed;
}

//
// The key binding of a parsed shortcut, which the accelerator table and the web view's shortcut handling match. A key this native app
// does not know fails, naming the menu item or action it belongs to.
//
fn shortcutBinding(owner: []const u8, parsed: c.ziggy_accelerator) !accelerator_lib.Binding {
    const key_name = std.mem.sliceTo(&parsed.key, 0);
    return accelerator_lib.bindingFor(parsed.modifiers, key_name) orelse {
        std.debug.print("ziggy native app: \"{s}\" has a shortcut with a key this native app does not know: {s}\n", .{ owner, key_name });
        return error.UnknownShortcutKey;
    };
}

//
// Builds the table of shortcuts the message loop uses when the window itself has the keyboard, with an entry for each key a
// shortcut matches. A shortcut with the Windows key is left out, because a table cannot hold one.
//
fn buildAcceleratorTable(native_app: *NativeApp, allocator: std.mem.Allocator) !void {
    var entries: std.ArrayList(c.ACCEL) = .empty;
    defer entries.deinit(allocator);
    for (native_app.menu_actions.items, 0..) |menu_action, index| {
        const binding = menu_action.binding orelse {
            continue;
        };
        if (binding.modifiers & accelerator_lib.modifier_windows != 0) {
            continue;
        }
        var flags: c.BYTE = c.FVIRTKEY;
        if (binding.modifiers & accelerator_lib.modifier_control != 0) {
            flags |= c.FCONTROL;
        }
        if (binding.modifiers & accelerator_lib.modifier_alt != 0) {
            flags |= c.FALT;
        }
        const keys = [_]c.WORD{ @intCast(binding.virtual_key), @intCast(binding.alternate_virtual_key) };
        for (keys) |key| {
            if (key == 0) {
                continue;
            }
            const command: c.WORD = @intCast(first_command_id + index);
            var shifted_flags = flags;
            if (binding.modifiers & accelerator_lib.modifier_shift != 0 or binding.shift_optional) {
                shifted_flags |= c.FSHIFT;
            }
            if (binding.shift_optional) {
                try entries.append(allocator, .{
                    .fVirt = flags,
                    .key = key,
                    .cmd = command,
                });
            }
            try entries.append(allocator, .{
                .fVirt = shifted_flags,
                .key = key,
                .cmd = command,
            });
        }
        // A Plus shortcut also runs on the key that types = in the layout, which is not VK_OEM_PLUS on every layout.
        if (binding.shift_optional) {
            const equal_scan = c.VkKeyScanExW('=', c.GetKeyboardLayout(0));
            if (accelerator_lib.layout_equal_key(equal_scan)) |equal| {
                if (equal.virtual_key != binding.virtual_key) {
                    const command: c.WORD = @intCast(first_command_id + index);
                    var equal_flags = flags;
                    if (equal.needs_shift or binding.modifiers & accelerator_lib.modifier_shift != 0) {
                        equal_flags |= c.FSHIFT;
                    }
                    try entries.append(allocator, .{
                        .fVirt = equal_flags,
                        .key = @intCast(equal.virtual_key),
                        .cmd = command,
                    });
                    if (!equal.needs_shift) {
                        try entries.append(allocator, .{
                            .fVirt = equal_flags | c.FSHIFT,
                            .key = @intCast(equal.virtual_key),
                            .cmd = command,
                        });
                    }
                }
            }
        }
    }
    if (entries.items.len == 0) {
        return;
    }
    native_app.accelerator_table = c.CreateAcceleratorTableW(entries.items.ptr, @intCast(entries.items.len)) orelse {
        return error.AcceleratorTableFailed;
    };
}

//
//
// The deepest a menu entry may be: menus of the menu bar are at 0, and each submenu is one deeper. Ziggy's own menus go two deep, so
// eight leaves room for any menu a user can still find their way around.
//
const menu_depth_max = 8;

//
// Reads the menu entries from the core and, when there are any, puts them in a menu bar on the window. Then builds the shortcuts,
// those of the actions that have no menu item included, with or without a menu bar. An app with no menu shows no menu bar.
//
fn buildMenu(native_app: *NativeApp, core: *anyopaque) !void {
    const allocator = std.heap.c_allocator;
    var count: usize = 0;
    const entries = c.ziggy_menu(core, &count);
    if (count > 0) {
        const menu_bar = c.CreateMenu() orelse {
            return error.MenuBuildFailed;
        };
        // The Win32 menu each depth's entries go into: the menu bar at depth 0, and below it the menu or submenu opened last at the
        // depth above.
        var containers: [menu_depth_max + 1]c.HMENU = undefined;
        containers[0] = menu_bar;
        for (entries[0..count]) |entry| {
            if (entry.depth > menu_depth_max) {
                std.debug.print("ziggy native app: the menu goes deeper than {d}\n", .{menu_depth_max});
                return error.MenuTooDeep;
            }
            const container = containers[entry.depth];
            if (entry.kind == c.ZIGGY_MENU_ENTRY_SEPARATOR) {
                if (c.AppendMenuW(container, c.MF_SEPARATOR, 0, null) == 0) {
                    return error.MenuBuildFailed;
                }
                continue;
            }
            if (entry.label == null) {
                return error.MenuEntryHasNoLabel;
            }
            const label = std.mem.span(entry.label);
            if (entry.kind == c.ZIGGY_MENU_ENTRY_MENU or entry.kind == c.ZIGGY_MENU_ENTRY_SUBMENU) {
                const popup = c.CreatePopupMenu() orelse {
                    return error.MenuBuildFailed;
                };
                const escaped = try menu_lib.escapeLabel(allocator, label);
                defer allocator.free(escaped);
                const wide_label = try std.unicode.utf8ToUtf16LeAllocZ(allocator, escaped);
                defer allocator.free(wide_label);
                if (c.AppendMenuW(container, c.MF_POPUP, @intFromPtr(popup), wide_label.ptr) == 0) {
                    return error.MenuBuildFailed;
                }
                containers[entry.depth + 1] = popup;
                continue;
            }
            try appendMenuItem(native_app, allocator, container, label, entry);
        }
        native_app.menu_bar = menu_bar;
        if (c.SetMenu(native_app.window, menu_bar) == 0) {
            return error.MenuBuildFailed;
        }
        resizeWebView(native_app);
    }
    try appendStandaloneActionShortcuts(native_app, allocator, core);
}

//
// Adds to the native app's list of menu actions, with no menu item, the shortcut of every action of the app's that has none, so the
// accelerator table and the web view's shortcut handling run it as they run a menu item's, with or without a menu bar.
//
fn appendStandaloneActionShortcuts(native_app: *NativeApp, allocator: std.mem.Allocator, core: *anyopaque) !void {
    var count: usize = 0;
    const shortcuts = c.ziggy_standalone_action_shortcuts(core, &count);
    for (shortcuts[0..count]) |shortcut| {
        const action = std.mem.span(shortcut.action);
        const parsed = try parseShortcut(action, std.mem.span(shortcut.shortcut));
        try native_app.menu_actions.append(allocator, .{
            .action = try allocator.dupe(u8, action),
            .binding = try shortcutBinding(action, parsed),
        });
    }
}

//
// Runs a menu action. The actions the native app knows are done here, and any other is sent to the core as a menu-action
// message. The core runs the app's item.
//
fn runAction(native_app: *NativeApp, action: []const u8) void {
    const known = actions_lib.fromName(action) orelse {
        sendMenuAction(native_app, action);
        return;
    };
    const web_view = native_app.web_view orelse {
        fatal("the menu action {s} ran before the web view existed", .{action});
    };
    const controller = native_app.controller orelse {
        fatal("the menu action {s} ran before the web view existed", .{action});
    };
    switch (known) {
        .quit => {
            if (c.PostMessageW(native_app.window, c.WM_CLOSE, 0, 0) == 0) {
                fatal("could not post a close to the window, error {d}", .{c.GetLastError()});
            }
        },
        .close_window => {
            if (c.PostMessageW(native_app.window, c.WM_CLOSE, 0, 0) == 0) {
                fatal("could not post a close to the window, error {d}", .{c.GetLastError()});
            }
        },
        .reload => {
            check("Reload", web_view.lpVtbl.*.Reload.?(web_view));
        },
        .toggle_devtools => {
            toggleDevTools(web_view);
        },
        .toggle_fullscreen => {
            toggleFullscreen(native_app);
        },
        .zoom_in => {
            changeZoom(controller, 1);
        },
        .zoom_out => {
            changeZoom(controller, -1);
        },
        .zoom_reset => {
            changeZoom(controller, 0);
        },
        .copy => {
            copySelection(web_view, &native_app.copy_handler.interface);
        },
        .cut => {
            copySelection(web_view, &native_app.cut_handler.interface);
        },
        .paste => {
            pasteClipboard(native_app, web_view);
        },
        .undo, .redo, .select_all => {
            runEditCommand(native_app, web_view, actions_lib.editCommand(known).?);
        },
        .focus_window => {
            focusWindow(native_app);
        },
    }
}

//
// Brings the window to the front, restoring it first when it is minimized, because a second copy of the app was started. Windows
// may refuse to give the foreground to a process that has received no input, in which case the taskbar button flashes instead.
//
fn focusWindow(native_app: *NativeApp) void {
    if (c.IsIconic(native_app.window) != 0) {
        _ = c.ShowWindow(native_app.window, c.SW_RESTORE);
    }
    if (c.SetForegroundWindow(native_app.window) == 0) {
        var flash = std.mem.zeroes(c.FLASHWINFO);
        flash.cbSize = @sizeOf(c.FLASHWINFO);
        flash.hwnd = native_app.window;
        flash.dwFlags = c.FLASHW_ALL | c.FLASHW_TIMERNOFG;
        _ = c.FlashWindowEx(&flash);
    }
}

//
// The search for the developer tools window: the browser process they belong to, and the window once it is found.
//
const DevToolsSearch = struct {
    // The id of the web view's browser process, which owns the developer tools window.
    process_id: c.DWORD,
    // The developer tools window, or null until it is found.
    window: c.HWND,
};

//
// Opens the developer tools, or closes them when they are open. WebView2 can open its developer tools window but has no call
// to close it, so the window is looked for among the visible top level windows of the web view's browser process, by the
// title WebView2 gives it, and sent WM_CLOSE. Looking every time, rather than remembering, keeps the toggle right when the
// user closes the window themselves.
//
fn toggleDevTools(web_view: *c.ICoreWebView2) void {
    var browser_process_id: c.UINT32 = 0;
    check("get_BrowserProcessId", web_view.lpVtbl.*.get_BrowserProcessId.?(web_view, &browser_process_id));
    var search = DevToolsSearch{
        .process_id = browser_process_id,
        .window = null,
    };
    _ = c.EnumWindows(findDevToolsWindow, @bitCast(@intFromPtr(&search)));
    if (search.window) |window| {
        if (c.PostMessageW(window, c.WM_CLOSE, 0, 0) == 0) {
            fatal("could not close the developer tools, error {d}", .{c.GetLastError()});
        }
        return;
    }
    check("OpenDevToolsWindow", web_view.lpVtbl.*.OpenDevToolsWindow.?(web_view));
}

//
// Called by EnumWindows for each top level window: records the window and stops the search when it is the developer tools
// window of the browser process being searched for.
//
fn findDevToolsWindow(window: c.HWND, lparam: c.LPARAM) callconv(.winapi) c.BOOL {
    const search: *DevToolsSearch = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var process_id: c.DWORD = 0;
    _ = c.GetWindowThreadProcessId(window, &process_id);
    if (process_id != search.process_id or c.IsWindowVisible(window) == 0) {
        return 1;
    }
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("DevTools");
    var title: [prefix.len + 1]u16 = undefined;
    const length = c.GetWindowTextW(window, &title, title.len);
    if (length < prefix.len or !std.mem.eql(u16, title[0..prefix.len], prefix)) {
        return 1;
    }
    search.window = window;
    return 0;
}

//
// Sends an action that belongs to the app to the core, as the system message {"kind":"system","name":"menu-action","data":{"action":...}}.
//
fn sendMenuAction(native_app: *NativeApp, action: []const u8) void {
    const core = native_app.core orelse {
        return;
    };
    const message = actions_lib.menuActionMessage(std.heap.c_allocator, action) catch {
        fatal("out of memory sending the menu action {s}", .{action});
    };
    defer std.heap.c_allocator.free(message);
    c.ziggy_send_message(core, message.ptr, message.len);
}

//
// Steps the frontend's zoom up or down by a tenth, or back to 100 percent for a direction of zero.
//
fn changeZoom(controller: *c.ICoreWebView2Controller, direction: i32) void {
    var current: f64 = 1.0;
    check("get_ZoomFactor", controller.lpVtbl.*.get_ZoomFactor.?(controller, &current));
    check("put_ZoomFactor", controller.lpVtbl.*.put_ZoomFactor.?(controller, actions_lib.nextZoom(current, direction)));
}

//
// Runs a script in the frontend, with the handler that receives its result.
//
fn runScript(web_view: *c.ICoreWebView2, script: []const u8, handler: *c.ICoreWebView2ExecuteScriptCompletedHandler) void {
    const allocator = std.heap.c_allocator;
    const wide_script = std.unicode.utf8ToUtf16LeAllocZ(allocator, script) catch {
        fatal("a script to run in the UI is not valid text", .{});
    };
    defer allocator.free(wide_script);
    check("ExecuteScript", web_view.lpVtbl.*.ExecuteScript.?(web_view, wide_script.ptr, handler));
}

//
// Copies the selected text to the clipboard. document.execCommand('copy') and ('cut') are refused to a script, which has no
// user gesture, so the native app reads the selected text with a script it runs in the frontend and puts it on the clipboard
// itself.
//
fn copySelection(web_view: *c.ICoreWebView2, handler: *c.ICoreWebView2ExecuteScriptCompletedHandler) void {
    runScript(web_view, actions_lib.selection_script, handler);
}

//
// Pastes the clipboard into the frontend with the web view's own paste command, as the paste key does, so the paste is an
// undo step of its own. document.execCommand('paste') is refused to a script and WebView2 has no paste call, so the command
// is sent through the DevTools protocol, whose key events can carry editing commands.
//
fn pasteClipboard(native_app: *NativeApp, web_view: *c.ICoreWebView2) void {
    check("CallDevToolsProtocolMethod", web_view.lpVtbl.*.CallDevToolsProtocolMethod.?(
        web_view,
        std.unicode.utf8ToUtf16LeStringLiteral("Input.dispatchKeyEvent"),
        std.unicode.utf8ToUtf16LeStringLiteral("{\"type\":\"keyDown\",\"commands\":[\"paste\"]}"),
        &native_app.paste_handler.interface,
    ));
}

//
// The frontend has been given the clipboard text to paste: checks that it worked.
//
fn pasteInvoke(this: [*c]c.ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, error_code: c.HRESULT, result: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    _ = this;
    _ = result;
    check("pasting", error_code);
    return c.S_OK;
}

//
// The character the key name types as one UTF-16 code unit, which VkKeyScanExW takes, or null for a key that types none and for a
// character that needs two code units.
//
fn press_key_character(key_name: []const u8) ?u16 {
    if (accelerator_lib.is_character_key(key_name)) {
        const code_point = std.unicode.utf8Decode(key_name) catch {
            std.debug.panic("the core wrote a key that is not one UTF-8 character: {s}", .{key_name});
        };
        if (code_point > std.math.maxInt(u16)) {
            return null;
        }
        return @intCast(code_point);
    }
    if (std.mem.eql(u8, key_name, "plus")) {
        return '+';
    }
    if (std.mem.eql(u8, key_name, "minus")) {
        return '-';
    }
    if (std.mem.eql(u8, key_name, "equal")) {
        return '=';
    }
    return null;
}

//
// Sends the core the result of a key press that failed, with the reason built from the format and its arguments.
//
fn press_key_fail(native_app: *NativeApp, reply: u64, comptime format: []const u8, arguments: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, arguments) catch "the key press failed";
    sendResult(native_app, reply, false, text);
}

//
// Presses and releases a key through the web view, for the remote control's press-key command. The native app handles no shortcut
// itself, so every press goes to the page, where the frontend's listener runs the shortcut, and to Chromium's own editing keys.
//
fn press_key(native_app: *NativeApp, reply: u64, key: []const u8) void {
    if (native_app.key_press_reply != null) {
        sendResult(native_app, reply, false, "a key press is already in progress");
        return;
    }
    if (native_app.web_view == null or native_app.controller == null) {
        sendResult(native_app, reply, false, "the web view is not ready");
        return;
    }
    var parsed: c.ziggy_accelerator = undefined;
    if (!c.ziggy_parse_accelerator(key.ptr, key.len, &parsed)) {
        press_key_fail(native_app, reply, "the native app cannot press {s}", .{key});
        return;
    }
    const key_name = std.mem.sliceTo(&parsed.key, 0);
    var layout_shift = false;
    var layout_virtual_key: ?u32 = null;
    if (press_key_character(key_name)) |character| {
        const scan = c.VkKeyScanExW(character, c.GetKeyboardLayout(0));
        if (scan == -1) {
            press_key_fail(native_app, reply, "the keyboard has no key for {s}", .{key});
            return;
        }
        const scan_value: u16 = @bitCast(scan);
        // The high byte has bit 0 for Shift, bit 1 for Ctrl and bit 2 for Alt. AltGr is Ctrl and Alt.
        if (scan_value & 0x0600 != 0) {
            press_key_fail(native_app, reply, "the keyboard types {s} only with Ctrl or Alt held, such as with AltGr, which the native app cannot press", .{key});
            return;
        }
        layout_shift = scan_value & 0x0100 != 0;
        layout_virtual_key = @as(u8, @truncate(scan_value));
    }
    var binding: accelerator_lib.Binding = undefined;
    if (accelerator_lib.bindingFor(parsed.modifiers, key_name)) |found| {
        binding = found;
    }
    else if (layout_virtual_key) |virtual_key| {
        binding = .{
            .modifiers = parsed.modifiers,
            .virtual_key = virtual_key,
            .alternate_virtual_key = 0,
            .shift_optional = true,
        };
    }
    else {
        press_key_fail(native_app, reply, "the native app has no key for {s}", .{key});
        return;
    }
    var modifiers = binding.modifiers;
    if (layout_shift) {
        modifiers |= accelerator_lib.modifier_shift;
    }
    var buffers: [3][256]u8 = undefined;
    var parameter_texts: [3][]const u8 = undefined;
    var count: u32 = 0;
    parameter_texts[count] = press_key_events.key_event_params(&buffers[count], .raw_key_down, binding, key_name, layout_shift) catch |err| {
        press_key_fail(native_app, reply, "the key press could not be written: {s}", .{@errorName(err)});
        return;
    };
    count += 1;
    if (press_key_events.has_char_event(modifiers, key_name)) {
        parameter_texts[count] = press_key_events.key_event_params(&buffers[count], .char, binding, key_name, layout_shift) catch |err| {
            press_key_fail(native_app, reply, "the key press could not be written: {s}", .{@errorName(err)});
            return;
        };
        count += 1;
    }
    parameter_texts[count] = press_key_events.key_event_params(&buffers[count], .key_up, binding, key_name, layout_shift) catch |err| {
        press_key_fail(native_app, reply, "the key press could not be written: {s}", .{@errorName(err)});
        return;
    };
    count += 1;
    for (parameter_texts[0..count], 0..) |text, index| {
        const written = std.unicode.utf8ToUtf16Le(&native_app.key_press_events[index], text) catch {
            press_key_fail(native_app, reply, "the key press could not be written as UTF-16", .{});
            return;
        };
        native_app.key_press_events[index][written] = 0;
    }
    native_app.key_press_event_count = count;
    native_app.key_press_next_event = 0;
    native_app.key_press_reply = reply;
    send_key_press_event(native_app);
}

//
// Sends the next Input.dispatchKeyEvent of the press under way.
//
fn send_key_press_event(native_app: *NativeApp) void {
    const web_view = native_app.web_view.?;
    const parameters: [*c]const c.WCHAR = @ptrCast(&native_app.key_press_events[native_app.key_press_next_event]);
    check("CallDevToolsProtocolMethod", web_view.lpVtbl.*.CallDevToolsProtocolMethod.?(
        web_view,
        std.unicode.utf8ToUtf16LeStringLiteral("Input.dispatchKeyEvent"),
        parameters,
        &native_app.key_press_handler.interface,
    ));
}

//
// The web view has sent one of the press's events: sends the next, or gives the core the press's result after the last.
//
fn press_key_callback(this: [*c]c.ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, error_code: c.HRESULT, result: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    _ = result;
    const handler = DevToolsCallHandler.fromInterface(this);
    const native_app = handler.native_app;
    const reply = native_app.key_press_reply orelse {
        return c.S_OK;
    };
    if (error_code < 0) {
        native_app.key_press_reply = null;
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Input.dispatchKeyEvent failed, HRESULT {d}", .{error_code}) catch "Input.dispatchKeyEvent failed";
        sendResult(native_app, reply, false, text);
        return c.S_OK;
    }
    native_app.key_press_next_event += 1;
    if (native_app.key_press_next_event >= native_app.key_press_event_count) {
        native_app.key_press_reply = null;
        sendResult(native_app, reply, true, "");
        return c.S_OK;
    }
    send_key_press_event(native_app);
    return c.S_OK;
}

//
// Puts text on the clipboard, replacing what it held.
//
fn setClipboardText(native_app: *NativeApp, text: []const u8) void {
    const allocator = std.heap.c_allocator;
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, text) catch {
        fatal("the text to copy is not valid UTF-8", .{});
    };
    defer allocator.free(wide);
    const bytes = (wide.len + 1) * @sizeOf(u16);
    const memory = c.GlobalAlloc(c.GMEM_MOVEABLE, bytes) orelse {
        fatal("GlobalAlloc failed copying to the clipboard, error {d}", .{c.GetLastError()});
    };
    const locked = c.GlobalLock(memory) orelse {
        fatal("GlobalLock failed copying to the clipboard, error {d}", .{c.GetLastError()});
    };
    @memcpy(@as([*]u8, @ptrCast(locked))[0..bytes], std.mem.sliceAsBytes(wide.ptr[0 .. wide.len + 1]));
    _ = c.GlobalUnlock(memory);
    if (c.OpenClipboard(native_app.window) == 0) {
        _ = c.GlobalFree(memory);
        std.debug.print("ziggy native app: could not open the clipboard to copy, error {d}\n", .{c.GetLastError()});
        return;
    }
    defer _ = c.CloseClipboard();
    if (c.EmptyClipboard() == 0) {
        _ = c.GlobalFree(memory);
        fatal("EmptyClipboard failed, error {d}", .{c.GetLastError()});
    }
    if (c.SetClipboardData(c.CF_UNICODETEXT, memory) == null) {
        _ = c.GlobalFree(memory);
        fatal("SetClipboardData failed, error {d}", .{c.GetLastError()});
    }
}

//
// The frontend has returned the selected text: puts it on the clipboard. Nothing selected leaves the clipboard as it was.
//
fn takeSelection(native_app: *NativeApp, error_code: c.HRESULT, result: [*c]const c.WCHAR) bool {
    check("reading the selected text", error_code);
    const allocator = std.heap.c_allocator;
    const json = std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.span(@as([*:0]const u16, @ptrCast(result)))) catch {
        fatal("the selected text cannot be converted to UTF-8", .{});
    };
    defer allocator.free(json);
    const text = actions_lib.selectionText(allocator, json) catch |err| {
        fatal("the UI gave a selection that is not a string: {s}", .{@errorName(err)});
    };
    defer allocator.free(text);
    if (text.len == 0) {
        return false;
    }
    setClipboardText(native_app, text);
    return true;
}

//
// The frontend has returned the selected text for a copy: puts it on the clipboard.
//
fn copyInvoke(this: [*c]c.ICoreWebView2ExecuteScriptCompletedHandler, error_code: c.HRESULT, result: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    _ = takeSelection(ScriptExecutedHandler.fromInterface(this).native_app, error_code, result);
    return c.S_OK;
}

//
// The frontend has returned the selected text for a cut: puts it on the clipboard and deletes it from the frontend.
//
fn cutInvoke(this: [*c]c.ICoreWebView2ExecuteScriptCompletedHandler, error_code: c.HRESULT, result: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    const native_app = ScriptExecutedHandler.fromInterface(this).native_app;
    if (takeSelection(native_app, error_code, result)) {
        runEditCommand(native_app, native_app.web_view.?, "delete");
    }
    return c.S_OK;
}

//
// Ends the screenshot being made, on the UI thread: sends the core the reason its call failed (null when the file was written),
// releases the stream the capture was written to and forgets the screenshot.
//
fn finishScreenshot(native_app: *NativeApp, failure: ?[]u8) void {
    const reply = native_app.screenshot_reply.?;
    if (failure) |reason| {
        sendResult(native_app, reply, false, reason);
        std.heap.c_allocator.free(reason);
    }
    else {
        sendResult(native_app, reply, true, "");
    }
    if (native_app.screenshot_stream) |stream| {
        _ = stream.lpVtbl.*.Release.?(stream);
        native_app.screenshot_stream = null;
    }
    if (native_app.screenshot_path) |path| {
        std.heap.c_allocator.free(path);
        native_app.screenshot_path = null;
    }
    native_app.screenshot_reply = null;
}

//
// Formats the reason a screenshot failed, for finishScreenshot.
//
fn screenshotReason(comptime format: []const u8, arguments: anytype) []u8 {
    return std.fmt.allocPrint(std.heap.c_allocator, format, arguments) catch @panic("out of memory describing a screenshot failure");
}

//
// Runs on the UI thread: starts a capture of the window into a memory stream, for the core's call. WebView2 calls capturePreviewInvoke
// when it is done, and the result is sent then.
//
fn startScreenshot(native_app: *NativeApp, reply: u64, output_path: []const u8) void {
    if (native_app.screenshot_reply != null) {
        sendResult(native_app, reply, false, "another screenshot is still being made");
        return;
    }
    const web_view = native_app.web_view orelse {
        sendResult(native_app, reply, false, "the window has no web view yet");
        return;
    };
    const wide_path = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, output_path) catch {
        sendResult(native_app, reply, false, "the path of the screenshot is not valid text");
        return;
    };
    native_app.screenshot_reply = reply;
    native_app.screenshot_path = wide_path;
    var stream: ?*c.IStream = null;
    const stream_result = c.CreateStreamOnHGlobal(null, 1, &stream);
    if (stream_result < 0 or stream == null) {
        finishScreenshot(native_app, screenshotReason("could not make a stream for the screenshot, HRESULT 0x{x}", .{@as(u32, @bitCast(stream_result))}));
        return;
    }
    native_app.screenshot_stream = stream;
    const capture_result = web_view.lpVtbl.*.CapturePreview.?(web_view, c.COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, stream, &native_app.capture_handler.interface);
    if (capture_result < 0) {
        finishScreenshot(native_app, screenshotReason("CapturePreview failed, HRESULT 0x{x}", .{@as(u32, @bitCast(capture_result))}));
    }
}

//
// WebView2 has captured the window into the stream: writes the stream's PNG to the screenshot's file and sends the core the result of its call.
//
fn capturePreviewInvoke(this: [*c]c.ICoreWebView2CapturePreviewCompletedHandler, error_code: c.HRESULT) callconv(.c) c.HRESULT {
    const native_app = CapturePreviewHandler.fromInterface(this).native_app;
    if (native_app.screenshot_reply == null) {
        fatal("WebView2 finished a capture that was not requested", .{});
    }
    if (error_code < 0) {
        finishScreenshot(native_app, screenshotReason("the capture failed, HRESULT 0x{x}", .{@as(u32, @bitCast(error_code))}));
        return c.S_OK;
    }
    finishScreenshot(native_app, writeCapture(native_app.screenshot_stream.?, native_app.screenshot_path.?));
    return c.S_OK;
}

//
// Writes everything in a memory stream to a file, and returns null when it worked or the reason it did not.
//
fn writeCapture(stream: *c.IStream, path: [:0]const u16) ?[]u8 {
    var memory: c.HGLOBAL = null;
    const memory_result = c.GetHGlobalFromStream(stream, &memory);
    if (memory_result < 0) {
        return screenshotReason("could not read the capture, HRESULT 0x{x}", .{@as(u32, @bitCast(memory_result))});
    }
    // The memory can be larger than what was written to the stream, so the stream reports how much of it is the picture.
    var status = std.mem.zeroes(c.STATSTG);
    const status_result = stream.lpVtbl.*.Stat.?(stream, &status, c.STATFLAG_NONAME);
    if (status_result < 0) {
        return screenshotReason("could not measure the capture, HRESULT 0x{x}", .{@as(u32, @bitCast(status_result))});
    }
    const bytes: [*]const u8 = @ptrCast(c.GlobalLock(memory) orelse {
        return screenshotReason("could not lock the capture's memory, error {d}", .{c.GetLastError()});
    });
    defer _ = c.GlobalUnlock(memory);
    const file = c.CreateFileW(path.ptr, c.GENERIC_WRITE, 0, null, c.CREATE_ALWAYS, c.FILE_ATTRIBUTE_NORMAL, null);
    if (file == c.INVALID_HANDLE_VALUE) {
        return screenshotReason("could not create the screenshot file, error {d}", .{c.GetLastError()});
    }
    defer _ = c.CloseHandle(file);
    const total: usize = @intCast(status.cbSize.QuadPart);
    var written: usize = 0;
    while (written < total) {
        var count: c.DWORD = 0;
        const chunk: c.DWORD = @intCast(@min(total - written, 1 << 20));
        if (c.WriteFile(file, bytes + written, chunk, &count, null) == 0) {
            return screenshotReason("could not write the screenshot file, error {d}", .{c.GetLastError()});
        }
        written += count;
    }
    return null;
}

//
// Runs an editing command in the frontend with document.execCommand, because WebView2 has no editing commands of its own.
//
fn runEditCommand(native_app: *NativeApp, web_view: *c.ICoreWebView2, command: []const u8) void {
    var script_buffer: [96]u8 = undefined;
    const script = std.fmt.bufPrint(&script_buffer, "document.execCommand('{s}');", .{command}) catch {
        fatal("the editing command {s} is too long", .{command});
    };
    var wide_buffer: [96:0]u16 = undefined;
    const wide_length = std.unicode.utf8ToUtf16Le(&wide_buffer, script) catch {
        fatal("the editing command {s} is not valid text", .{command});
    };
    wide_buffer[wide_length] = 0;
    check("ExecuteScript", web_view.lpVtbl.*.ExecuteScript.?(web_view, &wide_buffer, &native_app.script_executed_handler.interface));
}

//
// Switches the window between full screen and what it was: without the title bar, borders and menu bar, covering the
// monitor it is on, and then restoring its style, menu and its previous place and state (including maximized).
//
fn toggleFullscreen(native_app: *NativeApp) void {
    if (!native_app.fullscreen) {
        native_app.saved_placement.length = @sizeOf(c.WINDOWPLACEMENT);
        if (c.GetWindowPlacement(native_app.window, &native_app.saved_placement) == 0) {
            fatal("GetWindowPlacement failed, error {d}", .{c.GetLastError()});
        }
        var monitor_info = std.mem.zeroes(c.MONITORINFO);
        monitor_info.cbSize = @sizeOf(c.MONITORINFO);
        if (c.GetMonitorInfoW(c.MonitorFromWindow(native_app.window, c.MONITOR_DEFAULTTONEAREST), &monitor_info) == 0) {
            fatal("GetMonitorInfo failed, error {d}", .{c.GetLastError()});
        }
        _ = c.SetWindowLongPtrW(native_app.window, c.GWL_STYLE, @as(c.LONG_PTR, @intCast(window_style & ~@as(c.DWORD, c.WS_OVERLAPPEDWINDOW))) | c.WS_VISIBLE);
        _ = c.SetMenu(native_app.window, null);
        const bounds = monitor_info.rcMonitor;
        if (c.SetWindowPos(native_app.window, null, bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top, c.SWP_NOOWNERZORDER | c.SWP_FRAMECHANGED) == 0) {
            fatal("SetWindowPos failed going full screen, error {d}", .{c.GetLastError()});
        }
        native_app.fullscreen = true;
        return;
    }
    _ = c.SetWindowLongPtrW(native_app.window, c.GWL_STYLE, @as(c.LONG_PTR, @intCast(window_style)) | c.WS_VISIBLE);
    if (native_app.menu_bar != null) {
        _ = c.SetMenu(native_app.window, native_app.menu_bar);
    }
    if (c.SetWindowPlacement(native_app.window, &native_app.saved_placement) == 0) {
        fatal("SetWindowPlacement failed, error {d}", .{c.GetLastError()});
    }
    if (c.SetWindowPos(native_app.window, null, 0, 0, 0, 0, c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOZORDER | c.SWP_NOOWNERZORDER | c.SWP_FRAMECHANGED) == 0) {
        fatal("SetWindowPos failed leaving full screen, error {d}", .{c.GetLastError()});
    }
    native_app.fullscreen = false;
}

//
// A key was pressed with the keyboard inside the web view, before the frontend sees it. The frontend runs every shortcut, so the
// native app handles none and the key goes on to the page.
//
fn acceleratorInvoke(this: [*c]c.ICoreWebView2AcceleratorKeyPressedEventHandler, sender: [*c]c.ICoreWebView2Controller, args: [*c]c.ICoreWebView2AcceleratorKeyPressedEventArgs) callconv(.c) c.HRESULT {
    _ = this;
    _ = sender;
    _ = args;
    return c.S_OK;
}

//
// Runs on the UI thread: shows a file dialog for the core's call, or, while one is showing, keeps the call until it closes. A dialog
// runs its own message loop, so the window and the web view keep working while it is open, and the core's calls that come meanwhile are
// taken in that loop.
//
fn askForPick(native_app: *NativeApp, reply: u64, pick: native_message.PickPaths) !void {
    const allocator = std.heap.c_allocator;
    const pick_kind = pickers_lib.kindFromInt(pick.kind) orelse {
        sendResult(native_app, reply, false, "UnknownDialogKind");
        return;
    };
    const title = try std.unicode.utf8ToUtf16LeAllocZ(allocator, pick.title orelse pickers_lib.defaultTitle(pick_kind));
    errdefer allocator.free(title);
    const initial_name: ?[:0]u16 = if (pick.initial_name) |name| try std.unicode.utf8ToUtf16LeAllocZ(allocator, name) else null;
    errdefer if (initial_name) |name| allocator.free(name);
    try native_app.queued_picks.append(allocator, .{
        .reply = reply,
        .pick_kind = pick_kind,
        .title = title,
        .initial_name = initial_name,
    });
    if (native_app.open_dialog != null) {
        return;
    }
    // One dialog at a time, oldest first, until none is queued. A result is sent here only while the core exists.
    while (native_app.queued_picks.items.len > 0) {
        const queued = native_app.queued_picks.orderedRemove(0);
        defer freeQueuedPick(queued);
        const paths = showPicker(native_app, allocator, queued) catch |err| {
            sendResult(native_app, queued.reply, false, @errorName(err));
            continue;
        };
        defer allocator.free(paths);
        sendResult(native_app, queued.reply, true, paths);
    }
}

//
// Frees a dialog that waited.
//
fn freeQueuedPick(queued: QueuedPick) void {
    std.heap.c_allocator.free(queued.title);
    if (queued.initial_name) |name| {
        std.heap.c_allocator.free(name);
    }
}


//
// The HRESULT a dialog's Show returns when the user cancels it.
//
const hresult_cancelled: c.HRESULT = @bitCast(@as(u32, 0x800704C7));

//
// Shows a Common Item Dialog and returns the JSON array of what the user chose, "[]" when the user cancelled. The caller owns
// the result.
//
fn showPicker(native_app: *NativeApp, allocator: std.mem.Allocator, pick: QueuedPick) ![]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| {
            allocator.free(path);
        }
        paths.deinit(allocator);
    }
    if (pick.pick_kind == .save_file) {
        var save_dialog: ?*c.IFileSaveDialog = null;
        check("CoCreateInstance(FileSaveDialog)", c.CoCreateInstance(&c.CLSID_FileSaveDialog, null, c.CLSCTX_INPROC_SERVER, &c.IID_IFileSaveDialog, @ptrCast(&save_dialog)));
        const dialog = save_dialog orelse {
            return error.DialogMissing;
        };
        defer _ = dialog.lpVtbl.*.Release.?(dialog);
        var options: c.FILEOPENDIALOGOPTIONS = 0;
        check("GetOptions", dialog.lpVtbl.*.GetOptions.?(dialog, &options));
        check("SetOptions", dialog.lpVtbl.*.SetOptions.?(dialog, pickers_lib.dialogOptions(pick.pick_kind, options)));
        check("SetTitle", dialog.lpVtbl.*.SetTitle.?(dialog, pick.title.ptr));
        if (pick.initial_name) |name| {
            check("SetFileName", dialog.lpVtbl.*.SetFileName.?(dialog, name.ptr));
        }
        native_app.open_dialog = @ptrCast(dialog);
        defer native_app.open_dialog = null;
        const shown = dialog.lpVtbl.*.Show.?(dialog, native_app.window);
        if (shown == hresult_cancelled) {
            return pickers_lib.pathsJson(allocator, &.{});
        }
        check("Show", shown);
        var item: ?*c.IShellItem = null;
        check("GetResult", dialog.lpVtbl.*.GetResult.?(dialog, @ptrCast(&item)));
        try paths.append(allocator, try itemPath(allocator, item orelse return error.DialogGaveNoItem));
        return pickers_lib.pathsJson(allocator, paths.items);
    }
    var open_dialog: ?*c.IFileOpenDialog = null;
    check("CoCreateInstance(FileOpenDialog)", c.CoCreateInstance(&c.CLSID_FileOpenDialog, null, c.CLSCTX_INPROC_SERVER, &c.IID_IFileOpenDialog, @ptrCast(&open_dialog)));
    const dialog = open_dialog orelse {
        return error.DialogMissing;
    };
    defer _ = dialog.lpVtbl.*.Release.?(dialog);
    var options: c.FILEOPENDIALOGOPTIONS = 0;
    check("GetOptions", dialog.lpVtbl.*.GetOptions.?(dialog, &options));
    check("SetOptions", dialog.lpVtbl.*.SetOptions.?(dialog, pickers_lib.dialogOptions(pick.pick_kind, options)));
    check("SetTitle", dialog.lpVtbl.*.SetTitle.?(dialog, pick.title.ptr));
    native_app.open_dialog = @ptrCast(dialog);
    defer native_app.open_dialog = null;
    const shown = dialog.lpVtbl.*.Show.?(dialog, native_app.window);
    if (shown == hresult_cancelled) {
        return pickers_lib.pathsJson(allocator, &.{});
    }
    check("Show", shown);
    var results: ?*c.IShellItemArray = null;
    check("GetResults", dialog.lpVtbl.*.GetResults.?(dialog, @ptrCast(&results)));
    const chosen = results orelse {
        return error.DialogGaveNoItem;
    };
    defer _ = chosen.lpVtbl.*.Release.?(chosen);
    var count: c.DWORD = 0;
    check("GetCount", chosen.lpVtbl.*.GetCount.?(chosen, &count));
    var index: c.DWORD = 0;
    while (index < count) : (index += 1) {
        var item: ?*c.IShellItem = null;
        check("GetItemAt", chosen.lpVtbl.*.GetItemAt.?(chosen, index, @ptrCast(&item)));
        try paths.append(allocator, try itemPath(allocator, item orelse return error.DialogGaveNoItem));
    }
    return pickers_lib.pathsJson(allocator, paths.items);
}

//
// Returns the file system path of a chosen item as UTF-8 and lets go of the item. The caller owns the result.
//
fn itemPath(allocator: std.mem.Allocator, item: *c.IShellItem) ![]u8 {
    defer _ = item.lpVtbl.*.Release.?(item);
    var wide: [*c]c.WCHAR = null;
    check("GetDisplayName", item.lpVtbl.*.GetDisplayName.?(item, c.SIGDN_FILESYSPATH, &wide));
    defer c.CoTaskMemFree(wide);
    return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.span(@as([*:0]const u16, @ptrCast(wide))));
}

//
// WebView2 has created its environment: creates the controller of the window with it.
//
fn environmentInvoke(this: [*c]c.ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, error_code: c.HRESULT, environment: [*c]c.ICoreWebView2Environment) callconv(.c) c.HRESULT {
    const native_app = EnvironmentHandler.fromInterface(this).native_app;
    if (native_app.closing) {
        return c.S_OK;
    }
    check("creating the WebView2 environment (is the WebView2 runtime installed?)", error_code);
    if (environment == null) {
        fatal("WebView2 gave no environment", .{});
    }
    _ = environment.*.lpVtbl.*.AddRef.?(environment);
    native_app.environment = environment;
    check("CreateCoreWebView2Controller", environment.*.lpVtbl.*.CreateCoreWebView2Controller.?(environment, native_app.window, &native_app.controller_handler.interface));
    return c.S_OK;
}

//
// WebView2 has created the controller of the window: sets up the web view.
//
fn controllerInvoke(this: [*c]c.ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, error_code: c.HRESULT, controller: [*c]c.ICoreWebView2Controller) callconv(.c) c.HRESULT {
    const native_app = ControllerHandler.fromInterface(this).native_app;
    if (native_app.closing) {
        return c.S_OK;
    }
    check("creating the WebView2 controller", error_code);
    if (controller == null) {
        fatal("WebView2 gave no controller", .{});
    }
    onControllerCreated(native_app, controller);
    return c.S_OK;
}

//
// The app's own page has finished loading. With no splash it is shown at once. With one it stays hidden under the splash picture
// until the frontend sends frontend-ready, which is the frontend saying its own splash overlay has painted over the real UI.
//
fn mainNavigationCompletedInvoke(this: [*c]c.ICoreWebView2NavigationCompletedEventHandler, sender: [*c]c.ICoreWebView2, args: [*c]c.ICoreWebView2NavigationCompletedEventArgs) callconv(.c) c.HRESULT {
    _ = sender;
    _ = args;
    const native_app = NavigationCompletedHandler.fromInterface(this).native_app;
    if (native_app.closing) {
        return c.S_OK;
    }
    if (!splash.configured) {
        if (native_app.controller) |controller| {
            check("put_IsVisible", controller.lpVtbl.*.put_IsVisible.?(controller, 1));
        }
    }
    return c.S_OK;
}

//
// The undocumented messages Windows sends a window to draw its menu bar, which a window can answer to draw the bar itself. A
// UAHMENU, which the first gives, starts with the menu and then the device context of the window's frame; a UAHDRAWMENUITEM,
// which the second gives, starts with a DRAWITEMSTRUCT.
//
const WM_UAHDRAWMENU: c.UINT = 0x0091;
const WM_UAHDRAWMENUITEM: c.UINT = 0x0092;
const UahMenu = extern struct {
    menu: c.HMENU,
    device_context: c.HDC,
    flags: c.DWORD,
};

//
// With a splash, the window paints its own menu bar in the menu cover's colour from its first frame, labels and all, as the Linux cover hides it. A
// Win32 menu bar is in the window's frame, which no child window can cover, Windows paints it in its theme's colours whatever
// background the menu asks for, and a window of its own over it was shown a frame after the window.
//
fn startMenuBarCovered(native_app: *NativeApp) void {
    if (!splash.configured or native_app.menu_bar == null) {
        return;
    }
    native_app.menu_bar_covered = true;
}

//
// Answers WM_UAHDRAWMENU while the menu bar is covered: fills the whole bar. Returns false when the menu bar is drawn as usual.
//
fn paintMenuBarCovered(native_app: *NativeApp, lparam: c.LPARAM) bool {
    if (!native_app.menu_bar_covered) {
        return false;
    }
    const menu: *const UahMenu = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var info = std.mem.zeroes(MenuBarInfo);
    info.cbSize = @sizeOf(MenuBarInfo);
    // -3 is OBJID_MENU, the window's menu bar.
    if (GetMenuBarInfo(native_app.window, -3, 0, &info) == 0) {
        fatal("GetMenuBarInfo failed, error {d}", .{c.GetLastError()});
    }
    var window_rect: c.RECT = undefined;
    if (c.GetWindowRect(native_app.window, &window_rect) == 0) {
        fatal("GetWindowRect failed, error {d}", .{c.GetLastError()});
    }
    // The bar is in screen coordinates and the device context is the window's, frame included.
    var bar = info.rcBar;
    _ = c.OffsetRect(&bar, -window_rect.left, -window_rect.top);
    _ = FillRect(menu.device_context, &bar, native_app.menu_cover_brush);
    return true;
}

//
// While the menu bar is covered, paints over the one-pixel line Windows draws under the menu bar with its frame, which the menu bar's
// own drawing does not reach: the recordings showed it as a light line between the covered bar and the splash. Called after Windows
// has painted the frame, in the same message, so the line is never seen.
//
fn paintMenuBarLineCovered(native_app: *NativeApp) void {
    if (!native_app.menu_bar_covered) {
        return;
    }
    var info = std.mem.zeroes(MenuBarInfo);
    info.cbSize = @sizeOf(MenuBarInfo);
    // -3 is OBJID_MENU, the window's menu bar.
    if (GetMenuBarInfo(native_app.window, -3, 0, &info) == 0) {
        fatal("GetMenuBarInfo failed, error {d}", .{c.GetLastError()});
    }
    var window_rect: c.RECT = undefined;
    if (c.GetWindowRect(native_app.window, &window_rect) == 0) {
        fatal("GetWindowRect failed, error {d}", .{c.GetLastError()});
    }
    // The line is the row just below the bar. The bar is in screen coordinates and the window's device context includes the frame.
    var line = c.RECT{ .left = info.rcBar.left, .top = info.rcBar.bottom, .right = info.rcBar.right, .bottom = info.rcBar.bottom + 1 };
    _ = c.OffsetRect(&line, -window_rect.left, -window_rect.top);
    const device_context = c.GetWindowDC(native_app.window) orelse {
        fatal("GetWindowDC failed", .{});
    };
    _ = FillRect(device_context, &line, native_app.menu_cover_brush);
    _ = c.ReleaseDC(native_app.window, device_context);
}

//
// Answers WM_UAHDRAWMENUITEM while the menu bar is covered: fills the item, with no label. Returns false when the item is drawn as
// usual.
//
fn paintMenuItemCovered(native_app: *NativeApp, lparam: c.LPARAM) bool {
    if (!native_app.menu_bar_covered) {
        return false;
    }
    const item: *const c.DRAWITEMSTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    _ = FillRect(item.hDC, &item.rcItem, native_app.menu_cover_brush);
    return true;
}

//
// Shows the menu cover, a window in the cover's colour owned by the app's window so it stays above it, over the covered menu bar, and once the desktop
// has composed it gives the menu bar back to Windows under it. The cover then fades by its transparency, as the Linux cover does.
// Shown late, it shows the same colour as the bar under it.
//
fn addMenuCover(native_app: *NativeApp) void {
    const cover = c.CreateWindowExW(
        c.WS_EX_LAYERED | c.WS_EX_TRANSPARENT | c.WS_EX_NOACTIVATE | c.WS_EX_TOOLWINDOW,
        menu_cover_class_name.ptr,
        null,
        c.WS_POPUP,
        0,
        0,
        0,
        0,
        native_app.window,
        null,
        c.GetModuleHandleW(null),
        null,
    ) orelse {
        fatal("the menu cover window could not be created, error {d}", .{c.GetLastError()});
    };
    if (c.SetLayeredWindowAttributes(cover, 0, 255, c.LWA_ALPHA) == 0) {
        fatal("SetLayeredWindowAttributes failed for the menu cover, error {d}", .{c.GetLastError()});
    }
    native_app.menu_cover = cover;
    placeMenuCover(native_app);
    _ = c.ShowWindow(cover, c.SW_SHOWNOACTIVATE);
    if (c.RedrawWindow(cover, null, null, c.RDW_INVALIDATE | c.RDW_ERASE | c.RDW_UPDATENOW) == 0) {
        fatal("RedrawWindow failed for the menu cover", .{});
    }
    // Two passes of the desktop's composition: the cover was a frame late when shown with the window.
    _ = c.DwmFlush();
    _ = c.DwmFlush();
    native_app.menu_bar_covered = false;
    _ = c.DrawMenuBar(native_app.window);
}

//
// Moves the menu cover onto the menu bar, which moves with the window.
//
fn placeMenuCover(native_app: *NativeApp) void {
    const cover = native_app.menu_cover orelse {
        return;
    };
    var info = std.mem.zeroes(MenuBarInfo);
    info.cbSize = @sizeOf(MenuBarInfo);
    // -3 is OBJID_MENU, the window's menu bar.
    if (GetMenuBarInfo(native_app.window, -3, 0, &info) == 0) {
        fatal("GetMenuBarInfo failed, error {d}", .{c.GetLastError()});
    }
    const bar = info.rcBar;
    // One row taller than the bar, to cover the line Windows draws under it (paintMenuBarLineCovered).
    if (c.SetWindowPos(cover, null, bar.left, bar.top, bar.right - bar.left, bar.bottom - bar.top + 1, c.SWP_NOACTIVATE | c.SWP_NOZORDER) == 0) {
        fatal("SetWindowPos failed for the menu cover, error {d}", .{c.GetLastError()});
    }
}

//
// Destroys the menu cover, showing the menu bar under it.
//
fn destroyMenuCover(native_app: *NativeApp) void {
    const cover = native_app.menu_cover orelse {
        return;
    };
    native_app.menu_cover = null;
    if (c.DestroyWindow(cover) == 0) {
        fatal("DestroyWindow failed for the menu cover, error {d}", .{c.GetLastError()});
    }
}

//
// The frontend's splash-fading message: its splash overlay has started to fade over the duration, so the cover over the menu bar fades
// out over the same time on the same curve. A duration of 0 ends it at once.
//
fn startMenuCoverFade(native_app: *NativeApp, duration_milliseconds: u32) void {
    // The frontend's overlay, at full opacity, shows the splash under the picture, so the picture goes now.
    destroySplashPicture(native_app);
    if (!native_app.menu_bar_covered) {
        return;
    }
    if (duration_milliseconds == 0) {
        native_app.menu_bar_covered = false;
        _ = c.DrawMenuBar(native_app.window);
        return;
    }
    native_app.menu_cover_fade_started = c.GetTickCount64();
    native_app.menu_cover_fade_duration = duration_milliseconds;
    addMenuCover(native_app);
    if (c.SetTimer(native_app.window, menu_cover_timer, 16, null) == 0) {
        fatal("SetTimer failed, error {d}", .{c.GetLastError()});
    }
}

//
// One step of the menu cover's fade, on its timer: sets its opacity for the time gone, and destroys it once the fade is over.
//
fn stepMenuCoverFade(native_app: *NativeApp) void {
    const cover = native_app.menu_cover orelse {
        _ = c.KillTimer(native_app.window, menu_cover_timer);
        return;
    };
    const elapsed = c.GetTickCount64() - native_app.menu_cover_fade_started;
    const progress = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(native_app.menu_cover_fade_duration));
    if (progress >= 1.0) {
        _ = c.KillTimer(native_app.window, menu_cover_timer);
        destroyMenuCover(native_app);
        return;
    }
    const alpha: u8 = @intFromFloat(@round(255.0 * (1.0 - splash_fade.fadeEasing(progress))));
    if (c.SetLayeredWindowAttributes(cover, 0, alpha, c.LWA_ALPHA) == 0) {
        fatal("SetLayeredWindowAttributes failed for the menu cover, error {d}", .{c.GetLastError()});
    }
}

//
// The frontend's frontend-ready message: the app's web view, with the frontend's own splash overlay painted in it, is shown under the
// splash picture, and the frontend is told the app is showing so it can fade its overlay. The picture goes as the fade starts
// (startMenuCoverFade), by when the web view has drawn under it.
//
fn revealAppView(native_app: *NativeApp) void {
    if (!splash.configured) {
        return;
    }
    // The picture goes above the web view's window, which WebView2 made after it, before that window is shown. Shown first, it
    // drew one frame of its default background, the theme's, over the picture before the picture was raised.
    keepSplashPictureOnTop(native_app);
    if (native_app.controller) |controller| {
        check("put_IsVisible", controller.lpVtbl.*.put_IsVisible.?(controller, 1));
    }
    deliverToWebView(native_app, "{\"kind\":\"app\",\"data\":{\"type\":\"frontend-visible\"}}");
}

//
// Puts the splash picture above the web view's window, which WebView2 made after it.
//
fn keepSplashPictureOnTop(native_app: *NativeApp) void {
    const picture = native_app.splash_picture orelse {
        return;
    };
    if (c.SetWindowPos(picture, c.HWND_TOP, 0, 0, 0, 0, c.SWP_NOMOVE | c.SWP_NOSIZE | c.SWP_NOACTIVATE) == 0) {
        fatal("SetWindowPos failed for the splash picture, error {d}", .{c.GetLastError()});
    }
}

//
// Shows the splash picture over the window's client area, where the web view is, before the window is first shown. It is a child
// window, so it stays over the web view's own window until it is destroyed.
//
fn addSplashPicture(native_app: *NativeApp) void {
    if (!splash.configured) {
        return;
    }
    var bounds: c.RECT = undefined;
    if (c.GetClientRect(native_app.window, &bounds) == 0) {
        fatal("GetClientRect failed, error {d}", .{c.GetLastError()});
    }
    const picture = c.CreateWindowExW(
        0,
        splash_picture_class_name.ptr,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        0,
        0,
        bounds.right - bounds.left,
        bounds.bottom - bounds.top,
        native_app.window,
        null,
        c.GetModuleHandleW(null),
        native_app,
    ) orelse {
        fatal("the splash picture window could not be created, error {d}", .{c.GetLastError()});
    };
    native_app.splash_picture = picture;
    keepSplashPictureOnTop(native_app);
}

//
// The splash picture's window procedure: paints the splash.
//
fn splashPictureProc(window: c.HWND, message: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    if (message == c.WM_NCCREATE) {
        const create: *const c.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
        _ = c.SetWindowLongPtrW(window, c.GWLP_USERDATA, @intCast(@intFromPtr(create.lpCreateParams)));
        return c.DefWindowProcW(window, message, wparam, lparam);
    }
    const native_app = nativeAppOf(window) orelse {
        return c.DefWindowProcW(window, message, wparam, lparam);
    };
    switch (message) {
        // The paint covers every pixel, so erasing first would only show the erase colour for a moment.
        c.WM_ERASEBKGND => return 1,
        c.WM_PAINT => {
            paintSplash(native_app, window);
            return 0;
        },
        else => return c.DefWindowProcW(window, message, wparam, lparam),
    }
}

//
// Destroys the splash picture, showing the web view under it.
//
fn destroySplashPicture(native_app: *NativeApp) void {
    const picture = native_app.splash_picture orelse {
        return;
    };
    native_app.splash_picture = null;
    if (c.DestroyWindow(picture) == 0) {
        fatal("DestroyWindow failed for the splash picture, error {d}", .{c.GetLastError()});
    }
}

//
// Records the files that came with a message from the frontend, which WebView2 gives the native side as objects with real
// paths, as a drop with the core.
//
fn recordPostedFiles(core: ?*anyopaque, args: [*c]c.ICoreWebView2WebMessageReceivedEventArgs) void {
    var args2: ?*c.ICoreWebView2WebMessageReceivedEventArgs2 = null;
    check("QueryInterface for the message arguments with objects", args.*.lpVtbl.*.QueryInterface.?(args, &c.IID_ICoreWebView2WebMessageReceivedEventArgs2, @ptrCast(&args2)));
    defer _ = args2.?.lpVtbl.*.Release.?(args2.?);
    var objects: [*c]c.ICoreWebView2ObjectCollectionView = null;
    check("get_AdditionalObjects", args2.?.lpVtbl.*.get_AdditionalObjects.?(args2.?, &objects));
    if (objects == null) {
        return;
    }
    defer _ = objects.*.lpVtbl.*.Release.?(objects);
    var count: c.UINT = 0;
    check("get_Count", objects.*.lpVtbl.*.get_Count.?(objects, &count));
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| {
            std.heap.c_allocator.free(path);
        }
        paths.deinit(std.heap.c_allocator);
    }
    var index: c.UINT = 0;
    while (index < count) : (index += 1) {
        var object: [*c]c.IUnknown = null;
        check("GetValueAtIndex", objects.*.lpVtbl.*.GetValueAtIndex.?(objects, index, &object));
        defer _ = object.*.lpVtbl.*.Release.?(object);
        var file: ?*c.ICoreWebView2File = null;
        if (object.*.lpVtbl.*.QueryInterface.?(object, &c.IID_ICoreWebView2File, @ptrCast(&file)) < 0) {
            // An object that is not a file is not part of a drop.
            continue;
        }
        defer _ = file.?.lpVtbl.*.Release.?(file.?);
        var wide: [*c]c.WCHAR = null;
        check("get_Path", file.?.lpVtbl.*.get_Path.?(file.?, &wide));
        paths.append(std.heap.c_allocator, takeAddress(wide)) catch @panic("out of memory recording a drop");
    }
    const json = std.json.Stringify.valueAlloc(std.heap.c_allocator, paths.items, .{}) catch @panic("out of memory recording a drop");
    defer std.heap.c_allocator.free(json);
    if (!c.ziggy_files_dropped(core, json.ptr, json.len)) {
        std.debug.print("could not record the dropped files: {s}\n", .{json});
    }
}

//
// A message from the frontend: hands it to the core.
//
fn webMessageInvoke(this: [*c]c.ICoreWebView2WebMessageReceivedEventHandler, sender: [*c]c.ICoreWebView2, args: [*c]c.ICoreWebView2WebMessageReceivedEventArgs) callconv(.c) c.HRESULT {
    _ = sender;
    const native_app = WebMessageHandler.fromInterface(this).native_app;
    const core = native_app.core orelse {
        return c.S_OK;
    };
    var wide: [*c]c.WCHAR = null;
    const status = args.*.lpVtbl.*.TryGetWebMessageAsString.?(args, &wide);
    if (status < 0) {
        fatal("the UI posted a message that is not a string (HRESULT 0x{X:0>8})", .{@as(u32, @bitCast(status))});
    }
    const text = takeAddress(wide);
    defer std.heap.c_allocator.free(text);
    if (std.mem.eql(u8, text, "ziggy-file")) {
        // The frontend's getPathForFile handed the web view the File itself, which has its real path. It is recorded with the core,
        // and the frontend's request for the path follows through the same web message.
        recordPostedFiles(core, args);
        return c.S_OK;
    }
    c.ziggy_send_message(core, text.ptr, text.len);
    return c.S_OK;
}

//
// Decides every navigation with the core's origin check: the app's own frontend loads, external links open in the
// system browser, and everything else is blocked.
//
fn navigationInvoke(this: [*c]c.ICoreWebView2NavigationStartingEventHandler, sender: [*c]c.ICoreWebView2, args: [*c]c.ICoreWebView2NavigationStartingEventArgs) callconv(.c) c.HRESULT {
    _ = sender;
    const native_app = NavigationHandler.fromInterface(this).native_app;
    var wide: [*c]c.WCHAR = null;
    check("get_Uri", args.*.lpVtbl.*.get_Uri.?(args, &wide));
    const address = takeAddress(wide);
    defer std.heap.c_allocator.free(address);
    const verdict = checkAddress(native_app, address);
    if (verdict == c.ZIGGY_URL_ALLOW) {
        return c.S_OK;
    }
    check("put_Cancel", args.*.lpVtbl.*.put_Cancel.?(args, 1));
    if (verdict == c.ZIGGY_URL_OPEN_EXTERNALLY) {
        openAddress(address);
    }
    return c.S_OK;
}

//
// Blocks every request to open a new window, and opens external links in the system browser.
//
fn newWindowInvoke(this: [*c]c.ICoreWebView2NewWindowRequestedEventHandler, sender: [*c]c.ICoreWebView2, args: [*c]c.ICoreWebView2NewWindowRequestedEventArgs) callconv(.c) c.HRESULT {
    _ = sender;
    const native_app = NewWindowHandler.fromInterface(this).native_app;
    var user_initiated: c.BOOL = 0;
    check("get_IsUserInitiated", args.*.lpVtbl.*.get_IsUserInitiated.?(args, &user_initiated));
    const user_initiated_answer: []const u8 = if (user_initiated != 0) "yes" else "no";
    std.debug.print("ziggy native app: a new window was requested, user initiated: {s}\n", .{user_initiated_answer});
    var wide: [*c]c.WCHAR = null;
    check("get_Uri", args.*.lpVtbl.*.get_Uri.?(args, &wide));
    const address = takeAddress(wide);
    defer std.heap.c_allocator.free(address);
    check("put_Handled", args.*.lpVtbl.*.put_Handled.?(args, 1));
    if (checkAddress(native_app, address) == c.ZIGGY_URL_OPEN_EXTERNALLY) {
        openAddress(address);
    }
    return c.S_OK;
}

//
// Copies bytes into a new in-memory stream, which WebView2 reads a response from and releases when it is done. The copy is
// needed because WebView2 owns the stream's memory, and the embedded bytes are not its to free.
//
fn memoryStream(content: []const u8) *c.IStream {
    const memory = c.GlobalAlloc(c.GMEM_MOVEABLE, content.len) orelse {
        fatal("memory for a response could not be allocated", .{});
    };
    const locked = c.GlobalLock(memory) orelse {
        fatal("memory for a response could not be locked", .{});
    };
    @memcpy(@as([*]u8, @ptrCast(locked))[0..content.len], content);
    _ = c.GlobalUnlock(memory);
    var stream: ?*c.IStream = null;
    check("CreateStreamOnHGlobal", c.CreateStreamOnHGlobal(memory, 1, @ptrCast(&stream)));
    return stream orelse {
        fatal("a response stream was not created", .{});
    };
}

//
// Serves a request to the bundled frontend from the files the core holds, with a header that allows any origin to read
// the file (the frontend's script is a module loaded with the crossorigin attribute). A path that is not one of them
// gets a 404.
//
fn resourceInvoke(this: [*c]c.ICoreWebView2WebResourceRequestedEventHandler, sender: [*c]c.ICoreWebView2, args: [*c]c.ICoreWebView2WebResourceRequestedEventArgs) callconv(.c) c.HRESULT {
    _ = sender;
    const native_app = ResourceHandler.fromInterface(this).native_app;
    const environment = native_app.environment orelse {
        fatal("a UI request arrived before the web view environment existed", .{});
    };
    var request: ?*c.ICoreWebView2WebResourceRequest = null;
    check("get_Request", args.*.lpVtbl.*.get_Request.?(args, @ptrCast(&request)));
    const web_request = request orelse {
        fatal("the web view gave no request", .{});
    };
    defer _ = web_request.lpVtbl.*.Release.?(web_request);
    var wide: [*c]c.WCHAR = null;
    check("get_Uri", web_request.lpVtbl.*.get_Uri.?(web_request, &wide));
    const address = takeAddress(wide);
    defer std.heap.c_allocator.free(address);

    // The path is what follows the prefix, up to a query or a fragment.
    var path: []const u8 = "";
    if (std.mem.startsWith(u8, address, app_url_prefix)) {
        path = address[app_url_prefix.len..];
    }
    const path_end = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
    path = path[0..path_end];

    const core = native_app.core orelse {
        fatal("a UI request arrived before the core existed", .{});
    };
    var response: ?*c.ICoreWebView2WebResourceResponse = null;
    var file: c.ziggy_ui_file_result = undefined;
    if (c.ziggy_ui_file(core, path.ptr, path.len, &file)) {
        const stream = memoryStream(file.content[0..file.content_length]);
        defer _ = stream.lpVtbl.*.Release.?(stream);
        const headers = std.fmt.allocPrint(std.heap.c_allocator, "Content-Type: {s}\r\nAccess-Control-Allow-Origin: *", .{std.mem.span(file.content_type)}) catch {
            fatal("the response headers could not be built", .{});
        };
        defer std.heap.c_allocator.free(headers);
        const wide_headers = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, headers) catch {
            fatal("the response headers cannot be converted to UTF-16", .{});
        };
        defer std.heap.c_allocator.free(wide_headers);
        check("CreateWebResourceResponse", environment.lpVtbl.*.CreateWebResourceResponse.?(environment, @ptrCast(stream), 200, std.unicode.utf8ToUtf16LeStringLiteral("OK"), wide_headers.ptr, @ptrCast(&response)));
    } else {
        check("CreateWebResourceResponse", environment.lpVtbl.*.CreateWebResourceResponse.?(environment, null, 404, std.unicode.utf8ToUtf16LeStringLiteral("Not Found"), std.unicode.utf8ToUtf16LeStringLiteral(""), @ptrCast(&response)));
    }
    const created_response = response orelse {
        fatal("the web view gave no response", .{});
    };
    defer _ = created_response.lpVtbl.*.Release.?(created_response);
    check("put_Response", args.*.lpVtbl.*.put_Response.?(args, created_response));
    return c.S_OK;
}

//
// Opens an address with the system's handler for it.
//
fn openAddress(address: []const u8) void {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, address) catch {
        fatal("an external link cannot be converted to UTF-16", .{});
    };
    defer std.heap.c_allocator.free(wide);
    openExternally(wide.ptr);
}

//
// The injected script is in place, so the frontend can load.
//
fn scriptAddedInvoke(this: [*c]c.ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler, error_code: c.HRESULT, id: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    _ = id;
    const native_app = ScriptAddedHandler.fromInterface(this).native_app;
    if (native_app.closing) {
        return c.S_OK;
    }
    check("adding the injected script", error_code);
    const web_view = native_app.web_view orelse {
        fatal("the injected script was added without a web view", .{});
    };
    check("Navigate", web_view.lpVtbl.*.Navigate.?(web_view, native_app.ui_url.ptr));
    return c.S_OK;
}

//
// A message has been delivered to the frontend: checks that it worked.
//
fn scriptExecutedInvoke(this: [*c]c.ICoreWebView2ExecuteScriptCompletedHandler, error_code: c.HRESULT, result: [*c]const c.WCHAR) callconv(.c) c.HRESULT {
    _ = this;
    _ = result;
    check("delivering a message to the UI", error_code);
    return c.S_OK;
}

//
// The table of functions of the environment handler.
//
const environment_vtable = c.struct_ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandlerVtbl{
    .QueryInterface = EnvironmentHandler.queryInterface,
    .AddRef = EnvironmentHandler.addRef,
    .Release = EnvironmentHandler.release,
    .Invoke = environmentInvoke,
};

//
// The table of functions of the controller handler.
//
const controller_vtable = c.struct_ICoreWebView2CreateCoreWebView2ControllerCompletedHandlerVtbl{
    .QueryInterface = ControllerHandler.queryInterface,
    .AddRef = ControllerHandler.addRef,
    .Release = ControllerHandler.release,
    .Invoke = controllerInvoke,
};

//
// The table of functions of the web_message handler.
//
const web_message_vtable = c.struct_ICoreWebView2WebMessageReceivedEventHandlerVtbl{
    .QueryInterface = WebMessageHandler.queryInterface,
    .AddRef = WebMessageHandler.addRef,
    .Release = WebMessageHandler.release,
    .Invoke = webMessageInvoke,
};

//
// The table of functions of the navigation handler.
//
const navigation_vtable = c.struct_ICoreWebView2NavigationStartingEventHandlerVtbl{
    .QueryInterface = NavigationHandler.queryInterface,
    .AddRef = NavigationHandler.addRef,
    .Release = NavigationHandler.release,
    .Invoke = navigationInvoke,
};

//
// The table of functions of the new_window handler.
//
const new_window_vtable = c.struct_ICoreWebView2NewWindowRequestedEventHandlerVtbl{
    .QueryInterface = NewWindowHandler.queryInterface,
    .AddRef = NewWindowHandler.addRef,
    .Release = NewWindowHandler.release,
    .Invoke = newWindowInvoke,
};

//
// The table of functions of the resource handler.
//
const resource_vtable = c.struct_ICoreWebView2WebResourceRequestedEventHandlerVtbl{
    .QueryInterface = ResourceHandler.queryInterface,
    .AddRef = ResourceHandler.addRef,
    .Release = ResourceHandler.release,
    .Invoke = resourceInvoke,
};

//
// The table of functions of the script_added handler.
//
const script_added_vtable = c.struct_ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandlerVtbl{
    .QueryInterface = ScriptAddedHandler.queryInterface,
    .AddRef = ScriptAddedHandler.addRef,
    .Release = ScriptAddedHandler.release,
    .Invoke = scriptAddedInvoke,
};

//
// The table of functions of the script_executed handler.
//
const script_executed_vtable = c.struct_ICoreWebView2ExecuteScriptCompletedHandlerVtbl{
    .QueryInterface = ScriptExecutedHandler.queryInterface,
    .AddRef = ScriptExecutedHandler.addRef,
    .Release = ScriptExecutedHandler.release,
    .Invoke = scriptExecutedInvoke,
};

//
// The table of functions of the accelerator handler.
//
const accelerator_vtable = c.struct_ICoreWebView2AcceleratorKeyPressedEventHandlerVtbl{
    .QueryInterface = AcceleratorHandler.queryInterface,
    .AddRef = AcceleratorHandler.addRef,
    .Release = AcceleratorHandler.release,
    .Invoke = acceleratorInvoke,
};

//
// The table of functions of the copy handler.
//
const copy_vtable = c.struct_ICoreWebView2ExecuteScriptCompletedHandlerVtbl{
    .QueryInterface = ScriptExecutedHandler.queryInterface,
    .AddRef = ScriptExecutedHandler.addRef,
    .Release = ScriptExecutedHandler.release,
    .Invoke = copyInvoke,
};

//
// The table of functions of the cut handler.
//
const cut_vtable = c.struct_ICoreWebView2ExecuteScriptCompletedHandlerVtbl{
    .QueryInterface = ScriptExecutedHandler.queryInterface,
    .AddRef = ScriptExecutedHandler.addRef,
    .Release = ScriptExecutedHandler.release,
    .Invoke = cutInvoke,
};

//
// The table of functions of the paste handler.
//
const paste_vtable = c.struct_ICoreWebView2CallDevToolsProtocolMethodCompletedHandlerVtbl{
    .QueryInterface = DevToolsCallHandler.queryInterface,
    .AddRef = DevToolsCallHandler.addRef,
    .Release = DevToolsCallHandler.release,
    .Invoke = pasteInvoke,
};

//
// The table of functions of the key press handler.
//
const press_key_vtable = c.struct_ICoreWebView2CallDevToolsProtocolMethodCompletedHandlerVtbl{
    .QueryInterface = DevToolsCallHandler.queryInterface,
    .AddRef = DevToolsCallHandler.addRef,
    .Release = DevToolsCallHandler.release,
    .Invoke = press_key_callback,
};

//
// The table of functions of the capture handler.
//
const capture_vtable = c.struct_ICoreWebView2CapturePreviewCompletedHandlerVtbl{
    .QueryInterface = CapturePreviewHandler.queryInterface,
    .AddRef = CapturePreviewHandler.addRef,
    .Release = CapturePreviewHandler.release,
    .Invoke = capturePreviewInvoke,
};

//
// The table of functions of the main navigation completed handler.
//
const main_navigation_completed_vtable = c.struct_ICoreWebView2NavigationCompletedEventHandlerVtbl{
    .QueryInterface = NavigationCompletedHandler.queryInterface,
    .AddRef = NavigationCompletedHandler.addRef,
    .Release = NavigationCompletedHandler.release,
    .Invoke = mainNavigationCompletedInvoke,
};

//
// HKEY_CURRENT_USER, which the translated header cannot make on this Zig version: the handle is an odd number and the translated
// pointer type is aligned, so the value is made here with the alignment check off.
//
fn hkeyCurrentUser() c.HKEY {
    return hkeyFromValue(0x80000001);
}

//
// A registry handle from its value, with the alignment check off.
//
fn hkeyFromValue(value: usize) c.HKEY {
    @setRuntimeSafety(false);
    return @ptrFromInt(value);
}

//
// The core's theme call, parsed with the allocator.
//
fn queryTheme(native_app: *NativeApp, allocator: std.mem.Allocator) native_message.ThemeCall {
    var theme_length: usize = 0;
    const theme_pointer = c.ziggy_theme(native_app.core, &theme_length) orelse {
        fatal("the core could not give the theme", .{});
    };
    const theme_call = native_message.parse(allocator, theme_pointer[0..theme_length]) catch {
        fatal("the core gave a theme that cannot be read", .{});
    };
    return switch (theme_call) {
        .theme => |theme_value| theme_value,
        else => fatal("the core gave a call that is not the theme", .{}),
    };
}

//
// Follows the system's theme, the first time the theme setting is system: sends the core the system's theme, and from then on the
// window procedure sends it each change. Until then the app never reads the system's theme, so a start with light or dark reads
// nothing from the system.
//
fn followSystemTheme(native_app: *NativeApp) void {
    if (native_app.follows_system_theme) {
        return;
    }
    native_app.follows_system_theme = true;
    sendSystemTheme(native_app, readSystemTheme());
}

//
// Sends the core the system's theme as a system-theme message.
//
fn sendSystemTheme(native_app: *NativeApp, theme: system_theme.SystemTheme) void {
    const core = native_app.core orelse {
        return;
    };
    var buffer: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{{\"kind\":\"system\",\"name\":\"system-theme\",\"data\":\"{s}\"}}", .{if (theme == .dark) "dark" else "light"}) catch unreachable;
    c.ziggy_send_message(core, text.ptr, text.len);
}

//
// The system's theme, read from the registry.
//
fn readSystemTheme() system_theme.SystemTheme {
    var value: u32 = 0;
    var size: u32 = @sizeOf(u32);
    const result = c.RegGetValueW(hkeyCurrentUser(), std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme"), c.RRF_RT_REG_DWORD, null, &value, &size);
    if (result != c.ERROR_SUCCESS) {
        return system_theme.fromAppsUseLightTheme(null);
    }
    return system_theme.fromAppsUseLightTheme(value);
}

//
// Applies a theme call: the window's title bar and background, and the web view's background and colour scheme.
//
fn applyTheme(native_app: *NativeApp, theme_call: native_message.ThemeCall) void {
    const dark = std.mem.eql(u8, theme_call.theme, "dark");
    const background = parseBackground(theme_call.background);
    var use_dark: c.BOOL = if (dark) 1 else 0;
    _ = c.DwmSetWindowAttribute(native_app.window, 20, &use_dark, @sizeOf(c.BOOL));
    if (native_app.background_brush) |old| {
        _ = c.DeleteObject(old);
    }
    // The app's window background colour, else the theme's background.
    const window_background = if (splash.window_background) |colour| parseBackground(colour) else background;
    native_app.background_brush = c.CreateSolidBrush(colourRef(window_background));
    if (native_app.controller) |controller| {
        var controller2: ?*c.ICoreWebView2Controller2 = null;
        if (controller.lpVtbl.*.QueryInterface.?(controller, &c.IID_ICoreWebView2Controller2, @ptrCast(&controller2)) == c.S_OK) {
            if (controller2) |given| {
                const colour = c.COREWEBVIEW2_COLOR{
                    .A = 255,
                    .R = background.red,
                    .G = background.green,
                    .B = background.blue,
                };
                _ = given.lpVtbl.*.put_DefaultBackgroundColor.?(given, colour);
                _ = given.lpVtbl.*.Release.?(given);
            }
        }
    }
    if (native_app.web_view) |web_view| {
        var web_view13: ?*c.ICoreWebView2_13 = null;
        if (web_view.lpVtbl.*.QueryInterface.?(web_view, &c.IID_ICoreWebView2_13, @ptrCast(&web_view13)) == c.S_OK) {
            if (web_view13) |given| {
                var profile: ?*c.ICoreWebView2Profile = null;
                if (given.lpVtbl.*.get_Profile.?(given, @ptrCast(&profile)) == c.S_OK) {
                    if (profile) |profile_value| {
                        const scheme: c.COREWEBVIEW2_PREFERRED_COLOR_SCHEME = @intCast(system_theme.preferredColorScheme(theme_call.setting, theme_call.theme));
                        _ = profile_value.lpVtbl.*.put_PreferredColorScheme.?(profile_value, scheme);
                        _ = profile_value.lpVtbl.*.Release.?(profile_value);
                    }
                }
                _ = given.lpVtbl.*.Release.?(given);
            }
        }
    }
}

//
// The red, green and blue of a "#rrggbb" background.
//
const Background = struct {
    red: u8,
    green: u8,
    blue: u8,
};

//
// The colour of a "#rrggbb" background.
//
fn parseBackground(text: []const u8) Background {
    const value = std.fmt.parseInt(u24, text[1..], 16) catch 0;
    return .{
        .red = @intCast((value >> 16) & 0xff),
        .green = @intCast((value >> 8) & 0xff),
        .blue = @intCast(value & 0xff),
    };
}

//
// The COLORREF of a background, which is 0x00BBGGRR.
//
fn colourRef(background: Background) c.COLORREF {
    return @as(u32, background.red) | (@as(u32, background.green) << 8) | (@as(u32, background.blue) << 16);
}
