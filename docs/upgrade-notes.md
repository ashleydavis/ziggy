# Upgrade notes

What an app has to change to move to each version of Ziggy, newest first. The `/ziggy:upgrade` Claude Code command reads this, along with the release notes. A version with nothing listed needs no change to the app beyond taking the new version.

## v0.0.39

- **New, and optional:** a shortcut can be on any character a key types, such as `CmdOrCtrl+/`, with any modifiers, and on `Insert`, `PrintScreen`, `Pause`, `ScrollLock`, `NumLock`, `CapsLock` and `ContextMenu`. The remote control command `press-key` presses them too. See [Menus](user-guide/menus.md#keyboard-shortcuts).
- **`error.ModifierWithQuestionMark` is gone from the shortcut parser's errors,** because `?` takes modifiers like any other character. Code that names it removes it.
- **`press-key` replies once the page has handled the key.** A test needs no wait of its own between a key press and the next command. A key the page never gets is an error reply, where it was a success.

## v0.0.38

- **A task handler handles its messages with `services.handleMessages(io, allocator, timers)`, and `isCancelled()` and `checkCancelled()` take no arguments.** They return whether a cancel has been handled. Call `handleMessages` before each check, or a task that never waits for a child does not learn of its cancel. It also runs the completion callbacks of child tasks that ended. Where those callbacks must not run, pass `null` for the timers, which leaves them for the task's next wait.

## v0.0.37

- **The limit on child tasks one task may have in flight is now set in the app declaration, for every platform.** Add `.child_tasks_max = .{ .desktop = 10, .mobile = 2 }` to `ziggy.core.App` to choose it. An app that leaves it out gets those numbers.
- **Android: `ZiggyNativeApp` no longer takes the limit.** Remove the last argument, so `new ZiggyNativeApp(this, webView, "my_app", 5, 2)` becomes `new ZiggyNativeApp(this, webView, "my_app", 5)`, and give the number as `.mobile` in `.child_tasks_max` when it is not 2.
- **`FakeNativeApp.config` takes only the number of worker threads.** Remove the second argument in the app's backend tests. A test that needs a particular limit sets `child_tasks_max.desktop` on a copy of the app it starts.
- **A program that makes its own `ziggy_config` removes `max_concurrent_child_tasks`,** which is gone from `ziggy.h` and `ZiggyConfig`.
- **`--no-gpu` is Ziggy's.** It draws the app's window without the graphics card on Linux and Windows. See [Running without the graphics card](user-guide/no-gpu.md).
- **`on_create` receives every option on the command line,** including Ziggy's own: `--remote-control` and its address, `--theme` and its value, `--light`, `--dark`, `--system` and `--no-gpu`. An app that rejects options it does not know, or reads every argument as a file, has to accept these.

## v0.0.35

- **Every message and task handler has one signature.** A message handler is `fn (services: ziggy.core.HandlerServices, timers: ziggy.timers.Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome`. It parses its own payload with `ziggy.core.parsePayload`, and returns `.{ .result = .{ .response = text } }`, `.{ .result = .none }`, `.{ .result = .{ .task = ... } }`, `.{ .result = .later }`, or `.{ .invalid_data = text }`. A task handler is `fn (services: ziggy.task_runner.TaskServices, timers: ziggy.timers.Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8`; it parses its own payload and returns the result as JSON text, or null. `wrapNamed` and `wrapTask` are gone: an app lists its handler functions directly in `.messages` and `.tasks`.
- **`LogHandler.write` is given the main thread's allocator:** `write(user_data, allocator, worker_id, task_id, message_json)`. A handler of the app's own adds the argument, and builds its line with it instead of the process-wide allocator.
- **`on_create`, `on_destroy`, `on_task_end` and `on_task_event` are given the main thread's allocator, not an arena freed when they return.** Anything they allocate and keep, they must free themselves, or it is reported as a leak when the main thread ends. `ui_query` still receives the per-message arena, which Ziggy frees after the message.

## v0.0.32

- **`describe_error` is gone: a handler sets the text of its error response itself, with `fail_with(text)`.** Remove `.describe_error` from `ziggy.core.App` and from `WorkerPoolOptions`. Where the describer gave text for an error, call `services.fail_with("...")` on the handler services or task services just before the line that returns that error. An error thrown with `ziggy.utils.errors.throwError` is sent with the message it was thrown with, so a describer that only returned `errors.errorMessage(err)` needs no replacement. Any other error is sent by its name. `ziggy.core.ErrorDescriber` and `types.ErrorDescriber` are gone.
- **`Reply.fail` takes the text of the error response, not an error:** `reply.fail(io, allocator, text)`.

## v0.0.31

- **`ILog`'s error function is `err`,** matching `std.log.err`: every call of `@"error"` on an `ILog` becomes a call of `err`. A log of the app's own that builds an `ILog.VTable` names the field `.err`.
- **`task_queue.mock_worker_pool.MockWorkerPool` is replaced by a `WorkerPool` made with `WorkerPool.create`.** `WorkerPool.create(allocator, options)` takes `WorkerPoolOptions`: the session id and the child task limit go in `worker_options`, the task types in `tasks` and the function that describes a task's error in `describe_error`. `deinit` is `destroy`, `cancelTasks` is the backend's (`queueBackend().cancelTasks`), and `handleQueuedMessages` is `drainMessages`. `mock_worker_pool.handlers` and `IBaseContext` are gone: list task types as `TaskHandlerEntry` values made with `task_runner.fromQueueHandler` or `task_runner.wrapTask`.
- **`WorkerPool.waitForWorkerMessage` is `WorkerPool.waitForMessage`,** and it and `WorkerPool.queueBackend` work only on a pool made with `create`.
- **`LogHandler.write` takes the worker's number and the id of the task it runs:** `write(user_data, worker_id, task_id, message_json)`, where `task_id` is null between tasks. A handler of the app's own adds the two arguments.

## v0.0.30

- **The window background and the menu cover are no longer red and blue: each app sets its own, or gets its splash or theme colour.** To keep red and blue for splash recordings, as the template does, add `.window_background = "#FF0000"` and `.menu_cover = "#0000FF"` to `.splash` in `app.zon`, `ZiggyWindowBackground` set to `#FF0000` in the macOS and iOS `Info.plist`, and `<meta-data android:name="dev.ziggy.WINDOW_BACKGROUND" android:value="#FF0000" />` in the `<application>` of the Android `AndroidManifest.xml`. See [app icons and splash](user-guide/app-icons-and-splash.md).

## v0.0.29

- **Android: run `scripts/generate-app-assets.sh` again, then delete `splash_icon.png` from `drawable-nodpi`, `drawable-port-nodpi` and `drawable-land-nodpi`.** The system splash icon is now written for each screen density (`drawable-mdpi` to `drawable-xxxhdpi`, with `-port` and `-land` versions), so the system no longer shrinks one large icon with coarse filtering, which blurred it and broke its fine lines on low density screens. A splash SVG needs a `viewBox` on its root element, because the generator draws it at twice its size.

- **Take the template's `frontend/src/lib/splash.ts` and its test again.** The overlay now reads `--ziggy-splash-fit` and `--ziggy-splash-scale`, which the Android native app sets so the art keeps the fixed scale of Android's system splash on every screen, and the iOS native app now sets `--ziggy-window-inset-<side>` too. The overlay's image also sets `max-width: none`, so base styles that cap every image at the width of its box, as Tailwind's do, cannot shrink it. Without it the art changes size on Android as the overlay takes over, or vanishes before the fade, and jumps on iOS. Each frame now also moves the fade on by no more than 100 milliseconds, so a device that draws no frames for a while pauses the fade instead of jumping it ahead or hurrying through the rest of it.

- **Android: add Google's mirror of Maven Central to `native/android/build.gradle`.** In both `repositories` blocks, put `maven { url 'https://maven-central.storage-download.googleapis.com/maven2/' }` before `mavenCentral()`, as the template does. Maven Central refuses busy networks with "429 Too Many Requests", which failed every Android build on CI's runners; Ziggy's own Android build already uses the mirror.

## v0.0.28

- **Android: give the system splash the splash art at its full size.** Run `scripts/generate-app-assets.sh` for the app, which writes `splash_icon.png` in `drawable-nodpi`, `drawable-port-nodpi` and `drawable-land-nodpi` and points `android:windowSplashScreenAnimatedIcon` in `values-v31/styles.xml` at `@drawable/splash_icon`. Without it the system splash shows the small launcher icon, which jumps in size when the native splash picture replaces it. Keep the art inside the middle 192 dp circle, about 616 pixels across the middle of a 1290x2796 portrait image, as the template's art is: Android clips the system splash icon to that circle.
- **Take the template's `frontend/src/lib/splash.ts` and its test.** The overlay's image now covers the whole window: on Android the native app sets `--ziggy-window-inset-<side>`, and the image reaches past the page by those amounts, so the art stays where the native splash picture has it when the overlay takes over. Without it, on Android the art jumps as the overlay starts to fade.

## v0.0.26

- **iOS: show the splash art on the launch screen.** Copy the template's `native/ios/ZiggyTemplate/LaunchScreen.storyboard` into the app, add it to the app target's resources, and in `Info.plist` replace the `UILaunchScreen` entry with `UILaunchStoryboardName` set to `LaunchScreen`. Without it the launch screen is only the `SplashBackground` colour and the art appears after it.
- **An app with a splash calls `window.ziggy.splashFading(durationMilliseconds)` as its frontend overlay starts to fade.** Take the template's `frontend/src/lib/splash.ts` and its test, which add the `onFadeStart` option, and pass `onFadeStart: durationMilliseconds => window.ziggy.splashFading(durationMilliseconds)` to `installSplashScreen`, as the template's `frontend/src/main.ts` does. Until the app calls it, the Linux native splash picture stays over the app. A fake of `IZiggyBridge` in the app's tests adds `splashFading`.
- **Take `android:postSplashScreenTheme` out of `native/android/app/src/main/res/values-v31/styles.xml`.** The Android framework has no such attribute, so with it the Android build fails in `:app:processDebugResources`. `scripts/generate-app-assets.sh` no longer writes it.
- **Add `native/android/app/src/main/res/drawable/splash.png`, a copy of `drawable-port/splash.png`.** Without a default splash image, release lint fails the Android release build with `MissingDefaultResource`. `scripts/generate-app-assets.sh` now writes it.

## v0.0.24

- **`ziggy_config` has `has_key_press` and `is_mobile`.** Native code of the app's own that fills a `ziggy_config` field by field sets both.
- **New, and optional:** the remote control command `press-key` and the smoke test helper `press_key`. Copy `press_key` from the template's `smoke-tests/lib/common.sh` into the app's own to use it.
- **Every shortcut runs in the frontend.** A native app of the app's own registers no accelerator, key equivalent or key monitor: it shows each item's shortcut and runs the action the frontend posts.
- **`ziggy_standalone_action_shortcuts` returns no shortcut.** A native app that read it registers nothing.
- **A menu item with a shortcut a text box keeps fails the build,** so move the shortcut to an action with no menu item. Two shortcuts that are the same key press fail the build, which covers `Plus` and `Equal`, and on Linux and Windows `Ctrl+<key>` beside `CmdOrCtrl+<key>`. Two actions that are not on the menu and have the same shortcut also fail the build.
- **A held shortcut key runs its action once per press.**
- **A shortcut on a letter, a digit, `Plus`, `Minus`, `Equal` or `?` runs from the key that types its character.** One that holds Shift with a digit, `Plus`, `Minus` or `Equal` fails the build, so add Ctrl, Alt or Cmd.
- **WebView2's browser accelerator keys are off on Windows,** so an app that relied on F5 or Ctrl+F adds a menu item or an action.
- **New, and optional:** a shortcut can be `?` (see [Menus](user-guide/menus.md#keyboard-shortcuts)).
- **`ZiggyBridge.view` is the window or controller content for macOS and iOS apps.** Put `newBridge.view` on screen; `ZiggyBridge.webView` remains the app's own web view.
- **New, and optional:** `.splash` on `app.zon`. The frontend's matching overlay is app code; the template's `frontend/src/lib/splash.ts` is the copy to take. See [App icons and splash screens](user-guide/app-icons-and-splash.md).
- **`HandlerServices.VTable` has `configPath` and `statePath`.** Code of the app's that builds its own handler services vtable, such as a test, adds both.
- **`ITaskContext` has `configPath` and `statePath`,** and the task context constructor takes them. Code of the app's that builds a task context passes the two paths, or empty strings when the code it runs reads neither file.
- **`window.ziggy` has `getConfig`, `setConfig`, `getState`, `setState` and `getConfigProblem`.** A fake of `IZiggyBridge` in the app's tests adds the five.
- **The frontend reads and writes any config key or state key.** `window.ziggy.getConfig`, `setConfig`, `getState` and `setState` are not limited to a list; an app that wants to restrict them checks the key path in its own handlers.
- **The app's smoke tests set `<NAME>_CONFIG_DIR` and `<NAME>_STATE_DIR`.** The template's launchers show how: `env` on the desktop, `SIMCTL_CHILD_` variables on iOS and the `ZIGGY_TEST_APP_` extras on Android, which `ZiggyNativeApp.start` reads into the environment.
- **New, and optional:** the config and state files and `ziggy.config_state`, the typed key-path API that reads and writes them. See [the config file](user-guide/config-file.md) and [the state file](user-guide/state-file.md).
- **The theme setting.** `theme` is a top-level config key (`light`, `dark` or `system`), `--theme` overrides it for one run, and the Android extra `ziggy.theme` does the same. A page follows it with `prefers-color-scheme`. See [Theme](user-guide/theme.md).
- **`--light`, `--dark` and `--system` are Ziggy's,** short for `--theme`, and the environment variable `ZIGGY_THEME` sets the theme setting too. Ziggy takes the options out of the arguments, so an app that had an option of its own by one of those names renames it. An app's smoke tests can set `ZIGGY_THEME=light` so the Linux app never connects to the session bus (see [Theme](user-guide/theme.md)).
- **`window.ziggy` has `onConfigChanged` and `removeConfigChangedListener`.** A fake of `IZiggyBridge` in the app's tests adds the two.
- **`MainActivity.onConfigurationChanged` forwards to `ZiggyNativeApp.onConfigurationChanged`,** so a mobile's night mode change reaches the core. The template's activity shows it.
- **The template's `index.html` sets the page's background from `prefers-color-scheme`,** so the first paint has the right colour.
- **The Android web view must be created with the activity as its context,** which the template's `MainActivity` already does, so the activity's theme sets the page's colour scheme.
- **New, and optional:** `.backgrounds` on the app's `App`, the window colours each theme is painted in. The default is white and black.
- **The remote control server holds every app that connects, each as a numbered window.** A command names its window with a `window` field; a command for a window that has not connected waits for it. A smoke test that stops the app and starts it again starts a new remote control server for the new run, as the test app's `restart_test_app` does, so the new app is window 1.
- **`HandlerServices.VTable` has `new_window`.** Code of the app's that builds its own handler services vtable, such as a test, adds a `new_window` entry.
- **`window.ziggy` has `newWindow`.** A fake of `IZiggyBridge` in the app's tests adds it.
- **`ziggy_config` has `has_new_window`.** Native code of the app's own that fills a `ziggy_config` field by field sets it.
- **Log file names carry the process id: `<name>-<start time>-<pid>.log`.** A test or script of the app's that matches the file name exactly allows for it.
- **On Linux and macOS, Quit ends every window of the app, and SIGTERM ends a window as its Quit does.** Each window records itself under `windows` in the app's data directory.
- **New, and optional:** a new window, opened with `window.ziggy.newWindow(arguments)` or `HandlerServices.new_window` (see [New windows](user-guide/new-windows.md)).

## v0.0.23

- **Menu items' `accelerator` is now `shortcut`.** Rename every `.accelerator =` in the app's menu to `.shortcut =`. The syntax of the shortcut is unchanged.
- **`ziggy.accelerator` is now `ziggy.shortcut`,** and its type `Accelerator` is now `Shortcut`. Change any code of the app's that uses them.
- **The menu is no longer JSON.** `ziggy.menu.menuJson` and `RegisteredApp.menu_json` are gone: the menu is `ziggy.menu.menuEntries(menu, actions)` and `RegisteredApp.menu_entries`, a list of entries. Change any test of the app's that reads the menu JSON to read the entries. Native code of the app's own that called `ziggy_menu_json` calls `ziggy_menu` instead (see `ziggy.h`).
- **`HandlerServices.VTable` has `runAction`.** Code of the app's that builds its own handler services vtable, such as a test, adds a `runAction` entry.
- **`window.ziggy` has `registerAction`, `removeAction`, `runAction` and `listActions`.** A fake of `IZiggyBridge` in the app's tests adds the four.
- **New, and optional:** actions, passed to `ziggy.core.App` as `.actions` (see [Actions](user-guide/actions.md)).
