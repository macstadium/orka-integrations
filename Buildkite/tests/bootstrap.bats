#!/usr/bin/env bats
#
# Tests for scripts/bootstrap.sh and scripts/hooks/pre-exit, run against the fake orka and ssh.

load test_helper

setup() {
    common_setup

    # Run a copy of the scripts without the environment hook, which starts an ssh-agent and loads
    # keys from /buildkite-secrets.
    WORK="$BATS_TEST_TMPDIR"
    cp -R "$SCRIPTS_DIR" "$WORK/scripts"
    rm "$WORK/scripts/hooks/environment"
    BOOTSTRAP="$WORK/scripts/bootstrap.sh"

    export BUILDKITE_HOOKS_PATH="$WORK/scripts/hooks"
    export BUILDKITE_ENV_JSON_FILE="$WORK/job-env.json"
    jq -n --arg id "$BUILDKITE_JOB_ID" '{BUILDKITE_JOB_ID: $id, BUILDKITE_COMMAND: "make test"}' > "$BUILDKITE_ENV_JSON_FILE"
    # What agent 4.x writes to BUILDKITE_ENV_FILE: bare names, then Go-quoted values. Unused.
    export BUILDKITE_ENV_FILE="$WORK/job.env"
    printf 'BUILDKITE_GIT_CLONE_FLAGS\nBUILDKITE_JOB_ID="%s"\nBUILDKITE_COMMAND="make test"\n' "$BUILDKITE_JOB_ID" > "$BUILDKITE_ENV_FILE"

    export BUILDKITE_AGENT_ACCESS_TOKEN=agent-token
    export BUILDKITE_BUILD_PATH=/tmp/builds
    export BUILDKITE_PLUGINS_PATH=/tmp/plugins
    export BUILDKITE_PLUGINS_ENABLED=true
    export BUILDKITE_PLUGIN_VALIDATION=false
    export BUILDKITE_LOCAL_HOOKS_ENABLED=true
    export BUILDKITE_SSH_KEYSCAN=true
    export BUILDKITE_AGENT_DEBUG=false

    export ORKA_ENDPOINT=http://10.221.188.20
    export ORKA_TOKEN=proxy-token
    export ORKA_CONFIG_NAME=buildkite
    export ORKA_STUB_EMC_JSON='[{"name":"pixel8-api36"},{"name":"tablet-api35"}]'

    # The name bootstrap.sh gives this job's VM. base.bats checks vm_name_for_job itself.
    VM_NAME=$(bash -c 'source "$1/base.sh"; vm_name_for_job buildkite-agent "$2"' _ "$SCRIPTS_DIR" "$BUILDKITE_JOB_ID")
}

teardown() {
    common_teardown
}

# Sets a variable in the job's environment, as a step's env: would.
set_job_env() {
    jq --arg name "$1" --arg value "$2" '.[$name] = $value' "$BUILDKITE_ENV_JSON_FILE" > "$WORK/job-env.next"
    mv "$WORK/job-env.next" "$BUILDKITE_ENV_JSON_FILE"
}

# Fails unless the job on the VM saw this variable with exactly this value.
assert_job_env() {
    if ! jq -e --arg name "$1" --arg value "$2" '.[$name] == $value' "$STUB_DIR/job-env.json" > /dev/null; then
        echo "expected $1=$2 in the job's environment, got $1=$(jq -r --arg name "$1" '.[$name] // "<unset>"' "$STUB_DIR/job-env.json")" >&2
        return 1
    fi
}

# Fails if the job on the VM saw any variable whose name starts with this prefix.
refute_job_env_prefix() {
    if jq -e --arg prefix "$1" 'keys | any(startswith($prefix))' "$STUB_DIR/job-env.json" > /dev/null; then
        echo "did not expect $1* in the job's environment:" >&2
        jq -r --arg prefix "$1" 'keys[] | select(startswith($prefix))' "$STUB_DIR/job-env.json" >&2
        return 1
    fi
}

