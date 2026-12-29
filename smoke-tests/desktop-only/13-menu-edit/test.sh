#!/usr/bin/env bash

# Root cause experiment: the first half of 13-menu-edit, up to the paste that never arrived, with a probe of the clipboard.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

probe() {
    echo "PROBE at: $1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$(windows_native_path "$ZIGGY_SMOKE_DIR/../root-cause/probe.ps1")" 2>&1
}

# Prints whether the notes hold the text within 10 seconds.
report_value() {
    local waited=0
    local shown=""
    while [ "$waited" -lt 10 ]; do
        shown="$(control '{"command":"get-value","dataId":"notes"}')" || exit 1
        shown="$(printf '%s' "$shown" | jq -rb '.value')"
        if [ "$shown" = "$2" ]; then
            echo "STEP $1: notes hold \"$shown\" after $waited s"
            return 0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    echo "STEP $1: MISSING, notes hold \"$shown\" and not \"$2\""
    return 1
}

start_test_app

if [ "$EXPERIMENT_FOREGROUND" != "unchanged" ]; then
    powershell -NoProfile -ExecutionPolicy Bypass -File "$(windows_native_path "$ZIGGY_SMOKE_DIR/../root-cause/set-foreground.ps1")" -Target "$EXPERIMENT_FOREGROUND" 2>&1 || fail "SETUP: could not set the foreground window"
fi

insert_text notes "hello world"
report_value insert "hello world" || fail "insert"
choose_menu_item select-all
choose_menu_item cut
report_value cut "" || fail "cut"
choose_menu_item paste
if report_value paste "hello world"; then
    probe "after a paste that worked"
    exit 0
fi
probe "after a paste that did not arrive"
choose_menu_item paste
report_value second-paste "hello world"
press_key CmdOrCtrl+V
report_value ctrl-v "hello world"
fail "the first paste never arrived"
