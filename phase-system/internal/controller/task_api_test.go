package controller

import (
	"context"
	rt "github.com/SNU-RTOS/RTACC/api/v1"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"reflect"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"testing"
)

func task(name string, reads, writes []rt.DataLabel) *rt.CECKube {
	return &rt.CECKube{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "cec", UID: types.UID(name + "-uid"), Generation: 1}, Spec: rt.CECKubeSpec{Image: name + ":v1", Timing: rt.TaskTiming{PeriodUs: 20000, WCETUs: 3000, WCRTUs: 3000, DeadlineUs: 20000}, DataLabel: rt.DataLabels{Reads: reads, Writes: writes}, Runtime: rt.TaskRuntimeSpec{NodeName: "ava"}}}
}
func ready(t *rt.CECKube) {
	t.Status.ActiveContract = activeContract(t)
	t.Status.ActiveGeneration = t.Generation
	setCondition(t, "ExecutionReady", true, "ReadyPod", "test")
}
func pair() (*rt.CECKube, *rt.CECKube) {
	label := []rt.DataLabel{{Name: "x", SizeBytes: 256}}
	a, b := task("source", nil, append([]rt.DataLabel(nil), label...)), task("control", append([]rt.DataLabel(nil), label...), nil)
	b.Spec.Timing.WCETUs = 2000
	b.Spec.Timing.WCRTUs = 2000
	return a, b
}

