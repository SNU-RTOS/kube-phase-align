# Containerized RT Task Release Variability: 3-Condition Experiment Design

## 1. Objective

This experiment separates three operational paths that must not be pooled into
one distribution:

1. `k3s-runtime-clean-restart-warm`
   - OS and hardware remain running; only K3s is stopped and restarted
   - before every start, `k3s-killall.sh` removes the old K3s process,
     K3s-owned containerd shims, pod/plugin mounts, CNI namespaces/interfaces,
     CNI state, and K3s/CNI/flannel iptables rules
   - desired Deployment already stored in K3s
   - warm target image
   - primary interval: K3s process start to first release
2. `live-deploy-warm`
   - K3s, API server, and node already Ready
   - desired state absent before each trial
   - complete target image content and unpacked snapshot present
   - primary interval: Deployment API request start to first release
3. `live-deploy-cold`
   - K3s, API server, and node already Ready
   - desired state absent before each trial
   - target image reference, manifest, config, layer, and snapshot all absent
   - image pulled from the same-board loopback registry
   - primary interval: Deployment API request start to first release

Each condition targets 30 valid trials. Invalid attempts are retained and are
not silently replaced in the raw record set.

The existing five-boot pilot remains unchanged under `results/` and is treated
as a separate system-level case study. The new matrix is stored under
`results/matrix/`.

## 2. Interpretation Boundaries

`CLOCK_MONOTONIC` is an absolute timestamp only within one Linux boot. All
experiment-1 repetitions deliberately remain in that same boot and use:

```text
first_release_ns - k3s_start_ns
```

It deliberately excludes firmware, bootloader, kernel startup, driver startup,
systemd ordering, network-online delay, and all other work before the K3s
process starts.

Experiments 2 and 3 use:

```text
first_release_ns - submit_before_ns
```

where `submit_before_ns` is sampled immediately before the local controller
sends the Deployment create request to the Kubernetes API.

These intervals answer different questions:

- Experiment 1: reconciliation of already-declared desired state after a
  runtime-clean K3s-only restart
- Experiment 2: live deployment when the image is fully warm
- Experiment 3: live deployment when the target image is fully absent

No direct claim about end-to-end boot-to-release latency is made from the
primary metrics.

Experiment 1 is not a physical reboot surrogate. Kernel, drivers, hardware,
system services, network management, and Linux page cache stay warm. It
isolates the conditional interval requested here: K3s process start through
container recreation and first release. The separate five-reboot pilot remains
the only system-level boot case study.

## 3. Physical Hardware and Cluster

- physical topology: one board, one physical K3s node, hostname `ava`
- Kubernetes topology: single control-plane/master/worker node
- architecture: AArch64 (`arm64`)
- CPU: 64 ARM Neoverse-N1 cores, one hardware thread per core
- online CPUs: 0-63
- socket/NUMA: one socket, one NUMA node
- cache:
  - L1d 4 MiB total across 64 cores
  - L1i 4 MiB total across 64 cores
  - L2 64 MiB total across 64 cores
  - shared L3 32 MiB
- RAM: 65,417,944 KiB (approximately 62.4 GiB), no swap
- storage: WD Blue SN5100 500GB NVMe
- OS/root kernel: Linux 5.15.23 Ampere LTS build
- K3s/Kubernetes: v1.33.6+k3s1, arm64
- containerd: v1.7.28
- CNI: flannel `host-gw`
- target core: CPU 63

The kernel command line has no `isolcpus` option. CPU 63 is the probe's sole
allowed CPU but is not exclusive: IRQs, kernel threads, and unrelated
BestEffort Kubernetes processes may still execute there. This is a documented
limitation rather than a hidden assumption.

Project task Deployments are absent. `nri-phase-hook` and `phase-daemon` are
snapshotted, temporarily removed during measurement, and restored afterward.
Core pinning does not use NRI in this experiment.

## 4. Probe Image

The exact image used by all three conditions is:

