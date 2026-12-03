package main

import (
	"context"
	"fmt"
	"github.com/containerd/nri/pkg/api"
	"github.com/containerd/nri/pkg/stub"
	"log"
	"os"
	"strings"
)

const (
	DefaultLDPreloadPath = "/opt/nri/hooks/libphase_hook.so"
	DefaultControlSource = "/dev/shm/rtacc-phase"
	DefaultControlMount  = "/run/rtacc-phase"
	ModeLDPreload        = "ld-preload"
)

type PhaseHookPlugin struct{ mode, ldPreloadPath, targetNamespace string }

func (p *PhaseHookPlugin) Configure(context.Context, string, string, string) (stub.EventMask, error) {
	return 0, nil
}
func (p *PhaseHookPlugin) CreateContainer(_ context.Context, pod *api.PodSandbox, c *api.Container) (*api.ContainerAdjustment, []*api.ContainerUpdate, error) {
	if pod.GetNamespace() != p.targetNamespace || pod.GetLabels()["type"] != "task" {
		return nil, nil, nil
	}
	if task := pod.GetAnnotations()["rtacc.io/task-container"]; task != "" && c.GetName() != task {
		return nil, nil, nil
	}
	id := pod.GetLabels()["rtacc.io/runtime-id"]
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
	adjust.AddEnv("TASK_NAME", id)
	adjust.AddEnv("LD_PRELOAD", ld)
	adjust.AddMount(&api.Mount{Source: path, Destination: path, Type: "bind", Options: []string{"ro", "bind"}})
	adjust.AddMount(&api.Mount{Source: DefaultControlSource, Destination: DefaultControlMount, Type: "bind", Options: []string{"ro", "bind"}})
	return adjust, nil, nil
}
func main() {
	ns := os.Getenv("TARGET_NAMESPACE")
	if ns == "" {
		ns = "rtacc"
	}
	p := &PhaseHookPlugin{mode: ModeLDPreload, ldPreloadPath: DefaultLDPreloadPath, targetNamespace: ns}
	s, e := stub.New(p)
	if e != nil {
		log.Fatal(e)
	}
	if e = s.Run(context.Background()); e != nil {
		log.Fatal(e)
	}
}
