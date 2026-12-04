#!/usr/bin/env bats
#
# Unit tests for scripts/emulators.sh.

load test_helper

setup() {
    common_setup
    source "$SCRIPTS_DIR/base.sh"
    source "$SCRIPTS_DIR/emulators.sh"
    EMULATOR_POLL_INTERVAL=0.1
    export ORKA_EMULATOR_DEPLOY_TIMEOUT=10
    export ORKA_VM_NAME_PREFIX=buildkite-agent
    export ORKA_STUB_EMC_JSON='[{"name":"pixel8-api36"},{"name":"tablet-api35"},{"name":"android-37.0"},{"name":"android-37-0"},{"name":"2"}]'
}

teardown() {
    stop_emulator_deploys
    delete_emulators > /dev/null 2>&1 || true
    common_teardown
}

# Starts the deploys and waits for them in one shell, since only that shell can wait on them.
deploy_emulators() {
    start_emulator_deploys "$@" && wait_emulator_deploys
}

# --- parse_emulator_configs -------------------------------------------------------------------

@test "parse_emulator_configs prints nothing for an unset list" {
    unset ORKA_EMULATOR_CONFIGS

    run parse_emulator_configs "${ORKA_EMULATOR_CONFIGS-}"

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parse_emulator_configs prints nothing for an empty list" {
    run parse_emulator_configs ""

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parse_emulator_configs prints nothing for a blank list" {
    run parse_emulator_configs " , ,, "

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parse_emulator_configs trims entries and skips empty ones" {
    run parse_emulator_configs " pixel8-api36 ,tablet-api35,, android-37.0,"

    [ "$status" -eq 0 ]
    [ "$output" = $'pixel8-api36\ntablet-api35\nandroid-37.0' ]
}

@test "parse_emulator_configs keeps a config named twice" {
    run parse_emulator_configs "pixel8-api36,pixel8-api36"

    [ "$output" = $'pixel8-api36\npixel8-api36' ]
}

@test "parse_emulator_configs treats newlines as separators" {
    run parse_emulator_configs $'pixel8-api36\ntablet-api35'

    [ "$output" = $'pixel8-api36\ntablet-api35' ]
}

# --- emulator_alias ---------------------------------------------------------------------------

@test "emulator_alias upper-cases and replaces dots and dashes" {
    [ "$(emulator_alias pixel8-api36)" = "PIXEL8_API36" ]
    [ "$(emulator_alias android-37.0)" = "ANDROID_37_0" ]
    [ "$(emulator_alias android-37-0)" = "ANDROID_37_0" ]
    [ "$(emulator_alias 2)" = "2" ]
}

# --- print_emulator_plan ----------------------------------------------------------------------

@test "print_emulator_plan lists each emulator's variables" {
    run print_emulator_plan pixel8-api36 tablet-api35

    [ "$status" -eq 0 ]
    assert_output_contains "  1. pixel8-api36 (ORKA_EMULATOR_1_*, ORKA_EMULATOR_PIXEL8_API36_*)"
    assert_output_contains "  2. tablet-api35 (ORKA_EMULATOR_2_*, ORKA_EMULATOR_TABLET_API35_*)"
}

@test "print_emulator_plan gives a config's alias to its first emulator only" {
    run print_emulator_plan pixel8-api36 pixel8-api36

    assert_output_contains "  1. pixel8-api36 (ORKA_EMULATOR_1_*, ORKA_EMULATOR_PIXEL8_API36_*)"
    assert_output_contains "  2. pixel8-api36 (ORKA_EMULATOR_2_*)"
}

@test "print_emulator_plan shows an alias that would replace another emulator's variables as skipped" {
    run print_emulator_plan 2 pixel8-api36

    assert_output_contains "  1. 2 (ORKA_EMULATOR_1_*, no alias: ORKA_EMULATOR_2_* belongs to another emulator)"
    assert_output_contains "  2. pixel8-api36 (ORKA_EMULATOR_2_*, ORKA_EMULATOR_PIXEL8_API36_*)"
}

# --- validate_emulator_configs ----------------------------------------------------------------

@test "validate_emulator_configs accepts configs that exist" {
    run validate_emulator_configs pixel8-api36 tablet-api35 pixel8-api36

    [ "$status" -eq 0 ]
    assert_orka_called emulator-config list -o json
}

@test "validate_emulator_configs rejects an unknown config and lists the existing ones" {
    run validate_emulator_configs pixel8-api36 pixel9-api99 pixel9-api99

    [ "$status" -eq 1 ]
    assert_output_contains "Unknown Android emulator config(s) in ORKA_EMULATOR_CONFIGS: pixel9-api99."
    assert_output_contains "Configs on this cluster: pixel8-api36, tablet-api35, android-37.0, android-37-0, 2."
}

