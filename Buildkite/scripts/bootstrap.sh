#!/bin/bash -p
# The agent starts this script with the job's environment, ORKA_TOKEN included. Privileged mode (-p)
# keeps that environment from running code in this shell: bash ignores BASH_ENV, SHELLOPTS,
# BASHOPTS, CDPATH, GLOBIGNORE, and functions exported in the environment. The agent must run this
# file directly, not as 'bash bootstrap.sh', which would drop -p.
set -euo pipefail
# A bash script this one starts would still read them.
unset BASH_ENV ENV

echo "Called bootstrap.sh with args: $*"

currentDir="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
source "${currentDir}/base.sh"
source "${currentDir}/emulators.sh"

if ! require_job_env_json; then
    exit 1
fi

# A job that sets ORKA_ENDPOINT could have the token below sent to a server it controls, so check
# before anything reads either variable, whether or not the job requests emulators.
if ! reject_protected_env "$BUILDKITE_ENV_JSON_FILE"; then
    exit 1
fi

if ! drop_job_cli_env "$BUILDKITE_ENV_JSON_FILE"; then
    exit 1
fi

buildkite-hook environment "$BUILDKITE_HOOKS_PATH/environment"

ssh_pid=""

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
function cleanup {
    # Ignore further signals in this shell, so a second one does not stop teardown midway. The
    # commands it runs inherit the ignored SIGHUP and SIGINT, but the orka CLI, a Go program,
    # still exits on SIGTERM.
    trap '' HUP INT TERM
    buildkite-hook "pre-exit" "$BUILDKITE_HOOKS_PATH/pre-exit"
}

# shellcheck disable=SC2329 # Invoked by the signal traps.
function on_signal {
    if [[ -n "$ssh_pid" ]]; then
        kill "$ssh_pid" 2>/dev/null || true
    fi
    exit "$1"
}

# A cancelled job gets a signal. Exiting on it runs the EXIT trap, which deletes the VM and its
# emulators within Buildkite's cancel grace period.
trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

ORKA_VM_NAME_PREFIX="${ORKA_VM_NAME_PREFIX:-buildkite-agent}"
ORKA_VM_USER="${ORKA_VM_USER:-admin}"
ORKA_EMULATOR_DEPLOY_TIMEOUT="${ORKA_EMULATOR_DEPLOY_TIMEOUT:-10}"

emulator_configs=()
while IFS= read -r config; do
    emulator_configs+=("$config")
done < <(parse_emulator_configs "${ORKA_EMULATOR_CONFIGS-}")

echo "~~~ Configuring the Orka CLI"

orka config set --api-url "$ORKA_ENDPOINT"
orka user set-token "$ORKA_TOKEN"

