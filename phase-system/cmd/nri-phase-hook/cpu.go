package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strconv"
	"sync"

	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"github.com/containerd/nri/pkg/api"
	"golang.org/x/sys/unix"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/dynamic/dynamicinformer"
	"k8s.io/client-go/tools/cache"
)

type taskCPU struct {
	namespace, name, uid, runtimeID string
}

type liveCPU struct {
	node       string
	store      cache.Store
	mu         sync.Mutex
	running    map[int]*runningTask
	starting   map[string]requestedScheduling
	registered chan struct{}
	client     dynamic.Interface
}

func managedTask(pod *api.PodSandbox, c *api.Container, namespace string) (taskCPU, bool) {
	labels := pod.GetLabels()
	name := labels[rt.TaskNameLabel]
	uid := labels[rt.TaskUIDLabel]
	runtimeID := labels[rt.RuntimeIDLabel]
	if pod.GetNamespace() != namespace || labels[rt.ManagedLabel] != "true" || name == "" ||
		uid == "" || runtimeID == "" || c.GetName() != pod.GetAnnotations()["scheduling.cecoperator.io/task-container"] ||
		c.GetName() != name || c.GetId() == "" {
		return taskCPU{}, false
	}
	return taskCPU{namespace, name, uid, runtimeID}, true
}

func startCPUWatch(ctx context.Context, client dynamic.Interface, namespace, node string) (*liveCPU, error) {
	factory := dynamicinformer.NewFilteredDynamicSharedInformerFactory(client, 0, namespace, nil)
	informer := factory.ForResource(rt.GroupVersion.WithResource(rt.ResourcePlural)).Informer()
	live := &liveCPU{node: node, store: informer.GetStore(), running: map[int]*runningTask{}, starting: map[string]requestedScheduling{}, registered: make(chan struct{}), client: client}
	changed := make(chan struct{}, 1)
	enqueue := func(any) {
		select {
		case changed <- struct{}{}:
		default:
		}
	}
	if _, err := informer.AddEventHandler(cache.ResourceEventHandlerFuncs{
		AddFunc: enqueue, UpdateFunc: func(_, obj any) { enqueue(obj) }, DeleteFunc: enqueue,
	}); err != nil {
		return nil, err
	}
	factory.Start(ctx.Done())
	if !cache.WaitForCacheSync(ctx.Done(), informer.HasSynced) {
		return nil, fmt.Errorf("CECKube CPU informer did not sync")
	}
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-changed:
				live.publishPendingForRunningTasks()
			}
		}
	}()
	return live, nil
}

type requestedScheduling struct {
	periodUs   int64
	cpu        string
	fifo       uint32
	generation int64
}

func (l *liveCPU) desired(task taskCPU) (requestedScheduling, error) {
	obj, found, err := l.store.GetByKey(task.namespace + "/" + task.name)
	if err != nil || !found {
		return requestedScheduling{}, fmt.Errorf("CECKube %s is unavailable", task.name)
	}
	return l.settings(task, obj.(*unstructured.Unstructured))
}

func (l *liveCPU) startup(ctx context.Context, task taskCPU) (requestedScheduling, error) {
	cr, err := l.client.Resource(rt.GroupVersion.WithResource(rt.ResourcePlural)).Namespace(task.namespace).Get(ctx, task.name, metav1.GetOptions{})
	if err != nil {
		return requestedScheduling{}, err
	}
	return l.settings(task, cr)
}

func (l *liveCPU) settings(task taskCPU, cr *unstructured.Unstructured) (requestedScheduling, error) {
	node, _, _ := unstructured.NestedString(cr.Object, "spec", "runtime", "nodeName")
	if cr.GetDeletionTimestamp() != nil || node != l.node || string(cr.GetUID()) != task.uid ||
		rt.RuntimeID(cr.GetNamespace(), cr.GetUID(), cr.GetName()) != task.runtimeID {
		return requestedScheduling{}, fmt.Errorf("CECKube %s identity or node does not match", task.name)
	}
	cpu, present, err := unstructured.NestedInt64(cr.Object, "spec", "runtime", "cpuID")
	if err != nil || cpu < 0 || cpu > 2147483647 {
		return requestedScheduling{}, fmt.Errorf("invalid logical CPU for CECKube %s", task.name)
	}
	fifo, setFIFO, err := unstructured.NestedInt64(cr.Object, "spec", "runtime", "fifoPriority")
	if err != nil || (setFIFO && (fifo < 1 || fifo > 99)) {
		return requestedScheduling{}, fmt.Errorf("invalid FIFO priority for CECKube %s", task.name)
	}
	result := requestedScheduling{fifo: uint32(fifo), generation: cr.GetGeneration()}
	if deployment, _, _ := unstructured.NestedString(cr.Object, "spec", "deploymentName"); deployment != "" {
		period, present, err := unstructured.NestedInt64(cr.Object, "spec", "timing", "periodUs")
		if err != nil || !present || period <= 0 {
			return requestedScheduling{}, fmt.Errorf("invalid fixed period for CECKube %s", task.name)
		}
		result.periodUs = period
	}
	if present {
		result.cpu = strconv.FormatInt(cpu, 10)
	}
	return result, nil
}

