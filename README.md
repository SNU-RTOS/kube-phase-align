# CPKube

(정리/갱신: 2026-12-03 21:23:00 KST)

CPKube coordinates the release phases of independently deployed periodic services in Kubernetes. Deployment, image preparation, and initialization can take different amounts of time on each run. Anchoring each task's release schedule to its own startup can therefore change which producer sample a consumer sees and how old that sample is at the end of a cause–effect chain.

Each service declares one `RealtimeTask` with its image, node, timing inputs, and data endpoints. The offline design supplies CPU affinity, FIFO priority, and phase-independent response-time bounds. A service can start once the platform is ready, even if its peers have yet to arrive. CPKube derives a converging task graph from namespaced channel labels and uses the active execution contracts to compute phases for complete components.

1. **Dynamic phase application.** An NRI plugin injects a hook when a compatible container is created. A phase daemon reads the plan from a ConfigMap. The hook shifts supported absolute periodic sleeps to the requested release grid on the node's monotonic clock. Phase changes can reach peers while their current containers keep running.
2. **Automated heuristic phasing.** The phasing controller builds the graph from service declarations, waits for the desired revisions to become Ready, and computes a phase vector with a control-root greedy data-age objective. Phase computation and phase application meet at the ConfigMap.

The prototype targets one Linux node with latest-value shared-memory channels. Hook updates take effect at supported sleep calls and can occur at different times across tasks. ConfigMap publication records the stored plan. Steady-state model scores guide phase selection, and the evaluation reports finite-window observations.

| Read or run | Location |
| --- | --- |
| Build and deploy the single-node prototype | [Deployment guide](docs/DEPLOYMENT.md) |
| Service contracts, components, and timing limits | [Architecture](docs/phase-alignment-report/ARCHITECTURE.md) |
| Research problem and execution model | [Problem](PROBLEM.md), [System model](SYSTEM_MODEL.md) |
| Candidate selection, schedule model, and acceleration | [Calculation specification](docs/phase-alignment-report/PHASING_COMPUTATION.md) |
| ADAS data, audit, and paper figures | [Evaluation artifact](evaluation/README.md) |

The implementation is in [phase-system](phase-system/README.md). The eight ADAS task images, shared-memory initializer, and UDP logger are in [workloads/rtss](workloads/rtss). The paper snapshot is tagged `cpkube-esl-v1`.
