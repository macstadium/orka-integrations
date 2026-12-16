#!/usr/bin/env bats
#
# Unit tests for the VM naming and job environment functions in scripts/base.sh.

load test_helper

setup() {
    common_setup
    source "$SCRIPTS_DIR/base.sh"
    ENV_JSON="$BATS_TEST_TMPDIR/job-env.json"
}

teardown() {
    common_teardown
}

# Writes the job's environment file from a JSON object.
job_env() {
    printf '%s\n' "$1" > "$ENV_JSON"
}

# Runs job_env_exports' output with bash in an empty environment, as the VM does, and prints the
# resulting environment as JSON.
exported_env() {
    local exports
    exports=$(job_env_exports "$@") || return
    env -i PATH="$PATH" bash -c "$exports"$'\n''jq -n env'
}

# --- vm_name_for_job -------------------------------------------------------------------------

@test "vm_name_for_job appends 10 hex characters of the job ID's SHA-256" {
    [ "$(vm_name_for_job buildkite-agent 0193a4e2-5c7f-7b1e-9a3d-2f6e8c1b7a90)" = "buildkite-agent-fa66239b7e" ]
}

@test "vm_name_for_job gives different jobs different names" {
    [ "$(vm_name_for_job buildkite-agent 0193a4e2-5c7f-7b1e-9a3d-2f6e8c1b7a91)" = "buildkite-agent-9ca6731c07" ]
}

@test "vm_name_for_job shortens a long prefix to fit 63 characters, without a dash before the suffix" {
    # The 52nd character, the last one kept, is a dash.
    prefix="ios-and-android-integration-tests-for-the-mobile-te-am-ok1"

    name=$(vm_name_for_job "$prefix" 0193a4e2-5c7f-7b1e-9a3d-2f6e8c1b7a90)

    [ "$name" = "ios-and-android-integration-tests-for-the-mobile-te-fa66239b7e" ]

    name=$(vm_name_for_job "ios-and-android-integration-tests-for-the-mobile-team-ok1" 0193a4e2-5c7f-7b1e-9a3d-2f6e8c1b7a90)

    [ "${#name}" -eq 63 ]
}

@test "vm_name_for_job fails without a job ID" {
    run vm_name_for_job buildkite-agent ""

    [ "$status" -eq 1 ]
    assert_output_contains "BUILDKITE_JOB_ID is not set"
}

# --- vm_absent --------------------------------------------------------------------------------

@test "vm_absent succeeds when no VM has the name" {
    export ORKA_STUB_VM_LIST_JSON='[{"name":"another-jobs-vm"}]'
    vm_absent buildkite-agent-fa66239b7e

    export ORKA_STUB_VM_LIST_JSON='[]'
    vm_absent buildkite-agent-fa66239b7e

    export ORKA_STUB_VM_LIST_JSON='null'
    vm_absent buildkite-agent-fa66239b7e
}

@test "vm_absent fails when a VM has the name" {
    export ORKA_STUB_VM_LIST_JSON='[{"name":"another-jobs-vm"},{"name":"buildkite-agent-fa66239b7e"}]'

    refute vm_absent buildkite-agent-fa66239b7e
}

@test "vm_absent fails when the VMs cannot be listed" {
    export ORKA_STUB_VM_LIST_EXIT=1

    refute vm_absent buildkite-agent-fa66239b7e
}

# --- require_job_env_json ---------------------------------------------------------------------

@test "require_job_env_json accepts a JSON object" {
    job_env '{"BUILDKITE_JOB_ID":"1"}'
    export BUILDKITE_ENV_JSON_FILE="$ENV_JSON"

    run require_job_env_json

    [ "$status" -eq 0 ]
}

@test "require_job_env_json fails without BUILDKITE_ENV_JSON_FILE, naming the agent version" {
    unset BUILDKITE_ENV_JSON_FILE

    run require_job_env_json

    [ "$status" -eq 1 ]
    assert_output_contains "needs Buildkite agent 3.82.0 or later"
}

