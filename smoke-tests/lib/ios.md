# ios.sh

The iOS simulator platform library of the smoke tests: it builds the app, boots the simulator and installs the app once before the scenarios, installs it again for each scenario, launches it with `--remote-control` and, when
`ZIGGY_THEME` is set, `--theme`, and stops it. It also changes the simulator's appearance for the extras scenarios. When a
device is connected, `ios-device.sh` replaces these functions. `common.sh` sources it. See [run.md](../run.md).
