# RealtimeTask integration

(정리/갱신: 2026-12-03 21:23:00 KST)

Submit one [RealtimeTask](../../phase-system/api/v1alpha1/realtimetask_types.go) per task. Use spec.timing to declare period, implicit deadline, execution time, and phase-independent response-time inputs in microseconds. Periods are whole milliseconds, and `0 < wcetUs <= wcrtUs <= deadlineUs = periodUs`. CPU affinity and `SCHED_FIFO` priority are established by the task image. Channel labels and sizes in `spec.data_label` form the graph in the task namespace. The [Tracking example](../../deployment/rtss/tasks/tracking.yaml) shows the complete declaration.

Reconciliation, active revision selection, graph completion, phase publication, and runtime adoption are separate events. Consult the [architecture](ARCHITECTURE.md) for their order and [deployment guide](../DEPLOYMENT.md) for commands.