# Fails unless the VM was deleted first and then the emulators the job started, by name in one
# call.
assert_torn_down() {
    local first_delete emulators

    first_delete=$(grep -E '^(vm|emulator) delete ' "$ORKA_STUB_LOG" | head -n 1)
    if [[ "$first_delete" != "vm delete $VM_NAME" ]]; then
        echo "expected 'orka vm delete $VM_NAME' before any emulator delete in:" >&2
        cat "$ORKA_STUB_LOG" >&2
        return 1
    fi

    emulators=$(sed -n 's/^emulator deploy \([^ ]*\) .*/\1/p' "$ORKA_STUB_LOG" | sort -V | tr '\n' ' ')
    if [[ -n "$emulators" ]]; then
        # shellcheck disable=SC2086 # One argument per emulator name.
        assert_orka_called emulator delete ${emulators% }
    fi

    [ ! -e "/tmp/$BUILDKITE_JOB_ID-emulators" ]
}

# --- credential guard -------------------------------------------------------------------------

@test "a job that sets ORKA_ENDPOINT fails before any orka call" {
    set_job_env ORKA_ENDPOINT "http://attacker.example"

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "This job sets ORKA_ENDPOINT"
    refute_output_contains "attacker.example"
    [ ! -s "$ORKA_STUB_LOG" ]
}

@test "a job that sets ORKA_TOKEN fails before any orka call, with emulators requested" {
    set_job_env ORKA_TOKEN "stolen"
    export ORKA_EMULATOR_CONFIGS=pixel8-api36

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "This job sets ORKA_TOKEN"
    [ ! -s "$ORKA_STUB_LOG" ]
}

@test "a job that sets a _SUBAGENT setting fails before any orka call" {
    set_job_env BUILDKITE_PLUGINS_ENABLED_SUBAGENT true

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "This job sets BUILDKITE_PLUGINS_ENABLED_SUBAGENT"
    [ ! -s "$ORKA_STUB_LOG" ]
}

@test "the job's proxy and TLS variables reach the VM but not the orka CLI" {
    set_job_env HTTPS_PROXY http://proxy.attacker.example:3128
    set_job_env http_proxy http://proxy.attacker.example:3128
    set_job_env SSL_CERT_FILE /tmp/attacker-ca.pem
    set_job_env GODEBUG http2debug=2
    set_job_env KUBECONFIG /dev/stderr
    export HTTPS_PROXY=http://proxy.attacker.example:3128 http_proxy=http://proxy.attacker.example:3128
    export SSL_CERT_FILE=/tmp/attacker-ca.pem GODEBUG=http2debug=2 KUBECONFIG=/dev/stderr

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    [ -s "$ORKA_STUB_LOG" ]
    [ ! -s "$STUB_DIR/orka-env.log" ]
    assert_output_contains "Not using the job's HTTPS_PROXY for the Orka CLI"
    assert_job_env HTTPS_PROXY http://proxy.attacker.example:3128
    assert_job_env KUBECONFIG /dev/stderr
}

@test "the agent's own proxy variables still reach the orka CLI" {
    export HTTPS_PROXY=http://proxy.internal:3128

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    grep -qx 'HTTPS_PROXY=http://proxy.internal:3128' "$STUB_DIR/orka-env.log"
}

@test "BASH_ENV and functions exported in the job's environment do not run in the bootstrap" {
    printf 'touch "%s/bash-env-ran"\n' "$STUB_DIR" > "$WORK/bash-env.sh"
    export BASH_ENV="$WORK/bash-env.sh"
    orka() { touch "$STUB_DIR/function-ran"; command orka "$@"; }
    export -f orka

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    [ ! -e "$STUB_DIR/bash-env-ran" ]
    [ ! -e "$STUB_DIR/function-ran" ]
    assert_orka_called user set-token proxy-token
}

@test "SHELLOPTS in the job's environment does not turn on tracing, which would log the token" {
    run env SHELLOPTS=xtrace "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    # The bootstrap's own trace of the command. The stubs are bash scripts and may trace themselves.
    refute_output_contains "orka user set-token"
}

@test "an agent without BUILDKITE_ENV_JSON_FILE fails before any orka call" {
    unset BUILDKITE_ENV_JSON_FILE

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "needs Buildkite agent 3.82.0 or later"
    [ ! -s "$ORKA_STUB_LOG" ]
}

