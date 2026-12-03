# CPKube implementation

(정리/갱신: 2026-12-03 21:26:00 KST)

The manager runs separate reconciliation loops for task deployment and
phase planning. The daemon and NRI plugin run on the target node and
the injected hook runs in the task thread.

| Path | Responsibility |
| --- | --- |
| [api/v1alpha1](api/v1alpha1) | `RealtimeTask` API |
| [internal/controller](internal/controller) | Independent task deployments, lifecycle, graph, and plan publication |
| [pkg/phasing](pkg/phasing) | Control-root greedy phase selection and singleton acceleration |
| [cmd/daemon](cmd/daemon) | Plan watch, generation, and next-grid lookup |
| [cmd/nri-phase-hook](cmd/nri-phase-hook) and [hooks](hooks) | Hook injection and absolute-sleep interposition |

Follow the [deployment guide](../docs/DEPLOYMENT.md) for images and manifests.
See the [architecture](../docs/phase-alignment-report/ARCHITECTURE.md) and
[API integration](../docs/phase-alignment-report/CONTROLLER_INTEGRATION.md)
for the runtime and planning contracts.
