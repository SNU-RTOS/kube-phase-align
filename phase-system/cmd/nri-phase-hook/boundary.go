package main

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/containerd/nri/pkg/api"
	"github.com/containerd/nri/pkg/stub"
	"golang.org/x/sys/unix"
)

const boundaryVersion = 2

type runningTask struct {
	ref         taskCPU
	containerID string
	pid         int
	birth       string
	last        requestedScheduling
	signal      []byte
	mu          sync.Mutex
}

func processBirth(pid int) (string, error) {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return "", err
	}
	close := strings.LastIndexByte(string(data), ')')
	if close < 0 {
		return "", fmt.Errorf("invalid stat for %d", pid)
	}
	fields := strings.Fields(string(data[close+1:]))
	if len(fields) < 20 || fields[0] == "Z" || fields[0] == "X" {
		return "", fmt.Errorf("invalid or exited thread %d", pid)
	}
	return fields[19], nil
}

func (t *runningTask) checkIdentity() error {
	birth, err := processBirth(t.pid)
	if err != nil || birth != t.birth {
		return fmt.Errorf("container %s lost its registered init PID %d", t.containerID, t.pid)
	}
	return nil
}

func peerPID(conn *net.UnixConn) (int, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *unix.Ucred
	var socketErr error
	if err := raw.Control(func(fd uintptr) { cred, socketErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED) }); err != nil {
		return 0, err
	}
	if socketErr != nil {
		return 0, socketErr
	}
	return int(cred.Pid), nil
}

// The initial release can arrive before the runtime's PostStart event.
func (l *liveCPU) awaitRegistration(ctx context.Context, pid int) bool {
	for {
		l.mu.Lock()
		task, appeared := l.running[pid], l.registered
		l.mu.Unlock()
		if task != nil {
			return true
		}
		select {
		case <-appeared:
		case <-ctx.Done():
			return false
		}
	}
}

func (l *liveCPU) applyBoundary(pid int, runtime stub.Stub) (bool, uint64, error) {
	l.mu.Lock()
	task := l.running[pid]
	l.mu.Unlock()
	if task == nil {
		return false, 0, fmt.Errorf("PID %d is not a registered managed init", pid)
	}
	task.mu.Lock()
	defer task.mu.Unlock()
	if err := task.checkIdentity(); err != nil {
		return false, 0, err
	}
	desired, err := l.desired(task.ref)
	if err != nil {
		return false, 0, err
	}

	// The informer may briefly lag behind the direct GET used at startup.
	if desired.generation < task.last.generation {
		desired = task.last
	}

	var affinity unix.CPUSet
	if err = unix.SchedGetaffinity(pid, &affinity); err != nil {
		return false, 0, err
	}
	attr, err := unix.SchedGetAttr(pid, 0)
	if err != nil {
		return false, 0, err
	}

	cpu := -1
	changed := false
	if desired.cpu != "" {
		cpu, _ = strconv.Atoi(desired.cpu)
		if !affinity.IsSet(cpu) || affinity.Count() != 1 {
			began := time.Now()
			failed, err := runtime.UpdateContainers([]*api.ContainerUpdate{{ContainerId: task.containerID,
				Linux: &api.LinuxContainerUpdate{Resources: cpuResources(desired.cpu)}}})
			if err != nil || len(failed) != 0 {
				return false, 0, fmt.Errorf("cpuset application failed for %s CPU=%d: %v (failed=%d)", task.containerID, cpu, err, len(failed))
			}
			log.Printf("Boundary cpuset response: container=%s elapsed=%v", task.containerID, time.Since(began))
			changed = true
		}
	}
	if err := task.checkIdentity(); err != nil {
		return false, 0, err
	}
	if desired.fifo != 0 && (attr.Policy != unix.SCHED_FIFO || attr.Priority != desired.fifo) {
		if err := unix.SchedSetAttr(pid, &unix.SchedAttr{Policy: unix.SCHED_FIFO, Priority: desired.fifo}, 0); err != nil {
			return false, 0, fmt.Errorf("FIFO application on PID %d: %w", pid, err)
		}
		changed = true
	}
	if cpu >= 0 {
		if err := unix.SchedGetaffinity(pid, &affinity); err != nil || !affinity.IsSet(cpu) || affinity.Count() != 1 {
			return false, 0, fmt.Errorf("effective cpuset verification for PID %d CPU=%d: %v", pid, cpu, err)
		}
	}
	if desired.fifo != 0 {
		attr, err = unix.SchedGetAttr(pid, 0)
		if err != nil || attr.Policy != unix.SCHED_FIFO || attr.Priority != desired.fifo {
			return false, 0, fmt.Errorf("effective FIFO verification for PID %d priority=%d: %v", pid, desired.fifo, err)
		}
	}
	if err := task.checkIdentity(); err != nil {
		return false, 0, err
	}
	task.last = desired
	publishBoundarySignal(task.signal, desired.token())
	if changed {
		log.Printf("Boundary applied: container=%s pid=%d generation=%d CPU=%s FIFO=%d", task.containerID, pid, desired.generation, desired.cpu, desired.fifo)
	}
	return changed, desired.token(), nil
}

func (l *liveCPU) serveBoundary(ctx context.Context, runtime stub.Stub, path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	// Only remove a stale socket. A listening instance owns its existing socket.
	conn, err := net.DialTimeout("unixpacket", path, 50*time.Millisecond)
	if err == nil {
		conn.Close()
		return fmt.Errorf("another coordinator is listening on %s", path)
	}
	if info, err := os.Lstat(path); err == nil && info.Mode()&os.ModeSocket != 0 {
		if err := os.Remove(path); err != nil {
			return err
		}
	}
	listener, err := net.ListenUnix("unixpacket", &net.UnixAddr{Name: path, Net: "unixpacket"})
	if err != nil {
		return err
	}
	if err := os.Chmod(path, 0666); err != nil {
		listener.Close()
		return err
	}
	go func() { <-ctx.Done(); listener.Close() }()
	go func() {
		for {
			conn, err := listener.AcceptUnix()
			if err != nil {
				return
			}
			go func(conn *net.UnixConn) {
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
				pid, err := peerPID(conn)
				if err != nil {
					return
				}
				var request [1]byte
				if _, err := io.ReadFull(conn, request[:]); err != nil || request[0] != boundaryVersion {
					return
				}
				wait, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
				registered := l.awaitRegistration(wait, pid)
				cancel()
				if !registered {
					log.Printf("Boundary rejected: PID=%d did not register in time", pid)
					_, _ = conn.Write([]byte{0})
					return
				}
				changed, applied, err := l.applyBoundary(pid, runtime)
				if err != nil {
					log.Printf("Boundary rejected: PID=%d: %v", pid, err)
					_, _ = conn.Write([]byte{0})
					return
				}
				var reply [9]byte
				reply[0] = 1
				if changed {
					reply[0]++
				}
				binary.LittleEndian.PutUint64(reply[1:], applied)
				_, _ = conn.Write(reply[:])
			}(conn)
		}
	}()
	return nil
}