func cpuResources(cpu string) *api.LinuxResources {
	return &api.LinuxResources{Cpu: &api.LinuxCPU{Cpus: cpu}}
}

func (l *liveCPU) recordStartup(id string, settings requestedScheduling) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.starting == nil {
		l.starting = map[string]requestedScheduling{}
	}
	l.starting[id] = settings
}

func (p *PhaseHookPlugin) remember(pod *api.PodSandbox, container *api.Container) {
	if p.cpu == nil {
		return
	}
	task, ok := managedTask(pod, container, p.targetNamespace)
	if !ok {
		return
	}
	p.cpu.mu.Lock()
	pid := int(container.GetPid())
	birth, err := processBirth(pid)
	if pid <= 1 || err != nil {
		p.cpu.mu.Unlock()
		log.Printf("Unable to register boundary: container=%s PID=%d: %v", container.GetId(), pid, err)
		return
	}
	if existing := p.cpu.running[pid]; existing != nil && existing.containerID == container.GetId() && existing.birth == birth {
		p.cpu.mu.Unlock()
		return
	}
	path := p.signalPath(container.GetId())
	mapping, err := openBoundarySignal(path, false)
	if err != nil {
		p.cpu.mu.Unlock()
		log.Printf("Unable to map release signal for container %s: %v", container.GetId(), err)
		return
	}
	if existing := p.cpu.running[pid]; existing != nil {
		existing.closeSignal()
	}
	running := &runningTask{ref: task, containerID: container.GetId(), pid: pid, birth: birth, last: p.cpu.starting[container.GetId()], signal: mapping}
	p.cpu.running[pid] = running
	delete(p.cpu.starting, container.GetId())
	if p.cpu.registered != nil {
		close(p.cpu.registered)
	}
	p.cpu.registered = make(chan struct{})
	p.cpu.mu.Unlock()
	p.cpu.publishPending(running)
}

func (p *PhaseHookPlugin) signalPath(id string) string {
	source := p.controlSource
	if source == "" {
		source = DefaultControlSource
	}
	return filepath.Join(source, boundarySignalName(id))
}

func (t *runningTask) closeSignal() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.signal != nil {
		_ = unix.Munmap(t.signal)
		t.signal = nil
	}
}

func (p *PhaseHookPlugin) PostStartContainer(_ context.Context, pod *api.PodSandbox, container *api.Container) error {
	p.remember(pod, container)
	return nil
}

func (p *PhaseHookPlugin) RemoveContainer(_ context.Context, _ *api.PodSandbox, container *api.Container) error {
	if p.cpu != nil {
		p.cpu.mu.Lock()
		defer p.cpu.mu.Unlock()
		delete(p.cpu.starting, container.GetId())
		for pid, task := range p.cpu.running {
			if task.containerID == container.GetId() {
				task.closeSignal()
				delete(p.cpu.running, pid)
			}
		}
		if err := os.Remove(p.signalPath(container.GetId())); err != nil && !os.IsNotExist(err) {
			log.Printf("Unable to remove release signal for container %s: %v", container.GetId(), err)
		}
	}
	return nil
}

func (p *PhaseHookPlugin) StopContainer(ctx context.Context, pod *api.PodSandbox, container *api.Container) ([]*api.ContainerUpdate, error) {
	return nil, p.RemoveContainer(ctx, pod, container)
}

func (p *PhaseHookPlugin) Synchronize(_ context.Context, pods []*api.PodSandbox, containers []*api.Container) ([]*api.ContainerUpdate, error) {
	byID := map[string]*api.PodSandbox{}
	for _, pod := range pods {
		byID[pod.GetId()] = pod
	}
	for _, container := range containers {
		if pod := byID[container.GetPodSandboxId()]; pod != nil && container.GetState() == api.ContainerState_CONTAINER_RUNNING {
			p.remember(pod, container)
		}
	}
	return nil, nil
}