func TestUnrelatedPartialComponentDoesNotBlockCompleteTree(t *testing.T) {
	a, b := pair()
	ready(a)
	ready(b)
	partial := task("partial", nil, []rt.DataLabel{{Name: "later", SizeBytes: 256}})
	data, plans := computePlan(context.Background(), phaseSnapshot{tasks: []rt.CECKube{*a, *b, *partial}}, nil)
	count := 0
	for _, p := range plans {
		if p.ready {
			count++
		}
	}
	if len(data) != 4 || count != 1 || len(plans) != 2 {
		t.Fatalf("%+v %+v", data, plans)
	}
}
func TestMissingPeersDoNotBlockTaskDeployment(t *testing.T) {
	ctx := context.Background()
	a, _ := pair()
	scheme := runtime.NewScheme()
	rt.AddToScheme(scheme)
	appsv1.AddToScheme(scheme)
	corev1.AddToScheme(scheme)
	c := fake.NewClientBuilder().WithScheme(scheme).WithStatusSubresource(&rt.CECKube{}).WithObjects(a).Build()
	r := &RTTCReconciler{Client: c, Scheme: scheme}
	req := ctrl.Request{NamespacedName: types.NamespacedName{Namespace: a.Namespace, Name: a.Name}}
	if _, e := r.Reconcile(ctx, req); e != nil {
		t.Fatal(e)
	}
	dep := &appsv1.Deployment{}
	if e := c.Get(ctx, types.NamespacedName{Namespace: "cec", Name: "rt-source"}, dep); e != nil {
		t.Fatal(e)
	}
	if len(dep.Spec.Template.Spec.InitContainers) != 1 || dep.Spec.Template.Spec.InitContainers[0].Args[0] != "cec" {
		t.Fatal("SHM scope depends on a chain")
	}
	groups := components([]rt.CECKube{*a})
	if len(groups) != 1 || groups[0].resolved || groups[0].reason != "PendingPeers" {
		t.Fatalf("%+v", groups)
	}
	data, _ := computePlan(ctx, phaseSnapshot{tasks: []rt.CECKube{*a}}, nil)
	if len(data) != 0 {
		t.Fatal("fabricated a phase for a partial graph")
	}
}
func TestIndependentContractsBecomePhaseReady(t *testing.T) {
	a, b := pair()
	ready(a)
	ready(b)
	s := phaseSnapshot{tasks: []rt.CECKube{*a, *b}}
	data, p := computePlan(context.Background(), s, nil)
	id := rt.RuntimeID(a.Namespace, a.UID, a.Name)
	if len(p) != 1 || !p[0].ready || data[id+".phase"] != "17000" {
		t.Fatalf("%+v %+v", data, p)
	}
	before := (&RTTCReconciler{}).deploymentFor(a)
	a.Spec.Timing.WCRTUs = 5000
	a.Generation++
	after := (&RTTCReconciler{}).deploymentFor(a)
	if !reflect.DeepEqual(before.Spec, after.Spec) {
		t.Fatal("WCRT-only edit rolls a Pod")
	}
	held, plans := computePlan(context.Background(), phaseSnapshot{tasks: []rt.CECKube{*a, *b}}, data)
	if plans[0].ready || !reflect.DeepEqual(data, held) {
		t.Fatal("new timing was applied before active contract selection")
	}
	ready(a)
	next, p := computePlan(context.Background(), phaseSnapshot{tasks: []rt.CECKube{*a, *b}}, held)
	if !p[0].ready || next[id+".phase"] != "15000" {
		t.Fatalf("%+v", next)
	}
}
func TestRecreateKeepsOldContractUntilReady(t *testing.T) {
	a, b := pair()
	ready(a)
	ready(b)
	old := a.Status.ActiveContract
	a.Spec.Image = "source:v2"
	a.Spec.Timing.WCRTUs = 5000
	a.Generation++
	_, plans := computePlan(context.Background(), phaseSnapshot{tasks: []rt.CECKube{*a, *b}}, map[string]string{rt.RuntimeID(a.Namespace, a.UID, a.Name) + ".period": "20", rt.RuntimeID(a.Namespace, a.UID, a.Name) + ".phase": "17000"})
	if plans[0].ready || old.Timing.WCRTUs != 3000 {
		t.Fatal("desired spec replaced the active snapshot")
	}
	dep := (&RTTCReconciler{}).deploymentFor(a)
	if dep.Spec.Strategy.Type != appsv1.RecreateDeploymentStrategyType {
		t.Fatal("rolling was enabled")
	}
}
func TestConflictingEndpointsAreRejected(t *testing.T) {
	a, b := pair()
	if e := compatible(a, []rt.CECKube{*a, *b}); e != nil {
		t.Fatal(e)
	}
	dup := task("another-source", nil, a.Spec.DataLabel.Writes)
	if e := compatible(dup, []rt.CECKube{*a, *b, *dup}); e == nil {
		t.Fatal("second writer accepted")
	}
	b.Spec.DataLabel.Reads[0].SizeBytes = 128
	if e := compatible(b, []rt.CECKube{*a, *b}); e == nil {
		t.Fatal("size mismatch accepted")
	}
}
func TestReadyPodSelectsActiveContract(t *testing.T) {
	ctx := context.Background()
	a, _ := pair()
	scheme := runtime.NewScheme()
	rt.AddToScheme(scheme)
	appsv1.AddToScheme(scheme)
	corev1.AddToScheme(scheme)
	p := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "source-pod", Namespace: "cec", Labels: map[string]string{rt.TaskUIDLabel: string(a.UID), rt.ManagedLabel: "true", rt.TaskNameLabel: a.Name}, Annotations: map[string]string{rt.SpecRevisionLabel: executionRevision(a.Spec)}}, Status: corev1.PodStatus{Phase: corev1.PodRunning, Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue}}}}
	c := fake.NewClientBuilder().WithScheme(scheme).WithStatusSubresource(&rt.CECKube{}).WithObjects(a, p).Build()
	r := &RTTCReconciler{Client: c, Scheme: scheme}
	if _, e := r.Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Namespace: "cec", Name: a.Name}}); e != nil {
		t.Fatal(e)
	}
	now := &rt.CECKube{}
	c.Get(ctx, types.NamespacedName{Namespace: "cec", Name: a.Name}, now)
	if !activeCurrent(now) || now.Status.ActivePod != "source-pod" || !meta.IsStatusConditionTrue(now.Status.Conditions, "ExecutionReady") {
		t.Fatalf("%+v", now.Status)
	}
}

func TestCPUAndPriorityAreLive(t *testing.T) {
	a, _ := pair()
	cpu, priority := int32(0), int32(50)
	a.Spec.Runtime.CPUID, a.Spec.Runtime.FIFOPriority = &cpu, &priority
	r := &RTTCReconciler{}
	initial := r.deploymentFor(a)
	cpu, priority = 6, 49
	got := r.deploymentFor(a)
	if !reflect.DeepEqual(initial.Spec.Template, got.Spec.Template) {
		t.Fatal("CPU/FIFO edit changed template")
	}
}
func TestDeclaredPhaseKeepsPodTemplate(t *testing.T) {
	a, _ := pair()
	b := (&RTTCReconciler{}).deploymentFor(a)
	phase := int64(1234)
	a.Spec.Timing.PhaseUs = &phase
	if err := validateTask(a); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(b.Spec.Template, (&RTTCReconciler{}).deploymentFor(a).Spec.Template) {
		t.Fatal("phase-only edit changed the Pod template")
	}
	phase = a.Spec.Timing.PeriodUs
	if err := validateTask(a); err == nil {
		t.Fatal("phase at period was accepted")
	}
}
