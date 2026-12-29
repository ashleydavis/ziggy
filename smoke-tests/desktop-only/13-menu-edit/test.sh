#!/usr/bin/env bash

# Root cause experiment: sends variants of the app's paste key event to the app's page.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

export WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=9222 --remote-allow-origins=*"
start_test_app
powershell -NoProfile -Command "Set-Clipboard -Value 'from the clipboard'"
bun "$ZIGGY_SMOKE_DIR/../root-cause/dispatch-variants.ts" 9222 2>&1 || fail "SETUP: the variants did not run"