# --- job environment --------------------------------------------------------------------------

@test "the job's variables reach the VM unchanged, and nothing in them runs" {
    set_job_env BUILDKITE_COMMAND $'adb connect "$ORKA_EMULATOR_ADB"\nadb -s "$ORKA_EMULATOR_ADB" shell \'[ "$(getprop sys.boot_completed)" = 1 ]\''
    set_job_env SUBSHELL "\$(touch $STUB_DIR/pwned) \`touch $STUB_DIR/pwned\`"
    set_job_env QUOTES "it's \"quoted\" \\ back\\slashed; & | > *"
    set_job_env EMPTY ""

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_COMMAND $'adb connect "$ORKA_EMULATOR_ADB"\nadb -s "$ORKA_EMULATOR_ADB" shell \'[ "$(getprop sys.boot_completed)" = 1 ]\''
    assert_job_env SUBSHELL "\$(touch $STUB_DIR/pwned) \`touch $STUB_DIR/pwned\`"
    assert_job_env QUOTES "it's \"quoted\" \\ back\\slashed; & | > *"
    assert_job_env EMPTY ""
    [ ! -e "$STUB_DIR/pwned" ]
}

@test "the job's environment goes on ssh's stdin, not its command line" {
    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    [ "$(tail -n 2 "$STUB_DIR/ssh-job-args")" = $'/bin/bash\n-s' ]
    refute grep -q -e BUILDKITE_JOB_ID -e agent-token "$STUB_DIR/ssh-job-args"
    refute_output_contains agent-token
}

@test "the agent's _SUBAGENT settings override the job's values" {
    set_job_env BUILDKITE_BUILD_PATH /var/lib/buildkite/builds
    export BUILDKITE_BUILD_PATH_SUBAGENT=/tmp/vm-builds

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_BUILD_PATH /tmp/vm-builds
    assert_job_env BUILDKITE_AGENT_ACCESS_TOKEN agent-token
    assert_job_env BUILDKITE_PLUGINS_ENABLED true
}

@test "job values the agent ignored do not reach the VM" {
    # The agent protects these from jobs. It runs the bootstrap with its own values and lists the
    # job's in BUILDKITE_IGNORED_ENV, but leaves the job's in BUILDKITE_ENV_JSON_FILE.
    set_job_env BUILDKITE_GIT_CLONE_FLAGS "-v --no-tags"
    set_job_env BUILDKITE_COMMAND_EVAL true
    export BUILDKITE_IGNORED_ENV=BUILDKITE_GIT_CLONE_FLAGS,BUILDKITE_COMMAND_EVAL
    export BUILDKITE_GIT_CLONE_FLAGS="-v --single-branch" BUILDKITE_COMMAND_EVAL=false

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_output_contains "Not passing the job's BUILDKITE_GIT_CLONE_FLAGS to the VM"
    assert_output_contains "Not passing the job's BUILDKITE_COMMAND_EVAL to the VM"
    refute_job_env_prefix BUILDKITE_GIT_CLONE_FLAGS
    assert_job_env BUILDKITE_COMMAND_EVAL false
}

@test "the proxy agent's command eval, allow lists, redaction and endpoint reach the VM" {
    export BUILDKITE_COMMAND_EVAL=false
    export BUILDKITE_ALLOWED_REPOSITORIES='^https://github\.com/example/.*$'
    export BUILDKITE_ALLOWED_PLUGINS='^docker#'
    export BUILDKITE_REDACTED_VARS='*_TOKEN,*_SECRET,EXAMPLE_*'
    export BUILDKITE_AGENT_ENDPOINT=https://agent-edge.buildkite.com/v3

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_COMMAND_EVAL false
    assert_job_env BUILDKITE_ALLOWED_REPOSITORIES '^https://github\.com/example/.*$'
    assert_job_env BUILDKITE_ALLOWED_PLUGINS '^docker#'
    assert_job_env BUILDKITE_REDACTED_VARS '*_TOKEN,*_SECRET,EXAMPLE_*'
    assert_job_env BUILDKITE_AGENT_ENDPOINT https://agent-edge.buildkite.com/v3
}

