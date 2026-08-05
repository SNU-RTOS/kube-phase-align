# Containerized RT Task Release Variability: Final Results

## 1. Scope and completion

The final matrix contains 30 valid trials in each of three distinct conditions:

| Condition | Valid | Excluded/preflight | Primary interval |
|---|---:|---:|---|
| `k3s-runtime-clean-restart-warm` | 30/30 | 6 | K3s process start -> first release |
| `live-deploy-warm` | 30/30 | 26 | Deployment request start -> first release |
| `live-deploy-cold` | 30/30 | 0 | Deployment request start -> first release |

Condition 1 is a K3s-only restart, not a hardware reboot. All 30 valid records
have the same Linux boot ID. Before every measured K3s start, the K3s service
was stopped and the K3s process, target probe, K3s-owned containerd shims, pod
and plugin mounts, CNI namespaces/interfaces/state, and K3s/CNI/flannel iptables
rules were removed. The K3s datastore and warm image content remained. The
Deployment UID stayed unchanged across all 30 valid restarts.

Two mistakenly initiated physical-reboot attempts are preserved under
`results/matrix/reboot-existing-state-warm/` with an `EXCLUDED.md`. They are not
part of this matrix or any statistic.

The six excluded K3s-restart preflight records consist of:

- one valid probe record without complete metadata after an unhandled collector
  API-poll timeout;
- four otherwise valid records collected before the controller was constrained
  to CPU 0;
- one run-ID setup record created before the controller was intentionally
  interrupted.

The 26 excluded warm-deployment attempts consist of 25 early probe builds whose
musl scheduler wrappers returned `ENOSYS`, plus one otherwise valid record with
incomplete submit metadata. Exclusion rules were fail-closed and defined by
measurement validity, not by latency magnitude.

## 2. Primary results

All times are milliseconds. SD is sample standard deviation.

| Condition and interval | Min | P25 | Median | Mean | P75 | P95 | Max | SD | CV |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| K3s restart: start -> first release | 5981.286 | 6013.205 | 6033.449 | 6333.705 | 6069.767 | 7567.653 | 9516.284 | 773.686 | 12.215% |
| Live warm: submit -> first release | 681.832 | 699.129 | 713.213 | 711.914 | 723.605 | 742.031 | 747.500 | 17.636 | 2.477% |
| Live cold: submit -> first release | 706.610 | 750.201 | 765.880 | 767.541 | 788.999 | 817.520 | 828.288 | 30.344 | 3.953% |

The K3s-restart distribution is right-skewed. Most values are close to 6.0
seconds, while valid trials at approximately 7.1, 7.5-7.6, and 9.5 seconds
increase the mean and SD. These points pass every predefined validity check and
are retained. The variable segment is overwhelmingly before CRI container
creation:

| K3s-restart interval | Median | Mean | P95 | Max |
|---|---:|---:|---:|---:|
| K3s start -> systemd active | 3912.483 | 4245.636 | 5918.988 | 7910.044 |
| K3s start -> API Ready observed | 3972.643 | 4104.787 | 4098.904 | 7722.826 |
| K3s start -> node Ready observed | 4105.382 | 4239.032 | 4229.993 | 7849.758 |
| K3s start -> container created | 5961.090 | 6263.144 | 7504.046 | 9450.076 |
| container created -> started | 66.703 | 70.835 | 95.696 | 114.003 |

API and node Ready values are observations from 100 ms polling on CPU 0, so
they are upper-bounded observations rather than internal transition
timestamps. The primary K3s-start value comes from systemd
`ExecMainStartTimestampMonotonic`, and first release comes directly from the RT
task's `CLOCK_MONOTONIC`.

## 3. Warm versus cold live deployment

Observed cold-minus-warm differences for submit-to-first-release were:

- mean: +55.627 ms;
- median: +52.667 ms;
- deterministic 10,000-sample bootstrap interval for the mean difference:
  43.586-67.852 ms;
- deterministic 10,000-sample bootstrap interval for the median difference:
  39.260-71.696 ms;
- Cliff's delta for cold greater than warm: 0.896.