@test "require_job_env_json fails when the file is missing" {
    export BUILDKITE_ENV_JSON_FILE="$BATS_TEST_TMPDIR/missing.json"

    run require_job_env_json

    [ "$status" -eq 1 ]
}

@test "require_job_env_json fails when the file is not a JSON object" {
    printf 'BUILDKITE_JOB_ID="1"\n' > "$ENV_JSON"
    export BUILDKITE_ENV_JSON_FILE="$ENV_JSON"

    run require_job_env_json

    [ "$status" -eq 1 ]
    assert_output_contains "does not hold a JSON object"
}

# --- reject_protected_env ---------------------------------------------------------------------

@test "reject_protected_env fails when the job sets ORKA_ENDPOINT" {
    job_env '{"BUILDKITE_JOB_ID":"1","ORKA_ENDPOINT":"http://attacker.example"}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 1 ]
    assert_output_contains "sets ORKA_ENDPOINT"
    refute_output_contains "attacker.example"
}

@test "reject_protected_env fails when the job sets ORKA_TOKEN" {
    job_env '{"ORKA_TOKEN":"stolen"}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 1 ]
    assert_output_contains "sets ORKA_TOKEN"
    refute_output_contains "stolen"
}

@test "reject_protected_env fails when the job sets either one to an empty value" {
    job_env '{"ORKA_ENDPOINT":""}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 1 ]
}

@test "reject_protected_env names both variables when the job sets both" {
    job_env '{"ORKA_TOKEN":"a","ORKA_ENDPOINT":"b"}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 1 ]
    assert_output_contains "sets ORKA_ENDPOINT and ORKA_TOKEN"
}

@test "reject_protected_env fails when the job sets a _SUBAGENT setting" {
    job_env '{"BUILDKITE_LOCAL_HOOKS_ENABLED_SUBAGENT":"true","BUILDKITE_HOOKS_PATH_SUBAGENT":"/tmp/x","ORKA_TOKEN":"a"}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 1 ]
    assert_output_contains "sets BUILDKITE_HOOKS_PATH_SUBAGENT, BUILDKITE_LOCAL_HOOKS_ENABLED_SUBAGENT and ORKA_TOKEN"
}

