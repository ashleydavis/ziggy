# run.sh

Runs the Ziggy test app's smoke test scenarios for one platform. Invoked by the root `package.json` scripts `test:smoke`, `test:smoke:android` and `test:smoke:ios`, never directly. Terms are defined in [Ziggy's glossary](https://github.com/ashleydavis/ziggy/blob/main/docs/glossary.md).

## Arguments

- `<platform>`: `linux`, `windows`, `macos`, `android` or `ios` (a connected iPhone or iPad when there is one, see `lib/ios-device.sh`, otherwise a simulator). Each has a platform library in `lib/<platform>.sh` that puts the app in place, starts it and stops it.
- `--extras`: also run the scenarios in `extras`, the ones that check the system's theme (see below). Without it they never run, even when named.
- `[scenario]`: optional scenario number or name, to run one scenario.

## Behaviour

Puts the built test app in place once for the platform. `ZIGGY_SMOKE_BUILD` names a directory the platform's build script already built it into, as CI's `app-build` job does: `bin/ziggy-test-app` (Linux, `--prefix`), `ziggy-test-app/ziggy-test-app.exe` (Windows, `--prefix`), `xcode/Build/Products/Release/ZiggyTestApp.app` (macOS, `--build-dir <dir>/xcode`), `xcode/Build/Products/Release-iphonesimulator/ZiggyTestApp.app` (iOS simulator) or `ziggy-test-app.apk` (Android, `--output-dir`). When it is not set, the build script builds into the run directory. A connected iPhone or iPad always gets a device build of its own. Then runs each scenario's `test.sh`, one after another, giving each its own temporary directory and a held-to timeout.

Once the app is in place, a platform library may warm up before the scenarios: on the iOS simulator the library boots the simulator and installs the app before the first scenario, outside the scenarios' timeouts, so a slow boot is not a failed scenario. A scenario starts the app with `start_test_app`, which starts the [remote control server](../tools/remote-control-server/README.md) on ports the system chooses, reads the ports from the line it prints when it listens and starts the app with `--remote-control` and the server's app port (the `ziggy.remoteControl` extra on Android). The app connects out to the server. The scenario talks to the server's script port. On Android, `adb reverse` carries the app port from the device to the host. See `lib/common.sh` for what a scenario can do and what a platform library implements. Every process started is recorded as it is launched, and any still running at the end fails the run and is stopped. The whole run, builds included, is held to `ZIGGY_SUITE_TIMEOUT` (1500 seconds unless set, see `lib/test-timeout.sh`), which ends a stuck run with a report well inside the CI step caps, so the step keeps its log.

## Scenarios

- `1-reply`: the frontend loads and the backend sends a message response.
- `2-short-task`: a short task sends output and progress and its job goes away.
- `3-long-task-with-children`: a long task queues children and waits for them while the frontend stays responsive.
- `4-cancel-long-task`: cancelling a source stops its task early.
- `5-cancel-one-of-several-sources`: cancelling one source leaves the other tasks running.
- `6-edges`: a large payload, text with quotes and non-ASCII characters, an error message response, a failing task, a file in the data directory and the native call.
- `7-control-reports-bad-commands`: the remote control connection replies to a line that is not a command with an error and keeps working.
- `8-starts-without-remote-control`: the app started without `--remote-control` runs and never connects to the remote control server.
- `9-quit-ends-everything`: quitting with tasks running ends the app and everything it started.
- `10-pickers`: the file and directory buttons show what the dialogs return, several files, a directory, a save location and a cancel. The scenario supplies each dialog's result through the remote control connection, so no native dialog is shown.
- `16-media-server`: the frontend loads an image and a video from the loopback HTTP server in the test app's backend, and fetches a range of bytes with a `Range` header. The video is read to its metadata only, because the Android emulator's software video decoding crashes the emulator.
- `17-ui-storage`: a value the frontend writes to `localStorage` and to IndexedDB is still there after the app is quit and started again. It waits before the restart because Android's web view writes `localStorage` to disk a few seconds after the frontend sets it.
- `18-keep-alive-survives-leaving`: on a mobile device, a keep-alive background task goes on counting in a file in the data directory when the app is sent to the background, and on Android the foreground service is running. On a desktop, closing the window quits the app even with a keep-alive task running, and the scenario checks the app ends.
- `21-app-own-code`: the parts of Ziggy an app's own backend code uses beyond messages and tasks: an error the app describes in a sentence, a task that reads its id, type, source and child limit from its context, a task that runs children one after another and stops when cancelled, a task queued and a task cancelled from the app's code, an event the app sends to the frontend, the app observing tasks end and send events and the frontend removing its listeners for an event.

- `26-log-files`: a task's info and error lines, a message handler's line and a line the frontend logs with `window.ziggy.log` reach the log files the test app writes in its data directory, tagged with the worker and `Frontend` (the handler's line, logged on the main thread, has no tag), the error line is in the error log file too, and both files end with their footers when the app quits. On a connected iPhone or iPad, whose data directory the host cannot read, the files are not checked.
- `28-config-and-state`: the frontend sets and gets a value of the config file and of the state file through dotted key paths, the backend's message handler and its task read the config file, and both values are still there after the app is started again.

The scenarios in `native-only` run in a native app on every platform:

- `24-ui-address`: the frontend is served from the platform's address (`ziggy-app://app/` on Linux, macOS and iOS, `https://ziggy-app.invalid/` on Windows and Android), the page is a secure context, and `localStorage`, IndexedDB, and `fetch` and `XMLHttpRequest` of the frontend's own files work there.
- `32-external-links`: a plain link, a `target="_blank"` link followed 1.5 s after a click and a `window.open` 1.5 s after a click, so no user gesture is behind the last two. On Linux a failed open is first checked to reach the app's log, then each link reaches the system's handler for `https` (a URL handler of the scenario's own); on Android each reaches it through the device log. On Windows, macOS and iOS the app is still running half a second after each open, and on Windows the app's log shows the new window request; on Linux, Windows and macOS the frontend still holds the marker it was given. On Windows, macOS and iOS nothing checks that the system was asked to open the address, because no test hook reports it and the system's handler there cannot be replaced without changing a machine-wide setting.

The scenarios in `desktop-only` run on Linux, Windows and macOS and not on a mobile device, because they use the menu or the window, which are desktop features, or, like `36-window-targeting`, start a second app process, which a mobile does not run. The scenarios that use the menu choose items through the remote control connection's `menu` command, which calls the native app's own function for the item, the one a click runs, so the native app's actions really happen, and they press shortcuts through `press-key`, which the native app delivers as a user's key press:

- `11-menu-ui-actions`: About, and the items that start and cancel tasks, do what their buttons do.
- `12-menu-view`: Reload starts the frontend afresh, and the zoom items change the size of the area the frontend is drawn in.
- `13-menu-edit`: Select All, Cut, Paste, Copy, Undo and Redo edit the frontend's text area.
- `14-menu-quit`: Quit ends the app and everything it started, with tasks running.
- `15-menu-devtools`: Toggle Developer Tools opens and closes the developer tools, seen the way each platform shows them.
- `19-normal-task-ends-with-window`: closing the window with only a normal background task running ends the app.
- `20-drop-files`: a file dropped on the window gets its real path from `getPathForFile`, and a file of another size does not. The drop is faked in two steps, because no tool can drag a file into the window: the `drop` command records it with the backend and `drop-file` gives the frontend a drop event. The native app's own reading of a real drop is not covered by any automatic test.
- `25-close-with-dialog-open`: quitting while a real file dialog is open ends the app. Nothing reports that the dialog is on screen, so the scenario waits a second after the click before it quits.
- `29-config-files`: a config file with a bad line is reported by its line, the app runs on its defaults and the file is left alone; an unreadable state file is logged and the app starts with an empty state; a write keeps the file's comment and its other key; and a menu item's Zig function reads the config file.
- `32-text-box-keys`: a shortcut with no Ctrl, Alt or Cmd runs its action outside a text box, and a focused text area keeps Escape, Enter, Down and `?`, so Enter types a newline and `?` a question mark.
- `33-browser-keys`: Ctrl+= and Ctrl+Plus zoom in by one step, Ctrl+Minus zooms out and Ctrl+0 resets, and a key the app does not define, F5, does nothing to the page.
- `34-question-mark-shortcut`: `listActions` reports `?`, `?` runs its action outside a text box, and a focused text area types a question mark instead.
- `35-zoom-keys`: pressing the zoom shortcuts through `press-key` changes the size of the area the frontend is drawn in, and Ctrl+0 puts it back.
- `36-window-targeting`: two app processes on one remote control server are windows 1 and 2, a command reaches the window its `window` field names (window 1 when it has none) and closing window 1 leaves window 2 working.
- `37-new-window`: the menu item starts window 2 as a process of its own with the arguments its action gives; window 2 runs its own frontend and backend; on Linux and macOS closing window 4 ends its process, closing window 1 leaves windows 2 and 3 running, and Quit in window 3 ends window 2 and window 3 and writes every window's log footer; on Windows closing window 1 ends its process and leaves window 2, and Quit in window 2 ends only its process.


Every other scenario runs the app in the light theme: `lib/common.sh` sets `ZIGGY_THEME=light` unless the scenario sets it, so no scenario depends on the system's theme and the Linux app never connects to the session bus (see [Theme](../docs/user-guide/theme.md)).

The scenarios in `extras` check the system's theme, and set `ZIGGY_THEME=system`. They are optional: they run only when the runner is given `--extras`.

They are not run in the workflows. The app reads the system's theme from the desktop, and on Linux that is the desktop portal over a session bus. The CI runner has no session bus and no portal. Giving it them would mean installing and configuring a desktop session in the workflow for these two scenarios alone, and without them every start of an app with the setting `system` waits 25 seconds and the job runs out of time.

They are not run in a plain local run either. `30-system-theme` changes the system's appearance, which on a desktop is the developer's own screen, while the run lasts. Both scenarios also depend on the developer's own desktop, so a plain run would pass or fail by how that machine is set up rather than by Ziggy's code. Run them on purpose, with `--extras`:

- `30-system-theme`: with the setting `system`, a change of the system's appearance reaches the page while the app stays in front. It puts the appearance it found back at the end. It runs where the platform library can change the appearance (`ziggy_platform_changes_appearance`), which a connected iPhone or iPad cannot.
- `desktop-only/31-system-theme`: on Linux, Windows and macOS, with the setting `system`, the page's theme is the operating system's theme.

To run every scenario, extras included:

```
bun run test:smoke -- --extras
```

To run one of them:

```
bun run test:smoke -- --extras 30-system-theme
```

Toggle Full Screen is not smoke tested. The Linux suite runs on a virtual display with no window manager, and nothing honours a request for full screen there, so there is nothing to see change.

## Building on Android

The Android library builds the APKs with the package script through the one Gradle project and synced library directory of the checkout. Two runs building at the same time would swap the library under each other, so `ziggy_platform_prepare` in `lib/android.sh` holds a lock file inside that build directory for the whole build. A second run waits for the first to finish building, then builds its own.
