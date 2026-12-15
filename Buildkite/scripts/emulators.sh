#!/bin/bash
#
# Android emulator support for the Buildkite proxy agent.
#
# Sourced by bootstrap.sh and hooks/pre-exit, after base.sh, which defines EMULATOR_STATE_DIR.
#
# A job asks for emulators with ORKA_EMULATOR_CONFIGS, a comma-separated list of Orka emulator
# configs. The proxy deploys one emulator per entry, paired with the job's VM, passes the relay
# addresses to the inner agent, and deletes the emulators along with the VM. See
# ../ephemeral-agent.md#android-emulators for the job-facing contract.
#
# Per-job state lives in EMULATOR_STATE_DIR:
#   names       one emulator name per line, written before any deploy starts, read by pre-exit
#   <n>.config  the config emulator <n> deploys from
#   <n>.pid     the PID of emulator <n>'s deploy, removed once the deploy is waited on or stopped
#   <n>.out     the deploy's stdout, JSON on success
#   <n>.err     the deploy's stderr
#   <n>.json    the deployed emulator, normalized to a single JSON object

# Emulator names are Kubernetes object names, capped at 63 characters like VM names.
EMULATOR_NAME_MAX_LENGTH=63

# Seconds between checks on deploys still running.
EMULATOR_POLL_INTERVAL=1

# Matched case-insensitively against a failed deploy's output to report a capacity failure as such.
# Kubernetes scheduler wording; Orka 4.0 itself does not check node capacity for emulators.
EMULATOR_CAPACITY_PATTERN='insufficient (memory|cpu|resources)|unschedulable|nodes are available'