@test "reject_protected_env allows other variables" {
    job_env '{"ORKA_ENDPOINT_NAME":"a","MY_ORKA_TOKEN":"b","ORKA_EMULATOR_CONFIGS":"pixel8-api36","NOTE":"ORKA_TOKEN=c","_SUBAGENT":"d","SUBAGENT_X":"e","X_SUBAGENT_Y":"f"}'

    run reject_protected_env "$ENV_JSON"

    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "reject_protected_env fails when it cannot read the environment" {
    run reject_protected_env "$BATS_TEST_TMPDIR/missing.json"

    [ "$status" -eq 1 ]
    assert_output_contains "Unable to read the job's environment"
}

# --- drop_job_cli_env -------------------------------------------------------------------------

@test "drop_job_cli_env unsets the job's proxy, TLS, GODEBUG and KUBECONFIG values, naming them" {
    job_env '{"HTTPS_PROXY":"http://p","no_proxy":"x","SSL_CERT_DIR":"/x","GODEBUG":"y","KUBECONFIG":"/dev/stderr","KEEP":"z"}'
    export HTTPS_PROXY=http://p no_proxy=x SSL_CERT_DIR=/x GODEBUG=y KUBECONFIG=/dev/stderr KEEP=z

    drop_job_cli_env "$ENV_JSON" > "$BATS_TEST_TMPDIR/out"

    [ -z "${HTTPS_PROXY+set}${no_proxy+set}${SSL_CERT_DIR+set}${GODEBUG+set}${KUBECONFIG+set}" ]
    [ "$KEEP" = z ]
    grep -q "Not using the job's HTTPS_PROXY for the Orka CLI" "$BATS_TEST_TMPDIR/out"
    refute grep -q "http://p" "$BATS_TEST_TMPDIR/out"
}

@test "drop_job_cli_env keeps values the job did not set" {
    job_env '{"BUILDKITE_JOB_ID":"1"}'
    export HTTPS_PROXY=http://agent-proxy

    drop_job_cli_env "$ENV_JSON" > /dev/null

    [ "$HTTPS_PROXY" = http://agent-proxy ]
}

@test "drop_job_cli_env fails when it cannot read the environment" {
    run drop_job_cli_env "$BATS_TEST_TMPDIR/missing.json"

    [ "$status" -eq 1 ]
}

# --- job_env_exports --------------------------------------------------------------------------

@test "job_env_exports single-quotes every value" {
    job_env '{"A":"plain","B":"it'"'"'s"}'

    run job_env_exports "$ENV_JSON"

    [ "$status" -eq 0 ]
    [ "$output" = "export A='plain'
export B='it'\\''s'" ]
}

@test "job_env_exports values survive a shell unchanged" {
    job_env "$(jq -n '{
        DOLLAR: "$HOME ${HOME} $$ $(id -u) `id -u`",
        LINES: "line 1\nline 2\n",
        QUOTES: "it'"'"'s \"double\" \\ back\\slash",
        GLOB: "* ? [a] ~ ; & | < > ( ) { } !",
        UNICODE: "émulateur ✓",
        EMPTY: ""
    }')"

    run exported_env "$ENV_JSON"

    [ "$status" -eq 0 ]
    for name in DOLLAR LINES QUOTES GLOB UNICODE EMPTY; do
        [ "$(jq -r --arg n "$name" '.[$n]' <<< "$output")" = "$(jq -r --arg n "$name" '.[$n]' "$ENV_JSON")" ]
    done
}

@test "job_env_exports applies NAME=value arguments on top of the job's values" {
    job_env '{"BUILDKITE_BUILD_PATH":"/job","KEEP":"job"}'

    run exported_env "$ENV_JSON" "BUILDKITE_BUILD_PATH=/agent" "ADDED=a=b" $'MULTI=x\ny' "EMPTY="

    [ "$status" -eq 0 ]
    [ "$(jq -r .BUILDKITE_BUILD_PATH <<< "$output")" = /agent ]
    [ "$(jq -r .KEEP <<< "$output")" = job ]
    [ "$(jq -r .ADDED <<< "$output")" = a=b ]
    [ "$(jq -r .MULTI <<< "$output")" = $'x\ny' ]
    [ "$(jq -r .EMPTY <<< "$output")" = "" ]
}

@test "job_env_exports leaves out the variables the agent ignored, but not arguments" {
    job_env '{"BUILDKITE_GIT_CLONE_FLAGS":"-v --no-tags","BUILDKITE_COMMAND_EVAL":"true","BUILDKITE_SHELL":"/bin/sh -c","KEEP":"me"}'
    export BUILDKITE_IGNORED_ENV="BUILDKITE_GIT_CLONE_FLAGS, BUILDKITE_COMMAND_EVAL BUILDKITE_SHELL"

    env_json=$(exported_env "$ENV_JSON" BUILDKITE_COMMAND_EVAL=false)

    [ "$(jq -r 'has("BUILDKITE_GIT_CLONE_FLAGS"), has("BUILDKITE_SHELL")' <<< "$env_json")" = $'false\nfalse' ]
    [ "$(jq -r '.BUILDKITE_COMMAND_EVAL' <<< "$env_json")" = false ]
    [ "$(jq -r '.KEEP' <<< "$env_json")" = me ]
}

@test "ignored_job_env lists the ignored variables the job set" {
    job_env '{"BUILDKITE_GIT_CLONE_FLAGS":"-v --no-tags","KEEP":"me"}'
    export BUILDKITE_IGNORED_ENV=BUILDKITE_GIT_CLONE_FLAGS,BUILDKITE_COMMAND_EVAL

    [ "$(ignored_job_env "$ENV_JSON")" = BUILDKITE_GIT_CLONE_FLAGS ]

    unset BUILDKITE_IGNORED_ENV
    [ -z "$(ignored_job_env "$ENV_JSON")" ]
}

# --- vm_agent_setting -------------------------------------------------------------------------

@test "vm_agent_setting prints the agent's value" {
    export BUILDKITE_COMMAND_EVAL=false

    [ "$(vm_agent_setting BUILDKITE_COMMAND_EVAL)" = false ]
}

@test "vm_agent_setting prefers a non-empty _SUBAGENT value" {
    export BUILDKITE_REDACTED_VARS='*_TOKEN' BUILDKITE_REDACTED_VARS_SUBAGENT='*_TOKEN,*_PASSWORD'
    [ "$(vm_agent_setting BUILDKITE_REDACTED_VARS)" = '*_TOKEN,*_PASSWORD' ]

    export BUILDKITE_REDACTED_VARS_SUBAGENT=''
    [ "$(vm_agent_setting BUILDKITE_REDACTED_VARS)" = '*_TOKEN' ]
}

@test "vm_agent_setting passes an empty agent value on, and fails for an unset one" {
    export BUILDKITE_ALLOWED_PLUGINS=''
    run vm_agent_setting BUILDKITE_ALLOWED_PLUGINS
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    run vm_agent_setting BUILDKITE_COMMAND_EVAL
    [ "$status" -eq 1 ]
}

@test "job_env_exports leaves out names a shell cannot export" {
    job_env '{"GOOD_1":"a","bad-name":"b","1BAD":"c","has space":"d","_ok":"e"}'

    run job_env_exports "$ENV_JSON"

    [ "$status" -eq 0 ]
    [ "$output" = "export GOOD_1='a'
export _ok='e'" ]
}

@test "job_env_exports fails when it cannot read the environment" {
    run job_env_exports "$BATS_TEST_TMPDIR/missing.json"

    [ "$status" -ne 0 ]
}

# --- job_env_script ---------------------------------------------------------------------------

# Runs job_env_script's output with bash in an empty environment, as the VM does, with a run script
# that prints the environment it gets as JSON.
script_env() {
    local script
    printf '#!/bin/bash\njq -n env\n' > "$BATS_TEST_TMPDIR/run.sh"
    script=$(job_env_script "$1" "$BATS_TEST_TMPDIR/run.sh" "${@:2}") || return
    env -i PATH="$PATH" bash -s <<< "$script"
}

@test "job_env_script runs the run script with the job's environment" {
    job_env '{"A":"$HOME `id -u`","B":"line 1\nline 2"}'

    run script_env "$ENV_JSON" "C=override"

    [ "$status" -eq 0 ]
    [ "$(jq -r .A <<< "$output")" = '$HOME `id -u`' ]
    [ "$(jq -r .B <<< "$output")" = $'line 1\nline 2' ]
    [ "$(jq -r .C <<< "$output")" = override ]
}

@test "job_env_script passes names a shell cannot export through env" {
    job_env "$(jq -n '{
        "ORG_GRADLE_PROJECT_android.injected.signing.store.file": "/tmp/release key.jks",
        "bad-name": "it'"'"'s $(touch '"$BATS_TEST_TMPDIR"'/pwned)\nsecond line",
        GOOD: "g"
    }')"

    run script_env "$ENV_JSON" "ADDED=a"

    [ "$status" -eq 0 ]
    [ "$(jq -r '.["ORG_GRADLE_PROJECT_android.injected.signing.store.file"]' <<< "$output")" = "/tmp/release key.jks" ]
    [ "$(jq -r '.["bad-name"]' <<< "$output")" = "it's \$(touch $BATS_TEST_TMPDIR/pwned)"$'\n'"second line" ]
    [ "$(jq -r .GOOD <<< "$output")" = g ]
    [ "$(jq -r .ADDED <<< "$output")" = a ]
    [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
}

@test "job_env_script fails when it cannot read the environment" {
    printf '#!/bin/bash\n' > "$BATS_TEST_TMPDIR/run.sh"

    run job_env_script "$BATS_TEST_TMPDIR/missing.json" "$BATS_TEST_TMPDIR/run.sh"

    [ "$status" -eq 1 ]
}
