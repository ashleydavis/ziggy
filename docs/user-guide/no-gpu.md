# Running without the graphics card

`--no-gpu` on a desktop app's command line makes the web view draw without the graphics card for one run. A graphics driver with a fault can crash the web view's process, which leaves the app's window blank. A user it happens to starts the app with `--no-gpu`. Every Ziggy app has the option, and the app declares nothing for it.

| Platform | What it does |
|---|---|
| Linux | Turns off WebKitGTK's hardware acceleration and gives EGL and GLX Mesa's software drawing, so the graphics card's driver is not loaded. When Mesa's EGL library is missing (`libegl-mesa0` on Debian and Ubuntu), the app prints that the driver can still be loaded. |
| Windows | Adds `--disable-gpu` to WebView2's browser arguments (`WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS`), after any the user has set. |
| macOS | Prints that the option has no effect, because WKWebView has no setting for it. |

Drawing with the processor is slower, so the option is for a user who needs it, and for smoke tests on a machine whose driver crashes. The app's `on_create` receives `--no-gpu` with the rest of the command line. A [new window](new-windows.md) is started with it too.
