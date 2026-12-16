package controller

import (
	"context"
	"encoding/json"
	"fmt"
	rt "github.com/SNU-RTOS/RTACC/api/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/util/retry"
	"reflect"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sort"
	"strconv"
	"time"
)

const shmImage = "rtss-shm-init:task-api-v1"
const shmPVC = "cec-shm-pvc"

type RTTCReconciler struct {
	client.Client
	Scheme                *runtime.Scheme
	APIReader             client.Reader
	RequireInfrastructure bool
}

func reader(c client.Client, r client.Reader) client.Reader {
	if r != nil {
		return r
	}
	return c
}
func mutateStatus(ctx context.Context, c client.Client, r client.Reader, task rt.CECKube, change func(*rt.CECKube)) error {
	return retry.RetryOnConflict(retry.DefaultBackoff, func() error {
		now := &rt.CECKube{}
		if e := reader(c, r).Get(ctx, client.ObjectKeyFromObject(&task), now); e != nil {
			return client.IgnoreNotFound(e)
		}
		if now.UID != task.UID || now.Generation != task.Generation {
			return nil
		}
		before := now.DeepCopy()
		change(now)
		if reflect.DeepEqual(before.Status, now.Status) {
			return nil
		}
		return c.Status().Update(ctx, now)
	})
}
func boolPtr(v bool) *bool    { return &v }
func int64Ptr(v int64) *int64 { return &v }
func deploymentName(name string) string {
	n := "rt-" + name
	if len(n) <= 63 {
		return n
	}
	return n[:54] + "-" + hash(n)[:8]
}
func (r *RTTCReconciler) deploymentFor(t *rt.CECKube) *appsv1.Deployment {
	id := rt.RuntimeID(t.Namespace, t.UID, t.Name)
	revision := executionRevision(t.Spec)
	wire, _ := json.Marshal(t.Spec.DataLabel)
	labels := map[string]string{"app": t.Name, "type": "task", rt.TaskUIDLabel: string(t.UID), rt.TaskNameLabel: t.Name, rt.ManagedLabel: "true", rt.RuntimeIDLabel: id}
	annotations := map[string]string{rt.SpecRevisionLabel: revision, "scheduling.cecoperator.io/task-container": t.Name, "scheduling.cecoperator.io/data-labels": string(wire)}
	pull := t.Spec.ImagePullPolicy
	if pull == "" {
		pull = corev1.PullIfNotPresent
	}
	c := corev1.Container{Name: t.Name, Image: t.Spec.Image, ImagePullPolicy: pull, Command: t.Spec.Command, Args: t.Spec.Args, ReadinessProbe: t.Spec.ReadinessProbe, SecurityContext: &corev1.SecurityContext{RunAsUser: int64Ptr(0), Capabilities: &corev1.Capabilities{Add: []corev1.Capability{"IPC_LOCK"}}}}
	if t.Spec.Runtime.EnvConfigMap != "" {
		c.EnvFrom = []corev1.EnvFromSource{{ConfigMapRef: &corev1.ConfigMapEnvSource{LocalObjectReference: corev1.LocalObjectReference{Name: t.Spec.Runtime.EnvConfigMap}}}}
	}
	args := []string{t.Namespace}
	for kind, ls := range [][]rt.DataLabel{t.Spec.DataLabel.Reads, t.Spec.DataLabel.Writes} {
		dir := "inputs"
		if kind == 1 {
			dir = "outputs"
		}
		for _, l := range ls {
			c.VolumeMounts = append(c.VolumeMounts, corev1.VolumeMount{Name: "shm", MountPath: "/dev/shm/rtacc/" + dir + "/" + l.Name, SubPath: t.Namespace + "/" + l.Name, ReadOnly: kind == 0})
			args = append(args, l.Name+":"+strconv.FormatInt(l.SizeBytes, 10))
		}
	}
	c.Env = []corev1.EnvVar{{Name: "RTTC_PERIOD_US", Value: strconv.FormatInt(t.Spec.Timing.PeriodUs, 10)}}
	init := corev1.Container{Name: "shm-prepare", Image: shmImage, ImagePullPolicy: corev1.PullIfNotPresent, Args: args, VolumeMounts: []corev1.VolumeMount{{Name: "shm", MountPath: "/channels"}}, SecurityContext: &corev1.SecurityContext{RunAsUser: int64Ptr(0)}}
	one := int32(1)
	return &appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: deploymentName(t.Name), Namespace: t.Namespace, Labels: map[string]string{rt.TaskNameLabel: t.Name}}, Spec: appsv1.DeploymentSpec{Replicas: &one, Strategy: appsv1.DeploymentStrategy{Type: appsv1.RecreateDeploymentStrategyType}, Selector: &metav1.LabelSelector{MatchLabels: map[string]string{rt.RuntimeIDLabel: id}}, Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: labels, Annotations: annotations}, Spec: corev1.PodSpec{AutomountServiceAccountToken: boolPtr(false), NodeSelector: map[string]string{"kubernetes.io/hostname": t.Spec.Runtime.NodeName}, InitContainers: []corev1.Container{init}, Containers: []corev1.Container{c}, Volumes: []corev1.Volume{{Name: "shm", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: shmPVC}}}}}}}}
}
func podReady(p *corev1.Pod) bool {
	if !p.DeletionTimestamp.IsZero() || p.Status.Phase != corev1.PodRunning {
		return false
	}
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}
func (r *RTTCReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	t := &rt.CECKube{}
	if e := r.Get(ctx, req.NamespacedName, t); e != nil {
		return ctrl.Result{}, client.IgnoreNotFound(e)
	}
	if !t.DeletionTimestamp.IsZero() {
		return ctrl.Result{}, nil
	}
	if t.Spec.DeploymentName != "" {
		return r.reconcileExternal(ctx, t)
	}
	all := &rt.CECKubeList{}
	rd := reader(r.Client, r.APIReader)
	if e := rd.List(ctx, all, client.InNamespace(t.Namespace)); e != nil {
		return ctrl.Result{}, e
	}
	e := validateTask(t)
	if e == nil {
		e = compatible(t, all.Items)
	}
	if e != nil {
		return ctrl.Result{RequeueAfter: time.Second}, mutateStatus(ctx, r.Client, r.APIReader, *t, func(n *rt.CECKube) {
			n.Status.ObservedGeneration = n.Generation
			setCondition(n, "DeploymentReconciled", false, "InvalidContract", e.Error())
			setCondition(n, "ExecutionReady", false, "InvalidContract", e.Error())
		})
	}
	pods := &corev1.PodList{}
	if e = rd.List(ctx, pods, client.InNamespace(t.Namespace), client.MatchingLabels{rt.ManagedLabel: "true"}); e != nil {
		return ctrl.Result{}, e
	}
	// A just-deleted task may still have terminating Pods. Do not start another
	// owner of the same channel until those old processes have exited.
	for _, p := range pods.Items {
		if p.Labels[rt.TaskUIDLabel] == string(t.UID) || p.Status.Phase == corev1.PodSucceeded || p.Status.Phase == corev1.PodFailed {
			continue
		}
		var old rt.DataLabels
		if json.Unmarshal([]byte(p.Annotations["scheduling.cecoperator.io/data-labels"]), &old) != nil {
			continue
		}
		conflict := false
		for kind, ls := range [][]rt.DataLabel{t.Spec.DataLabel.Reads, t.Spec.DataLabel.Writes} {
			prev := old.Reads
			if kind == 1 {
				prev = old.Writes
			}
			for _, l := range ls {
				for _, v := range prev {
					if l.Name == v.Name {
						conflict = true
					}
				}
			}
		}
		if conflict {
			return ctrl.Result{RequeueAfter: time.Second}, mutateStatus(ctx, r.Client, r.APIReader, *t, func(n *rt.CECKube) {
				setCondition(n, "ExecutionReady", false, "WaitingOldPod", "waiting for former channel owner to exit")
			})
		}
	}
	if r.RequireInfrastructure {
		for _, name := range []string{"nri-phase-hook", "phase-daemon"} {
			d := &appsv1.DaemonSet{}
			if e = rd.Get(ctx, types.NamespacedName{Namespace: t.Namespace, Name: name}, d); e != nil || d.Status.NumberReady == 0 || d.Status.NumberReady != d.Status.DesiredNumberScheduled {
				return ctrl.Result{RequeueAfter: time.Second}, nil
			}
		}
	}
	desired := r.deploymentFor(t)
	current := &appsv1.Deployment{}
	e = r.Get(ctx, client.ObjectKeyFromObject(desired), current)
	if apierrors.IsNotFound(e) {
		if e = controllerutil.SetControllerReference(t, desired, r.Scheme); e == nil {
			e = r.Create(ctx, desired)
		}
	} else if e == nil && !equality.Semantic.DeepDerivative(desired.Spec, current.Spec) {
		if !metav1.IsControlledBy(current, t) {
			return ctrl.Result{}, fmt.Errorf("Deployment %s belongs to another owner", current.Name)
		}
		current.Spec = desired.Spec
		e = r.Update(ctx, current)
	}
	if e != nil {
		return ctrl.Result{}, e
	}
	selected := ""
	sort.Slice(pods.Items, func(i, j int) bool { return pods.Items[i].Name < pods.Items[j].Name })
	for _, p := range pods.Items {
		if p.Labels[rt.TaskUIDLabel] == string(t.UID) && p.Annotations[rt.SpecRevisionLabel] == executionRevision(t.Spec) && podReady(&p) {
			selected = p.Name
			break
		}
	}
	return ctrl.Result{}, mutateStatus(ctx, r.Client, r.APIReader, *t, func(n *rt.CECKube) {
		n.Status.ObservedGeneration = n.Generation
		setCondition(n, "DeploymentReconciled", true, "Reconciled", "task Deployment declared independently of peer availability")
		if selected != "" {
			n.Status.ActiveContract = activeContract(n)
			n.Status.ActiveGeneration = n.Generation
			n.Status.ActivePod = selected
			setCondition(n, "ExecutionReady", true, "ReadyPod", "desired execution revision is Ready")
		} else {
			setCondition(n, "ExecutionReady", false, "WaitingReadyPod", "retaining last active contract until the desired Pod is Ready")
		}
	})
}
func (r *RTTCReconciler) podToTask(_ context.Context, o client.Object) []ctrl.Request {
	name := o.GetLabels()[rt.TaskNameLabel]
	if name == "" {
		return nil
	}
	return []ctrl.Request{{NamespacedName: types.NamespacedName{Namespace: o.GetNamespace(), Name: name}}}
}
func (r *RTTCReconciler) SetupWithManager(mgr ctrl.Manager) error {
	r.APIReader = mgr.GetAPIReader()
	return ctrl.NewControllerManagedBy(mgr).For(&rt.CECKube{}).Owns(&appsv1.Deployment{}).Watches(&appsv1.Deployment{}, handler.EnqueueRequestsFromMapFunc(externalDeploymentToTask)).Watches(&corev1.Pod{}, handler.EnqueueRequestsFromMapFunc(r.podToTask)).Named("rttc").Complete(r)
}