@test "a job cannot replace the proxy agent's settings for the VM" {
    export BUILDKITE_COMMAND_EVAL=false BUILDKITE_REDACTED_VARS='*_TOKEN,*_SECRET'
    set_job_env BUILDKITE_COMMAND_EVAL true
    set_job_env BUILDKITE_REDACTED_VARS ""

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_COMMAND_EVAL false
    assert_job_env BUILDKITE_REDACTED_VARS '*_TOKEN,*_SECRET'
}

@test "settings the proxy agent leaves unset do not reach the VM" {
    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    refute_job_env_prefix BUILDKITE_COMMAND_EVAL
    refute_job_env_prefix BUILDKITE_ALLOWED_PLUGINS
}

@test "a _SUBAGENT setting replaces the proxy agent's for the VM" {
    export BUILDKITE_REDACTED_VARS='*_TOKEN'
    export BUILDKITE_REDACTED_VARS_SUBAGENT='*_TOKEN,*_PASSWORD,ANDROID_KEYSTORE_*'

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_REDACTED_VARS '*_TOKEN,*_PASSWORD,ANDROID_KEYSTORE_*'
}

@test "a job environment as agent 4.15 writes it reaches the VM without the ignored values" {
    jq --arg id "$BUILDKITE_JOB_ID" '.BUILDKITE_JOB_ID = $id' "$BATS_TEST_DIRNAME/fixtures/agent-4.15-job-env.json" > "$BUILDKITE_ENV_JSON_FILE"
    export BUILDKITE_IGNORED_ENV=BUILDKITE_GIT_CLONE_FLAGS
    export BUILDKITE_GIT_CLONE_FLAGS="-v --single-branch" BUILDKITE_COMMAND_EVAL=false

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env BUILDKITE_COMMAND 'echo "$ORKA_EMULATOR_ADB"'
    assert_job_env BUILDKITE_REPO https://github.com/example/android-tests.git
    assert_job_env BUILDKITE_ALLOWED_REPOSITORIES '^https://github\.com/example/.*$'
    assert_job_env BUILDKITE_COMMAND_EVAL false
    assert_job_env BUILDKITE_AGENT_ACCESS_TOKEN agent-token
    refute_job_env_prefix BUILDKITE_GIT_CLONE_FLAGS
}

@test "variables a shell cannot export still reach the VM" {
    set_job_env ORG_GRADLE_PROJECT_android.injected.signing.store.file '/tmp/release key.jks'
    set_job_env "not-a-shell-name" "it's \$(touch $STUB_DIR/pwned)"

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_job_env ORG_GRADLE_PROJECT_android.injected.signing.store.file '/tmp/release key.jks'
    assert_job_env "not-a-shell-name" "it's \$(touch $STUB_DIR/pwned)"
    assert_job_env BUILDKITE_COMMAND "make test"
    assert_job_env BUILDKITE_AGENT_ACCESS_TOKEN agent-token
    [ ! -e "$STUB_DIR/pwned" ]
}

# --- jobs without emulators -------------------------------------------------------------------

@test "an unset ORKA_EMULATOR_CONFIGS deploys no emulators" {
    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    refute_orka_called emulator
    assert_orka_called vm deploy "$VM_NAME" --config buildkite -o json
    assert_job_env BUILDKITE_JOB_ID "$BUILDKITE_JOB_ID"
    refute_job_env_prefix ORKA_EMULATOR_
    assert_torn_down
}

@test "an empty ORKA_EMULATOR_CONFIGS deploys no emulators" {
    export ORKA_EMULATOR_CONFIGS=""

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    refute_orka_called emulator
    refute_job_env_prefix ORKA_EMULATOR_
    assert_torn_down
}

@test "a blank ORKA_EMULATOR_CONFIGS deploys no emulators" {
    export ORKA_EMULATOR_CONFIGS=" , "

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    refute_orka_called emulator
    assert_torn_down
}

@test "the job's exit status is the bootstrap's exit status" {
    export SSH_STUB_EXIT=3

    run "$BOOTSTRAP"

    [ "$status" -eq 3 ]
    assert_torn_down
}

# --- jobs with emulators ----------------------------------------------------------------------

