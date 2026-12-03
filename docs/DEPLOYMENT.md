# Run CPKube on one node

(정리/갱신: 2026-12-03 21:23:00 KST)

Use a dedicated Linux K3s node with containerd NRI enabled and compatible kernel, libc, and CPU capabilities. The supplied ADAS tasks pin themselves to CPUs 2–9, set FIFO priority 50, and check that `/proc/sys/kernel/sched_rt_runtime_us` is `-1`. Prepare that real-time profile on an isolated testbed before deploying. The NRI DaemonSet installs a library on the host and needs access to `/var/run/nri`. The data PV uses node-local `/dev/shm/rtacc`, and daemon control uses a separate host directory. The manifests assume a single workload node.

From the repository root, build on the target architecture and import the images into K3s. The local daemon image tag below matches the node manifest in this artifact.

```sh
docker build -t rtacc-control-plane:task-api-v2 -f phase-system/Dockerfile phase-system
docker build -t rtacc-phase-daemon-dynamic:20260828 -f phase-system/deployment/docker/Dockerfile.daemon phase-system
docker build -t rtacc-nri:task-api-v1 -f phase-system/deployment/docker/Dockerfile.nri phase-system
sh workloads/rtss/build.sh

docker save rtacc-control-plane:task-api-v2 rtacc-phase-daemon-dynamic:20260828 \
  rtacc-nri:task-api-v1 rtss-shm-init:task-api-v1 rtss-logger:task-api-v1 \
  $(for task in 2d-perception 3d-perception perception-fusion tracking prediction localization planning control; do
      printf 'rtss-%s:task-ticks-v1\n' "$task"
    done) rtss-perception-fusion:task-ticks-v2 rtss-prediction:task-ticks-v2 |
  sudo k3s ctr images import -
```

Use `kubectl` with the prepared cluster context. Set `NODE` to the target Node name.

```sh
kubectl apply -k phase-system/config/default
kubectl apply -k deployment/rtss/node
kubectl apply -f deployment/rtss/platform.yaml
kubectl -n phase-system-system rollout status deployment/phase-system-controller-manager
kubectl -n rtacc rollout status daemonset/phase-daemon
kubectl -n rtacc rollout status daemonset/nri-phase-hook
kubectl -n rtacc rollout status deployment/rtss-logger

NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
sed "s/REPLACE_WITH_NODE/$NODE/g" deployment/rtss/tasks/tracking.yaml | kubectl apply -f -
for manifest in deployment/rtss/tasks/*.yaml; do
  sed "s/REPLACE_WITH_NODE/$NODE/g" "$manifest" | kubectl apply -f -
done
kubectl -n rtacc get rttask,pod
kubectl -n rtacc get configmap task-phases
```

An independently deployed Tracking task can start while the graph is incomplete. After all peers are Ready, the published ConfigMap should contain phase/period pairs. Use the task conditions to inspect the active revision and publication, and the workload logs or packet timing to check realized job starts.

To exercise an image update at fixed periods, apply the two `RealtimeTask` objects for Fusion and Prediction from [the v2 inputs](../evaluation/data/task-inputs-v2.json), substituting the node name. The other six task containers can continue running. The timing inputs in that file are empirical settings from the paper's testbed. Re-evaluate the timing contract for a different node or workload.

For developers, run `go test ./...` from `phase-system` and `make -C phase-system/hooks` on Linux. The shared-memory initializer, UDP logger, workload, and audit are described in the [evaluation artifact](../evaluation/README.md). To clear old shared-memory samples, first stop all tasks in the namespace and then run `python3 tools/rtss/cleanup_channels.py --namespace rtacc --node "$NODE"`.
