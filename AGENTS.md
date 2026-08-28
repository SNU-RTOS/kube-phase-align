# Repository agent guide

This file is the canonical instruction and architecture summary for agents
working in `kube-phase-align`. Keep it consistent with the executable code and
the root `README.md`.

## Project purpose

This repository evaluates phase alignment and end-to-end data age for periodic
real-time task chains on Kubernetes. The active stack is:

- one C++ `TaskRunner` binary configured by task YAML;
- SOURCE, MIDDLE, and SINK workloads communicating through shared memory;
- the active FIFO implementation of `IScheduler`;
- an NRI plugin that injects `libphase_hook.so`, `LD_PRELOAD`, `TASK_NAME`,
  and the tmpfs-backed phase-control directory;
- a Phase Daemon that returns a task-specific absolute `CLOCK_MONOTONIC` T0;
- phase ConfigMaps that can be selected before an experiment or changed at
  runtime to trigger asynchronous dynamic Phasing.

The Kubebuilder controller/CRD tree is retained but is not part of the active
deployment path. The legacy OCI hook is a comparison path, not the proposed
task-level path.

## Non-intrusive phase-alignment contract

Be precise when describing the design philosophy.

The system preserves workload implementations and task YAML while phase
alignment is enabled or disabled. Every RTACC workload runs inside the common
loop:

```text
TaskRunner -> IScheduler::waitNextCycle() -> workload->execute(arrival_time)
```

NRI only injects the phase library and task identity. It does not create a
periodic control flow or replace an arbitrary application's scheduler.

Therefore, "no application modification" means no modification to workloads
that already follow the RTACC `TaskRunner`/`IScheduler` contract. Never claim
that injecting the library transparently phase-aligns an arbitrary external
periodic binary.

Active scheduler behavior:

- FIFO installs `SCHED_FIFO` during scheduler initialization. The first job is
  immediate, and each later release uses absolute `clock_nanosleep()`. The hook
  aligns the first absolute sleep to T0 and release-shifts later absolute sleeps.
- The active dynamic path uses one global generation in
  `/run/rtacc-phase/control.v1`. The hook checks the mmap value at each absolute
  sleep and queries the UDS once on a mismatch, then commits
  `T0 - original_request` only after the T0 sleep succeeds.
- The 2026-08-12 Deadline prototype is retained as source only and was disabled
  on 2026-08-13. T0 followed by `sched_setattr()` introduced 54.2–144.8 us of
  measured activation delay. It is not an active paper experiment path.
- Code, entrypoint, and deployment runners must reject Deadline unless the
  explicit archival-reproduction gate `RTACC_ENABLE_EXPERIMENTAL_DEADLINE=1`
  is present. Do not add this gate to normal ConfigMaps or manifests.
- Future Deadline work must define a standard task ABI and complete placement,
  admission, and `sched_setattr()` before the first measured T0. Prefer
  absolute sleeps for application releases and DL for budget enforcement.

## Active scheduler and cgroup mode

The default remains `SCHED_TYPE=fifo`.

FIFO mode:

- uses NRI `core-id` OCI cpuset binding;
- moves benchmark processes into the shared cgroup-v1 CPU group
  `kubepods.slice/kubepods-besteffort.slice/rtacc-tasks`;
- sets the relevant RT runtime values and global `sched_rt_runtime_us` to `-1`.

The live Deadline cpuset was removed on 2026-08-13. Kubernetes and Docker use
CPUs 0-63, global `sched_rt_runtime_us` is `-1`, and normal FIFO core IDs 2-10
remain authoritative. Deadline setup scripts are retained for the historical
report only; do not run them during normal experiments.

## Core architecture invariants

Preserve these valid invariants recovered from the former `CLAUDE.md`:

- Separate functional and timing configuration. Task YAML defines identity,
  role, period, communication edges/sizes, and execution phases. Environment,
  phase ConfigMaps, and launch options define architecture and experiment
  timing.
- One generic C++ binary is configured by one task YAML and maps one task
  process to one task container. Add task variants through configuration and
  common interfaces rather than cloning binaries.
