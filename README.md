# Unreal Engine server forking on Edgegap

![Unreal Engine Server Forking](docs/images/card.jpg)

Several Unreal Engine dedicated servers in one Edgegap deployment, forked from one parent process with Unreal's `-WaitAndFork`, sharing memory through Linux copy-on-write. Everything below was run on UE 5.8.4: locally in Docker with no privileges, then on Edgegap, with a client connected to each forked server.

| Files | What they are |
|---|---|
| `ForkProof/` | The smallest Unreal project that forks: a C++ module of about 60 lines, a Server target, two ini files. No content. |
| `build-server.sh` | Builds, cooks and packages the Linux server inside Epic's development container image. |
| `Dockerfile` | `ubuntu:22.04`, non-root user, `tini` as PID 1, the packaged server, the scripts below. |
| `launch.sh` | Starts the parent, waits until it is ready, forks the children, then prints a status and memory line every minute. |
| `fork-signal.c` | 30-line helper that sends the fork signal with a value (`sigqueue`). |
| `mem-report.sh` | Rss and Pss of every server process, from `/proc/<pid>/smaps_rollup`. |
| `scripts/edgegap-setup.sh`, `.ps1` | Pushes the image and creates the Edgegap app and version through the Edgegap API. |

## What server forking is and why it saves memory

A dedicated server spends most of its startup memory on things every match needs: engine modules, config, class default objects and loaded assets. With forking, one parent process does that work once and then calls `fork()` once per match. Linux gives each child the parent's memory pages, shared and read-only, and copies a page only when a child writes to it (copy-on-write). Pages nobody writes to stay in RAM once for all matches.

`Rss` counts every page a process maps, shared or not, so it overstates the cost of forked processes. `Pss` (proportional set size) divides each shared page between the processes that map it, so the Pss of all processes added together is what the group really costs. The tables below use Pss.

## Requirements

