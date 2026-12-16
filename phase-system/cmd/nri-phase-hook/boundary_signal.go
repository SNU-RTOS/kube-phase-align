package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"strconv"
	"sync/atomic"
	"unsafe"

	"golang.org/x/sys/unix"
)

const invalidScheduling = ^uint64(0)

func (s requestedScheduling) token() uint64 {
	var cpu uint64
	if s.cpu != "" {
		id, _ := strconv.ParseUint(s.cpu, 10, 32)
		cpu = id + 1
	}
	return cpu<<8 | uint64(s.fifo)
}

func boundarySignalName(id string) string {
	return fmt.Sprintf("boundary-%x.v2", sha256.Sum256([]byte(id)))
}

func openBoundarySignal(path string, initialize bool) ([]byte, error) {
	flags := os.O_RDWR
	if initialize {
		flags |= os.O_CREATE
	}
	f, err := os.OpenFile(path, flags, 0644)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if initialize && info.Size() == 0 {
		if err := f.Truncate(8); err != nil {
			return nil, err
		}
	} else if info.Size() != 8 {
		return nil, fmt.Errorf("invalid boundary signal size: %d", info.Size())
	}
	return unix.Mmap(int(f.Fd()), 0, 8, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
}

func publishBoundarySignal(mapping []byte, value uint64) {
	if len(mapping) != 0 {
		token := (*uint64)(unsafe.Pointer(&mapping[0]))
		if atomic.LoadUint64(token) != value {
			atomic.StoreUint64(token, value)
		}
	}
}

func (l *liveCPU) publishPending(task *runningTask) {
	task.mu.Lock()
	defer task.mu.Unlock()
	desired, err := l.desired(task.ref)
	if err != nil {
		publishBoundarySignal(task.signal, invalidScheduling)
		return
	}
	if desired.generation < task.last.generation {
		desired = task.last
	}
	publishBoundarySignal(task.signal, desired.token())
}

func (l *liveCPU) publishPendingForRunningTasks() {
	l.mu.Lock()
	tasks := make([]*runningTask, 0, len(l.running))
	for _, task := range l.running {
		tasks = append(tasks, task)
	}
	l.mu.Unlock()
	for _, task := range tasks {
		l.publishPending(task)
	}
}
