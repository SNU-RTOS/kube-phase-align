# Design goals and contributions

(정리/갱신: 2026-12-03 21:23:00 KST)

Independent service deployment is the user-facing API. Coordinated release phases are a property of the cooperating task graph. CPKube connects the two through channel declarations and active timing contracts. Core assignment, fixed FIFO priority, and WCRT come from the offline design.

## Dynamic phase application

A recurring absolute sleep after initialization is the point at which a compatible application can enter an externally specified release grid. The daemon and injected hook apply phases through a ConfigMap. This lets a changed phase reach a running peer through its next supported sleep call.

## Automated heuristic phasing

The controller matches namespaced channel endpoints and uses Ready execution contracts in complete converging trees. The calculation adapts LET phasing candidate reduction and singleton acceleration to a fixed-response-time scoring model for converging task graphs. It minimizes each extension conditional on the fixed downstream suffix. The heuristic's score guides selection and its relation to worst-case runtime age remains open.

## Historical startContainer approach

A startup gate releases the container before the application performs its initialization. If two applications take different amounts of time to initialize after that gate opens, their first jobs start at different offsets from the gate. CPKube instead joins the requested grid at a compatible periodic sleep. The application can run jobs before that first alignment.

See the [architecture](ARCHITECTURE.md) and [model](../../SYSTEM_MODEL.md).
