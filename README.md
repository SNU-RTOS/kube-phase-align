# CEC-Kube runtime reconfiguration

(Updated: 2026-12-16 22:44:07 KST)

This snapshot contains the runtime source and deployment configuration for the
board deployment of the CEC-Kube manuscript. The public resource is
**CECKube** in API group **scheduling.cecoperator.io/v1**. The example runs eight
independent ADAS task containers in namespace **cec** on a single Linux node.

Each resource binds a standard Deployment to designer-specified release phase,
logical CPU, and Linux SCHED_FIFO priority. The period is fixed by the task
image and is supplied in the resource for matching and phase alignment.
The controller binds the Pod template. The node runtime applies the configured
CPU and priority at startup. At job boundaries, the hook compares the published
CPU and priority with the last acknowledged values through shared memory. A
pending change triggers a local request and kernel verification. Ordinary job
releases do not contact the Boundary server. If publishing pauses, a task keeps
its acknowledged settings. If a detected change cannot be verified, the hook
exits the task container's init process with status 125 before the next READ.
The release hook aligns compatible absolute sleeps to the configured phase and
keeps the task period. The prewired workload owns its data channels through
explicit mounts.

## Build

From this directory, build for the target node's architecture.

```sh
docker build -t cec-kube-controller:api-v1 phase-system
docker build -f phase-system/deployment/docker/Dockerfile.nri -t cec-kube-nri:api-v1 phase-system
docker build -f phase-system/deployment/docker/Dockerfile.daemon -t cec-kube-phase-daemon:api-v1 phase-system
sh workloads/rtss/build.sh
```

Load the resulting runtime, task, and shared-memory init images into the target
K3s node's containerd image store, or set the manifest image references to a
registry accessible from that node.

## Deploy

Use an NRI-enabled K3s node configured to run SCHED_FIFO tasks. Ensure the
selected logical CPUs are available to the task containers. The supplied
manifests use node selector `ava`. Set the workload node selectors and CR
`runtime.nodeName` to the selected node and review the CPU, priority, fixed
period, and phase values before applying the examples.

```sh
kubectl apply -k phase-system/config/default
kubectl apply -f deployment/rtss/storage.yaml \
  -f deployment/rtss/nri-runtime-rbac.yaml \
  -f deployment/rtss/nri.yaml \
  -f deployment/rtss/phase-daemon-cr.yaml
```

Follow [the prewired workload guide](deployment/rtss/prewired/README.md) to
bind the resources before starting the task Pods. The supplied workload
manifest sets replicas to one. To start with the settings already bound,
first apply a copy with replicas set to zero, apply the execution settings,
wait for `DeploymentReconciled=True`, then scale the task Deployments to one.
The workloads use Recreate. Edits to the same resource's phase, CPU, and
priority use the runtime path while leaving its Deployment's Pod template intact.

## Board provenance

The previous board deployment used the following runtime images in namespace
`cec`, as observed on December 16, 2026. Build a fresh NRI image for the
shared-memory boundary protocol in this source. Deploy the Boundary server and
preloaded hook together and start new task containers to install the matching
hook and signal.

| Image | Image ID |
| --- | --- |
| `cec-kube-controller:api-v1` | `sha256:2af7bacb0b3db962802ab82f80e9abc79e4e4a06ac5b1fcfb8c71a20a3f49fb3` |
| `cec-kube-nri:api-v1` | `sha256:50b5f3b6dd87c2048f1af35da15134e6fcfaa91808cfd9be8ddc893bf7f6dbf1` |
| `cec-kube-phase-daemon:api-v1` | `sha256:640012dd33701158e80695de614e38f1a34e8b09a3dec1c2278a927638fbd372` |

The board's live check retained the Tracking Pod and container, changed CPU
from 5 to 10 and FIFO priority from 50 to 49, and observed job-start remainders
of 15,208 and 35,235 microseconds for the 15 and 35 ms settings, respectively.
The deployment, recovery, and workload-update latency comparisons used the
[earlier evaluation version](https://github.com/SNU-RTOS/kube-phase-align/tree/cpkube-esl-v1).

The shared-memory boundary path was also checked in a separate namespace on the
Arm board. Tracking kept its Pod UID, container ID, and host PID when a CR update
moved it from CPU 12 to CPU 13 and changed FIFO priority from 50 to 49. A
phase-only edit left the CPU and FIFO signal unchanged. The replacement
container started with the revised CPU and priority.

Run the Go unit tests from `phase-system` using `go test ./...`.
On Linux, run the release-hook regression with
`python3 hooks/test_boundary.py /path/to/libphase_hook.so`.
