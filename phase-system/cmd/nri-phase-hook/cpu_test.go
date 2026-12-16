package main

import (
	"context"
	"testing"
	"time"

	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"github.com/containerd/nri/pkg/api"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/tools/cache"
)

func TestStartupReadsCurrentCRAndConfiguresFIFO(t *testing.T) {
	const ns = "cec"
	const name = "tracking"
	uid := "task-uid"
	task := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "scheduling.cecoperator.io/v1", "kind": "CECKube",
		"metadata": map[string]any{"name": name, "namespace": ns, "uid": uid, "generation": int64(6)},
		"spec":     map[string]any{"runtime": map[string]any{"nodeName": "ava", "cpuID": int64(0), "fifoPriority": int64(49)}},
	}}
	other := task.DeepCopy()
	if err := unstructured.SetNestedField(other.Object, int64(7), "spec", "runtime", "cpuID"); err != nil {
		t.Fatal(err)
	}
	l := &liveCPU{node: "ava", store: cache.NewStore(cache.MetaNamespaceKeyFunc), client: fake.NewSimpleDynamicClient(runtime.NewScheme(), task), running: map[int]*runningTask{}}
	if err := l.store.Add(other); err != nil {
		t.Fatal(err)
	}
	p := &PhaseHookPlugin{targetNamespace: ns, fifoHookPath: "/opt/hook", controlSource: t.TempDir(), cpu: l}
	pod := &api.PodSandbox{Namespace: ns, Id: "pod", Labels: map[string]string{
		"type": "task", rt.ManagedLabel: "true", rt.TaskNameLabel: name, rt.TaskUIDLabel: uid, rt.RuntimeIDLabel: rt.RuntimeID(ns, task.GetUID(), name),
	}, Annotations: map[string]string{"scheduling.cecoperator.io/task-container": name}}
	c := &api.Container{Id: "container", Name: name}
	adjust, _, err := p.CreateContainer(context.Background(), pod, c)
	if err != nil {
		t.Fatal(err)
	}
	if cpus := adjust.GetLinux().GetResources().GetCpu().GetCpus(); cpus != "0" {
		t.Fatalf("startup used stale cpuset %q", cpus)
	}
	hooks := adjust.GetHooks().GetCreateRuntime()
	if len(hooks) != 1 || hooks[0].GetArgs()[2] != "49" {
		t.Fatalf("missing FIFO hook: %v", hooks)
	}
	if l.starting[c.GetId()].generation != 6 {
		t.Fatal("startup generation was not retained")
	}
	if _, _, err := l.applyBoundary(1234, nil); err == nil {
		t.Fatal("unregistered peer permitted")
	}
}

func TestBoundaryWaitsForPostStart(t *testing.T) {
	l := &liveCPU{running: map[int]*runningTask{}, registered: make(chan struct{})}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	waiting := make(chan bool, 1)
	go func() { waiting <- l.awaitRegistration(ctx, 42) }()
	l.mu.Lock()
	l.running[42] = &runningTask{pid: 42}
	close(l.registered)
	l.registered = make(chan struct{})
	l.mu.Unlock()
	if !<-waiting {
		t.Fatal("waiting peer missed PostStart registration")
	}
	cancel()
	if l.awaitRegistration(ctx, 43) {
		t.Fatal("unknown peer accepted")
	}
}
