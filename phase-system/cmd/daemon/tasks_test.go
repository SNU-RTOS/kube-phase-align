package main

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"github.com/SNU-RTOS/RTACC/pkg/control"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/dynamic/fake"
)

func TestCECKubeWatchPublishesChanges(t *testing.T) {
	create := func(name, node string) *unstructured.Unstructured {
		return &unstructured.Unstructured{Object: map[string]any{
			"apiVersion": "scheduling.cecoperator.io/v1", "kind": "CECKube",
			"metadata": map[string]any{"name": name, "namespace": "cec", "uid": name},
			"spec": map[string]any{"runtime": map[string]any{"nodeName": node},
				"timing": map[string]any{"phaseUs": int64(0), "periodUs": int64(100000)}},
		}}
	}
	task := create("tracking", "ava")
	client := fake.NewSimpleDynamicClient(runtime.NewScheme(), task, create("remote", "other-node"))
	region, err := control.OpenWriter(filepath.Join(t.TempDir(), "control.v1"))
	if err != nil {
		t.Fatal(err)
	}
	defer region.Close()
	d := &PhaseDaemon{clientset: client, namespace: "cec", nodeName: "ava", control: region}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := d.startTaskInformer(ctx); err != nil {
		t.Fatal(err)
	}
	id := rt.RuntimeID("cec", task.GetUID(), "tracking")
	wait := func(expected int, present bool, generation uint32) {
		t.Helper()
		for {
			d.phasesMutex.RLock()
			phase, exists := d.phases[id]
			matched := phase == expected && exists == present && d.cacheGeneration == generation && len(d.phases) <= 1 && (!exists || d.periods[id] == 100)
			d.phasesMutex.RUnlock()
			if matched && region.Generation() == generation {
				return
			}
			select {
			case <-ctx.Done():
				t.Fatalf("phase did not converge to %d", expected)
			case <-time.After(5 * time.Millisecond):
			}
		}
	}
	wait(0, true, 1)
	if err := unstructured.SetNestedField(task.Object, int64(18000), "spec", "timing", "phaseUs"); err != nil {
		t.Fatal(err)
	}
	if _, err := client.Resource(realtimeTasks).Namespace("cec").Update(ctx, task, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
	wait(18000, true, 2)
	if err := client.Resource(realtimeTasks).Namespace("cec").Delete(ctx, "tracking", metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	wait(0, false, 3)
}