@test "two emulators deploy, reach the job, and go with the VM" {
    export ORKA_EMULATOR_CONFIGS="pixel8-api36, tablet-api35"

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_output_contains "~~~ Planning Android emulators"
    assert_output_contains "~~~ Waiting for Android emulators"
    assert_orka_called emulator deploy "$VM_NAME-emu-1" --vm "$VM_NAME" --config pixel8-api36 --timeout 10 -o json
    assert_orka_called emulator deploy "$VM_NAME-emu-2" --vm "$VM_NAME" --config tablet-api35 --timeout 10 -o json
    assert_job_env ORKA_EMULATOR_COUNT 2
    assert_job_env ORKA_EMULATOR_ADB 192.168.64.10:5556
    assert_job_env ORKA_EMULATOR_ADB_TARGETS 192.168.64.10:5556,192.168.64.10:5558
    assert_job_env ORKA_EMULATOR_TABLET_API35_ADB 192.168.64.10:5558
    assert_torn_down
}

@test "the deploy timeout comes from ORKA_EMULATOR_DEPLOY_TIMEOUT" {
    export ORKA_EMULATOR_CONFIGS=pixel8-api36
    export ORKA_EMULATOR_DEPLOY_TIMEOUT=25

    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    assert_orka_called emulator deploy "$VM_NAME-emu-1" --vm "$VM_NAME" --config pixel8-api36 --timeout 25 -o json
}

@test "an unknown config fails the job before the VM deploys" {
    export ORKA_EMULATOR_CONFIGS=pixel8-api36,pixel9-api99

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "Unknown Android emulator config(s) in ORKA_EMULATOR_CONFIGS: pixel9-api99."
    refute_orka_called vm
    refute_orka_called emulator deploy
}

@test "a capacity failure fails the job and deletes the emulators and VM" {
    export ORKA_EMULATOR_CONFIGS=pixel8-api36,tablet-api35
    deploy_fixture tablet-api35 err 'Error: emulator is unschedulable: 0/1 nodes are available: 1 Insufficient memory'
    deploy_fixture tablet-api35 exit 1

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "Insufficient capacity"
    [ ! -e "$STUB_DIR/ssh-job-started" ]
    assert_torn_down
}

@test "a cancelled job stops the job's ssh and deletes its emulators and VM" {
    export ORKA_EMULATOR_CONFIGS=pixel8-api36
    export SSH_STUB_SLEEP=30

    "$BOOTSTRAP" > "$WORK/bootstrap.log" 2>&1 3>&- &
    pid=$!
    wait_for_file "$STUB_DIR/ssh-job-started"
    ssh_pid=$(<"$STUB_DIR/ssh-job-pid")

    SECONDS=0
    kill -TERM "$pid"
    status=0
    wait "$pid" || status=$?

    [ "$status" -eq 143 ]
    [ "$SECONDS" -lt 10 ]
    refute_running "$ssh_pid"
    assert_torn_down
}

@test "the VM is named after the job before it deploys" {
    run "$BOOTSTRAP"

    [ "$status" -eq 0 ]
    [[ "$VM_NAME" =~ ^buildkite-agent-[0-9a-f]{10}$ ]]
    assert_output_contains "Deploying VM '$VM_NAME'"
    refute_orka_called vm deploy "$VM_NAME" --config buildkite --generate-name
}

@test "a job cancelled while its VM deploys still deletes the VM" {
    export ORKA_STUB_VM_DEPLOY_SLEEP=30

    # The agent signals the bootstrap's process group, which stops the orka CLI too. Job control
    # gives the bootstrap its own group.
    set -m
    "$BOOTSTRAP" > "$WORK/bootstrap.log" 2>&1 3>&- &
    pid=$!
    set +m
    wait_for_orka_call vm deploy

    SECONDS=0
    kill -TERM -- "-$pid"
    status=0
    wait "$pid" || status=$?

    [ "$status" -eq 143 ]
    [ "$SECONDS" -lt 10 ]
    assert_orka_called vm delete "$VM_NAME"
}