- The component boundary is `IScheduler`, `IWorkload`, `ICommunicator`, and
  `ILogger`, assembled by `TaskFactory` and orchestrated by `TaskRunner`.
- The SHM wire layout is `[TaskHeader][AccumulatedChain x N][application data]`.
  `TaskHeader` is exactly 36 bytes and each `AccumulatedChain` is exactly 16
  bytes. Both metadata sections count toward configured payload size. Preserve
  packed layout/static assertions and update producers, consumers, tests, and
  documentation together if the protocol changes.
- SHM communication uses a lock-free two-buffer publication scheme. Producers
  write the inactive buffer and release-publish its index; consumers
  acquire-load the index and read the published buffer. Do not weaken atomic
  ordering or return a pointer whose lifetime crosses an unsafe publication.
- SOURCE creates chain metadata, MIDDLE merges/preserves source metadata, and
  SINK computes E2E age from the original source timestamp. Preserve this
  provenance when changing payload or graph handling.
- Logging is asynchronous UDP in the experiment path and records individual,
  middle, and E2E observations. Do not introduce blocking logging into the RT
  job path or assert overhead/jitter bounds without current measurements.
- Keep phase control separate from application SHM. Host
  `/dev/shm/rtacc-phase` is mounted at container `/run/rtacc-phase` and
  contains `control.v1` plus `phase-daemon.sock`; application wire data
  remains under `/dev/shm/rtacc`.
- Daemon ConfigMap updates are last-known-good and whole-cache: validate the
  full phase/period set, swap under the cache write lock, unlock, and only then
  publish generation. Do not publish partial or invalid configuration.

## Phase preset invariants

- Kubernetes `phases/*.yaml` stores phase in integer microseconds.
- Native `phases/*.conf` stores phase in milliseconds and supports decimals.
- Final `optimal` values supplied on 2026-08-21 exist for all three benchmarks.
  Every benchmark exposes exactly `zero-phase` (all zero) and `optimal`; there is
  no `default` or `worst` phase preset.
- Do not rewrite historical experiment result snapshots when presets change.

## Safety on the live board

- Never reboot, restart k3s, change bootloader arguments, or migrate cgroup
  versions unless the user explicitly authorizes that exact action.
- Treat cpuset and global RT-runtime changes as live operational changes.
- Do not re-enable or apply the historical Deadline partition without explicit
  user authorization for that experiment.
- Preserve the user's existing phase ConfigMap and restore it after temporary
  benchmark tests.
- Do not assume a command caused a reboot without evidence. Inspect boot ID,
  uptime, journal/pstore availability, and executed commands.
- Preserve unrelated dirty-worktree changes. Use `apply_patch` for edits.

## Canonical commands

Build the task image:

```bash
docker build -t rtacc-validation:local -f deployment/docker/Dockerfile .
```

Build the active hook and NRI image:

```bash
make -C phase-system/hooks clean all
docker build -t rtacc-nri-validation:local \
  -f phase-system/deployment/docker/Dockerfile.nri phase-system
```

Run Kubernetes experiments:

```bash
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark waters2019 \
  --mode phase --hook-mode ld-preload --scheduler fifo

./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark waters2019 \
  --mode phase --hook-mode ld-preload --phase-preset optimal --scheduler fifo
```

Validation expected after scheduler/cgroup changes:

- production task image build;
- hook/NRI build when those sources change;
- `bash -n` or `sh -n` for edited scripts;
- `git diff --check`;
- server-side dry-run for all benchmark Deployment manifests;
- live policy, CPU, cpuset/cpu-cgroup, admission/runtime, restart count, NRI
  injection, Phase Daemon request, and release telemetry checks.

## Documentation rules

Canonical user documentation is:

- `README.md` for system overview and experiment entry points;
- `phase-system/README.md` for injection/daemon architecture;
- `docs/benchmark/README.md` for benchmark selection;
- `docs/benchmark/SCHED_DEADLINE_KO.md` for the dated disabled prototype record
  and requirements for a future redesign.

Historical boot-release experiment documents describe their own fixed
experimental conditions and must not be silently rewritten as current general
system behavior. When code changes, search all active README and benchmark docs
for stale scheduler, hook, core-map, and verifier claims.