```text
127.0.0.1:5000/boot-release-probe:v2
manifest: sha256:bb7f20b45856c0e051c5a7db767cec0e1a98b728a7fd10595a03233803f8ee76
config:   sha256:401fdc8e4d0d801f1b05fbce8b6d4b10ee8043c253764ec4410c4e7aec380456
layer:    sha256:836865d3c46f5ba45021806bf4ae92a0f11d01580451ed127a5782bdaaf38d8f
diff ID:  sha256:365158ebf673e8c7e97b0990e15d6a8d4cda8d381180e4e10c4a884e6d1a7a11
```

- target architecture: arm64
- base image: `scratch`
- root filesystem layers: one
- executable: one statically linked musl C binary
- Docker image uncompressed size: 66,944 bytes
- registry content: 36,810 bytes total
  - manifest: 526 bytes
  - config: 1,573 bytes
  - compressed layer: 34,711 bytes
- dynamic libraries: none
- shell, package manager, interpreter, and application framework: none

The one-layer scratch construction prevents sharing a base layer with K3s or
project images. A cold trial can therefore remove every target object without
deleting unrelated containerd content.

## 5. Registry and Image Conditions

The registry is Docker Distribution v2 exposed only on:

```text
127.0.0.1:5000
```

It runs on the same physical board. Experiment 3 therefore measures a
containerd image-cache miss, registry protocol, loopback TCP transfer, content
write, decompression, snapshot unpack, and container creation. It does **not**
measure an external Ethernet, WAN, DNS, or public-registry path. Linux page
cache is intentionally not dropped because that is a host-wide intervention
that would alter K3s and unrelated system state.

Warm precondition (all must be true):

- image reference present
- manifest digest present
- config digest present
- compressed layer digest present
- unpacked snapshot/diff ID present
- `imagePullPolicy: Never`

Cold precondition (all must be false):

- image reference absent
- manifest digest absent
- config digest absent
- compressed layer digest absent
- unpacked snapshot/diff ID absent
- `imagePullPolicy: Always`

`crictl rmi` has been pre-validated on this exact one-layer image: it removes
the reference, all three content objects, and the snapshot while leaving all
other K3s images untouched. Every trial rechecks the five conditions and fails
closed on a mismatch.

## 6. Kubernetes Workload

The experiment uses one Deployment with one replica and one container.

- namespace: `release-variability`
- node selection: explicit `nodeName: ava`
- strategy: `Recreate`
- QoS: BestEffort; no CPU/memory requests or limits
- host PID namespace: enabled
- security: privileged root container
- additional declared capabilities:
  - `IPC_LOCK`
  - `SYS_ADMIN`
  - `SYS_NICE`
  - `SYS_RESOURCE`
- init containers: none
- sidecars: none
- readiness/liveness/startup probes: none
- Services, Ingress, ConfigMap, Secret: none
- PVC and StorageClass use: none
- termination grace period: one second

Three read/write mappings are used:

1. result `hostPath`
   - host: condition-specific directory under `results/matrix/`
   - container: `/results`
   - writes occur only after the RT measurement
2. CPU cgroup v1 `hostPath`
   - host: `/sys/fs/cgroup/cpu,cpuacct`
   - container: `/host-cgroup`
3. kernel scheduler sysctl `hostPath`
   - host: `/proc/sys/kernel`
   - container: `/host-proc-sys-kernel`

No application data volume is mounted.

For live experiments, a unique Deployment and Pod are created per attempt and
fully deleted before the next attempt. The namespace is kept to exclude
namespace creation latency from application deployment latency.

For the K3s-restart experiment, the same Deployment desired state remains in
the K3s datastore while K3s is down. A unique run ID is first persisted in the
Pod template. That setup rollout is not counted; its record is deleted, then
the old probe process and all K3s-owned shims are verified absent. After K3s
starts, the Deployment UID and template are checked unchanged and the Pod and
container are recreated by reconciliation.

## 7. RT Task and Pre-Release Ready Logic

The binary performs no application payload and no busy-loop workload. Its only
purpose is to establish a minimal real-time execution environment and record a
periodic release.

