/*
Copyright 2025.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"syscall"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/rest"

	"golang.org/x/sys/unix"

	"github.com/SNU-RTOS/RTACC/pkg/control"
	"github.com/SNU-RTOS/RTACC/pkg/protocol"
)

type PhaseDaemon struct {
	clientset dynamic.Interface
	namespace string
	nodeName  string

	phasesMutex     sync.RWMutex
	phases          map[string]int
	periods         map[string]int
	cacheGeneration uint32

	socketPath  string
	controlPath string
	control     *control.Region
	mockMode    bool
	done        chan struct{}
	stopOnce    sync.Once
}

func NewPhaseDaemon(namespace, socketPath, controlPath string, mockMode bool) (*PhaseDaemon, error) {
	var clientset dynamic.Interface
	if !mockMode {
		config, err := rest.InClusterConfig()
		if err != nil {
			return nil, fmt.Errorf("load in-cluster config: %w", err)
		}
		clientset, err = dynamic.NewForConfig(config)
		if err != nil {
			return nil, fmt.Errorf("create clientset: %w", err)
		}
	}
	return &PhaseDaemon{
		clientset: clientset, namespace: namespace,
		phases: make(map[string]int), periods: make(map[string]int),
		socketPath: socketPath, controlPath: controlPath,
		mockMode: mockMode, done: make(chan struct{}),
	}, nil
}

func (d *PhaseDaemon) Start(ctx context.Context) error {
	log.Printf("Phase Daemon starting (namespace=%s, socket=%s, control=%s, mockMode=%v)",
		d.namespace, d.socketPath, d.controlPath, d.mockMode)

	region, err := control.OpenWriter(d.controlPath)
	if err != nil {
		return err
	}
	d.control = region
	defer d.control.Close()
	d.cacheGeneration = region.Generation()

	if d.mockMode {
		d.publishExistingCache()
		log.Println("Running in mock mode - CECKube watch disabled")
	} else if err := d.startTaskInformer(ctx); err != nil {
		return err
	}

	go d.startUDSServer(ctx)
	<-d.done
	return nil
}

func (d *PhaseDaemon) Stop() {
	d.stopOnce.Do(func() { close(d.done) })
}

func parseConfigData(data map[string]string) (map[string]int, map[string]int, error) {
	phases := make(map[string]int)
	periods := make(map[string]int)
	for key, raw := range data {
		var target map[string]int
		var task string
		switch {
		case strings.HasSuffix(key, ".phase"):
			target, task = phases, strings.TrimSuffix(key, ".phase")
		case strings.HasSuffix(key, ".period"):
			target, task = periods, strings.TrimSuffix(key, ".period")
		default:
			continue
		}
		if task == "" {
			return nil, nil, fmt.Errorf("empty task name in key %q", key)
		}
		value, err := strconv.Atoi(strings.TrimSpace(raw))
		if err != nil {
			return nil, nil, fmt.Errorf("%s is not an integer: %w", key, err)
		}
		target[task] = value
	}
	if len(phases) == 0 {
		return nil, nil, fmt.Errorf("no task phase entries")
	}
	if len(phases) != len(periods) {
		return nil, nil, fmt.Errorf("phase/period entry counts differ (%d/%d)", len(phases), len(periods))
	}
	for task, phaseUs := range phases {
		periodMs, ok := periods[task]
		if !ok {
			return nil, nil, fmt.Errorf("task %s has no period", task)
		}
		if periodMs <= 0 {
			return nil, nil, fmt.Errorf("task %s has non-positive period %d ms", task, periodMs)
		}
		periodUs := int64(periodMs) * 1000
		if phaseUs < 0 || int64(phaseUs) >= periodUs {
			return nil, nil, fmt.Errorf("task %s phase %d us is outside [0,%d)", task, phaseUs, periodUs)
		}
	}
	for task := range periods {
		if _, ok := phases[task]; !ok {
			return nil, nil, fmt.Errorf("task %s has no phase", task)
		}
	}
	return phases, periods, nil
}

func (d *PhaseDaemon) applySchedule(phases, periods map[string]int) error {
	d.phasesMutex.Lock()
	for task, oldPeriod := range d.periods {
		if newPeriod, exists := periods[task]; exists && newPeriod != oldPeriod {
			d.phasesMutex.Unlock()
			return fmt.Errorf("runtime period change rejected for %s: %d -> %d ms", task, oldPeriod, newPeriod)
		}
	}
	if reflect.DeepEqual(d.phases, phases) && reflect.DeepEqual(d.periods, periods) {
		d.phasesMutex.Unlock()
		return nil
	}
	d.phases = phases
	d.periods = periods
	d.cacheGeneration++
	generation := d.cacheGeneration
	d.phasesMutex.Unlock()

	// Publish only after the complete cache is visible and its write lock is released.
	d.control.Publish(generation)
	log.Printf("Published CECKube phases: tasks=%d generation=%d", len(phases), generation)
	return nil
}

func (d *PhaseDaemon) publishExistingCache() {
	d.phasesMutex.Lock()
	d.cacheGeneration++
	generation := d.cacheGeneration
	count := len(d.phases)
	d.phasesMutex.Unlock()
	d.control.Publish(generation)
	log.Printf("Published mock cache: tasks=%d generation=%d", count, generation)
}

// LoadMockConfig accepts task:phase_us:period_ms entries separated by commas.
func (d *PhaseDaemon) LoadMockConfig(configStr string) error {
	data := make(map[string]string)
	for _, entry := range strings.Split(configStr, ",") {
		parts := strings.Split(strings.TrimSpace(entry), ":")
		if len(parts) != 3 {
			return fmt.Errorf("invalid mock entry %q", entry)
		}
		data[parts[0]+".phase"] = parts[1]
		data[parts[0]+".period"] = parts[2]
	}
	phases, periods, err := parseConfigData(data)
	if err != nil {
		return err
	}
	d.phases, d.periods = phases, periods
	return nil
}

func (d *PhaseDaemon) startUDSServer(ctx context.Context) {
	_ = os.Remove(d.socketPath)
	if err := os.MkdirAll(filepath.Dir(d.socketPath), 0755); err != nil {
		log.Fatalf("create socket directory: %v", err)
	}
	listener, err := net.Listen("unix", d.socketPath)
	if err != nil {
		log.Fatalf("listen on UDS: %v", err)
	}
	defer listener.Close()
	if err := os.Chmod(d.socketPath, 0666); err != nil {
		log.Fatalf("chmod socket: %v", err)
	}
	log.Printf("UDS server listening on %s", d.socketPath)
	for {
		conn, err := listener.Accept()
		if err != nil {
			select {
			case <-ctx.Done():
				return
			default:
				log.Printf("accept UDS connection: %v", err)
				continue
			}
		}
		go d.handleClient(conn)
	}
}

func (d *PhaseDaemon) handleClient(conn net.Conn) {
	defer conn.Close()
	request := make([]byte, protocol.RequestSize)
	if _, err := io.ReadFull(conn, request); err != nil {
		log.Printf("read UDS request: %v", err)
		return
	}
	taskName := strings.TrimRight(string(request), "\x00")

	// The lock protects only the coherent cache snapshot copy.
	d.phasesMutex.RLock()
	phaseUs, hasPhase := d.phases[taskName]
	periodMs, hasPeriod := d.periods[taskName]
	generation := d.cacheGeneration
	d.phasesMutex.RUnlock()

	if !hasPhase || !hasPeriod {
		log.Printf("Task %s not found in phase cache", taskName)
		d.sendResponse(conn, protocol.NewPhaseDaemonErrorResponse())
		return
	}
	tvSec, tvNsec := d.calculateActivationTime(phaseUs, periodMs)
	response := protocol.NewPhaseDaemonResponse(tvSec, tvNsec, uint64(phaseUs)*1000, generation)
	d.sendResponse(conn, response)
	log.Printf("Served task=%s generation=%d T0=%d.%09d phase=%dus period=%dms",
		taskName, generation, tvSec, tvNsec, phaseUs, periodMs)
}

func earliestFutureActivationUs(nowUs, phaseUs, periodUs int64) int64 {
	if nowUs < phaseUs {
		return phaseUs
	}
	return phaseUs + ((nowUs-phaseUs)/periodUs+1)*periodUs
}

func (d *PhaseDaemon) calculateActivationTime(phaseUs, periodMs int) (uint64, uint64) {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_MONOTONIC, &ts); err != nil {
		log.Printf("CLOCK_MONOTONIC failed: %v", err)
		return 0, 0
	}
	nowUs := int64(ts.Sec)*1_000_000 + int64(ts.Nsec)/1_000
	t0Us := earliestFutureActivationUs(nowUs, int64(phaseUs), int64(periodMs)*1_000)
	return uint64(t0Us / 1_000_000), uint64(t0Us%1_000_000) * 1_000
}

func (d *PhaseDaemon) sendResponse(conn net.Conn, response *protocol.PhaseDaemonResponse) {
	buf := make([]byte, protocol.ResponseSize)
	copy(buf[0:8], toBytes(response.TvSec))
	copy(buf[8:16], toBytes(response.TvNsec))
	copy(buf[16:20], toBytes(uint32(response.Status)))
	copy(buf[20:24], toBytes(response.Generation))
	copy(buf[24:32], toBytes(response.Phase))
	if _, err := conn.Write(buf); err != nil {
		log.Printf("write UDS response: %v", err)
	}
}

func toBytes(v interface{}) []byte {
	switch value := v.(type) {
	case uint64:
		return []byte{byte(value), byte(value >> 8), byte(value >> 16), byte(value >> 24),
			byte(value >> 32), byte(value >> 40), byte(value >> 48), byte(value >> 56)}
	case uint32:
		return []byte{byte(value), byte(value >> 8), byte(value >> 16), byte(value >> 24)}
	}
	return nil
}

func main() {
	namespace := flag.String("namespace", "cec", "Kubernetes namespace")
	nodeName := flag.String("node", "", "Linux worker node name (required with Kubernetes)")
	socketPath := flag.String("socket", protocol.PhaseDaemonSocket, "UDS socket path")
	controlPath := flag.String("control", control.DefaultPath, "shared generation mmap path")
	mockMode := flag.Bool("mock", false, "run without Kubernetes")
	mockConfig := flag.String("mock-config", "", "task:phase_us:period_ms entries")
	flag.Parse()

	if !*mockMode && *nodeName == "" {
		log.Fatal("-node is required with Kubernetes")
	}
	daemon, err := NewPhaseDaemon(*namespace, *socketPath, *controlPath, *mockMode)
	if err != nil {
		log.Fatalf("create daemon: %v", err)
	}
	daemon.nodeName = *nodeName
	if *mockMode {
		if *mockConfig == "" {
			log.Fatal("-mock-config is required in mock mode")
		}
		if err := daemon.LoadMockConfig(*mockConfig); err != nil {
			log.Fatalf("load mock config: %v", err)
		}
	}
	signalChannel := make(chan os.Signal, 1)
	signal.Notify(signalChannel, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		log.Printf("Received signal %v", <-signalChannel)
		daemon.Stop()
	}()
	if err := daemon.Start(context.Background()); err != nil {
		log.Fatalf("daemon: %v", err)
	}
}
