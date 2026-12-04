#!/bin/bash

# Used by the scripts that source this file.
# shellcheck disable=SC2034
CONNECTION_INFO_FILE=/tmp/$BUILDKITE_JOB_ID-connection-info
# shellcheck disable=SC2034
EMULATOR_STATE_DIR=/tmp/$BUILDKITE_JOB_ID-emulators
SETTINGS_FILE='/var/buildkite/settings.json'

function buildkite-comment {
  echo -ne "\033[90m"
  echo "#" "$@"
  echo -ne "\033[0m"
}

function buildkite-hook {
  HOOK_LABEL="$1"
  HOOK_SCRIPT_PATH="$2"

  echo "~~~ Running $HOOK_LABEL hook"

  if [[ -e "$HOOK_SCRIPT_PATH" ]]; then
    # shellcheck source=/dev/null
    source "$HOOK_SCRIPT_PATH"
  elif [[ "$BUILDKITE_AGENT_DEBUG" == "true" ]]; then
    buildkite-comment "Skipping, no hook script found at: $HOOK_SCRIPT_PATH"
  fi
}

# VM names are Kubernetes object names: at most 63 characters.
VM_NAME_MAX_LENGTH=63

# Prints the name of the job's VM: <prefix>-<the first 10 hex characters of the job ID's SHA-256>.
# The proxy names the VM itself, instead of 'orka vm deploy --generate-name', so it can record the
# name before the deploy starts and pre-exit can delete a VM whose deploy a cancel interrupted. The
# suffix comes from the job ID, which Buildkite never reuses (a retry is a new job), so the name
# cannot be another job's VM. A long prefix gives up characters from its end to fit 63 characters.
#
# Usage: vm_name_for_job <prefix> <job-id>
function vm_name_for_job {
    local prefix="$1" job_id="$2" digest suffix

    if [[ -z "$job_id" ]]; then
        echo "BUILDKITE_JOB_ID is not set, so the VM cannot be named after the job." >&2
        return 1
    fi

    if command -v sha256sum > /dev/null; then
        digest=$(printf '%s' "$job_id" | sha256sum)
    else
        digest=$(printf '%s' "$job_id" | shasum -a 256)
    fi
    suffix="-${digest:0:10}"

    prefix="${prefix:0:$((VM_NAME_MAX_LENGTH - ${#suffix}))}"
    while [[ "$prefix" == *- ]]; do
        prefix="${prefix%-}"
    done

    printf '%s%s\n' "$prefix" "$suffix"
}

# Succeeds when Orka has no VM with this name. Fails when it has one, or when the VMs cannot be
# listed. Reads the JSON list rather than the wording of an error.
#
# Usage: vm_absent <vm-name>
function vm_absent {
    local vms

    if ! vms=$(orka vm list -o json 2>/dev/null); then
        return 1
    fi

    if [[ -z "$vms" ]]; then
        return 0
    fi

    jq -e --arg name "$1" '(. // []) | (if type == "array" then . else [.] end) | all(.name != $name)' <<< "$vms" > /dev/null
}

