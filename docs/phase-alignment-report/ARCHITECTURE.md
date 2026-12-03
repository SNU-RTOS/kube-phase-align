# Architecture and timing contract

(정리/갱신: 2026-12-03 21:23:00 KST)

## Deployment and the data path

The [task reconciler](../../phase-system/internal/controller/rttc_controller.go) manages one `Recreate` Deployment per `RealtimeTask`. Kubernetes creates and places the Pod on the declared node. The reconciler checks the namespace's phase daemon and NRI DaemonSets. The initializer prepares node-local latest-value shared-memory channels. Each task can execute while peers are missing. Channel files survive individual Pod replacements and task deletions. Unwritten channels carry invalid samples.

Each channel has one producer, one consumer, and equal endpoint sizes in the task namespace. The [ADAS implementation](../../workloads/rtss/common/channel.h) publishes a double-buffer index with release/acquire ordering. The producer must leave the selected slot intact during the consumer copy. With one publication per job and valid steady-state bounds, `R_consumer < T_producer - R_producer` is a sufficient condition. The timing contract is described in the [system model](../../SYSTEM_MODEL.md).

## Planning

The [phasing reconciler](../../phase-system/internal/controller/phasing_controller.go) matches the declared graph and plans for a complete converging component once every desired execution contract is active. The task controller selects the contract from a non-terminating Running/Ready Pod matching the desired execution revision. Readiness therefore selects inputs for planning. It neither gates task execution nor validates the task's supplied WCRT.

The [calculator](../../phase-system/pkg/phasing/compute.go) fixes the terminal phase to zero and works toward the producers. Its fixed-response-time model puts READ at nominal release and WRITE at release plus WCRT, with WRITE first on ties. It minimizes a conditional age score at each suffix extension and resolves ties with the smallest phase. The [calculation specification](PHASING_COMPUTATION.md) gives the score, endpoint recurrence, singleton acceleration, and resource limits.

## Runtime application and updates

The [NRI plugin](../../phase-system/cmd/nri-phase-hook/main.go) passes the runtime ID and injects `LD_PRELOAD` and read-only phase-control mounts for task containers. The [daemon](../../phase-system/cmd/daemon/main.go) watches `task-phases` in the task namespace and uses the last valid phase/period table. An effective change advances its memory-mapped generation counter. ConfigMap keys are `<runtime-id>.phase` (µs) and `<runtime-id>.period` (ms).

The [hook](../../phase-system/hooks/libphase_hook.c) intercepts dynamically linked absolute `clock_nanosleep` calls on `CLOCK_MONOTONIC`. It queries for the next future grid point on initial alignment or generation change, and remembers a per-thread shift after successful sleep. Repeated supported calls can reuse the shift. A missing plan entry or a returned socket error falls back to the prior or application grid. Socket calls have no explicit timeout. Job dispatch can lag its target, and threads can adopt a new grid at different calls. `PhasePublished` records ConfigMap publication. Runtime adoption is observed separately.

Fixed-period image changes use `Recreate` for the changed tasks. Timing-only WCET/WCRT edits can retain the existing execution revision. The phasing controller retains the last plan while a desired contract is pending. Separately submitted updates can publish intermediate complete snapshots. A period change under the same runtime ID is outside the supported update lifecycle. [Rolling handoff](ROLLING_DESIGN.md) is a design record.
