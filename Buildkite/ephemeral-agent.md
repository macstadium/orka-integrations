# Using an Еphemeral Buildkite Аgent to Run CI/CD Pipelines in Orka

> **Orka 4.0 renamed the CLI from `orka3` to `orka`.** The commands below use `orka`. On Orka 3.x, use `orka3`. Runner images built for Orka 4.0 and later include an `orka3` symlink, so older custom scripts keep working.

This guide explains how to set up an ephemeral Buildkite agent in an [Orka by MacStadium][orka] environment. 

The ephemeral agent is used to run a single Buildkite job in a Buildkite [pipeline][pipeline].  
The agent is created before the job execution and deleted once the job completes.

This is achieved by overwriting the Buildkite agent [bootstrap][bootstrap] command of the registered agent.  
This way we create a proxy agent that instead of executing the Buildkite job locally, spins up an Orka VM and delegates the job to that VM.

## Requirements

- [Orka][orka] VM config
- [Docker][docker]

## Setup overview

1. Set up an Orka VM base image. The image must have SSH enabled and contain an installed Buildkite agent.
2. Set up an Orka VM config using the base image from **Step 1**. The Orka VM config is the container template that the proxy agent will use to spin up the ephemeral agent.
3. Set up the proxy agent.

## Set up an Orka VM base image

The Orka VM used as an ephemeral agent needs to have the Buildkite agent installed locally. This is needed to allow the delegation of Buildkite jobs from the proxy agent.

If your Orka environment does not provide a base image pre-configured with a Buildkite agent, you need to create one yourself.

You will later use this base image to create a VM config (a container template) for the ephemeral agent.

1. Set up a new Orka VM. You can set up an Orka VM using the Orka [CLI][cli] or [REST API][api]. For more information, see the Orka [quick start guide][quick-start].  
2. Connect to the Orka VM using VNC.  
**Note**: The VM IP and VNC ports are displayed once the VM is deployed in Orka.  
3. Verify that [Homebrew][homebrew] is installed on the VM. To install Homebrew, see [here][homebrew].
4. Install the Buildkite agent on the VM by running:  
    ```
    brew tap buildkite/buildkite
    brew install buildkite/buildkite/buildkite-agent@4
    brew link buildkite-agent@4
    ```
    On Homebrew 6 and later, run `brew trust buildkite/buildkite` after `brew tap`. Homebrew refuses to install from the tap until you do. Name the version: plain `buildkite-agent` installs agent 3.
5. Verify that SSH login with a private key is enabled. SSH login is used by the proxy agent to communicate with the ephemeral agent.
6. On your local machine, save the VM as a new base image: `orka vm save <vm-name> <new-image-name>`.

## Set up an Orka VM config for the ephemeral agents

To allow the proxy agent to spin up ephemeral agents in Orka, create an Orka VM config (a container template) that uses the Buildkite-enabled base image you just created.  

You can create an Orka VM config using the Orka [CLI][cli] or [REST API][api]. For more information, see the Orka [quick start guide][quick-start].

## Set up the Buildkite proxy agent

The recommended way to set up a proxy agent is to use the provided [Dockerfile](Dockerfile).  

On the machine where you want to run the proxy agent container:  

