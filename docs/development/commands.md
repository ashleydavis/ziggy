# Commands in Ziggy's repository

Terms are defined in the [glossary](../glossary.md). An app's own scripts are in [Scripts](../user-guide/scripts.md).

`<platform>` is `linux`, `windows`, `macos`, `android` or `ios`, and each platform's commands run on that platform: Linux on Linux, Windows under Git Bash on Windows, macOS and iOS on a Mac with Xcode 14.2 or newer, Android on Linux or a Mac.

Run from the root of Ziggy's repository.

| Command | What it does |
|---|---|
| `bun run setup` | Runs the `setup` of the template and of the test app. |
| `bun run compile` (alias `bun run c`) | Type-checks the TypeScript: `ziggy`, the template's frontend and the test app's frontend. |
| `bun run compile:zig` | Runs the `compile:zig` of the template and of the test app. |
| `bun run test` (alias `bun run t`) | The TypeScript unit tests: `ziggy`, the template's frontend and the test app's frontend. |
| `bun run test:zig` | Every Zig test (`zig build test`): Ziggy's core library and its task queue, the config-state package, the utils and the log, the parts of the Linux and Windows native apps that need no platform, the dev backend, the template's backend and the test app's backend. It builds each app's frontend first. `bun run test:zig -- -Dtest-filter=<text>` runs only the tests whose names contain the text, in every suite the loop runs, `config-state` included. The option may be given more than once. `zig build test -Dcoverage=<dir>` writes a kcov line-coverage report of each unit test program under the directory, which needs `kcov` on `PATH`. |
| `zig build compile` | Compiles every Zig source file and test set without running anything: the core, utils, log and config-state packages with their tests, the Linux and Windows native app tests, the dev host tests, and the template's and test app's backends with their tests. It also compiles each app's backend for macOS, iOS and Windows, checks the Windows native app for a Windows target, and builds each app's Android APK. |
| `bun run test:zig:android` | The Zig unit tests of Ziggy's core library and the test app's backend, on an Android emulator or device. |
| `bun run test:zig:ios` | The Zig unit tests of Ziggy's core library and the test app's backend, on a booted iOS simulator. |
| `bun run test:android-shell` | The JUnit tests of Ziggy's Android native app, on this machine's JVM. Needs no device. |
| `bun run diagrams` | Draws every diagram under `docs/development/diagrams` from its Mermaid source into the SVG the docs show. |
| `bun run install-hooks` | Installs the pre-commit hook into this clone. Run once per clone. See `scripts/install-hooks.md`. |
| `bun run test:everything` | Runs the checks (`compile`, `test`, `compile:zig`, `test:zig` and `test:smoke`) whose files changed since each last passed. The pre-commit hook runs it. `-- --force` runs them all. See `scripts/test-everything.md`. |
| `bun run <command>:ziggy-template:<platform>` | Runs the template's `<command>:<platform>`, for `sync`, `build`, `run`, `open`, `package` and `clean`. |
| `bun run distribute:ziggy-template:android` | Runs the template's `distribute:android`. |
| `bun run dev:ziggy-template` | Runs the template's `dev`. |
| `bun run test:smoke` | Ziggy's smoke tests, which drive its test app (`apps/ziggy-test-app`), on this machine's desktop platform. `test:smoke:android` and `test:smoke:ios` run them on an attached Android device or emulator (the ones `ZIGGY_ANDROID_DEVICES` names when it is set, else a plugged-in device in preference to an emulator) and on a connected iPhone or iPad or else the iOS simulator. `-- <number\|name>` after any of them runs one scenario. `-- --extras` also runs the optional scenarios that check the system's theme, which never run without it (see `smoke-tests/run.md`). |

Any other command of the template runs from the root with `bun run --filter=ziggy-template <command>`.

## Dev mode

An app's `bun run dev` runs the supervisor (`zig build <name>-dev`). Its options go after `--`, as in `zig build my-app-dev -- --no-open`:

| Option | What it does |
|---|---|
| `--no-open` | Leaves the browser closed. The address to open is printed. |
| `--port <port>` | Serves the app on that port instead of one the operating system chooses. |
| `--remote-control <host:port>` | Passes the address on to the dev backend, which connects to the [remote control server](../../tools/remote-control-server/README.md) there and starts in test mode, so a test can drive it as it drives a native app. |

`zig build <name>-dev-host` builds the dev backend alone, to `zig-out/bin/<name>-dev-host`. It takes `--data-dir <dir>` (the app's data directory) and `--ui-port <port>` (the port of the dev server it forwards to), and optionally `--port <port>`, `--port-file <file>` (where it writes the port it listens on) and `--remote-control <host:port>` (the remote control server it connects to, which turns test mode on, as in a native app).

## See also

- [Dependencies](../user-guide/dependencies.md): what to install on each platform before these commands run, what each dependency is and why it is needed.
- [Developing Ziggy](developing-ziggy.md#setting-up): setting up Ziggy's repository.
- [Smoke tests](../../smoke-tests/run.md): how the smoke tests run.