function valid_ip {
    local ip=${1-}

    if [[ $ip =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        OIFS=$IFS
        IFS='.' read -ra ip <<< "$ip"
        IFS=$OIFS

        if [[ ${ip[0]} -le 255 && ${ip[1]} -le 255 && ${ip[2]} -le 255 && ${ip[3]} -le 255 ]]; then
            return 0
        fi
    fi
    return 1
}

# Variable names a shell can export.
JOB_ENV_NAME_PATTERN='^[A-Za-z_][A-Za-z0-9_]*$'

# Names a job may not set: the Orka credentials, and the _SUBAGENT settings bootstrap.sh applies to
# the VM's agent.
JOB_ENV_REJECTED_PATTERN='^(ORKA_ENDPOINT|ORKA_TOKEN|.+_SUBAGENT)$'

# Names that change where the Orka CLI connects, or what it logs or writes.
JOB_ENV_CLI_PATTERN='^((HTTPS?|ALL|NO)_PROXY|(https?|all|no)_proxy|SSL_CERT_(FILE|DIR)|GODEBUG|KUBECONFIG)$'

# Settings of the proxy's agent that bootstrap.sh passes to the VM's agent, on top of the job's
# environment. The agent gives these to the bootstrap in its own environment, not in
# BUILDKITE_ENV_JSON_FILE, so without this the VM's agent would run with its defaults: the proxy's
# --no-command-eval, allowed repositories and plugins, and redacted variables would not apply to
# the job. <NAME>_SUBAGENT, set on the proxy agent, replaces a setting for the VM.
VM_AGENT_SETTINGS=(
    BUILDKITE_AGENT_ACCESS_TOKEN
    BUILDKITE_AGENT_ENDPOINT
    BUILDKITE_AGENT_DEBUG
    BUILDKITE_BUILD_PATH
    BUILDKITE_HOOKS_PATH
    BUILDKITE_PLUGINS_PATH
    BUILDKITE_PLUGINS_ENABLED
    BUILDKITE_PLUGIN_VALIDATION
    BUILDKITE_LOCAL_HOOKS_ENABLED
    BUILDKITE_SSH_KEYSCAN
    BUILDKITE_COMMAND_EVAL
    BUILDKITE_ALLOWED_REPOSITORIES
    BUILDKITE_ALLOWED_PLUGINS
    BUILDKITE_REDACTED_VARS
)

# Prints the value the VM's agent gets for <name>, one of VM_AGENT_SETTINGS: <name>_SUBAGENT's if
# that is set and not empty, otherwise the proxy agent's own. Fails when neither is set.
#
# Usage: vm_agent_setting <name>
function vm_agent_setting {
    local name="$1" override="${1}_SUBAGENT"

    if [[ -n "${!override-}" ]]; then
        printf '%s\n' "${!override}"
    elif [[ -n "${!name+set}" ]]; then
        printf '%s\n' "${!name}"
    else
        return 1
    fi
}

# jq definitions for the job's environment. without_ignored removes the variables the agent lists
# in BUILDKITE_IGNORED_ENV, passed as $ignored: job values for variables the agent protects, such
# as BUILDKITE_COMMAND_EVAL or BUILDKITE_GIT_CLONE_FLAGS. The agent runs the bootstrap with its own
# values for those, but BUILDKITE_ENV_JSON_FILE still holds the job's.
# shellcheck disable=SC2016 # jq variables, not shell ones.
JOB_ENV_JQ_DEFS='def without_ignored($ignored): del(.[$ignored | splits("[,\\s]+") | select(length > 0)]);'

# Prints, one per line, the variables in <env-json-file> that the agent ignored (see
# JOB_ENV_JQ_DEFS), so the bootstrap can say they do not reach the VM.
#
# Usage: ignored_job_env <env-json-file>
function ignored_job_env {
    jq -r --arg ignored "${BUILDKITE_IGNORED_ENV-}" "$JOB_ENV_JQ_DEFS"'
        keys - (without_ignored($ignored) | keys) | .[]
    ' "$1"
}

# Fails unless BUILDKITE_ENV_JSON_FILE names a readable file holding a JSON object. Agents 3.82.0
# and later write the job's environment there. The proxy does not read BUILDKITE_ENV_FILE: its
# KEY="value" lines are quoted for Go, not for a shell, and since agent 4.0 the file starts with
# bare variable names.
function require_job_env_json {
    if [[ -z "${BUILDKITE_ENV_JSON_FILE-}" || ! -r "$BUILDKITE_ENV_JSON_FILE" ]]; then
        echo "BUILDKITE_ENV_JSON_FILE is not set or not readable. The Orka proxy agent needs Buildkite agent 3.82.0 or later." >&2
        return 1
    fi

    if ! jq -e 'type == "object"' "$BUILDKITE_ENV_JSON_FILE" > /dev/null 2>&1; then
        echo "BUILDKITE_ENV_JSON_FILE ($BUILDKITE_ENV_JSON_FILE) does not hold a JSON object." >&2
        return 1
    fi
}

# Fails when the job's environment sets ORKA_ENDPOINT, ORKA_TOKEN, or a *_SUBAGENT setting. A job
# that could set ORKA_ENDPOINT could have the proxy send its token to a server the job controls, and
# the _SUBAGENT settings would let it turn on plugins or local hooks the proxy agent turns off.
# Agents that list the credentials in protected-environment-variables drop them from the job's
# environment, so those jobs are not rejected for them. The error names the variables, never their
# values.
#
# Usage: reject_protected_env <env-json-file>
function reject_protected_env {
    local found

    if ! found=$(jq -r --arg pattern "$JOB_ENV_REJECTED_PATTERN" '
        [keys[] | select(test($pattern))]
        | if length > 1 then (.[:-1] | join(", ")) + " and " + .[-1] else join("") end
    ' "$1"); then
        echo "Unable to read the job's environment from $1." >&2
        return 1
    fi

    if [[ -n "$found" ]]; then
        echo "This job sets $found in its environment. Only the proxy agent may set these, so the job will not run." >&2
        echo "Remove them from the pipeline and set them on the proxy agent. Agent operators can also list ORKA_ENDPOINT and ORKA_TOKEN in the agent's protected-environment-variables, which ignores job values instead." >&2
        return 1
    fi

    return 0
}

# Removes from this shell's environment the job's values for variables that change where the Orka
# CLI connects, or what it logs or writes: proxy settings, TLS roots, GODEBUG and KUBECONFIG. A
# pipeline could otherwise route the CLI, and the token it sends, through a server it controls.
# The job still gets these variables on the VM. Run it before the environment hook, so the hook can
# set the agent's own values.
#
# Usage: drop_job_cli_env <env-json-file>
function drop_job_cli_env {
    local names name

    if ! names=$(jq -r --arg pattern "$JOB_ENV_CLI_PATTERN" 'keys[] | select(test($pattern))' "$1"); then
        echo "Unable to read the job's environment from $1." >&2
        return 1
    fi

    while IFS= read -r name; do
        if [[ -n "$name" ]]; then
            unset "$name"
            echo "Not using the job's $name for the Orka CLI. The job still gets it on the VM."
        fi
    done <<< "$names"
}

# Prints one 'export NAME=value' line per variable of the job's environment. Starts from
# <env-json-file> without the variables the agent ignored (see JOB_ENV_JQ_DEFS), and applies each
# NAME=value argument on top, so arguments win. jq's @sh single-quotes every value, so bash takes
# it as is: '$' and '`' are not expanded and newlines are kept. Names a shell cannot export are
# left out; job_env_script passes them another way.
#
# Usage: job_env_exports <env-json-file> [NAME=value]...
function job_env_exports {
    local env_json_file="$1"
    shift

    jq -r --arg pattern "$JOB_ENV_NAME_PATTERN" --arg ignored "${BUILDKITE_IGNORED_ENV-}" "$JOB_ENV_JQ_DEFS"'
        without_ignored($ignored)
        + ($ARGS.positional | map(index("=") as $i | {key: .[:$i], value: .[$i + 1:]}) | from_entries)
        | to_entries[]
        | select(.key | test($pattern))
        | "export \(.key)=\(.value | tostring | @sh)"
    ' "$env_json_file" --args "$@"
}

# Prints the script the VM's bash reads from ssh's stdin: the job's environment as export lines
# (see job_env_exports), then <run-script>. Variables whose names a shell cannot export, such as
# Gradle's ORG_GRADLE_PROJECT_android.injected.signing.store.file, go to 'env' as single-quoted
# NAME=value arguments instead, and env starts a second bash to run <run-script>.
#
# The environment goes on stdin rather than ssh's command line because the remote login shell
# re-parses the command line, which would expand '$' in step commands.
#
# Usage: job_env_script <env-json-file> <run-script> [NAME=value]...
function job_env_script {
    local env_json_file="$1" run_script="$2" exports others
    shift 2

    if ! exports=$(job_env_exports "$env_json_file" "$@"); then
        echo "Unable to read the job's environment from $env_json_file." >&2
        return 1
    fi

    if ! others=$(jq -r --arg pattern "$JOB_ENV_NAME_PATTERN" --arg ignored "${BUILDKITE_IGNORED_ENV-}" "$JOB_ENV_JQ_DEFS"'
        [without_ignored($ignored) | to_entries[] | select(.key | test($pattern) | not) | "\(.key)=\(.value | tostring)" | @sh] | join(" ")
    ' "$env_json_file"); then
        echo "Unable to read the job's environment from $env_json_file." >&2
        return 1
    fi

    printf '%s\n' "$exports"
    if [[ -z "$others" ]]; then
        printf '%s\n' "$(<"$run_script")"
    else
        printf "exec env %s /bin/bash -s <<'ORKA_RUN_SCRIPT'\n" "$others"
        printf '%s\n' "$(<"$run_script")"
        printf 'ORKA_RUN_SCRIPT\n'
    fi
}

function map_ip {
    local current_ip=${1}
    local result=$current_ip
    local mapping
    local -a mappings=()
    if [[ -f "$SETTINGS_FILE" ]]; then
        while IFS= read -r mapping; do
            mappings+=("$mapping")
        done < <(jq -r '.mappings[] | .private_host, .public_host' "$SETTINGS_FILE")
        for ((i = 0; i < ${#mappings[@]}; i+=2)); do
            if [[ "$current_ip" == "${mappings[$i]}" ]]; then
                result=${mappings[$((i + 1))]}
                break
            fi
        done
    fi

    echo "$result"

    return 0
}