1. Navigate to the [Dockerfile](Dockerfile) directory.
2. Build a Docker image by running `docker build . -t orka-buildkite`.
**Note**: By default the [Dockerfile](Dockerfile) uses the latest Buildkite docker image. If you want to specify another version, use the `BASE_VERSION` build argument: `docker build . -t orka-buildkite --build-arg BASE_VERSION=3`. The proxy agent needs Buildkite agent 3.82.0 or later, which writes the job's environment to `BUILDKITE_ENV_JSON_FILE`.  
**Note**: The image installs the Orka 4.0 CLI by default. If your Orka cluster runs 3.x, set `ORKA_CLI_VERSION` to the 3.6 CLI version that matches your cluster: `docker build . -t orka-buildkite --build-arg ORKA_CLI_VERSION=<3.6.x>`.
3. Run a container using the docker image you built and pass your [Buildkite token][agent-token] as a variable.
Verify that the private SSH key for connecting to the ephemeral agent is mounted in the `buildkite-secrets` folder on the container. This key was created earlier during the Orka base image setup.  
Verify that the private SSH keys for the code repositories used by the build job are mounted in the `buildkite-secrets` folder on the container.  
The above is done by running `docker run -v {folder-containing-all-ssh-keys}:/buildkite-secrets -e BUILDKITE_AGENT_TOKEN="{your-token}" -e ORKA_ENDPOINT="{orka-endpoint}" -e ORKA_TOKEN="{orka-service-account-token}" -e ORKA_CONFIG_NAME="{vm-config}" -e BUILDKITE_PROTECTED_ENVIRONMENT_VARIABLES="ORKA_ENDPOINT,ORKA_TOKEN,BASH_ENV" orka-buildkite`. See [Buildkite environment variables](#buildkite-environment-variables) for the Orka settings. The protected variables keep pipelines from overriding the Orka credentials. See [Protect the Orka credentials](#protect-the-orka-credentials).
4. Verify that the container has network visibility to the Orka environment. If the machine, running the container, is part of the Orka environment, skip this step. You can use any VPN client to connect to the Orka environment. For more information, see your Orka [IP Plan][ip-plan].

**Note** If you want to set up the proxy agent manually, see [here](proxy-agent-manual-setup.md).

## Buildkite environment variables

The provided scripts read the following environment variables. Set them on the proxy agent: with `docker run -e` for the container, or in the agent's environment for a [manual setup](proxy-agent-manual-setup.md).

* `ORKA_TOKEN` - The authentication token to use. Use a service account token, not a personal one, personal tokens expire after one hour and will break a long-running proxy agent. Create one with `orka sa create <name>` and `orka sa token <name>`. Set it only on the proxy agent: a job whose environment sets `ORKA_TOKEN` or `ORKA_ENDPOINT` fails. See [Protect the Orka credentials](#protect-the-orka-credentials).
* `ORKA_ENDPOINT` - The Orka endpoint. Usually, it is `http://10.221.188.20`
* `ORKA_CONFIG_NAME` - The name of the VM config to be deployed. This should match the VM config created [earlier](#set-up-an-orka-vm-config-for-the-ephemeral-agents)
* `ORKA_VM_NAME_PREFIX` - The start of the runner VM's name. The proxy adds a suffix from the Buildkite job ID, as in `buildkite-agent-3f9c1a0b7e`, and shortens a long prefix to keep the name within 63 characters. Defaults to `buildkite-agent`. Because the proxy picks the name before the VM deploys, a job cancelled while its VM is deploying still deletes the VM.
* `ORKA_VM_USER` - User used to SSH to the VM. Defaults to `admin`.
* `ORKA_EMULATOR_CONFIGS` - Optional. A comma-separated list of Orka emulator configs to deploy for each job, one Android emulator per entry. Set on the container, it is the default for the queue, and a step's `env:` overrides it. Unset or empty deploys no emulators. See [Android emulators](#android-emulators).
* `ORKA_EMULATOR_DEPLOY_TIMEOUT` - Minutes to wait for each Android emulator to deploy. Defaults to `10`.

## Secrets and credentials

This integration doesn't add or restrict how you manage secrets for your build jobs. Credentials for jobs running on the ephemeral agent are handled the same way they are for any Buildkite agent, through your pipeline's normal Buildkite secrets and environment variable configuration. If your requirements call for centralized secret management (Vault, AWS Secrets Manager, or similar), configure that the same way you would for any other Buildkite agent, it's a pipeline/workflow decision, not something this integration mediates.

### Protect the Orka credentials

The proxy agent runs each job's bootstrap with that job's environment, and Buildkite applies a step's `env:` after the agent's own. Without protection, a pipeline could set `ORKA_ENDPOINT` to a server it controls and receive the proxy's `ORKA_TOKEN`, or route the Orka CLI through its own proxy.

The bootstrap guards against this by itself:

* It fails any job whose environment sets `ORKA_ENDPOINT`, `ORKA_TOKEN`, or a `*_SUBAGENT` setting, before it calls Orka.
* It runs bash in privileged mode, so a job's `BASH_ENV`, `SHELLOPTS`, and exported shell functions do not run in the proxy agent.
* It does not use the job's `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `NO_PROXY` (in either case), `SSL_CERT_FILE`, `SSL_CERT_DIR`, `GODEBUG`, or `KUBECONFIG` for the Orka CLI. The job still gets them on the VM.
* It does not pass the VM a job's value for a variable the Buildkite agent protects, such as `BUILDKITE_COMMAND_EVAL` or `BUILDKITE_GIT_CLONE_FLAGS`. The agent ignores those values, lists them in `BUILDKITE_IGNORED_ENV`, and the job's log says which ones the VM did not get.
* It passes the proxy agent's own settings to the VM's agent, so they apply to the job: `--no-command-eval`, `--allowed-repositories`, `--allowed-plugins`, `--redacted-vars`, and the agent endpoint, along with the settings in [Additional Buildkite environment variables](#advanced-additional-buildkite-environment-variables).

**On Buildkite agent 4.5.0 or later**, also list the Orka variables in the agent's protected environment variables. Pass `-e BUILDKITE_PROTECTED_ENVIRONMENT_VARIABLES="ORKA_ENDPOINT,ORKA_TOKEN,BASH_ENV"` to `docker run`, or set `protected-environment-variables` in `buildkite-agent.cfg`. The agent then ignores job values for these variables instead of the bootstrap failing the job, and the job runs with the container's values. `BASH_ENV` is a second safeguard, for a setup that starts the bootstrap through another shell, which drops privileged mode.

If the proxy agent itself needs a proxy to reach Orka, list `HTTPS_PROXY`, `HTTP_PROXY`, and `NO_PROXY` too. A job that sets one replaces the agent's value, and the Orka CLI then runs without either.

To keep pipelines from choosing their own Android emulators, add `ORKA_EMULATOR_CONFIGS` to the protected list as well. Jobs then always get the container's list.

**Upgrading:** earlier versions of these scripts accepted `ORKA_ENDPOINT` and `ORKA_TOKEN` from a pipeline's environment. Jobs that still set them now fail. Move both to the proxy agent.

## Android emulators

On Orka 4.0 and later, the proxy agent can deploy Android emulators next to each job's VM. A job lists the emulator configs it needs in `ORKA_EMULATOR_CONFIGS`, and the proxy:

1. Checks each name against `orka emulator-config list` before it deploys the VM. An unknown name, two names that would set the same variables (such as `android-37.0` and `android-37-0`), or a cluster without emulator support fails the job, and nothing is left behind.
2. Deploys the VM, then one emulator per entry, named `<vm-name>-emu-<n>`, while it waits for the VM's SSH. Emulator names are capped at 63 characters, so for a long VM name the part from `ORKA_VM_NAME_PREFIX` is shortened, keeping the VM name's job suffix.
3. Passes the emulators' ADB relay addresses to the job as environment variables.
4. Deletes the VM and its emulators when the job ends, including when it fails, times out, or is cancelled.

Emulators are all or nothing. If any emulator fails to deploy, or deploys without a relay address, the job fails and every emulator and the VM are deleted.

The proxy does not wait for Android to boot. The job connects with `adb` and waits for `sys.boot_completed`, as in the [example below](#pipeline-example).

### Requirements

* Orka 4.0 or later on Apple silicon, and the Orka 4.0 CLI in the proxy agent, which the [Dockerfile](Dockerfile) installs by default.
* At least one emulator config. List them with `orka emulator-config list`.
* An emulator config with a `google_apis` system image. Play Store images (`google_apis_playstore`) are not supported yet: those emulators only trust an ADB key given when they are deployed, and the proxy does not pass one, so `adb` lists them as `unauthorized`.
* `adb` on the VM image, or installed by the job.
* 5 to 6 GB of free host memory per emulator, on top of the VM's own.

### Choose emulators

Set a default for the queue on the proxy agent's container:

```
docker run ... -e ORKA_EMULATOR_CONFIGS="pixel8-api36" orka-buildkite
```

A step overrides the default in its `env:`. An empty value turns emulators off for that step, and naming a config twice deploys two emulators from it:

```yaml
env:
  ORKA_EMULATOR_CONFIGS: "pixel8-api36,tablet-api35"
```

### Job environment

The job gets these variables. `<n>` counts from 1, in the order of `ORKA_EMULATOR_CONFIGS`:

| Variable | Value |
| --- | --- |
| `ORKA_EMULATOR_COUNT` | Number of emulators |
| `ORKA_EMULATOR_<n>_ADB` | `host:port` to pass to `adb connect` |
| `ORKA_EMULATOR_<n>_ADB_HOST`, `ORKA_EMULATOR_<n>_ADB_PORT` | The host and port separately |
| `ORKA_EMULATOR_<n>_NAME` | Emulator name in Orka |
| `ORKA_EMULATOR_<n>_CONFIG` | Emulator config it was deployed from |
| `ORKA_EMULATOR_<n>_PLATFORM`, `ORKA_EMULATOR_<n>_IMAGE_TYPE`, `ORKA_EMULATOR_<n>_DEVICE_PROFILE` | Android platform, system image type, and device profile |
| `ORKA_EMULATOR_ADB`, `ORKA_EMULATOR_ADB_HOST`, `ORKA_EMULATOR_ADB_PORT` | The first emulator's address |
| `ORKA_EMULATOR_ADB_TARGETS` | Every emulator's `host:port`, comma-separated |
| `ORKA_EMULATOR_<CONFIG>_ADB`, `_ADB_HOST`, `_ADB_PORT`, `_NAME`, `_CONFIG` | The first emulator deployed from a config. `<CONFIG>` is the config name upper-cased, with `.` and `-` replaced by `_`. For example, `tablet-api35` gives `ORKA_EMULATOR_TABLET_API35_ADB`. |

A config alias never replaces one of the numbered or fixed variables. For example, with two emulators, a config named `2` gets no `ORKA_EMULATOR_2_*` alias.

### Pipeline example

When the job starts, an emulator can still be starting: for a minute or two, `adb connect` may fail and `adb` may list the emulator as `offline`. Connect in a loop until Android reports `sys.boot_completed`. A script in your repository can do that for every emulator, for example `.buildkite/wait-for-emulators.sh`:

```bash
#!/bin/bash
# Connects to each emulator in ORKA_EMULATOR_ADB_TARGETS and waits up to 5 minutes for it to boot.
set -euo pipefail

IFS=',' read -ra targets <<< "$ORKA_EMULATOR_ADB_TARGETS"
for target in "${targets[@]}"; do
    for _ in $(seq 1 60); do
        adb connect "$target" > /dev/null 2>&1 || true
        if [ "$(adb -s "$target" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
            echo "$target booted"
            continue 2
        fi
        sleep 5
    done
    echo "$target did not boot within 5 minutes" >&2
    exit 1
done
```

```yaml
steps:
  - label: ":android: Instrumented tests"
    agents:
      queue: orka
    timeout_in_minutes: 40
    env:
      ORKA_EMULATOR_CONFIGS: pixel8-api36
    command: |
      .buildkite/wait-for-emulators.sh
      ./gradlew connectedAndroidTest
```

Buildkite interpolates `$VAR` in pipeline YAML, both on upload and in the YAML Steps editor, so inline commands must write `$$VAR` to read the job's variables. Scripts that a step runs use plain `$VAR`. With several emulators, address each one by config:

```yaml
    env:
      ORKA_EMULATOR_CONFIGS: "pixel8-api36,tablet-api35"
    command: |
      .buildkite/wait-for-emulators.sh
      adb -s "$$ORKA_EMULATOR_TABLET_API35_ADB" install app-debug.apk
```

### Timeouts and capacity

* **Cold image pulls count against the step.** The emulators deploy inside the job, so the first emulator on a node with a new system image can take up to `ORKA_EMULATOR_DEPLOY_TIMEOUT` minutes before any test starts. Set `timeout_in_minutes` high enough for that, or run the image once before short steps rely on it. If cold pulls take longer than 10 minutes, raise `ORKA_EMULATOR_DEPLOY_TIMEOUT` on the container.
* **Capacity.** Each emulator runs on the VM's node and needs 5 to 6 GB of free host memory. Orka 4.0 does not reserve that memory or check for it before it deploys an emulator, so a full node does not fail the deploy with a capacity error. Expect slow boots, emulators that never finish booting, or deploy timeouts instead, and size the VM config and emulator count to fit the node. There is no limit on emulators per job, so to control usage, set `ORKA_EMULATOR_CONFIGS` on the container and protect it (see [Protect the Orka credentials](#protect-the-orka-credentials)).
* **Contention.** Emulators get lower priority than VMs, so tests may be slower or flakier on busy nodes.

### Network access

The ADB relay listens on the node's network. **Any VM on the same node can reach that node's emulators**, not only the VM it was deployed for. Hosts outside the node cannot reach them, so the job gets the relay address unchanged, without the IP mappings from the [advanced settings](template-settings.md).

## Advanced configuration

For more information about the advanced settings you can use, see [here](template-settings.md).

## Using the Buildkite agent

Once the setup of the Buildkite agent is finished, you can run your CI/CD pipelines in Orka.

## Connectivity

### Ephemeral agent <-> Buildkite server

The communication between an ephemeral Buildkite agent and the Buildkite server is instantiated from the agent.  

This means your Orka environment must have visibility to the Buildkite server.

Visibility from the Buildkite server to the Orka environment is not required. 

### Proxy agent <-> Orka environment

The Orka environment is behind a firewall.  

This means your proxy agent must have visibility to the Orka environment. You can use any VPN client to connect to the Orka environment. For more information, see your Orka [IP Plan][ip-plan].

## Advanced: Additional Buildkite environment variables

The proxy agent passes these settings of its own to the agent on the VM, which runs the job:

* `BUILDKITE_AGENT_ACCESS_TOKEN`
* `BUILDKITE_AGENT_ENDPOINT`
* `BUILDKITE_AGENT_DEBUG`
* `BUILDKITE_BUILD_PATH`
* `BUILDKITE_HOOKS_PATH`
* `BUILDKITE_PLUGINS_PATH`
* `BUILDKITE_PLUGINS_ENABLED`
* `BUILDKITE_PLUGIN_VALIDATION`
* `BUILDKITE_LOCAL_HOOKS_ENABLED`
* `BUILDKITE_SSH_KEYSCAN`
* `BUILDKITE_COMMAND_EVAL`
* `BUILDKITE_ALLOWED_REPOSITORIES`
* `BUILDKITE_ALLOWED_PLUGINS`
* `BUILDKITE_REDACTED_VARS`

To give the VM's agent a different value, set the same name with a `_SUBAGENT` suffix on the proxy agent. For example: `BUILDKITE_BUILD_PATH_SUBAGENT` replaces `BUILDKITE_BUILD_PATH` on the VM. A setting the proxy agent leaves unset is not passed, and the VM's agent uses its default. A job's step environment cannot change these settings, and it cannot set a `_SUBAGENT` variable.

For more information about Buildkite environment variables, see [here][env-variables].

[orka]: https://docs.macstadium.com/orka/orka-overview/orka-overview
[agent]: https://buildkite.com/docs/agent/v3
[cli]: https://docs.macstadium.com/orka/quick-start-guides/orka-cli-quick-start
[api]: https://documenter.getpostman.com/view/6574930/S1ETRGzt?version=latest
[quick-start]: https://docs.macstadium.com/orka/quick-start-guides/orka-cli-quick-start
[pipeline]: https://buildkite.com/docs/pipelines
[env-variables]: https://buildkite.com/docs/pipelines/environment-variables
[ip-plan]: https://docs.macstadium.com/macstadium/macstadium-overview/ip-plan
[bootstrap]: https://buildkite.com/docs/agent/v3/cli-bootstrap
[homebrew]: https://brew.sh/
[agent-token]: https://buildkite.com/docs/agent/v3/tokens
[docker]: https://www.docker.com/
