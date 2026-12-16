package main

import (
	"context"
	"testing"

	"github.com/containerd/nri/pkg/api"
)

func TestManagedPodUsesFrameworkRuntimeID(t *testing.T) {
	p := &PhaseHookPlugin{mode: ModeLDPreload, ldPreloadPath: DefaultLDPreloadPath, targetNamespace: "cec"}
	pod := &api.PodSandbox{Id: "p", Namespace: "cec", Labels: map[string]string{"type": "task", "app": "human-name", "scheduling.cecoperator.io/managed": "true", "scheduling.cecoperator.io/runtime-id": "r123"}}
	adjust, _, err := p.CreateContainer(context.Background(), pod, &api.Container{Id: "c"})
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, entry := range adjust.Env {
		if entry.Key == "TASK_NAME" && entry.Value == "r123" {
			found = true
		}
	}
	if !found {
		t.Fatalf("runtime identity not injected: %#v", adjust.Env)
	}
}

func TestManagedPodWithoutRuntimeIDFailsClosed(t *testing.T) {
	p := &PhaseHookPlugin{mode: ModeLDPreload, ldPreloadPath: DefaultLDPreloadPath, targetNamespace: "cec"}
	pod := &api.PodSandbox{Id: "p", Namespace: "cec", Labels: map[string]string{"type": "task", "app": "human-name", "scheduling.cecoperator.io/managed": "true"}}
	if _, _, err := p.CreateContainer(context.Background(), pod, &api.Container{Id: "c"}); err == nil {
		t.Fatal("expected managed Pod rejection")
	}
}

func TestInitContainerIsNotHooked(t *testing.T) {
	p := &PhaseHookPlugin{targetNamespace: "cec", ldPreloadPath: DefaultLDPreloadPath}
	pod := &api.PodSandbox{Namespace: "cec", Labels: map[string]string{"type": "task", "scheduling.cecoperator.io/runtime-id": "r1"}, Annotations: map[string]string{"scheduling.cecoperator.io/task-container": "control"}}
	a, _, e := p.CreateContainer(context.Background(), pod, &api.Container{Name: "shm-prepare"})
	if e != nil || a != nil {
		t.Fatalf("init unexpectedly hooked: %+v %v", a, e)
	}
	a, _, e = p.CreateContainer(context.Background(), pod, &api.Container{Name: "control"})
	if e != nil || a == nil || len(a.Mounts) != 2 {
		t.Fatalf("task injection missing: %+v %v", a, e)
	}
	for _, env := range a.Env {
		if env.Key == "RTACC_CPU_ID" || env.Key == "RTACC_FIFO_PRIORITY" {
			t.Fatal("placement injection remains")
		}
	}
}