@test "validate_emulator_configs says when the cluster has no configs" {
    export ORKA_STUB_EMC_JSON='[]'

    run validate_emulator_configs pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "This cluster has no Android emulator configs."
}

@test "validate_emulator_configs rejects two configs that share an alias" {
    run validate_emulator_configs android-37.0 android-37-0

    [ "$status" -eq 1 ]
    assert_output_contains "'android-37.0' and 'android-37-0' would both set ORKA_EMULATOR_ANDROID_37_0_*"
}

@test "validate_emulator_configs fails on a cluster without emulator support" {
    export ORKA_STUB_EMC_ERROR='Error: the server could not find the requested resource'

    run validate_emulator_configs pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "could not find the requested resource"
    assert_output_contains "Android emulators need Orka 4.0 or later"
}

@test "validate_emulator_configs rejects a deploy timeout that is not a whole number of minutes" {
    export ORKA_EMULATOR_DEPLOY_TIMEOUT=1.5

    run validate_emulator_configs pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "ORKA_EMULATOR_DEPLOY_TIMEOUT must be a whole number of minutes, but is '1.5'."
}

# --- emulator_name ----------------------------------------------------------------------------

@test "emulator_name appends -emu-<n> to a short VM name" {
    [ "$(emulator_name buildkite-agent-x7k2p 1 buildkite-agent)" = "buildkite-agent-x7k2p-emu-1" ]
    [ "$(emulator_name buildkite-agent-x7k2p 12 buildkite-agent)" = "buildkite-agent-x7k2p-emu-12" ]
}

@test "emulator_name shortens the prefix of a 63-character VM name and keeps the generated suffix" {
    prefix="ios-and-android-integration-tests-for-the-mobile-team-a"
    vm="${prefix}-x7k2p"
    [ "${#vm}" -eq 61 ]
    prefix="${prefix}bc"
    vm="${prefix}-x7k2p"
    [ "${#vm}" -eq 63 ]

    name=$(emulator_name "$vm" 1 "$prefix")

    [ "${#name}" -eq 63 ]
    [ "$name" = "ios-and-android-integration-tests-for-the-mobile-te-x7k2p-emu-1" ]
}

@test "emulator_name keeps names within 63 characters for multi-digit indexes" {
    prefix="$(printf 'a%.0s' {1..57})"
    vm="${prefix}-x7k2p"

    name=$(emulator_name "$vm" 10 "$prefix")

    [ "${#name}" -eq 63 ]
    [[ "$name" == *-x7k2p-emu-10 ]]
}

@test "emulator_name never leaves a double dash where it shortens" {
    # The cut falls right after the dash at position 51.
    prefix="$(printf 'b%.0s' {1..50})-cccccc"
    vm="${prefix}-x7k2p"
    [ "${#vm}" -eq 63 ]

    name=$(emulator_name "$vm" 1 "$prefix")

    [ "$name" = "$(printf 'b%.0s' {1..50})-x7k2p-emu-1" ]
}

@test "emulator_name falls back to the text after the last dash when the prefix does not match" {
    vm="$(printf 'c%.0s' {1..57})-x7k2p"

    name=$(emulator_name "$vm" 1 "some-other-prefix")

    [ "${#name}" -eq 63 ]
    [[ "$name" == *-x7k2p-emu-1 ]]
}

@test "emulator_name keeps the end of a long VM name without a dash or the prefix" {
    # Orka shortened a long prefix without dashes, so neither the prefix nor a dash marks the suffix.
    long="$(printf 'a%.0s' {1..58})"

    name_1=$(emulator_name "${long}b1234" 1 "${long}aaaa")
    name_2=$(emulator_name "${long}c9876" 1 "${long}aaaa")

    [ "${#name_1}" -eq 63 ]
    [[ "$name_1" == *b1234-emu-1 ]]
    [[ "$name_2" == *c9876-emu-1 ]]
    [ "$name_1" != "$name_2" ]
}

# --- deploy, wait, and export -----------------------------------------------------------------