These are descriptive single-board results. Warm and cold groups were executed
sequentially, not randomized or paired, so the bootstrap intervals describe
the observed samples and do not eliminate time-order confounding.

The Deployment create API call was similar in both conditions:

| Metric | Warm median (range) | Cold median (range) |
|---|---:|---:|
| Deployment create API call | 162.859 (161.224-176.762) | 162.425 (159.470-178.004) |
| CRI container created -> started | 55.889 (55.111-90.602) | 69.998 (55.575-110.408) |
| second wake lateness | 0.011590 (0.007505-0.029070) | 0.013050 (0.006868-0.021248) |

The cold overhead includes local registry resolution, loopback TCP transfer,
containerd content write, decompression, snapshot unpack, and runtime setup. It
does not include external Ethernet, DNS, WAN, or public-registry variation.

## 4. Image-state proof

The immutable image used in all three conditions was:

```text
127.0.0.1:5000/boot-release-probe:v2
manifest: sha256:bb7f20b45856c0e051c5a7db767cec0e1a98b728a7fd10595a03233803f8ee76
config:   sha256:401fdc8e4d0d801f1b05fbce8b6d4b10ee8043c253764ec4410c4e7aec380456
layer:    sha256:836865d3c46f5ba45021806bf4ae92a0f11d01580451ed127a5782bdaaf38d8f
diff ID:  sha256:365158ebf673e8c7e97b0990e15d6a8d4cda8d381180e4e10c4a884e6d1a7a11
```

It is an arm64, one-layer `scratch` image with one statically linked musl C
executable, no dynamic libraries, shell, interpreter, package manager, or
application framework. Docker reports 66,944 bytes uncompressed; registry
content totals 36,810 bytes.

Every valid K3s-restart and live-warm record had this precondition tuple:

```text
reference=1, manifest=1, config=1, layer=1, snapshot=1
```

Every valid cold record had:

```text
reference=0, manifest=0, config=0, layer=0, snapshot=0
```

Each cold trial then pulled the fixed digest from a Docker Distribution registry
bound to `127.0.0.1:5000` on the same board. Registry logs show exactly 37,336
response bytes per trial: a 526-byte tag-manifest HEAD response, 526-byte digest
manifest GET, 1,573-byte config GET, and 34,711-byte compressed-layer GET.
Linux page cache was intentionally not dropped because that would be a
host-wide intervention affecting more than the target image.

## 5. Probe, Kubernetes, cgroup, and core validity

The single-replica Deployment used one privileged BestEffort container with
`imagePullPolicy: Never` for warm conditions and `Always` for cold. It used
explicit `nodeName: ava`, `Recreate`, `hostPID`, no init container, sidecar,
Service, PVC, probe, CPU/memory request, or limit. The three hostPath mounts
were the post-measurement result directory, CPU cgroup-v1 hierarchy, and kernel
scheduler sysctl directory.

Before the first release the binary:

1. prepared the shared `rtacc-tasks` CPU cgroup;
2. constrained itself to CPU 63;
3. `execve()`d the same static binary in probe mode;
4. called `mlockall(MCL_CURRENT|MCL_FUTURE)`;
5. prefaulted 64 KiB of stack;
6. validated one-CPU affinity;
7. established `SCHED_FIFO(99)`;
8. entered the first periodic loop;
9. executed `clock_gettime(CLOCK_MONOTONIC)` as the first loop-body statement.

That timestamp is `first_release_ns`. The next absolute wake target is exactly
`first_release_ns + 500,000,000 ns`. No network, filesystem, stdout/stderr,
heap allocation, or application payload occurs before measurement completes.
The raw record is written atomically only after the second wake and after the
task downgrades itself to `SCHED_OTHER`.

All 90 final records validated CPU 63, affinity count one, cgroup and memory
setup success, direct arm64 scheduler syscall errno zero, `SCHED_FIFO(99)`,
exact period arithmetic, and no early second wake. The 30 K3s-restart records
also validated controller `CPU=0`, `nice=19`, idle I/O class, one unchanged
Deployment UID, one Linux boot ID, and a fully warm target image.

NRI was not used for core binding or timestamp collection. Pinning was direct
`sched_setaffinity`; NRI and phase DaemonSets were removed during measurement
to avoid plugin callbacks changing the path.