Before the first release it performs, in order:

1. launcher entry timestamp
2. host RT bandwidth/cgroup preparation
3. move launcher PID into shared `rtacc-tasks` cgroup
4. `sched_setaffinity()` to CPU 63
5. pre-`execve` marker
6. `execve()` into the same static binary's probe mode
7. probe `main` entry timestamp
8. `mlockall(MCL_CURRENT | MCL_FUTURE)`
9. touch one byte per page of a fixed 64 KiB stack buffer
10. validate the inherited one-CPU affinity
11. read `CLOCK_MONOTONIC` resolution
12. set `SCHED_FIFO`, priority 99
13. enter the first periodic loop iteration
14. immediately execute `clock_gettime(CLOCK_MONOTONIC)`

The timestamp in step 14 is `first_release_ns`. There is deliberately no
operation between entry into the loop body and this call. The next target is:

```text
next_target_ns = first_release_ns + 500,000,000
```

The task then uses `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, ...)`.
Second-wakeup lateness validates the periodic mechanism.

After the second wake, the task validates CPU, policy, and priority, downgrades
itself to `SCHED_OTHER`, atomically persists the record, and blocks in
`pause()`. It does not exit and trigger a Deployment restart.

The task has:

- no heap allocation on the release path
- no network operation
- no stdout/stderr output
- no filesystem access before measurement completion
- no dynamic loader
- no heavy library
- no workload cycles after release

It is intentionally not representative of a heavy production application. The
result isolates orchestration and minimal RT preparation rather than inference,
sensor I/O, IPC, model loading, or domain logic.

The target's musl 1.2.5 scheduler wrappers returned `ENOSYS` even for an
unconfined privileged OCI process. The final static probe therefore invokes the
three available arm64 Linux scheduler syscalls directly through `syscall(2)`.
Each errno is recorded and must be zero. This avoids adding glibc and a dynamic
loader while preserving the same kernel operation used by the previously
validated dynamic probe.

## 8. Cgroup and Core Pinning

Kubelet CPU Manager policy is `none`, so Kubernetes resource requests alone do
not provide exclusive pinning. NRI core binding is excluded.

The PID 1 launcher:

1. sets host/kernel, root CPU cgroup, kubepods, and BestEffort RT runtime to
   `-1`
2. creates or reuses the BestEffort child cgroup `rtacc-tasks`
3. sets that child RT runtime to `-1`
4. writes its PID to `rtacc-tasks/cgroup.procs`
5. applies an affinity mask containing only CPU 63
6. `execve()`s the probe, preserving affinity and cgroup membership

The shared cgroup name follows the existing project mechanism and avoids an
invalid cgroup-v1 configuration with multiple unlimited sibling RT cgroups.
No other project RT task is deployed during measurement.

This modifies RT bandwidth controls at host scope. The probe sleeps rather than
spins, is FIFO only for approximately 500 ms, and is downgraded before disk I/O.
The project already uses unlimited RT bandwidth (`-1`) in its RT setup path.
Cleanup therefore preserves that project-consistent host/parent setting and
removes only the experiment-created `rtacc-tasks` child after it is empty.

## 9. Timestamp Points and Precision

### Direct monotonic timestamps

Recorded in the probe:

- launcher entry
- cgroup ready
- affinity ready
- pre-exec marker
- probe main entry
- memory lock/prefault ready
- FIFO ready
- first release
- next absolute target
- second wakeup

Recorded by the controller:

- controller entry
- API/node precheck bracket
- Deployment request immediately before send
- Deployment response immediately after receive
- K3s process start from systemd `ExecMainStartTimestampMonotonic`
  (with `/proc/<pid>/stat` only as fallback)
- K3s systemd active-enter timestamp
- first observed API Ready and node Ready for K3s-restart trials

### Realtime-derived auxiliary timestamps

- Deployment object creation
- PodScheduled condition transition
- Kubernetes `Pulling` and `Pulled` Events
- CRI container creation
- CRI container start