if (( ${#emulator_configs[@]} > 0 )); then
    echo "~~~ Planning Android emulators"

    print_emulator_plan "${emulator_configs[@]}"
    if ! validate_emulator_configs "${emulator_configs[@]}"; then
        # Expand this log group so the error shows.
        echo "^^^ +++"
        exit 1
    fi
fi

echo "~~~ Deploying ephemeral agent"

if ! vm_name=$(vm_name_for_job "$ORKA_VM_NAME_PREFIX" "${BUILDKITE_JOB_ID-}"); then
    exit 1
fi

# Recorded before the deploy starts, so pre-exit deletes the VM even when a cancel stops the deploy
# after Orka has created it.
echo "$vm_name" > "$CONNECTION_INFO_FILE"

echo "Deploying VM '$vm_name'"
if ! vm_info=$(orka vm deploy "$vm_name" --config "$ORKA_CONFIG_NAME" -o json 2>&1); then
    echo "VM deploy failed with $vm_info" 1>&2
    exit 1
fi

echo "VM deployed with name '$vm_name'"

if (( ${#emulator_configs[@]} > 0 )); then
    start_emulator_deploys "$vm_name" "${emulator_configs[@]}"
fi

vm_ip=$(echo "$vm_info" | jq -r '.[0]|.ip')
vm_ip=$(map_ip "$vm_ip")
vm_ssh_port=$(echo "$vm_info" | jq -r '.[0]|.ssh')

if ! valid_ip "$vm_ip"; then
    echo "Invalid ip: $vm_ip" 1>&2
    exit 1
fi

if [ -z "$vm_ssh_port" ]; then
    echo "Invalid port: $vm_ssh_port" 1>&2
    exit 1
fi

echo "Connecting to '$vm_name' ($vm_ip:$vm_ssh_port)"

echo "Waiting for sshd to be available"
for i in $(seq 1 30); do
    if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$ORKA_VM_USER@$vm_ip" -p "$vm_ssh_port" "echo ok"  >/dev/null 2>/dev/null; then
        break
    fi

    if [ "$i" == "30" ]; then
        echo 'Waited 30 seconds for sshd to start, exiting...' 1>&2
        exit 1
    fi

    sleep 1s
done

# Applied on top of the job's environment.
env_vars=(
    "BUILDKITE_AGENT_ACCESS_TOKEN=${BUILDKITE_AGENT_ACCESS_TOKEN_SUBAGENT:-$BUILDKITE_AGENT_ACCESS_TOKEN}"
    "BUILDKITE_BUILD_PATH=${BUILDKITE_BUILD_PATH_SUBAGENT:-$BUILDKITE_BUILD_PATH}"
    "BUILDKITE_HOOKS_PATH=${BUILDKITE_HOOKS_PATH_SUBAGENT:-$BUILDKITE_HOOKS_PATH}"
    "BUILDKITE_PLUGINS_PATH=${BUILDKITE_PLUGINS_PATH_SUBAGENT:-$BUILDKITE_PLUGINS_PATH}"
    "BUILDKITE_PLUGINS_ENABLED=${BUILDKITE_PLUGINS_ENABLED_SUBAGENT:-$BUILDKITE_PLUGINS_ENABLED}"
    "BUILDKITE_PLUGIN_VALIDATION=${BUILDKITE_PLUGIN_VALIDATION_SUBAGENT:-$BUILDKITE_PLUGIN_VALIDATION}"
    "BUILDKITE_LOCAL_HOOKS_ENABLED=${BUILDKITE_LOCAL_HOOKS_ENABLED_SUBAGENT:-$BUILDKITE_LOCAL_HOOKS_ENABLED}"
    "BUILDKITE_SSH_KEYSCAN=${BUILDKITE_SSH_KEYSCAN_SUBAGENT:-$BUILDKITE_SSH_KEYSCAN}"
    "BUILDKITE_AGENT_DEBUG=${BUILDKITE_AGENT_DEBUG_SUBAGENT:-$BUILDKITE_AGENT_DEBUG}"
)

if (( ${#emulator_configs[@]} > 0 )); then
    echo "~~~ Waiting for Android emulators"

    if ! wait_emulator_deploys; then
        echo "^^^ +++"
        exit 1
    fi

    emulator_vars=$(emulator_env_vars)
    while IFS= read -r emulator_var; do
        env_vars+=("$emulator_var")
    done <<< "$emulator_vars"
fi

echo "~~~ Delegating job to the ephemeral agent"

if ! vm_script=$(job_env_script "$BUILDKITE_ENV_JSON_FILE" "${currentDir}/run.sh" "${env_vars[@]}"); then
    exit 1
fi

# The VM's bash reads the job's environment, then run.sh, from stdin. Nothing goes on the remote
# command line, which the VM's login shell would parse. ssh runs in the background so that a cancel
# signal interrupts the wait below at once, instead of after the job finishes.
ssh -A -o ServerAliveInterval=60 -o ServerAliveCountMax=60 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$ORKA_VM_USER@$vm_ip" -p "$vm_ssh_port" /bin/bash -s \
    <<< "$vm_script" &
ssh_pid=$!

ssh_status=0
wait "$ssh_pid" || ssh_status=$?
ssh_pid=""

exit "$ssh_status"
