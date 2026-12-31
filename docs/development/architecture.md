# Ziggy architecture

Ziggy is a framework for building cross-platform apps with JavaScript/TypeScript, HTML and CSS for the user interface and Zig for everything else. The same code-base builds for Linux, Windows, macOS, Android and iOS, using each platform's system web view for the frontend.

Check the [glossary](../glossary.md) to understand the jargon.

This diagram shows the main parts of a Ziggy app and how they interact:

![How the parts communicate: the frontend, the native app, the backend and the OS, and the messages, responses, native calls and OS calls between them](diagrams/communication.svg)

- **The frontend** (`frontend/`): the app's HTML, CSS and TypeScript, which runs in the system web view and talks to the backend through `window.ziggy`.
- **The native app** (`native/<platform>/`): the app's native project for each platform, built on the native app Ziggy provides for it. It does the things only native code can do:
  - Opens the window.
  - Hosts the system web view.
  - Carries messages between the frontend and the backend.
  - Draws the menus.
  - Shows dialogs.
  - Reads files dropped on the window.
- **The backend** (`backend/`): the app's own Zig code, declared to Ziggy in `backend/src/app.zig`. Its message handlers and task handlers do the work on local files, network sockets, processes and so on. Message handlers run on the backend's main thread, which Ziggy starts apart from the native app's UI thread, so slow work goes in tasks, which run on worker threads and never hold up the frontend's other messages. See [Messages](../user-guide/messages.md) and [Tasks](../user-guide/tasks.md).
- **The scripts** (`scripts/`): set up, build, run, package and clean the app for each platform. See [Scripts](../user-guide/scripts.md).
- **The tests**: the frontend's unit tests (`frontend/src/test`), the backend's unit tests (`backend/src/test`) and the smoke tests (`smoke-tests`). See [Testing your app](../user-guide/testing.md).
- **The workflows** (`.github/workflows`): GitHub Actions workflows that test the app and publish a release for each platform. See [Distributing your app](../user-guide/distributing-your-app.md).

## Dev mode

In dev mode the frontend runs in an ordinary browser and the dev backend takes the place of the native app. The frontend and the dev backend exchange messages, message responses and events over a WebSocket.

