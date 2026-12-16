#!/bin/bash
#
# Shared setup for the Buildkite bats tests. Puts the fake orka and ssh from stubs/ first on PATH.

SCRIPTS_DIR="$(cd "$BATS_TEST_DIRNAME/../scripts" && pwd)"

common_setup() {
    # base.sh keeps per-job state under /tmp/$BUILDKITE_JOB_ID-*, so each test gets its own job.
    export BUILDKITE_JOB_ID="bats-$$-${BATS_TEST_NUMBER}-${RANDOM}"
    export STUB_DIR="$BATS_TEST_TMPDIR/stub"
    export ORKA_STUB_LOG="$STUB_DIR/orka.log"
    export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"

    mkdir -p "$STUB_DIR"
    : > "$ORKA_STUB_LOG"

    unset ORKA_EMULATOR_CONFIGS ORKA_EMULATOR_DEPLOY_TIMEOUT ORKA_VM_NAME_PREFIX
    unset ORKA_STUB_EMC_JSON ORKA_STUB_EMC_ERROR ORKA_STUB_EMULATOR_DELETE_EXIT ORKA_STUB_VM_DELETE_EXIT SSH_STUB_EXIT SSH_STUB_SLEEP
    unset ORKA_STUB_VM_DEPLOY_EXIT ORKA_STUB_VM_DEPLOY_SLEEP ORKA_STUB_VM_LIST_JSON ORKA_STUB_VM_LIST_EXIT
    unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy SSL_CERT_FILE SSL_CERT_DIR GODEBUG KUBECONFIG
    unset BUILDKITE_IGNORED_ENV BUILDKITE_AGENT_ENDPOINT BUILDKITE_COMMAND_EVAL BUILDKITE_ALLOWED_REPOSITORIES BUILDKITE_ALLOWED_PLUGINS BUILDKITE_REDACTED_VARS
    unset BUILDKITE_GIT_CLONE_FLAGS BUILDKITE_REDACTED_VARS_SUBAGENT BUILDKITE_COMMAND_EVAL_SUBAGENT
}

common_teardown() {
    rm -rf "/tmp/${BUILDKITE_JOB_ID:?}"-*
}

# Writes fixture <suffix> for 'orka emulator deploy --config <config>'. See stubs/orka.
deploy_fixture() {
    local config="$1" suffix="$2" content="$3"
    printf '%s\n' "$content" > "$STUB_DIR/deploy-$config.$suffix"
}

# Fails unless the orka stub was called with exactly these arguments.
assert_orka_called() {
    if ! grep -Fxq -- "$*" "$ORKA_STUB_LOG"; then
        echo "expected 'orka $*' in:" >&2
        cat "$ORKA_STUB_LOG" >&2
        return 1
    fi
}

# Fails if any orka stub call starts with these arguments.
refute_orka_called() {
    if grep -q -- "^$*" "$ORKA_STUB_LOG"; then
        echo "did not expect 'orka $*' in:" >&2
        cat "$ORKA_STUB_LOG" >&2
        return 1
    fi
}

# Fails if the command succeeds. Use it instead of '! command', which never fails a bats test
# unless it is the test's last line.
refute() {
    if "$@"; then
        echo "expected this to fail: $*" >&2
        return 1
    fi
}

# Fails if the process is still running 2 seconds from now.
refute_running() {
    local tries=0
    while kill -0 "$1" 2>/dev/null; do
        tries=$((tries + 1))
        if (( tries > 20 )); then
            echo "process $1 is still running" >&2
            return 1
        fi
        sleep 0.1
    done
}

# Fails unless $output contains the given text.
assert_output_contains() {
    if [[ "$output" != *"$1"* ]]; then
        echo "expected output to contain '$1', got:" >&2
        echo "$output" >&2
        return 1
    fi
}

# Fails if $output contains the given text.
refute_output_contains() {
    if [[ "$output" == *"$1"* ]]; then
        echo "expected output not to contain '$1', got:" >&2
        echo "$output" >&2
        return 1
    fi
}

# Waits up to 10 seconds for an orka stub call that starts with these arguments.
wait_for_orka_call() {
    local tries=0
    while ! grep -q -- "^$*" "$ORKA_STUB_LOG"; do
        tries=$((tries + 1))
        if (( tries > 100 )); then
            echo "timed out waiting for 'orka $*'" >&2
            return 1
        fi
        sleep 0.1
    done
}

# Waits up to 10 seconds for a file to appear.
wait_for_file() {
    local tries=0
    while [[ ! -e "$1" ]]; do
        tries=$((tries + 1))
        if (( tries > 100 )); then
            echo "timed out waiting for $1" >&2
            return 1
        fi
        sleep 0.1
    done
}