- Unreal Engine **5.8.4** for the server build. This guide uses Epic's development container image `ghcr.io/epicgames/unreal-engine:dev-slim-5.8.4`, which needs a GitHub account linked to an Epic Games account (see Epic's documentation on Unreal Engine container images), and `docker login ghcr.io` with that GitHub account. The other route is building the engine from source; a Launcher install cannot build Server targets.
- A Linux Docker host for the build (WSL 2 works) with about 90 GB free: the image is 82.5 GB unpacked.
- Docker to build and push the image, `linux/amd64`.
- An Edgegap account and an [API token](https://app.edgegap.com/user-settings?tab=tokens). `scripts/edgegap-setup.sh` (bash, needs `curl` and `jq`) or `scripts/edgegap-setup.ps1` (PowerShell) does the Edgegap setup through the API.
- Optional, for a client test: the same engine version with the Windows editor (the Launcher install is enough for a client).

## What the engine does: source check (UE 5.8.4)

Read in the 5.8.4 release (`Engine/Build/Build.version`: 5.8.4).

| Topic | Finding | Source |
|---|---|---|
| Fork loop | `FUnixPlatformProcess::WaitAndFork()` blocks, waits for signals and calls `fork()` once per signal. The parent only returns when an exit is requested. The child returns `EWaitAndForkResult::Child` and carries on. | `Engine/Source/Runtime/Core/Private/Unix/UnixPlatformProcess.cpp` (comment block above the function, and the function), `Linux/LinuxPlatformProcess.cpp` |
| Who calls it | **Nothing in the stock engine.** `-WaitAndFork` only makes `FForkProcessHelper::IsForkRequested()` true; the only caller of `WaitAndFork()` in the source tree is the `TestPAL` program. The game must call it. | `Core/Private/Misc/Fork.cpp`; search of `Engine/Source` and `Engine/Plugins` |
| Threading | `WaitAndFork()` returns `Error` at once when `FPlatformProcess::SupportsMultithreading()` is true, so the server needs **`-nothreading`**. `-PostForkThreading` (or `DEFAULT_FORK_PROCESS_MULTITHREAD`) lets children start "forkable" threads after the fork; `-DisablePostForkThreading` turns that off. | `UnixPlatformProcess.cpp`, `GenericPlatform/GenericPlatformProcess.cpp` (`SupportsMultithreading`), `Misc/Fork.cpp` (`SupportsMultithreadingPostFork`) |
| Signal | `WAIT_AND_FORK_QUEUE_SIGNAL` = `SIGRTMIN+1` (35 on Linux; the log prints `awaiting signal 35`). | `UnixPlatformProcess.cpp` |
| Signal value | The integer sent with the signal (`si_value.sival_int`) is used: low 16 bits = child **index**, high 16 bits = **cookie**. The child is renamed `DS-<cookie>-<index>` (`prctl(PR_SET_NAME)`). `kill` sends no value; use `sigqueue`. | `UnixPlatformProcess.cpp` |
| Per-child arguments | `-WaitAndForkCmdLinePath=<dir>`: the child reads the file `<dir>/<index>` and **replaces its whole command line** with it (`FCommandLine::Set`), then reopens its log, so `-abslog=` in that file gives each child its own log file. | `UnixPlatformProcess.cpp` |
| Other flags | `-NumForks=N` forks N children at start without signals and re-forks any that exit. `-WaitAndForkRequireResponse` holds each child until it gets `SIGRTMIN+2` (`-WaitAndForkResponseTimeout=<s>`). CVar `server.WaitAndForkDelay` (default 0.125 s) spaces out forks. | `UnixPlatformProcess.cpp` |
| Port | `-port=` is read once, in `UEngine::Init`, into `FURL::UrlConfig.DefaultPort`. A child that only gets a new command line still has the parent's port; calling `FURL::StaticInit()` reads it again. | `Engine/Private/URL.cpp`, `Core/Private/Misc/CoreMisc.cpp` (`FUrlConfig::Init`), `Engine/Private/UnrealEngine.cpp` |
| HTTP | `FHttpManager::OnBeforeFork()` / `OnAfterFork()` exist but nothing in the engine calls them. Without them every child asserts `bIsManagerThread` (`EventLoopTimer.h`) on its first tick: the HTTP event loop still holds the parent's thread id. | `Online/HTTP/Public/HttpManager.h`, `Online/HTTP/Private/Curl/CurlHttpManager.cpp` |
| Hooks | `FCoreDelegates::OnParentBeginFork`, `OnParentPreFork`, `OnPostFork(EForkProcessRole)`; `FForkProcessHelper::GetForkedChildProcessIndex()`. | `UnixPlatformProcess.cpp`, `Core/Public/Misc/Fork.h` |

## The minimal server

`ForkProof/` is a C++ Blank project with three targets (`ForkProof`, `ForkProofEditor`, `ForkProofServer` with `Type = TargetType.Server`). The server map is the engine's built-in empty map `/Engine/Maps/Entry` (`ServerDefaultMap` in `DefaultEngine.ini`, `MapsToCook` in `DefaultGame.ini`), so the project has no binary assets. Use your own map in a real game.

The only code is the game module, `Source/ForkProof/ForkProof.cpp`. When the command line has `-WaitAndFork`, it subscribes to `FCoreDelegates::GetOnPostEngineInit()`, which fires after `GEngine->Init()` and before `GEngine->Start()` loads the map and opens the game port. There it:

1. calls `FHttpModule::Get().GetHttpManager().OnBeforeFork()`;
2. calls `FPlatformProcess::WaitAndFork()`;
3. in each child: `OnAfterFork()` on the HTTP manager, then `FURL::StaticInit()` to pick up the child's `-port=`; the engine then carries on, loads the map and listens on that port;
4. in the parent, when `WaitAndFork()` returns (exit requested): exits.

Forking at that point shares everything the engine loaded during init, and no socket exists yet, so each child opens its own port. To also share map assets, load the map package in the parent before forking.

### Build

On the Linux Docker host, logged in to `ghcr.io` with the GitHub account linked to Epic:

```bash
./build-server.sh            # -> ./Packaged/LinuxServer (server binary: ForkProof/Binaries/Linux/ForkProofServer)
```

It copies the project into a Docker volume and runs, inside `dev-slim-5.8.4`:

```bash
RunUAT.sh BuildCookRun -project=/work/ForkProof/ForkProof.uproject -platform=Linux \
  -server -noclient -serverplatform=Linux -serverconfig=Development \
  -build -cook -stage -pak -archive -archivedirectory=/work/Packaged -nop4 -utf8output -unattended -UbtArgs=-NoUBA
```

Build, cook and package took 2 min 42 s on a 20-core machine, image already pulled. Development keeps the logs readable. The output is 938 MB, mostly `ForkProofServer.debug`, which `.dockerignore` leaves out of the image.

## Container image

`Dockerfile`:

- stage 1 compiles `fork-signal.c` with `gcc`;
- stage 2 (`ubuntu:22.04`) installs `tini`, `procps` (`pgrep`) and `iproute2` (`ss`), creates user `ue` (uid 1000), copies the helper, the scripts and `Packaged/LinuxServer`, switches to `USER ue`;
- `ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/launch.sh"]`: `tini` is PID 1, reaps orphans and, with `-g`, forwards `SIGTERM` to the whole process group.

```bash
docker build --platform linux/amd64 -t forkproof:local .
```

Compressed size: 341 MB.

### launch.sh

Environment variables: `NUM_CHILDREN` (default 3), `BASE_PORT` (7777), `MODE` (`fork` or `separate`), `STATUS_EVERY` (seconds, default 60), `LOG_FILTER` (regex of server log lines copied to stdout; `.` copies all), `MAP`.

`MODE=fork`:

1. Writes `/tmp/forkproof/cmdline/1..N`, one file per child, e.g. `/Engine/Maps/Entry -port=7778 -log -abslog=/tmp/forkproof/logs/child2.log -nothreading -unattended -NoCrashReports`. The file replaces the child's whole command line, so it repeats the map and the flags.
2. Starts `ForkProofServer ForkProof /Engine/Maps/Entry -WaitAndFork -WaitAndForkCmdLinePath=/tmp/forkproof/cmdline -log -abslog=.../parent.log -nothreading -unattended -NoCrashReports`.
3. Waits for `WaitAndFork awaiting signal` in the parent log.
4. Runs `fork-signal <parent-pid> <i>` for i = 1..N: `SIGRTMIN+1` with value i, so child i reads file `i` and gets port `7776+i`.
5. Copies the server logs to stdout with a `[parent]`, `[childN]` prefix. A child's log file starts with a replay of the parent's startup log; `launch.sh` skips that and copies from `WaitAndFork child process ... has started` onward.
6. Every `STATUS_EVERY` seconds: one line per child (pid, UDP port, `listening` when `ss` shows the port open), the parent's state and the memory table. It exits when no child is left. On `SIGTERM` it sends `SIGTERM` to the parent and children and waits for them.

`MODE=separate` starts N independent servers with the same flags and no `-WaitAndFork`: the comparison run.

## Local test

```bash
docker run -d --name fp --cap-drop ALL --security-opt no-new-privileges --user 1000:1000 forkproof:local
docker logs -f fp
docker exec fp ss -ulnp
docker exec fp mem-report.sh
```

Inside the container, `/proc/1/status` shows `CapPrm`, `CapEff` and `CapBnd` all `0000000000000000` and `NoNewPrivs: 1`; `id` is `uid=1000(ue)`. Nothing here needs a privilege.

Log (trimmed):

```
[launch] parent is waiting for fork signals
[launch] sent SIGRTMIN+1 value 1 (port 7777)
[parent] LogFork:    *** WaitAndFork awaiting signal 35 to process pid 14 create child processes... ***
[parent] LogFork: [Parent] WaitAndFork Successfully processed request 0000-0001, made a child with pid 41! Total number of children: 1.
[child1] LogFork: [Child] WaitAndFork child process 0000-0001 has started with pid 41.
[child1] LogForkProof: Display: ForkProof: child 1 pid 41 will listen on port 7777
[child1] LogNet: Name:GameNetDriver Def:GameNetDriver IpNetDriver_2147482432 IpNetDriver listening on port 7777
[child1] LogLoad: Took 0.025739 seconds to LoadMap(/Engine/Maps/Entry)
... same for child2 (7778) and child3 (7779)
```

```
$ docker exec fp ss -ulnp
UNCONN 0 0 0.0.0.0:7777 0.0.0.0:* users:(("DS-0000-0001",pid=41,fd=10))
UNCONN 0 0 0.0.0.0:7778 0.0.0.0:* users:(("DS-0000-0002",pid=42,fd=10))
UNCONN 0 0 0.0.0.0:7779 0.0.0.0:* users:(("DS-0000-0003",pid=43,fd=10))
```

Run the comparison with `-e MODE=separate`, and more servers with `-e NUM_CHILDREN=6`.

Process behaviour seen locally:

- `docker stop` returns in under 1 s; parent and children exit on `SIGTERM`.
- `kill -9` of one child: the other children and the parent keep running. The child is not restarted (the engine only re-forks with `-NumForks`).
- `kill -9` of the parent: the children keep running and keep their ports; they are re-parented to `tini`. No new child can be forked after that.

## Edgegap deployment

### Set up with the API

One run of the setup script pushes the image and registers it, with no dashboard step:

```bash
export EDGEGAP_API_TOKEN="token <your API token>"
./scripts/edgegap-setup.sh --image forkproof:local
```

```powershell
$env:EDGEGAP_API_TOKEN = "token <your API token>"
./scripts/edgegap-setup.ps1 -Image forkproof:local
```

It:

1. creates your Container Registry if needed (`POST /v3/container-registry`), gets short-lived push credentials (`POST /v3/container-registry/short-lived-credentials`), runs `docker login --password-stdin`, pushes `unreal-server-forking:<UTC YYYYMMDD-HHMM>` and deletes the credentials right after the push;
2. creates the application `unreal-server-forking` and a version named after the tag:
   - image `registry.edgegap.com` / `<project>/unreal-server-forking` / `<tag>`, on the Edgegap registry;
   - ports **7777, 7778, 7779, all UDP** (named `server1`..`server3`), one per child;
   - 1 vCPU, memory sized for all children together (1024 MB is enough for this map; `--memory 2048` reproduces the test below);
   - restart policy `never`, a 30-minute max duration, env `STATUS_EVERY=60`.

Run it again with the same `--tag` to push a rebuilt image to the same version. Options: `--tag`, `--app`, `--memory` (`-Tag`, `-App`, `-Memory` in PowerShell).

<details>
<summary>The same calls with curl</summary>

```bash
API=https://api.edgegap.com; AUTH="authorization: $EDGEGAP_API_TOKEN"; TAG=$(date -u +%Y%m%d-%H%M)

# Registry (no body) and short-lived push credentials (fields: id, username, secret).
curl -s -X POST $API/v3/container-registry -H "$AUTH"                     # returns your registry project
curl -s -X POST $API/v3/container-registry/short-lived-credentials -H "$AUTH" \
  -H 'content-type: application/json' -d '{"label":"unreal-server-forking"}'
printf '%s' "<secret>" | docker login registry.edgegap.com --username "<username>" --password-stdin
docker tag forkproof:local registry.edgegap.com/<project>/unreal-server-forking:$TAG
docker push registry.edgegap.com/<project>/unreal-server-forking:$TAG
curl -s -X DELETE $API/v3/container-registry/short-lived-credentials/<id> -H "$AUTH"

# App and version.
curl -s -X POST $API/v1/app -H "$AUTH" -H 'content-type: application/json' -d '{"name":"unreal-server-forking","is_active":true}'
curl -s -X POST $API/v1/app/unreal-server-forking/version -H "$AUTH" -H 'content-type: application/json' -d '{
  "name":"'$TAG'","is_active":true,"docker_repository":"registry.edgegap.com","registry_profile":"Edgegap",
  "docker_image":"<project>/unreal-server-forking","docker_tag":"'$TAG'","req_cpu":1024,"req_memory":1024,
  "max_duration":30,"restart_policy":"never",
  "ports":[{"port":7777,"protocol":"UDP","to_check":true,"name":"server1"},
           {"port":7778,"protocol":"UDP","to_check":true,"name":"server2"},
           {"port":7779,"protocol":"UDP","to_check":true,"name":"server3"}],
  "envs":[{"key":"STATUS_EVERY","value":"60","is_hidden":false}]}'

# Deploy near an IP, read its ports, stop it.
curl -s -X POST $API/v1/deploy -H "$AUTH" -H 'content-type: application/json' \
  -d '{"app_name":"unreal-server-forking","version_name":"'$TAG'","ip_list":["<your public IP>"]}'   # returns request_id
curl -s $API/v1/status/<request_id> -H "$AUTH"            # current_status, public_ip, ports.server1..3.external
curl -s $API/v1/deployment/<request_id>/container-logs -H "$AUTH"
curl -s -X DELETE $API/v1/stop/<request_id> -H "$AUTH"
```

</details>

You can also create the app and version in the [dashboard](https://app.edgegap.com) with the values above.

### Deploy and connect

1. Deploy the version in one location (`POST /v1/deploy` above, or the Edgegap MCP tools) and wait for it to be ready. Each internal port gets its own external port, e.g.:

   | Internal | External |
   |---|---|
   | 7777/udp | 31867 |
   | 7778/udp | 31605 |
   | 7779/udp | 31833 |

2. Client test: three Windows clients (same project, UE 5.8 editor in `-game -nullrhi` mode), one per external port:

   ```
   UnrealEditor.exe ForkProof.uproject <public-ip>:31867 -game -nullrhi -nosound -log
   ```

   Each client logged `Welcomed by server (Level: /Engine/Maps/Entry, Game: /Script/Engine.GameModeBase)`, and the deployment log showed a `Login request` in `[child1]`, `[child2]` and `[child3]`.
3. The comparison runs used the same version with env `MODE=separate` (3 servers, no forking) and `MODE=separate NUM_CHILDREN=1` (one server alone).
4. Stop every deployment when done.

### Differences from local Docker

- **Signals, PID limits, privileges:** none. The same image ran unchanged: `sigqueue`, `fork()` and `prctl` all worked with Edgegap's default container settings.
- **Logs:** the deployment log view stopped after its first ~50 KB. With full Unreal logs from four processes, the status lines never appeared. `launch.sh` therefore copies only fork, net, load and error lines by default (`LOG_FILTER`) and skips each child's replay of the parent log.
- **Memory metric:** the deployment memory metric is a **percentage of the version's memory**. The same fork run read 14.85 with 1024 MB and 7.36 with 2048 MB. Multiply by the allocation to get MB.
- The metric (container memory) is lower than the summed Pss: it does not count the shared executable pages the same way. Use the Pss sum or the metric, not a mix.

## Results

### Edgegap (Toronto, 1 vCPU, 2048 MB, idle empty map)

| 3 servers | Pss sum in container | Edgegap memory metric |
|---|---|---|
| Forked (parent + 3 children) | **314 MiB** (parent 147, each child 56) | 7.36 % = **151 MiB** |
| 3 separate processes, one container | 441 MiB (147 each) | 13.4 % = **275 MiB** |
| 3 separate deployments (1 server alone, × 3) | 3 × 152 = 456 MiB ¹ | 3 × 4.52 % = 3 × 93 = **278 MiB** |

The Edgegap metric is the fairest comparison: **3 matches forked in one deployment use 151 MiB; 3 one-match deployments use about 278 MiB, 1.8 times as much.** The metric stayed flat (7.37 %) with a client connected to each child. CPU was 9–11 % of 1 vCPU forked and about 3.5 % per idle single server.

¹ A server alone has no sibling in its container, yet its Pss is below its Rss (265 MiB): Pss also splits read-only file pages with other containers on the same host that use the same image layers. Inside one container, compare Pss sums; across deployments, compare the metric.

### Local Docker (WSL 2, idle empty map)

| Servers | Forked, Pss sum | Separate, Pss sum |
|---|---|---|
| 3 | 342 MiB (parent 155, each child 62) | 484 MiB (about 161 each) |
| 6 | 423 MiB (parent 140, each child 47) | 805 MiB (about 134 each) |
| Cost of each extra server (3 → 6) | **27 MiB** | **107 MiB** |

The forked group pays once for the parent (about 150 MiB here), then a small amount per server. Separate servers pay their full private memory each time. The gap grows with every server, and with every asset the parent loads before forking.

Pss moves while the processes run (the kernel trims shared file pages): two minutes after the client test, the forked group on Edgegap read 252 MiB (parent 94, each child 53). The tables show the first reading after start-up.

## Limits and trade-offs

- **One location for all matches.** Every match in a deployment runs where that deployment runs, so placing each match close to its own players no longer applies. Use it where players share a region, or for long-running and Private Fleet setups.
- **Shared fate.** A crash in the parent before it forks means no match starts. After forking, the children are separate processes: in this test, killing the parent left the children running, but nothing could fork new ones, and the engine only restarts children it made with `-NumForks`. A bug in code every match runs crashes every match the same way. Treat the deployment as one unit: when the parent is gone, drain it and replace it.
- **Memory grows during a match.** A child's memory starts small (about 56 MiB Pss here) and grows each time it writes to a page it shares with the parent: spawned actors, garbage collection, replication state. Size the version for the children at their peak, measured with real matches.
- **`-nothreading`.** The fork only works single-threaded, so each match runs its game, network and physics on one thread unless `-PostForkThreading` is used. Fine for many dedicated servers; measure before relying on it for a heavy one.
- **Engine systems that keep threads or event loops** from before the fork must be told about it. The HTTP manager needed it here; other plugins your game uses may need the same (`OnParentPreFork`/`OnPostFork` delegates).
- **Best fit:** long-running servers and Private Fleet hosts, where memory density sets how many matches fit on a machine.

## License

MIT, see `LICENSE`. Unreal Engine itself, and Epic's container images, are covered by the Unreal Engine EULA.