![How the parts communicate in dev mode: the frontend in a browser, the dev backend, the app's dev server and the OS](diagrams/dev-mode.svg)

[Dev mode](dev-mode.md) explains how it works.

## Native apps

Ziggy provides native code for each platform and hosts the app's frontend in a system web view. Here is what it looks like for each platform:

| Platform | Native app | Web view |
|---|---|---|
| Linux | Zig executable | WebKitGTK 4.1 with GTK 3 |
| Windows | Zig executable | WebView2 |
| MacOS | Swift | WKWebView |
| Android | Java activity, JNI entry points written in Zig | Android WebView |
| iOS | Swift | WKWebView |

## The bundled frontend

The frontend is bundled and embedded in the app and served through the native app to the system web view rather than from files on disk. Each native app serves it from an address its web view treats as a secure context in which `fetch` of the frontend's own files works, so the address depends on the web view:

- **Linux, macOS and iOS** (WebKitGTK and WKWebView): `ziggy-app://app/`, a scheme the native app registers with the web view. These web views do not let an app serve `http` or `https` addresses itself, so a scheme of its own is the only choice.
- **Windows and Android** (WebView2 and the Android web view): `https://ziggy-app.invalid/`, a host under `.invalid`, which can never be looked up, whose requests the native app answers itself. The Android web view cannot make a scheme of an app's own a secure context or let `fetch` load from it, so a frontend served from `ziggy-app://` there would lose `crypto.subtle`, `crypto.randomUUID`, the clipboard and `fetch` of its own files. WebView2 could register `ziggy-app`, but that needs an environment options object the SDK provides only in C++, so Windows uses the same address as Android.

A frontend must not depend on which address it is served from. A Content-Security-Policy in an app's frontend names both origins, `ziggy-app://app` and `https://ziggy-app.invalid`.

The smoke test scenario `24-ui-address` checks on every platform that the frontend is served from that platform's address, that the page is a secure context and that `localStorage`, IndexedDB, and `fetch` and `XMLHttpRequest` of the frontend's own files work there.

## Links to other pages

Each native app asks the core's origin check (`ziggy_check_url`, from `origin-check.zig`) about every navigation and every request for a new window. The app's own frontend loads, an `http`, `https` or `mailto` address opens with the platform's opener and anything else is blocked. A request for a new window is opened with the opener or dropped, and never creates a second web view: Linux opens it in `onCreate` and `onDecidePolicy` with `gtk_show_uri_on_window`, Windows in `newWindowInvoke` with `ShellExecuteW`, macOS in `createWebViewWith` with `NSWorkspace.shared.open`, iOS in `createWebViewWith` with `UIApplication.shared.open`, and Android in `shouldOverrideUrlLoading` with an `ACTION_VIEW` intent. `window.open` and `target="_blank"` work with or without a click of the user's, because each native app lets the frontend open windows automatically (`javascript-can-open-windows-automatically` on Linux, `javaScriptCanOpenWindowsAutomatically` on macOS and iOS, and `setJavaScriptCanOpenWindowsAutomatically` on Android; WebView2 needs no setting). An address the system cannot open is written to standard error on Linux, macOS and iOS, written to the device log on Android, and ends the app on Windows. The smoke test scenario `32-external-links` checks this on every platform.

## The message bridge

- The frontend talks to the backend through `window.ziggy`, which the native app injects into the page.
- The native app passes messages to the backend through a C interface, declared and documented in `ziggy.h`. Every native app hands every message to the one entry point, `ziggy_send_message` (`sendMessage` in `core.zig`), which posts it to the core's main thread's queue and returns at once. `ziggy_create` returns that queue, and every other function of the C interface is given it. `ziggy_ui_query` gives the page's query and `ziggy_theme` gives the theme, both before the page loads.
- There are two kinds of message, kept apart from end to end. An app message belongs to the app: the backend handles it by calling the Zig handler the app registered for its name. A system message belongs to Ziggy itself (tasks, the platform, menu actions, dropped files and the remote control connection): the backend handles it with Ziggy's own handlers.
- What the app's handler returns is sent back to the frontend as the message response.

![How a message and its message response travel between the frontend, the native app and the backend](diagrams/message-bridge.svg)

Each message, message response and event is the JSON text of one object. The native app carries it between the web view and the backend without reading it, except to post the `menu-action` system message when a menu item it does not run itself is chosen:

| What | From | Laid out like |
|---|---|---|
| An app message | The frontend | `{"kind": "app", "id": 1, "name": "<message name>", "data": ...}`, or `{"kind": "app", "name": "<message name>", "data": ...}` for one sent with `send`, which gets no message response |
| A system message | The frontend script or the native app | `{"kind": "system", "id": 1, "name": "<name>", "data": ...}`, with no `id` when it gets no message response |
| A message response, of either kind | The backend | `{"id": 1, "ok": true, "data": ...}`, or `{"id": 1, "ok": false, "error": "<text>"}` when the message failed |
| An app event | The backend | `{"kind": "app", "data": ...}`, sent by the handler services' `sendEvent` |
| A system event | The backend | `{"kind": "system", "name": "<name>", "data": ...}` |

The `kind` field shows which kind a message or event is:

- The main thread's `handleFrontendMessage` reads the `kind` and does nothing else. It passes an app message to `runAppMessage`, which finds its name among the app's messages. It passes a system message to `runSystemMessage`, which finds Ziggy's function for its name. See "Handlers" below.
- A message that is not a JSON object, or has no `kind` or any other value, is refused as `InvalidMessage` and reported as a `core-error` system event.
- The backend refuses an app message with no name, an empty name or a name that is not a string, with `MissingMessageName` and a name no app message is registered under with `UnknownMessageName`, before any handler runs. A system message with no name is `InvalidMessage`.
- The frontend script hands an app event to the `onEvent` listeners and a system event only to Ziggy's listener for its name.
- Each of Ziggy's own calls on `window.ziggy` names its own system message.
- The `id` is any JSON value the frontend chooses, and the message response carries it back unchanged.

## Config and state

- The app's config file and state file are read and written by `packages/ziggy/config-state`, a package of its own that needs no core, so a program with no native app can use it.
- The config file is TOML, read and written losslessly with [`sakakibara/toml-zig`](https://github.com/sakakibara/toml-zig) at `v0.6.0`, which `build.zig.zon` takes with `zig fetch`. The state file is nested JSON.
- The two formats stay inside the package. The core exports only the typed API as `ziggy.config_state`: `config.get`, `config.set`, `config.update`, `config.problem` and their `state` twins. No TOML or JSON type reaches an app's code.
- A write takes a lock file `<file>.lock` beside the file, reads it under the lock, applies the change, writes a temporary file beside it, checks the file did not change under it, renames it into place and releases the lock. Writers in other threads and processes take turns through that file alone: they share nothing in memory.
- The paths reach each thread as copied strings, in the handler services for the main thread and in the worker and task contexts for a worker. Nothing of the files is kept between calls.
- The frontend reaches the files through the system messages `get-config`, `set-config`, `get-state`, `set-state` and `get-config-problem`, for any config key or state key.

## Handlers

- **App messages and task types.** The app declares them in `ziggy.core.App` (`app.zig`), which makes the lists of messages and task types, constants of the app's code that the main thread and every worker read.
- **System messages.** Each part of Ziggy has a function for each of its system messages, in its file under `system-messages/`: the platform `get-platform`, the menu `menu-action`, the dropped files `get-dropped-paths`, the log `log`, the task runner `add-task` and `cancel-tasks` and the remote control connection `test-result` and `test-ui-ready`, which fail with `RemoteControlNotRunning` when the app was started without `--remote-control`. The main thread finds the function by the message's name and gives it only the piece of its state it uses.
- **The standard arguments.** Every app message handler, menu item function and app function takes the same arguments first: the handler services, the main thread's timers, its Io and an allocator. Every task handler takes the task services, its worker's timers, its worker's Io, an allocator and its context. Ziggy passes them to every handler of a kind alike. The services are interfaces, as `std.Io` is: the handler services carry out each call on the main thread, and the task services send each call to the main thread as a JSON message (`services.zig`, `task-runner.zig`).
- **The app's message handlers.** `handlers.zig` wraps every app message handler in the one function the main thread calls. The wrapper parses the message's data into the handler's payload type, refusing data that does not fit with `InvalidMessageData` without running the handler. It turns what the handler returns (a result, `void`, a `ziggy.core.Response` of `.now`, `.task` or `.later`, or a `ziggy.core.MessageResult` from a handler that takes the message unparsed) into the message response. A handler that returns `.later` takes a `ziggy.core.Reply`, which posts the response to the main thread's queue. The main thread records each such message until its response comes. It reports any that never gets one as a `core-error` system event naming `MessageNotAnswered` when it stops. The [Messages](../user-guide/messages.md#what-a-handler-returns) guide lists the forms.

## The backend library

An app's backend library is built by `addAppBackend` in Ziggy's `build.zig`. Its root is Ziggy's `packages/ziggy/core/src/app-root.zig`, not a file of the app's: `createAppBackendModule` imports the app's `backend_source_file` (its `app.zig`) into it as `app-backend`. `app-root.zig` exports Ziggy's C interface (`ziggy-api.zig`) for that file's `pub const app` and, for an Android target, the JNI entry points (`jni.zig`). A backend source file with no `app` declaration fails the build with a message reporting that.

The app's details come from its `app.zon` (see [Building your app](../user-guide/building-your-app.md#the-apps-details)). `dependency` in Ziggy's `build.zig` reads it with Zig's ZON parser (`readAppDetails`) and passes its name, title and version to Ziggy's build as the options `app-name`, `app-title` and `app-version`. They become `build_options` of the core, which `ziggy.core.App` copies into the registered app's `name`, `title` and `version`.
## Protocol

The system messages, each handled by Ziggy's core library and never by the app:

| Message | From | What it does |
|---|---|---|
| `get-platform` | `window.ziggy.getPlatform()` | Answers with `platformKind` (`desktop` or `mobile`), `os` and `arch`. |
| `add-task` | `window.ziggy.addTask(task)` | Queues a task. |
| `cancel-tasks` | `window.ziggy.cancelTasks(source)` | Cancels the tasks of a source. |
| `get-dropped-paths` | `window.ziggy.getPathForFile`, when a drop happens | Answers with the paths of the files in the last drop. |
| `log` | `window.ziggy.log(level, message, errorText, toolOutput)` | Writes a line to the main thread's log tagged `Frontend` (see [Logging](../user-guide/logging.md)). A level it does not know fails with `UnknownLogLevel`. |
| `menu-action` | The native app | Passes on a menu item the native app does not run itself, by its name: the core calls a `.zig` item's function or sends a `.ui` item to the frontend as the app event `{"type": "menu", "item": "<name>"}`. An action's name runs the action, whether or not it is on the menu. Any other name the menu does not have, or a standard action, fails with `UnknownMenuItem`. |
| `run-action` | `window.ziggy.runAction(name)` | Runs the action named in `action`: one of the app's actions, or a standard action on the app's menu. See [Actions](../user-guide/actions.md#running-an-action) for the errors. |
| `list-actions` | `window.ziggy.listActions()` | Answers with the `name`, `label` and `shortcut` of every action of the app and every `.standard` item of its menu. `shortcut` is as the platform shows it, or null. |
| `list-shortcuts` | The inject script, when it runs | Answers with every shortcut the frontend runs: the action's name, whether it is a standard item, whether a text box keeps it, its modifiers, and its `code` or the `key` character it types. Empty on a mobile. |
| `test-result` | `window.ziggy.sendTestResult(requestId, result)` | The frontend's result for a `test-command`. Fails with `RemoteControlNotRunning` when the app was started without `--remote-control`. |
| `test-ui-ready` | `window.ziggy.testUiReady()` | Reports that the frontend is listening for test commands. Fails with `RemoteControlNotRunning` when the app was started without `--remote-control`. |
| `get-system-theme` | `window.ziggy.getSystemTheme()` | Answers with the operating system's theme, `light` or `dark`, whatever the app's theme setting is. |
| `system-theme` | The native app | Reports the system's theme, `light` or `dark`, when it changes. The core applies it and sends the native app a `theme` call. |

A system message with a name no part of Ziggy has registered gets the error `UnknownSystemMessage`.

The system events, each with its own listener on `window.ziggy`:

| Event | Listener | What it reports |
|---|---|---|
| `task-event` | `onTaskEvent` | A task sent an event while it ran: `taskId`, `source` and `data`. |
| `task-completed` | `onTaskCompleted` | A task ended: `taskId` and `result`. |
| `core-error` | `onCoreError` | A message failed with no message response to carry the error: `error`. With no listener it is logged to the console. |
| `action` | The handler registered with `registerAction` | Runs the frontend handler of the action named in `action`. With no handler registered, the frontend logs an error naming the action and throws. |
| `test-command` | `onTestCommand` | A command from the remote control connection: `requestId` and `command`. Sent only when the app was started with `--remote-control`. |
| `config-changed` | `onConfigChanged` | A config value changed: `path` and `value`. `set-config` sends it, and the core applies the theme when the path is `theme`. |

## Tasks

- Background tasks run on a pool of worker threads in the backend, so slow work never blocks the frontend.
- A task writes to its worker's log, `services.log` on its task services, which sends each line to the main thread as a message. The main thread writes it, tagged `Worker <id>`, to its own log, `services.log`, which is the app's file log for the whole run (see [Logging](../user-guide/logging.md)). There is no global log: every function that logs is given the log.
- Message handlers, menu functions and timers run on the backend's main thread, which Ziggy starts apart from the native app's UI thread. No thread touches another thread's state and they talk only by JSON messages, so the app's own state needs no locks. See [Threads and state](../user-guide/tasks.md#threads-and-state).
- The frontend queues a task with `window.ziggy.addTask`, can cancel it with `cancelTasks` and hears back through `onTaskEvent` and `onTaskCompleted`.
- A keep-alive task keeps a mobile app running in the background until it ends.
- The [Tasks](../user-guide/tasks.md) guide explains how to write, queue and cancel one.

![How the frontend queues a task, follows its progress, can cancel it and is told when it ends](diagrams/task-queue.svg)

## Native calls

- A native call is how the backend has the native app do something only native code can do: show a file dialog, read the operating system's version, quit, run a menu action, keep a mobile app running, take a screenshot or set the web view's theme.
- An app can add native calls of its own, which its own native code handles.
- The [Native calls](../user-guide/native-calls.md) guide explains how to use them.

## Actions

- An action is a named piece of the app's functionality that takes no arguments. The app declares each as a `ziggy.action.Action`, with a name, a label and an optional shortcut, and passes them to `ziggy.core.App` as `.actions` (`core/src/lib/action.zig`).
- Every action's handler is in the frontend, registered with `window.ziggy.registerAction(name, handler)`.
- An action is run by a menu item of the `.action` kind, the action's shortcut, `window.ziggy.runAction(name)` or the handler services' `runAction`. The core runs each of them through its `runAction`, which sends the frontend the `action` system event naming the action. The injected script calls the handler registered for that name.
- The frontend runs every shortcut, those of the menu's items and of the actions alike, and the native apps register none. A native app shows each item's shortcut and runs the action the frontend posts.
- `window.ziggy.listActions()` lists every action and every `.standard` item of the menu with its label and shortcut, so an app can draw its own command palette.

## Menus

- The app declares the desktop menu once, as a `ziggy.menu.Menu` value passed to `ziggy.core.App` as `.menu` (`core/src/lib/menu.zig`). `App` checks it when the app is built and turns it, at compile time, into the menu entries the native apps read through `ziggy_menu` and the table of named items the core runs. Each desktop native app builds a native menu from those entries with the platform's own menu API.
- Each item names what it runs. The native app does a `.standard` item itself (quit, reload, zoom, full screen, focusing the window, the editing commands and the developer tools). Any other item it posts to the core by name as the `menu-action` system message. The core calls a `.zig` item's function on the thread that handles messages. An error it returns becomes a `core-error` system event, since the message has no id. The core sends a `.ui` item to the frontend as the app event `{"type": "menu", "item": "<name>"}`, which reaches the `onEvent` listeners.
- Choosing an `.action` item runs its action's handler in the frontend (see [Actions](#actions)).
- `menu-action` is only a system message the native apps post.
- [Menus](../user-guide/menus.md) explains how to write one.

## Remote control

- The remote control connection lets the smoke tests drive the running app from outside.
- Its code is in every build. It does nothing unless the app is started with `--remote-control <host:port>` (the string Intent extra `ziggy.remoteControl` on Android). Test mode is on exactly when the app is started that way.
- The Linux and Windows native apps read the address after `--remote-control` with `core/src/lib/remote-control-arguments.zig`. The macOS and iOS native apps do the same in `ZiggyBridge.swift`.
- The core (`core/src/lib/remote-control.zig`) connects out to the remote control server at that address. It opens one WebSocket connection to `ws://<host:port>/` with websocket.zig's client, on a thread of its own. When the connect fails, the core prints the address and the app fails to start.
- Each text message from the server is one command. Each reply is one text message. A command the native app does (`quit`, `menu`, `screenshot`, `press-key`) goes to the native app. `press-key` also has the page watch for the key, and replies once the page has handled it. Every other command goes to the core's main thread.
- The [remote control server](../../tools/remote-control-server/README.md) (`tools/remote-control-server`) is a separate program. The app connects to it on one port and the test script on another. It passes each line the script writes to the app and each reply back to the script as a line. It numbers each app that connects as a window, from 1, and sends each line to the window its `window` field names, or window 1 when it has none.
- A command the frontend performs reaches it as a `test-command` event (`window.ziggy.onTestCommand`), and the frontend answers with `window.ziggy.sendTestResult`. The frontend reports it is listening with `window.ziggy.testUiReady()`.
- [Testing your app](../user-guide/testing.md) lists the commands.

## New windows

- A new window is another window of the app, run as a process of its own with its own backend and task queue. The frontend asks for one with `window.ziggy.newWindow(arguments)`, which sends the `new-window` system message, and the backend asks with `HandlerServices.new_window`.
- The core sends the native app the `new-window` call beside `quit` and `screenshot`, with the new process's command-line arguments. Each native app declares it does the call with `has_new_window` in its `ziggy_config`. The call is true on Linux, Windows and macOS and false on Android, iOS and in dev mode, where the core fails with `NewWindowUnavailable`.
- The native app starts the app's own executable again through `ziggy_start_instance` (`core/src/lib/new_instance.zig`), which uses `std.process.spawn` with this process's environment and leaves the new process in this process's group. It copies the arguments from the call, and answers the call with the new process's id as text.
- On Linux GLib's child watch reaps each process the window starts. On macOS a `DispatchSource` process source calls `waitpid` when it ends. Windows closes both handles at start, where a process leaves no zombie.
- Each window of the app on Linux and macOS records itself as a file named by its process id in the `windows` folder of the app's data directory, through `ziggy_window_opened` and `ziggy_window_closed` (`core/src/lib/app_windows.zig`). A Quit ends every other recorded process of the same executable through `ziggy_end_other_windows`, which sends each SIGTERM. A native app that receives SIGTERM ends its window as its own Quit would: on Linux with a `g_unix_signal_add` source and on macOS with a `DispatchSource` signal source.
