package main

import (
	"context"
	"fmt"
	"github.com/containerd/nri/pkg/api"
	"github.com/containerd/nri/pkg/stub"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	DefaultLDPreloadPath = "/opt/cec/nri/hooks/libphase_hook.so"
	DefaultControlSource = "/dev/shm/cec-phase"
	DefaultControlMount  = "/run/rtacc-phase"
	ModeLDPreload        = "ld-preload"
)

type PhaseHookPlugin struct {
	mode, ldPreloadPath, targetNamespace, controlSource, fifoHookPath string
	cpu                                                               *liveCPU
}

func (p *PhaseHookPlugin) Configure(context.Context, string, string, string) (stub.EventMask, error) {
	return 0, nil
}
func (p *PhaseHookPlugin) CreateContainer(ctx context.Context, pod *api.PodSandbox, c *api.Container) (*api.ContainerAdjustment, []*api.ContainerUpdate, error) {
	if pod.GetNamespace() != p.targetNamespace || pod.GetLabels()["type"] != "task" {
		return nil, nil, nil
	}
	if task := pod.GetAnnotations()["scheduling.cecoperator.io/task-container"]; task != "" && c.GetName() != task {
		return nil, nil, nil
	}
	id := pod.GetLabels()["scheduling.cecoperator.io/runtime-id"]
	if id == "" {
		return nil, nil, fmt.Errorf("RT task missing runtime identity")
	}
	path := p.ldPreloadPath
	if path == "" {
		path = DefaultLDPreloadPath
	}
	ld := path
	for _, env := range c.Env {
		if strings.HasPrefix(env, "LD_PRELOAD=") {
			old := strings.TrimPrefix(env, "LD_PRELOAD=")
			if old != "" && old != path {
				ld += ":" + old
			}
		}
	}
	adjust := &api.ContainerAdjustment{}
	source := p.controlSource
	if source == "" {
		source = DefaultControlSource
	}
	taskRef, managed := managedTask(pod, c, p.targetNamespace)
	if managed && p.cpu != nil {
		start, cancel := context.WithTimeout(ctx, time.Second)
		defer cancel()
		settings, err := p.cpu.startup(start, taskRef)
		if err != nil {
			return nil, nil, err
		}
		if settings.cpu != "" {
			adjust.Linux = &api.LinuxContainerAdjustment{Resources: cpuResources(settings.cpu)}
		}
		if settings.fifo != 0 {
			adjust.AddHooks(&api.Hooks{CreateRuntime: []*api.Hook{{Path: p.fifoHookPath,
				Args:    []string{p.fifoHookPath, c.GetId(), strconv.FormatUint(uint64(settings.fifo), 10)},
				Timeout: api.Int(3)}}})
		}
		// Compatible task images can check the declared period against their fixed period.
		if settings.periodUs > 0 {
			adjust.AddEnv("RTTC_PERIOD_US", strconv.FormatInt(settings.periodUs, 10))
		}
		signal := boundarySignalName(c.GetId())
		signalPath := filepath.Join(source, signal)
		mapping, err := openBoundarySignal(signalPath, true)
		if err != nil {
			return nil, nil, fmt.Errorf("create release boundary signal: %w", err)
		}
		publishBoundarySignal(mapping, settings.token())
		_ = unix.Munmap(mapping)
		p.cpu.recordStartup(c.GetId(), settings)
		adjust.AddEnv("RTTC_BOUNDARY_SOCKET", DefaultControlMount+"/boundary.v2.sock")
		adjust.AddEnv("RTTC_BOUNDARY_SIGNAL", DefaultControlMount+"/"+signal)
		adjust.AddEnv("RTTC_BOUNDARY_INITIAL", strconv.FormatUint(settings.token(), 10))
	}
	adjust.AddEnv("TASK_NAME", id)
	adjust.AddEnv("LD_PRELOAD", ld)
	adjust.AddMount(&api.Mount{Source: path, Destination: path, Type: "bind", Options: []string{"ro", "bind"}})
	adjust.AddMount(&api.Mount{Source: source, Destination: DefaultControlMount, Type: "bind", Options: []string{"ro", "bind"}})
	return adjust, nil, nil
}
func main() {
	ns := os.Getenv("TARGET_NAMESPACE")
	if ns == "" {
		ns = "cec"
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	node := os.Getenv("NODE_NAME")
	if node == "" {
		log.Fatal("NODE_NAME is required")
	}
	cfg, err := rest.InClusterConfig()
	if err != nil {
		log.Fatal(err)
	}
	client, err := dynamic.NewForConfig(cfg)
	if err != nil {
		log.Fatal(err)
	}
	cpu, err := startCPUWatch(ctx, client, ns, node)
	if err != nil {
		log.Fatal(err)
	}
	hook := os.Getenv("FIFO_HOOK_PATH")
	if hook == "" {
		hook = "/opt/cec/nri/hooks/fifo-runtime-hook"
	}
	p := &PhaseHookPlugin{mode: ModeLDPreload, ldPreloadPath: os.Getenv("LD_PRELOAD_PATH"), targetNamespace: ns,
		controlSource: os.Getenv("PHASE_CONTROL_SOURCE"), fifoHookPath: hook, cpu: cpu}
	s, e := stub.New(p)
	if e != nil {
		log.Fatal(e)
	}
	if e = s.Start(ctx); e != nil {
		log.Fatal(e)
	}
	controlSource := p.controlSource
	if controlSource == "" {
		controlSource = DefaultControlSource
	}
	if err := cpu.serveBoundary(ctx, s, filepath.Join(controlSource, "boundary.v2.sock")); err != nil {
		s.Stop()
		log.Fatal(err)
	}
	go func() { <-ctx.Done(); s.Stop() }()
	s.Wait()
}