@test "two emulators deploy in parallel and export the job contract" {
    run deploy_emulators buildkite-agent-x7k2p pixel8-api36 tablet-api35

    [ "$status" -eq 0 ]
    assert_orka_called emulator deploy buildkite-agent-x7k2p-emu-1 --vm buildkite-agent-x7k2p --config pixel8-api36 --timeout 10 -o json
    assert_orka_called emulator deploy buildkite-agent-x7k2p-emu-2 --vm buildkite-agent-x7k2p --config tablet-api35 --timeout 10 -o json
    assert_output_contains "Android emulator 'buildkite-agent-x7k2p-emu-2' (config 'tablet-api35') is reachable at 192.168.64.10:5558"

    run emulator_env_vars

    [ "$status" -eq 0 ]
    [ "$output" = "ORKA_EMULATOR_COUNT=2
ORKA_EMULATOR_1_ADB=192.168.64.10:5556
ORKA_EMULATOR_1_ADB_HOST=192.168.64.10
ORKA_EMULATOR_1_ADB_PORT=5556
ORKA_EMULATOR_1_NAME=buildkite-agent-x7k2p-emu-1
ORKA_EMULATOR_1_CONFIG=pixel8-api36
ORKA_EMULATOR_1_PLATFORM=android-36
ORKA_EMULATOR_1_IMAGE_TYPE=google_apis
ORKA_EMULATOR_1_DEVICE_PROFILE=pixel_8
ORKA_EMULATOR_2_ADB=192.168.64.10:5558
ORKA_EMULATOR_2_ADB_HOST=192.168.64.10
ORKA_EMULATOR_2_ADB_PORT=5558
ORKA_EMULATOR_2_NAME=buildkite-agent-x7k2p-emu-2
ORKA_EMULATOR_2_CONFIG=tablet-api35
ORKA_EMULATOR_2_PLATFORM=android-36
ORKA_EMULATOR_2_IMAGE_TYPE=google_apis
ORKA_EMULATOR_2_DEVICE_PROFILE=pixel_8
ORKA_EMULATOR_ADB=192.168.64.10:5556
ORKA_EMULATOR_ADB_HOST=192.168.64.10
ORKA_EMULATOR_ADB_PORT=5556
ORKA_EMULATOR_ADB_TARGETS=192.168.64.10:5556,192.168.64.10:5558
ORKA_EMULATOR_PIXEL8_API36_ADB=192.168.64.10:5556
ORKA_EMULATOR_PIXEL8_API36_ADB_HOST=192.168.64.10
ORKA_EMULATOR_PIXEL8_API36_ADB_PORT=5556
ORKA_EMULATOR_PIXEL8_API36_NAME=buildkite-agent-x7k2p-emu-1
ORKA_EMULATOR_PIXEL8_API36_CONFIG=pixel8-api36
ORKA_EMULATOR_TABLET_API35_ADB=192.168.64.10:5558
ORKA_EMULATOR_TABLET_API35_ADB_HOST=192.168.64.10
ORKA_EMULATOR_TABLET_API35_ADB_PORT=5558
ORKA_EMULATOR_TABLET_API35_NAME=buildkite-agent-x7k2p-emu-2
ORKA_EMULATOR_TABLET_API35_CONFIG=tablet-api35" ]
}

@test "an alias points to the first emulator with that config" {
    run deploy_emulators buildkite-agent-x7k2p pixel8-api36 pixel8-api36
    [ "$status" -eq 0 ]

    run emulator_env_vars

    [[ "$output" == *$'\nORKA_EMULATOR_PIXEL8_API36_ADB=192.168.64.10:5556\n'* ]]
    [[ "$output" == *$'\nORKA_EMULATOR_PIXEL8_API36_NAME=buildkite-agent-x7k2p-emu-1\n'* ]]
    [ "$(grep -c '^ORKA_EMULATOR_PIXEL8_API36_ADB=' <<< "$output")" -eq 1 ]
}

@test "an alias never replaces a fixed variable" {
    run deploy_emulators buildkite-agent-x7k2p 2 pixel8-api36
    [ "$status" -eq 0 ]

    run emulator_env_vars

    [ "$(grep -c '^ORKA_EMULATOR_2_NAME=' <<< "$output")" -eq 1 ]
    [[ "$output" == *$'\nORKA_EMULATOR_2_NAME=buildkite-agent-x7k2p-emu-2\n'* ]]
    [[ "$output" == *$'\nORKA_EMULATOR_2_CONFIG=pixel8-api36\n'* ]]
    assert_output_contains "Skipping ORKA_EMULATOR_2_*"
}

@test "a missing device profile exports an empty value" {
    deploy_fixture pixel8-api36 out '[{"name":"x","platform":"android-36","imageType":"google_apis","relayIp":"192.168.64.10","relayPort":5556}]'

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36
    [ "$status" -eq 0 ]

    run emulator_env_vars

    [[ "$output" == *$'\nORKA_EMULATOR_1_DEVICE_PROFILE=\n'* ]]
}

@test "a deploy that prints a single object instead of a list is accepted" {
    deploy_fixture pixel8-api36 out '{"name":"x","platform":"android-36","imageType":"google_apis","relayIp":"192.168.64.20","relayPort":6000}'

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36
    [ "$status" -eq 0 ]

    run emulator_env_vars

    [[ "$output" == *$'\nORKA_EMULATOR_ADB=192.168.64.20:6000\n'* ]]
}

@test "values are printed unquoted, on one line each" {
    deploy_fixture pixel8-api36 out '[{"name":"x","platform":"android 36","imageType":"it'"'"'s","deviceProfile":"pixel\n8","relayIp":"192.168.64.10","relayPort":5556}]'

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36
    [ "$status" -eq 0 ]

    run emulator_env_vars

    [[ "$output" == *$'\nORKA_EMULATOR_1_PLATFORM=android 36\n'* ]]
    [[ "$output" == *$'\nORKA_EMULATOR_1_IMAGE_TYPE=it\'s\n'* ]]
    [[ "$output" == *$'\nORKA_EMULATOR_1_DEVICE_PROFILE=pixel 8\n'* ]]
}

@test "a deploy without a relay address fails" {
    deploy_fixture pixel8-api36 out '[{"name":"x","status":"Pending","platform":"android-36","imageType":"google_apis"}]'

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "has no relay address (status: Pending)"
}

@test "a capacity failure says insufficient capacity" {
    deploy_fixture tablet-api35 err 'Error: emulator buildkite-agent-x7k2p-emu-2 is unschedulable: 0/1 nodes are available: 1 Insufficient memory'
    deploy_fixture tablet-api35 exit 1

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36 tablet-api35

    [ "$status" -eq 1 ]
    assert_output_contains "'buildkite-agent-x7k2p-emu-2' (config 'tablet-api35') failed to deploy (exit status 1)"
    assert_output_contains "1 Insufficient memory"
    assert_output_contains "Insufficient capacity"
}

@test "a failure that only mentions 'insufficient' is not called a capacity failure" {
    deploy_fixture pixel8-api36 err 'Error: insufficient permissions to create emulators'
    deploy_fixture pixel8-api36 exit 1

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "insufficient permissions"
    refute_output_contains "Insufficient capacity"
}

@test "a timed out deploy points at ORKA_EMULATOR_DEPLOY_TIMEOUT" {
    deploy_fixture pixel8-api36 err 'Error: timed out waiting for the emulator to deploy'
    deploy_fixture pixel8-api36 exit 1

    run deploy_emulators buildkite-agent-x7k2p pixel8-api36

    [ "$status" -eq 1 ]
    assert_output_contains "longer than ORKA_EMULATOR_DEPLOY_TIMEOUT (10 minute(s))"
}

@test "one failed deploy fails the wait and stops the others" {
    deploy_fixture pixel8-api36 sleep 20
    deploy_fixture tablet-api35 exit 1
    start_emulator_deploys buildkite-agent-x7k2p pixel8-api36 tablet-api35 > /dev/null
    pid=$(<"$EMULATOR_STATE_DIR/1.pid")

    SECONDS=0
    status=0
    wait_emulator_deploys > /dev/null 2>&1 || status=$?

    [ "$status" -eq 1 ]
    [ "$SECONDS" -lt 10 ]
    refute_running "$pid"
    [ ! -e "$EMULATOR_STATE_DIR/1.pid" ]
}

# --- stop_emulator_deploys and delete_emulators -----------------------------------------------

@test "stop_emulator_deploys stops running deploys and forgets them" {
    deploy_fixture pixel8-api36 sleep 20
    start_emulator_deploys buildkite-agent-x7k2p pixel8-api36 tablet-api35 > /dev/null
    pid=$(<"$EMULATOR_STATE_DIR/1.pid")

    stop_emulator_deploys

    refute_running "$pid"
    [ -z "$(find "$EMULATOR_STATE_DIR" -name '*.pid')" ]
    [ -f "$EMULATOR_STATE_DIR/names" ]
    refute_orka_called emulator delete
}

@test "delete_emulators deletes every recorded emulator" {
    start_emulator_deploys buildkite-agent-x7k2p pixel8-api36 tablet-api35 > /dev/null
    wait_emulator_deploys > /dev/null

    run delete_emulators

    [ "$status" -eq 0 ]
    assert_orka_called emulator delete buildkite-agent-x7k2p-emu-1 buildkite-agent-x7k2p-emu-2
    [ ! -d "$EMULATOR_STATE_DIR" ]
}

@test "delete_emulators succeeds when the delete fails" {
    export ORKA_STUB_EMULATOR_DELETE_EXIT=1
    start_emulator_deploys buildkite-agent-x7k2p pixel8-api36 > /dev/null
    wait_emulator_deploys > /dev/null

    run delete_emulators

    [ "$status" -eq 0 ]
    assert_output_contains "Ignoring the failed emulator delete"
}

@test "delete_emulators does nothing for a job without emulators" {
    run delete_emulators

    [ "$status" -eq 0 ]
    refute_orka_called emulator
}