CRI and Kubernetes timestamps are converted to monotonic using the probe's
adjacent `MONOTONIC -> REALTIME -> MONOTONIC` samples. The bracket span is
stored. Kubernetes Event timestamps can be coarse and are auxiliary only.

No eBPF, audit-policy change, containerd patch, kubelet patch, or synchronous
logging is added. Those would improve some internal visibility but would also
change the measured system or add unjustified observer load.

The K3s-restart controller and its polling children are constrained to CPU 0,
nice 19, and idle I/O class; this is a fail-closed runtime precondition recorded
per trial. The RT probe runs only on CPU 63. The result file is polled from host
storage. API/node readiness polling is observational and runs on CPU 0; it is
not used to define the primary K3s-start timestamp or first-release timestamp.

## 10. Validity and Failure Policy

A valid record requires:

- schema version 2
- matching experiment and run IDs
- exact image/digest condition
- target and observed CPU 63
- affinity count one
- cgroup setup success
- launcher affinity success
- `mlockall` success
- `SCHED_FIFO` policy and priority 99
- exactly 500 ms target arithmetic
- no early second wake
- CRI container ID and timestamps available
- atomic raw and metadata persistence

Precondition failure aborts the experiment. Invalid attempts are retained with
their reason. No value is deleted because it is slow or inconvenient.

## 11. Memo Review and Incorporation

The user's Memo correctly identifies that release latency depends on much more
than Kubernetes:

- board CPU and storage performance
- firmware/kernel/driver state
- physical and logical cluster topology
- image architecture, size, layers, and libraries
- registry placement and network path
- image-cache and snapshot state
- task startup, memory, runtime-linker, and application logic
- Kubernetes object type, probes, resources, volumes, CNI, and scheduler state
- cgroup hierarchy, RT bandwidth, scheduler policy, and core affinity
- unrelated host and cluster interference

This design therefore fixes and reports each of those factors rather than
presenting “Kubernetes latency” as a context-free constant.

The Memo statement that a lower-performance board may show greater variability
is a reasonable hypothesis, especially when CPU, storage, decompression, and
control-plane contention are slower. It is not testable from this one-board
experiment and must not be presented as an observed conclusion.

The Memo also states that `boot -> K3s start` has large variability. The
existing five-boot pilot supports a **large absolute delay**, approximately
130.23-130.47 seconds, caused by a 120-second networkd wait-online timeout. It
does not yet support large variability: the observed range is 0.24 seconds and
CV is approximately 0.068%. The approximately 4.01-second range in
boot-to-first-release was dominated by K3s-to-container-create variation,
including one 9.768-second result versus 5.756-5.932 seconds in the other four.

Accordingly:

- the 5-run boot-level data are preserved as a system case study
- pre-K3s time is excluded from the three primary metrics
- the report will not infer a population distribution from five samples
- the 30-trial groups focus on K3s reconciliation and deployment paths

The Memo's requested minimal workload is implemented as a 66,944-byte scratch
arm64 image containing only the static probe. Kubernetes uses one basic
Deployment, one replica, no PVC, no Service, no probes, and a single physical
node. Experiment 3 uses the same board's loopback registry specifically to
exclude external-network variability. CPU 63 pinning is performed directly
with `sched_setaffinity`, and RT execution uses `SCHED_FIFO(99)` plus the
documented cgroup-v1 setup.

## 12. Execution and Cleanup

Execution order:

1. snapshot cluster and host state
2. build/push/describe exact image
3. validate clock overhead, image removal, and scratch-image execution
4. temporarily remove NRI/phase DaemonSets
5. run non-counted validation attempts
6. collect 30 valid live warm-image trials
7. configure loopback registry for K3s and collect 30 valid live cold-image trials
8. collect 30 valid runtime-clean K3s-only restart trials with persisted desired state
9. validate raw/meta/CSV counts and statistics
10. write result report
11. delete experiment namespace/controller/registry configuration and content
12. restore NRI/phase DaemonSets and verify Ready state
13. capture a post-experiment snapshot

The existing project source changes and data are not reset or overwritten.