# Prints each config named in a comma-separated list on its own line, trimming whitespace and
# skipping empty entries, so an unset, empty, or blank list prints nothing. A config named twice is
# printed twice, for two emulators from the same config.
function parse_emulator_configs {
    local list="${1-}" entry
    local -a entries=()

    list="${list//$'\n'/,}"
    IFS=',' read -r -a entries <<< "$list"

    for entry in ${entries[@]+"${entries[@]}"}; do
        entry="${entry#"${entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        if [[ -n "$entry" ]]; then
            printf '%s\n' "$entry"
        fi
    done
}

# Prints the alias a config's variables use: upper-cased, with every character that cannot appear
# in a variable name, such as '.' and '-', replaced by '_'. android-37.0 becomes ANDROID_37_0.
function emulator_alias {
    printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9_' '_'
    printf '\n'
}

# Succeeds when the first argument equals any of the others.
function list_contains {
    local needle="$1" item
    shift

    for item in "$@"; do
        if [[ "$item" == "$needle" ]]; then
            return 0
        fi
    done

    return 1
}

# Joins the arguments with ", ".
function join_names {
    local IFS=','
    local joined="$*"
    printf '%s\n' "${joined//,/, }"
}

# Succeeds when ORKA_EMULATOR_<alias>_* would replace a variable a job with <count> emulators already
# gets, such as the alias of a config named '2' in a job with two emulators.
#
# Usage: emulator_alias_taken <alias> <count>
function emulator_alias_taken {
    local alias="$1" count="$2" index field
    local fixed=" ORKA_EMULATOR_COUNT ORKA_EMULATOR_ADB ORKA_EMULATOR_ADB_HOST ORKA_EMULATOR_ADB_PORT ORKA_EMULATOR_ADB_TARGETS "

    for ((index = 1; index <= count; index++)); do
        for field in ADB ADB_HOST ADB_PORT NAME CONFIG PLATFORM IMAGE_TYPE DEVICE_PROFILE; do
            fixed+="ORKA_EMULATOR_${index}_${field} "
        done
    done

    for field in ADB ADB_HOST ADB_PORT NAME CONFIG; do
        if [[ "$fixed" == *" ORKA_EMULATOR_${alias}_${field} "* ]]; then
            return 0
        fi
    done

    return 1
}

# Logs which emulators the job asked for, and the variables each one gets, before anything is
# deployed. A config's alias belongs to its first emulator.
function print_emulator_plan {
    local index=0 config alias variables
    local -a seen=()

    echo "ORKA_EMULATOR_CONFIGS requests $# Android emulator(s), deployed after the VM:"
    for config in "$@"; do
        index=$((index + 1))
        variables="ORKA_EMULATOR_${index}_*"
        alias=$(emulator_alias "$config")
        if ! list_contains "$alias" ${seen[@]+"${seen[@]}"}; then
            seen+=("$alias")
            if emulator_alias_taken "$alias" "$#"; then
                variables+=", no alias: ORKA_EMULATOR_${alias}_* belongs to another emulator"
            else
                variables+=", ORKA_EMULATOR_${alias}_*"
            fi
        fi
        echo "  $index. $config ($variables)"
    done
    echo "Each deploy may take up to ${ORKA_EMULATOR_DEPLOY_TIMEOUT-} minute(s)."
}

# Fails, before any VM exists, unless the cluster supports emulators, every requested config exists,
# no two different configs share an alias, and ORKA_EMULATOR_DEPLOY_TIMEOUT is a whole number of
# minutes. Logs every problem it finds, not only the first.
function validate_emulator_configs {
    local timeout_pattern='^[1-9][0-9]*$'
    local output available config other alias failed=0 i j
    local -a unique=() unknown=() existing=()

    if (( $# == 0 )); then
        return 0
    fi

    if [[ ! "${ORKA_EMULATOR_DEPLOY_TIMEOUT-}" =~ $timeout_pattern ]]; then
        echo "ORKA_EMULATOR_DEPLOY_TIMEOUT must be a whole number of minutes, but is '${ORKA_EMULATOR_DEPLOY_TIMEOUT-}'." >&2
        failed=1
    fi

    for config in "$@"; do
        if ! list_contains "$config" ${unique[@]+"${unique[@]}"}; then
            unique+=("$config")
        fi
    done

    if ! output=$(orka emulator-config list -o json); then
        echo "Unable to list Android emulator configs. Android emulators need Orka 4.0 or later on both the cluster and the orka CLI in this agent." >&2
        return 1
    fi

    if ! available=$(printf '%s' "$output" | jq -r '(if type == "array" then .[] elif type == "object" then . else empty end) | .name // empty'); then
        echo "Unexpected output from 'orka emulator-config list -o json': $output" >&2
        return 1
    fi

    while IFS= read -r config; do
        if [[ -n "$config" ]]; then
            existing+=("$config")
        fi
    done <<< "$available"

    for config in "${unique[@]}"; do
        if ! list_contains "$config" ${existing[@]+"${existing[@]}"}; then
            unknown+=("$config")
        fi
    done

    if (( ${#unknown[@]} > 0 )); then
        echo "Unknown Android emulator config(s) in ORKA_EMULATOR_CONFIGS: $(join_names "${unknown[@]}")." >&2
        if (( ${#existing[@]} > 0 )); then
            echo "Configs on this cluster: $(join_names "${existing[@]}")." >&2
        else
            echo "This cluster has no Android emulator configs." >&2
        fi
        failed=1
    fi

    for ((i = 0; i < ${#unique[@]}; i++)); do
        config="${unique[i]}"
        alias=$(emulator_alias "$config")
        for ((j = i + 1; j < ${#unique[@]}; j++)); do
            other="${unique[j]}"
            if [[ "$(emulator_alias "$other")" == "$alias" ]]; then
                echo "Android emulator configs '$config' and '$other' would both set ORKA_EMULATOR_${alias}_*. Request only one of them." >&2
                failed=1
            fi
        done
    done

    return "$failed"
}

# Prints the name of the job's <index>th emulator, <vm>-emu-<index>. Names are capped at 63
# characters and a VM name can already be 63, so a name that would be longer gives up characters
# from the end of the ORKA_VM_NAME_PREFIX part and keeps the VM name's last part, the job's suffix
# from vm_name_for_job, which is what makes it unique. A VM name without a dash keeps its end.
#
# Usage: emulator_name <vm-name> <index>
function emulator_name {
    local vm_name="$1" index="$2"
    local suffix="-emu-${index}" job_part head keep name

    if (( ${#vm_name} + ${#suffix} <= EMULATOR_NAME_MAX_LENGTH )); then
        printf '%s\n' "${vm_name}${suffix}"
        return 0
    fi

    keep=$((EMULATOR_NAME_MAX_LENGTH - ${#suffix}))
    job_part="-${vm_name##*-}"
    if [[ "$vm_name" != *-* ]] || (( ${#job_part} >= keep )); then
        head=""
        job_part="${vm_name:$((${#vm_name} - keep))}"
    else
        head="${vm_name:0:$((${#vm_name} - ${#job_part}))}"
        head="${head:0:$((keep - ${#job_part}))}"
    fi

    while [[ "$head" == *- ]]; do
        head="${head%-}"
    done

    name="${head}${job_part}"
    while [[ "$name" == -* ]]; do
        name="${name#-}"
    done

    printf '%s\n' "${name}${suffix}"
}

# Prints how many emulators the job has, from the names file.
function emulator_count {
    local count=0

    if [[ -f "$EMULATOR_STATE_DIR/names" ]]; then
        while IFS= read -r _; do
            count=$((count + 1))
        done < "$EMULATOR_STATE_DIR/names"
    fi

    printf '%s\n' "$count"
}

# Records the job's emulator names for pre-exit, then starts one 'orka emulator deploy' per config
# in the background, so the deploys run while the proxy waits for the VM's SSH. Every name is
# recorded before the first deploy starts, so pre-exit can delete any emulator a cancelled or timed
# out deploy left behind.
#
# Usage: start_emulator_deploys <vm-name> <config>...
function start_emulator_deploys {
    local vm_name="$1"
    shift
    local dir="$EMULATOR_STATE_DIR" index config name
    local -a names=()

    rm -rf "$dir"
    mkdir -p "$dir"

    index=0
    for config in "$@"; do
        index=$((index + 1))
        names+=("$(emulator_name "$vm_name" "$index")")
    done
    printf '%s\n' "${names[@]}" > "$dir/names"

    index=0
    for config in "$@"; do
        name="${names[index]}"
        index=$((index + 1))
        printf '%s\n' "$config" > "$dir/$index.config"

        echo "Deploying Android emulator '$name' from config '$config'"
        orka emulator deploy "$name" --vm "$vm_name" --config "$config" --timeout "$ORKA_EMULATOR_DEPLOY_TIMEOUT" -o json \
            > "$dir/$index.out" 2> "$dir/$index.err" &
        printf '%s\n' "$!" > "$dir/$index.pid"
    done
}

# Explains a failed deploy when its output says why: capacity failures must say so in the log.
function explain_emulator_failure {
    local output="$1"

    if grep -Eqi "$EMULATOR_CAPACITY_PATTERN" <<< "$output"; then
        echo "Insufficient capacity: the VM's node has no room for this Android emulator. Plan for 5 to 6 GB of free host memory per emulator." >&2
    elif grep -Eqi 'timed out|timeout' <<< "$output"; then
        echo "If the deploy timed out, note that a cold system-image pull can take longer than ORKA_EMULATOR_DEPLOY_TIMEOUT (${ORKA_EMULATOR_DEPLOY_TIMEOUT-} minute(s)). Raise it on the proxy agent, or warm the image first." >&2
    fi
}

# Checks the result of emulator <index>'s finished deploy and saves the emulator as <index>.json.
# Fails if the deploy failed or the emulator has no relay address.
#
# Usage: check_emulator_deploy <index> <exit-status>
function check_emulator_deploy {
    local index="$1" status="$2" dir="$EMULATOR_STATE_DIR"
    local name config emulator relay_ip relay_port

    name=$(sed -n "${index}p" "$dir/names")
    config=$(<"$dir/$index.config")

    if (( status != 0 )); then
        echo "Android emulator '$name' (config '$config') failed to deploy (exit status $status):" >&2
        cat "$dir/$index.err" "$dir/$index.out" >&2 2>/dev/null || true
        explain_emulator_failure "$(cat "$dir/$index.err" "$dir/$index.out" 2>/dev/null || true)"
        return 1
    fi

    # 'orka emulator deploy -o json' prints a one-item list. Accept a bare object too.
    if ! emulator=$(jq -ce '(if type == "array" then .[0] else . end) | objects' "$dir/$index.out" 2>/dev/null); then
        echo "Android emulator '$name' (config '$config') deployed, but 'orka emulator deploy' printed unexpected output:" >&2
        cat "$dir/$index.out" "$dir/$index.err" >&2 2>/dev/null || true
        return 1
    fi

    relay_ip=$(jq -r '.relayIp // empty' <<< "$emulator")
    relay_port=$(jq -r '.relayPort // empty' <<< "$emulator")
    if [[ -z "$relay_ip" || -z "$relay_port" ]]; then
        echo "Android emulator '$name' (config '$config') has no relay address (status: $(jq -r '.status // "unknown"' <<< "$emulator"))." >&2
        return 1
    fi

    printf '%s\n' "$emulator" > "$dir/$index.json"
    echo "Android emulator '$name' (config '$config') is reachable at $relay_ip:$relay_port"
}

# Waits for the deploys start_emulator_deploys started. Fails as soon as one fails or comes back
# without a relay address, and stops the others. pre-exit deletes the emulators with the VM.
function wait_emulator_deploys {
    local dir="$EMULATOR_STATE_DIR" count remaining index pid status

    count=$(emulator_count)
    remaining=$count

    while (( remaining > 0 )); do
        for ((index = 1; index <= count; index++)); do
            if [[ ! -f "$dir/$index.pid" ]]; then
                continue
            fi

            pid=$(<"$dir/$index.pid")
            if kill -0 "$pid" 2>/dev/null; then
                continue
            fi

            status=0
            wait "$pid" || status=$?
            rm -f "$dir/$index.pid"
            remaining=$((remaining - 1))

            if ! check_emulator_deploy "$index" "$status"; then
                stop_emulator_deploys
                return 1
            fi
        done

        if (( remaining > 0 )); then
            sleep "$EMULATOR_POLL_INTERVAL"
        fi
    done
}

# Prints KEY=value on one line, unquoted. job_env_exports quotes it for the VM's shell. A newline in
# the value, which no emulator field should have, becomes a space to keep the one-line format.
function env_assignment {
    printf '%s=%s\n' "$1" "${2//$'\n'/ }"
}

# Prints the job-facing variables, one KEY=value per line:
#
#   ORKA_EMULATOR_COUNT
#   ORKA_EMULATOR_<n>_ADB, _ADB_HOST, _ADB_PORT, _NAME, _CONFIG, _PLATFORM, _IMAGE_TYPE, _DEVICE_PROFILE
#   ORKA_EMULATOR_ADB, _ADB_HOST, _ADB_PORT for the first emulator, and _ADB_TARGETS for all of them
#   ORKA_EMULATOR_<ALIAS>_ADB, _ADB_HOST, _ADB_PORT, _NAME, _CONFIG for the first emulator of each config
#
# An alias never replaces a fixed variable: one that would, such as the alias of a config named '2'
# in a job with two emulators, is skipped. Relay addresses pass through unchanged. They are only
# routable from VMs on the emulator's node, so the IP mappings in settings.json do not apply.
function emulator_env_vars {
    local dir="$EMULATOR_STATE_DIR" count index name config json host port prefix alias
    local targets=""
    local -a aliases=() alias_indexes=()

    count=$(emulator_count)
    env_assignment ORKA_EMULATOR_COUNT "$count"

    for ((index = 1; index <= count; index++)); do
        name=$(sed -n "${index}p" "$dir/names")
        config=$(<"$dir/$index.config")
        json=$(<"$dir/$index.json")
        host=$(jq -r '.relayIp' <<< "$json")
        port=$(jq -r '.relayPort' <<< "$json")
        prefix="ORKA_EMULATOR_${index}"

        env_assignment "${prefix}_ADB" "$host:$port"
        env_assignment "${prefix}_ADB_HOST" "$host"
        env_assignment "${prefix}_ADB_PORT" "$port"
        env_assignment "${prefix}_NAME" "$name"
        env_assignment "${prefix}_CONFIG" "$config"
        env_assignment "${prefix}_PLATFORM" "$(jq -r '.platform // empty' <<< "$json")"
        env_assignment "${prefix}_IMAGE_TYPE" "$(jq -r '.imageType // empty' <<< "$json")"
        env_assignment "${prefix}_DEVICE_PROFILE" "$(jq -r '.deviceProfile // empty' <<< "$json")"

        targets="${targets:+$targets,}$host:$port"

        alias=$(emulator_alias "$config")
        if ! list_contains "$alias" ${aliases[@]+"${aliases[@]}"}; then
            aliases+=("$alias")
            alias_indexes+=("$index")
        fi
    done

    if (( count > 0 )); then
        json=$(<"$dir/1.json")
        host=$(jq -r '.relayIp' <<< "$json")
        port=$(jq -r '.relayPort' <<< "$json")
        env_assignment ORKA_EMULATOR_ADB "$host:$port"
        env_assignment ORKA_EMULATOR_ADB_HOST "$host"
        env_assignment ORKA_EMULATOR_ADB_PORT "$port"
        env_assignment ORKA_EMULATOR_ADB_TARGETS "$targets"
    fi

    for ((index = 0; index < ${#aliases[@]}; index++)); do
        alias="${aliases[index]}"
        prefix="ORKA_EMULATOR_${alias}"

        if emulator_alias_taken "$alias" "$count"; then
            echo "Skipping ${prefix}_*, which would replace another emulator's variables." >&2
            continue
        fi

        name=$(sed -n "${alias_indexes[index]}p" "$dir/names")
        config=$(<"$dir/${alias_indexes[index]}.config")
        json=$(<"$dir/${alias_indexes[index]}.json")
        host=$(jq -r '.relayIp' <<< "$json")
        port=$(jq -r '.relayPort' <<< "$json")

        env_assignment "${prefix}_ADB" "$host:$port"
        env_assignment "${prefix}_ADB_HOST" "$host"
        env_assignment "${prefix}_ADB_PORT" "$port"
        env_assignment "${prefix}_NAME" "$name"
        env_assignment "${prefix}_CONFIG" "$config"
    done
}

# Stops the deploys still running, waits for them, and forgets their PIDs, so a later call cannot
# signal a PID the system has reused. Only the shell that started the deploys can wait on them.
# Never fails.
function stop_emulator_deploys {
    local pid_file pid

    for pid_file in "$EMULATOR_STATE_DIR"/*.pid; do
        if [[ -f "$pid_file" ]]; then
            pid=$(<"$pid_file")
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            rm -f "$pid_file"
        fi
    done

    return 0
}

# Deletes the job's emulators by name, ignoring the result. pre-exit calls this after it deletes the
# VM. Deleting the VM deletes the emulators it owns, but Orka makes the VM an emulator's owner a
# moment after it creates the emulator, so one created just before a cancel can outlive the VM.
# Each emulator gets its own delete, all at once, so one that is already gone neither stops the
# others nor uses up a cancelled job's grace period. Never fails.
function delete_emulators {
    local dir="$EMULATOR_STATE_DIR" name pid failed=0
    local -a names=() pids=()

    if [[ ! -d "$dir" ]]; then
        return 0
    fi

    if [[ -f "$dir/names" ]]; then
        while IFS= read -r name; do
            if [[ -n "$name" ]]; then
                names+=("$name")
            fi
        done < "$dir/names"
    fi

    if (( ${#names[@]} > 0 )); then
        echo "Deleting Android emulators: $(join_names "${names[@]}")"
        for name in "${names[@]}"; do
            orka emulator delete "$name" &
            pids+=($!)
        done
        for pid in "${pids[@]}"; do
            wait "$pid" || failed=1
        done
        if (( failed )); then
            echo "Ignoring the failed emulator delete. An emulator that its VM's delete already removed cannot be deleted again."
        fi
    fi

    rm -rf "$dir"
    return 0
}