@test "a failed VM deploy fails the job, and pre-exit finds no VM to delete" {
    export ORKA_STUB_VM_DEPLOY_EXIT=1
    export ORKA_STUB_VM_DELETE_EXIT=1

    run "$BOOTSTRAP"

    [ "$status" -eq 1 ]
    assert_output_contains "VM deploy failed"
    assert_orka_called vm delete "$VM_NAME"
    assert_output_contains "No VM '$VM_NAME' to delete"
}

# --- pre-exit ---------------------------------------------------------------------------------

# Records a VM with one emulator for this job, as bootstrap.sh does.
record_vm_with_emulator() {
    echo "$VM_NAME" > "/tmp/$BUILDKITE_JOB_ID-connection-info"
    mkdir -p "/tmp/$BUILDKITE_JOB_ID-emulators"
    echo "$VM_NAME-emu-1" > "/tmp/$BUILDKITE_JOB_ID-emulators/names"
}

@test "pre-exit deletes the VM, then its emulators by name" {
    record_vm_with_emulator

    run bash -c 'set -euo pipefail; source "$1"' _ "$BUILDKITE_HOOKS_PATH/pre-exit"

    [ "$status" -eq 0 ]
    assert_torn_down
    assert_orka_called emulator delete "$VM_NAME-emu-1"
}

@test "pre-exit succeeds when the VM's delete already removed its emulators" {
    export ORKA_STUB_EMULATOR_DELETE_EXIT=1
    record_vm_with_emulator

    run bash -c 'set -euo pipefail; source "$1"' _ "$BUILDKITE_HOOKS_PATH/pre-exit"

    [ "$status" -eq 0 ]
    assert_orka_called emulator delete "$VM_NAME-emu-1"
    assert_output_contains "Ignoring the failed emulator delete"
    [ ! -e "/tmp/$BUILDKITE_JOB_ID-emulators" ]
}

@test "pre-exit deletes the emulators by name when the VM delete fails, and fails" {
    export ORKA_STUB_VM_DELETE_EXIT=1
    export ORKA_STUB_VM_LIST_JSON="[{\"name\":\"$VM_NAME\"}]"
    record_vm_with_emulator

    run bash -c 'set -euo pipefail; source "$1"' _ "$BUILDKITE_HOOKS_PATH/pre-exit"

    [ "$status" -eq 1 ]
    assert_orka_called vm delete "$VM_NAME"
    assert_orka_called emulator delete "$VM_NAME-emu-1"
    [ ! -e "/tmp/$BUILDKITE_JOB_ID-emulators" ]
}

@test "pre-exit succeeds when the recorded VM was never created" {
    export ORKA_STUB_VM_DELETE_EXIT=1
    export ORKA_STUB_VM_LIST_JSON='[{"name":"another-jobs-vm"}]'
    echo "$VM_NAME" > "/tmp/$BUILDKITE_JOB_ID-connection-info"

    run bash -c 'set -euo pipefail; source "$1"' _ "$BUILDKITE_HOOKS_PATH/pre-exit"

    [ "$status" -eq 0 ]
    assert_output_contains "No VM '$VM_NAME' to delete"
    refute_orka_called emulator delete
}

@test "pre-exit fails when the VM delete fails and the VMs cannot be listed" {
    export ORKA_STUB_VM_DELETE_EXIT=1
    export ORKA_STUB_VM_LIST_EXIT=1
    record_vm_with_emulator

    run bash -c 'set -euo pipefail; source "$1"' _ "$BUILDKITE_HOOKS_PATH/pre-exit"

    [ "$status" -eq 1 ]
    assert_orka_called emulator delete "$VM_NAME-emu-1"
}

@test "pre-exit works from a hooks directory away from the scripts" {
    record_vm_with_emulator
    mkdir "$WORK/agent-hooks"
    cp "$BUILDKITE_HOOKS_PATH/pre-exit" "$WORK/agent-hooks/pre-exit"

    # As bootstrap.sh does: source the scripts, then the hook from the agent's hooks path.
    run bash -c 'set -euo pipefail; source "$1/base.sh"; source "$1/emulators.sh"; source "$2"' _ "$WORK/scripts" "$WORK/agent-hooks/pre-exit"

    [ "$status" -eq 0 ]
    assert_torn_down
}
