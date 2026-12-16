package controller

import (
	"context"
	"fmt"
	"maps"
	"time"

	rt "github.com/SNU-RTOS/RTACC/api/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const externalTaskAnnotation = "scheduling.cecoperator.io/realtime-task"
const taskContainerAnnotation = "scheduling.cecoperator.io/task-container"

func externalDeploymentToTask(_ context.Context, deployment client.Object) []ctrl.Request {
	name := deployment.GetAnnotations()[externalTaskAnnotation]
	if name == "" {
		return nil
	}
	return []ctrl.Request{{NamespacedName: types.NamespacedName{Namespace: deployment.GetNamespace(), Name: name}}}
}

func bindExternalDeployment(t *rt.CECKube, d *appsv1.Deployment) (bool, error) {
	if d.Annotations[externalTaskAnnotation] != t.Name || len(d.OwnerReferences) != 0 ||
		d.Spec.Strategy.Type != appsv1.RecreateDeploymentStrategyType ||
		(d.Spec.Replicas != nil && *d.Spec.Replicas > 1) ||
		d.Spec.Template.Spec.NodeSelector["kubernetes.io/hostname"] != t.Spec.Runtime.NodeName {
		return false, fmt.Errorf("Deployment must opt in, have no controller owner, use singleton Recreate, and select the declared node")
	}
	found := false
	for _, container := range d.Spec.Template.Spec.Containers {
		found = found || container.Name == t.Name
	}
	if !found {
		return false, fmt.Errorf("Deployment has no application container named %s", t.Name)
	}
	labels := map[string]string{"type": "task", rt.ManagedLabel: "true", rt.TaskNameLabel: t.Name,
		rt.TaskUIDLabel: string(t.UID), rt.RuntimeIDLabel: rt.RuntimeID(t.Namespace, t.UID, t.Name)}
	template := &d.Spec.Template
	if other := template.Labels[rt.TaskNameLabel]; other != "" && other != t.Name {
		return false, fmt.Errorf("Deployment already identifies another scheduling task %s", other)
	}
	if template.Labels == nil {
		template.Labels = map[string]string{}
	}
	changed := template.Annotations[taskContainerAnnotation] != t.Name
	for key, value := range labels {
		changed = changed || template.Labels[key] != value
	}
	if changed {
		maps.Copy(template.Labels, labels)
		if template.Annotations == nil {
			template.Annotations = map[string]string{}
		}
		template.Annotations[taskContainerAnnotation] = t.Name
	}
	return changed, nil
}

func (r *RTTCReconciler) reconcileExternal(ctx context.Context, t *rt.CECKube) (ctrl.Result, error) {
	rd := reader(r.Client, r.APIReader)
	status := func(bound bool, reason, message string, pod string) (ctrl.Result, error) {
		return ctrl.Result{}, mutateStatus(ctx, r.Client, r.APIReader, *t, func(n *rt.CECKube) {
			n.Status.ObservedGeneration = n.Generation
			setCondition(n, "DeploymentReconciled", bound, reason, message)
			if pod == "" {
				n.Status.ActivePod = ""
				setCondition(n, "ExecutionReady", false, reason, message)
				return
			}
			n.Status.ActivePod = pod
			setCondition(n, "ExecutionReady", true, "ReadyPod", "bound Deployment has a Ready Pod")
		})
	}
	if err := validateTask(t); err != nil {
		return status(false, "InvalidContract", err.Error(), "")
	}
	d := &appsv1.Deployment{}
	if err := rd.Get(ctx, types.NamespacedName{Namespace: t.Namespace, Name: t.Spec.DeploymentName}, d); err != nil {
		if apierrors.IsNotFound(err) {
			return ctrl.Result{RequeueAfter: time.Second}, nil
		}
		return ctrl.Result{}, err
	}
	before := d.DeepCopy()
	changed, err := bindExternalDeployment(t, d)
	if err != nil {
		return status(false, "InvalidDeployment", err.Error(), "")
	}
	if changed {
		if r.RequireInfrastructure {
			for _, name := range []string{"nri-phase-hook", "phase-daemon"} {
				ds := &appsv1.DaemonSet{}
				if err := rd.Get(ctx, types.NamespacedName{Namespace: t.Namespace, Name: name}, ds); err != nil ||
					ds.Status.NumberReady == 0 || ds.Status.NumberReady != ds.Status.DesiredNumberScheduled {
					return ctrl.Result{RequeueAfter: time.Second}, nil
				}
			}
		}
		if err := r.Patch(ctx, d, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{})); err != nil {
			return ctrl.Result{}, err
		}
		return status(true, "Bound", "scheduling identity attached; waiting for bound Pod", "")
	}
	if d.Status.ObservedGeneration == d.Generation && d.Status.UpdatedReplicas == 1 && d.Status.AvailableReplicas == 1 {
		pods := &corev1.PodList{}
		if err := rd.List(ctx, pods, client.InNamespace(t.Namespace), client.MatchingLabels{rt.TaskUIDLabel: string(t.UID)}); err != nil {
			return ctrl.Result{}, err
		}
		for _, pod := range pods.Items {
			if podReady(&pod) {
				return status(true, "Bound", "scheduling identity attached to the workload Deployment", pod.Name)
			}
		}
	}
	return status(true, "Bound", "waiting for bound Deployment to become Ready", "")
}
