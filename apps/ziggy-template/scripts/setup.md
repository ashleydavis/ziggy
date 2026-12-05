# setup.sh

Runs the setup scripts that apply to this machine: iOS and Android on a Mac, Windows under Git Bash and Android on Linux. Every platform also fetches the pinned WebView2 SDK, because `zig build compile` checks the Windows native app. The Windows script fetches the WiX Toolset and installs Microsoft's C++ toolchain and the Windows SDK when they are missing. No arguments. The root `bun run setup` reaches it through this package's `setup` script.

## See also

- [setup-windows.sh](setup-windows.md): what the Windows setup installs and why.
