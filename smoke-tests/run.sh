#!/usr/bin/env bash

# Runs the Ziggy test app's smoke test scenarios for one platform. Invoked by the root package.json scripts, never directly.
# See run.md.

set -u

SMOKE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SMOKE_DIR/../apps/ziggy-test-app" && pwd)"

source "$SMOKE_DIR/lib/test-lib.sh"
source "$SMOKE_DIR/lib/test-timeout.sh"
source "$SMOKE_DIR/lib/process-control.sh"


PLATFORM="${1:-}"
SCENARIO_FILTER=""
EXTRAS=""

usage() {
    echo "Usage: run.sh <linux|windows|macos|android|ios> [--extras] [scenario number or name]" >&2
    exit 2
}

case "$PLATFORM" in
    linux|windows|macos|android|ios)
        ;;
    *)
        usage
        ;;
esac
shift

for argument in "$@"; do
    case "$argument" in
        --extras)
            EXTRAS="yes"
            ;;
        -*)
            usage
            ;;
        *)
            if [ -n "$SCENARIO_FILTER" ]; then
                usage
            fi
            SCENARIO_FILTER="$argument"
            ;;
    esac
done

if [ ! -f "$SMOKE_DIR/lib/$PLATFORM.sh" ]; then
    echo "There is no platform library for $PLATFORM: $SMOKE_DIR/lib/$PLATFORM.sh" >&2
    exit 2
fi

# Every process this run starts is recorded as it is launched, so it can be checked for leaks and cleaned up at the end.
export ZIGGY_LAUNCHED_GROUPS
ZIGGY_LAUNCHED_GROUPS="$(mktemp "${TMPDIR:-/tmp}/ziggy-test-app-launched-XXXXXX")"

RUN_DIR="$(ziggy_test_temp_dir "ziggy-test-app-run")"
export ZIGGY_SMOKE_RUN_DIR="$RUN_DIR"
export ZIGGY_SMOKE_DIR="$SMOKE_DIR"
export ZIGGY_SMOKE_PLATFORM="$PLATFORM"
export ZIGGY_SMOKE_APP_DIR="$APP_DIR"

cleanup_run() {
    stop_suite_watchdog
    local pgid
    while read -r kind pgid; do
        if [ "$kind" = "pgid" ]; then
            kill_process_group "$pgid" || true
        fi
    done < "$ZIGGY_LAUNCHED_GROUPS"
    rm -f "$ZIGGY_LAUNCHED_GROUPS"
}
trap cleanup_run EXIT

# The Windows smoke jobs of four Release workflow runs (the latest 40153891121) ran a smoke step for 45 minutes until the runner
# lost contact, past the step's own cap, and GitHub kept no log of which scenario hung. The ceiling ends the run
# well inside every step cap, so the step fails with its log.
start_suite_watchdog "smoke tests on $PLATFORM" "$ZIGGY_SUITE_TIMEOUT"

source "$SMOKE_DIR/lib/$PLATFORM.sh"

echo "Building the test app for $PLATFORM..."
if ! ziggy_platform_prepare "$RUN_DIR"; then
    echo "FAILED: could not build the test app for $PLATFORM." >&2
    exit 1
fi

# A platform may do what its first scenario would otherwise pay for before the scenarios start, outside their timeouts, such
# as the iOS simulator's boot. A platform that needs nothing defines nothing, and this does nothing.
if ! declare -F ziggy_platform_warm_up > /dev/null; then
    ziggy_platform_warm_up() {
        return 0
    }
fi

if ! ziggy_platform_warm_up "$RUN_DIR"; then
    echo "FAILED: could not prepare $PLATFORM for the scenarios." >&2
    exit 1
fi
#
# Prints the scenario directories this platform runs, one per line, in numeric order: the ones every platform runs, in
# a native app the ones about what only a native app has (such as the address it serves the frontend from), on a desktop
# platform the ones about desktop features such as the menu, and with --extras the ones that check the system's theme.
#
list_scenarios() {
    {
        ls -d "$SMOKE_DIR"/[0-9]*
        case "$PLATFORM" in
            linux|windows|macos|android|ios)
                ls -d "$SMOKE_DIR"/native-only/[0-9]*
                ;;
        esac
        case "$PLATFORM" in
            linux|windows|macos)
                ls -d "$SMOKE_DIR"/desktop-only/[0-9]*
                ;;
        esac
        # The extras check the system's theme, which depends on the machine's desktop and, for 30-system-theme, changes it.
        # They run only when --extras is given.
        if [ -n "$EXTRAS" ]; then
            if ziggy_platform_changes_appearance; then
                ls -d "$SMOKE_DIR"/extras/[0-9]*
            fi
            case "$PLATFORM" in
                linux|windows|macos)
                    ls -d "$SMOKE_DIR"/extras/desktop-only/[0-9]*
                    ;;
            esac
        fi
    } | while IFS= read -r directory; do
        printf '%s\t%s\n' "$(basename "$directory")" "$directory"
    done | sort -V | cut -f2
}


passed=0
failed=0
failed_names=""

while IFS= read -r scenario_dir; do
    [ -f "$scenario_dir/test.sh" ] || continue
    scenario_name="$(basename "$scenario_dir")"
    scenario_number="${scenario_name%%-*}"
    if [ -n "$SCENARIO_FILTER" ] && [ "$SCENARIO_FILTER" != "$scenario_name" ] && [ "$SCENARIO_FILTER" != "$scenario_number" ]; then
        continue
    fi
    test_dir="$(ziggy_test_temp_dir "ziggy-test-app-$scenario_name")"
    echo "--- $scenario_name"
    ZIGGY_TEST_DIR="$test_dir" run_test_with_timeout "$ZIGGY_PER_TEST_TIMEOUT" bash "$scenario_dir/test.sh" < /dev/null
    status=$?
    if [ "$status" -eq 0 ]; then
        echo "PASSED: $scenario_name"
        passed=$((passed + 1))
    else
        if test_timed_out "$status"; then
            echo "FAILED: $scenario_name ran out of time. Its files are in $test_dir"
        else
            echo "FAILED: $scenario_name (exit $status). Its files are in $test_dir"
        fi
        # A runner keeps none of the scenario's files, so the end of each log the app, its dev server and its browser wrote is
        # printed here, where the run's own log keeps it.
        for log_file in "$test_dir"/*.log; do
            if [ -f "$log_file" ]; then
                echo "--- the end of $(basename "$log_file"):"
                tail -n 60 "$log_file"
            fi
        done
        failed=$((failed + 1))
        failed_names="$failed_names $scenario_name"
    fi
done < <(list_scenarios)

leaked="$(list_leaked_launches)"
if [ -n "$leaked" ]; then
    echo "FAILED: processes this run started are still running:" >&2
    echo "$leaked" >&2
    failed=$((failed + 1))
fi

echo "Passed $passed, failed $failed."
if [ "$failed" -ne 0 ]; then
    echo "Failed:$failed_names"
    exit 1
fi
if [ "$passed" -eq 0 ]; then
    echo "No scenario ran." >&2
    exit 1
fi
exit 0