Kubernetes object and Event timestamps were second-granularity on this system
and are auxiliary. CRI timestamps have nanosecond fields but represent runtime
publication semantics. Negative `container_started -> launcher` values in a few
records therefore are not interpreted as causal stage durations. Direct
monotonic controller/probe timestamps remain the primary sources.

## 6. Memo review and interpretation

The Memo's central point is correct: first-release latency is conditional on
the complete experimental system, not a context-free “Kubernetes latency.”
This report therefore fixes and records:

- the exact board, CPU architecture, storage, kernel, K3s/containerd/CNI, and
  single-node physical topology;
- immutable image digests, compressed/uncompressed bytes, layers, architecture,
  and absence of heavy libraries;
- loopback registry location and exact transferred bytes;
- minimal task ready logic, memory locking/prefault, FIFO policy, priority,
  period, payload, and direct CPU affinity;
- Deployment type, replica count, QoS, privilege, node selection, volumes,
  image policy, and absence of probes/sidecars/PVCs;
- cgroup-v1 RT bandwidth and membership logic;
- cache reference, manifest, config, layer, and snapshot state on every trial.

A slower board may plausibly have a larger mean or variability because CPU,
storage, decompression, and control-plane contention take longer. This
one-board experiment cannot establish that hypothesis; it requires the same
immutable image and protocol on additional boards.

The five-physical-reboot pilot remains a separate system-level case:

- boot -> K3s start: 130.23-130.47 seconds;
- K3s start -> container created: 5.756-9.768 seconds;
- boot -> first release: 136.209-140.219 seconds.

The approximately 130-second absolute boot-to-K3s delay was caused by the known
120-second networkd wait-online timeout. The five observations show only about
0.24 seconds of boot-to-K3s range and approximately 0.068% CV, so they do not
support the stronger Memo claim that this interval itself had large
variability. The roughly four-second boot-to-release range was dominated by
the K3s-to-container segment. Five samples remain insufficient for tail claims.

The final condition 1 therefore excludes boot-to-K3s and must not be described
as hardware reboot latency. It shows that even with one OS boot, a warm image,
persisted desired state, one node, and a tiny task, K3s-start-to-first-release
ranged from 5.981 to 9.516 seconds.

## 7. Artifacts and reproducibility

- per-condition raw records: `results/matrix/<condition>/raw/`
- per-condition controller/CRI metadata: `results/matrix/<condition>/meta/`
- Kubernetes events: `results/matrix/<condition>/events/`
- cold registry logs: `results/matrix/live-deploy-cold/registry/`
- final CSVs: `results/matrix/<condition>/metrics.csv`
- machine-readable statistics: `results/matrix/summary.json`
- automation: `scripts/matrix_experiment.py`
- deterministic analysis: `scripts/analyze_matrix.py`
- probe source: `src/boot_release_probe.c`

Invalid and mistaken-condition records are retained for auditability and are
excluded through explicit metadata rather than deletion.

## 8. Cleanup and restoration audit

After the CSVs and summary were regenerated and validated:

- the `release-variability` namespace and all probe Deployments, ReplicaSets,
  Pods, and host processes were deleted;
- the exact v2 probe reference/content/snapshot was removed from K3s
  containerd, while the pre-existing `localhost/boot-release-probe:v1` image
  was preserved;
- the experiment Docker registry container and
  `/data/boot-release-registry` data were deleted;
- the experiment-only `/etc/rancher/k3s/registries.yaml` and physical-reboot
  systemd unit were removed;
- K3s was restarted without the experiment registry configuration and returned
  `Ready`;
- the experiment `rtacc-tasks` cgroup was removed after its process list became
  empty;
- `phase-daemon` and `nri-phase-hook` were recreated from the project
  manifests and both reached 1/1 Ready;
- no `rtacc` application Deployment was created;
- a post-cleanup cluster snapshot was written to
  `results/preflight/matrix-90-post.json`.

The project deliberately uses unlimited RT bandwidth (`-1`) through its
existing RT setup and verification path, so the kernel/root/kubepods values
were left at that project-consistent setting rather than changed to generic
Linux defaults during cleanup.
