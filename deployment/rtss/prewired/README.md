# Prewired RTSS workload

Updated: 2026-12-15 13:34:27 KST

`workloads.yaml` declares eight standard Deployments. Apply it independently of the CEC-Kube API. It expects the node-local `cec-shm-pvc` declared in `../storage.yaml` and the task and init images on the selected node. Each Pod prepares its predeclared channel files with `shm-prepare` and mounts the relevant files. The same mount subpath on two Deployments is the wiring contract.

`execution-settings.yaml` is an independent manifest for the external Deployment mode in the updated CEC-Kube CRD and controller. The Deployment's `scheduling.cecoperator.io/realtime-task` annotation opts it into a same-namespace binding. Only the scheduling identity is added to its Pod template. This triggers Recreate if a Pod is already running. To start with scheduling configured, stage `workloads.yaml` with zero replicas, apply the settings, wait for each CR's `DeploymentReconciled` condition, then scale the Deployments to one replica. Edits to phase, CPU, and FIFO priority use the runtime path and preserve the template.

The example uses zero phase values as placeholders for offline inputs. The fixed-period field is checked against the task image and does not set the image's period. Keep the binding CR present while its Deployment is managed. To return to standalone execution, stop the Deployment, remove the scheduling opt-in and controller-injected Pod template metadata, and start it again under the application's default policy.

The execution settings use `apiVersion: scheduling.cecoperator.io/v1`, `kind: CECKube`, and `namespace: cec`. The CRD is packaged with `phase-system/config/default`. The runtime manifests are `../nri-runtime-rbac.yaml`, `../nri.yaml`, and `../phase-daemon-cr.yaml`. Node-side hooks and the shared volume use CEC-specific host paths. The application images still use their existing in-container SHM path.

The previous API is a separate group. Kubernetes does not transfer its objects to `CECKube`. An operator performing a cutover must provision the new runtime, create the new settings from reviewed configuration, verify the new workloads, and retire old resources only after the cutover is approved.
