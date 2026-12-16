package main

import (
	"context"
	"fmt"
	"log"
	"math"

	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/client-go/dynamic/dynamicinformer"
	"k8s.io/client-go/tools/cache"
)

var realtimeTasks = rt.GroupVersion.WithResource(rt.ResourcePlural)

func taskSchedule(objects []any, node string) (map[string]int, map[string]int) {
	phases := map[string]int{}
	periods := map[string]int{}
	for _, obj := range objects {
		task := obj.(*unstructured.Unstructured)
		targetNode, _, _ := unstructured.NestedString(task.Object, "spec", "runtime", "nodeName")
		if targetNode != node || task.GetDeletionTimestamp() != nil {
			continue
		}
		phase, hasPhase, phaseErr := unstructured.NestedInt64(task.Object, "spec", "timing", "phaseUs")
		if !hasPhase && phaseErr == nil {
			continue
		}
		period, _, periodErr := unstructured.NestedInt64(task.Object, "spec", "timing", "periodUs")
		if task.GetUID() == "" || phaseErr != nil || periodErr != nil || period <= 0 || period%1000 != 0 || phase < 0 || phase >= period || period > math.MaxInt64/1000 || int64(int(phase)) != phase || int64(int(period/1000)) != period/1000 {
			log.Printf("Invalid declared phase or period for CECKube %s/%s", task.GetNamespace(), task.GetName())
			continue
		}
		id := rt.RuntimeID(task.GetNamespace(), task.GetUID(), task.GetName())
		phases[id], periods[id] = int(phase), int(period/1000)
	}
	return phases, periods
}

func (d *PhaseDaemon) startTaskInformer(ctx context.Context) error {
	factory := dynamicinformer.NewFilteredDynamicSharedInformerFactory(d.clientset, 0, d.namespace, nil)
	informer := factory.ForResource(realtimeTasks).Informer()
	reconcile := func() {
		phases, periods := taskSchedule(informer.GetStore().List(), d.nodeName)
		if err := d.applySchedule(phases, periods); err != nil {
			log.Printf("Rejected CECKube phase snapshot: %v", err)
		}
	}
	handler, err := informer.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc:    func(any) { reconcile() },
		UpdateFunc: func(any, any) { reconcile() },
		DeleteFunc: func(any) { reconcile() },
	})
	if err != nil {
		return fmt.Errorf("register CECKube handler: %w", err)
	}
	factory.Start(ctx.Done())
	if !cache.WaitForCacheSync(ctx.Done(), informer.HasSynced, handler.HasSynced) {
		return fmt.Errorf("CECKube informer failed to synchronize")
	}
	return nil
}
