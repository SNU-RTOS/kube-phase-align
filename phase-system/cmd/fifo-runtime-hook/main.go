package main

import (
	"encoding/json"
	"io"
	"log"
	"os"
	"strconv"

	"golang.org/x/sys/unix"
)

func main() {
	if len(os.Args) != 3 {
		log.Fatal("usage: fifo-runtime-hook container-id priority")
	}
	priority, err := strconv.ParseUint(os.Args[2], 10, 8)
	if err != nil || priority < 1 || priority > 99 {
		log.Fatal("invalid FIFO priority")
	}
	var state struct {
		ID  string
		Pid int
	}
	if err := json.NewDecoder(io.LimitReader(os.Stdin, 1<<20)).Decode(&state); err != nil {
		log.Fatal(err)
	}
	if state.ID != os.Args[1] || state.Pid <= 1 {
		log.Fatal("unexpected OCI container identity")
	}
	if err := unix.SchedSetAttr(state.Pid, &unix.SchedAttr{Policy: unix.SCHED_FIFO, Priority: uint32(priority)}, 0); err != nil {
		log.Fatalf("set FIFO on OCI init: %v", err)
	}
	attr, err := unix.SchedGetAttr(state.Pid, 0)
	if err != nil || attr.Policy != unix.SCHED_FIFO || attr.Priority != uint32(priority) {
		log.Fatalf("verify FIFO on OCI init: %+v (%v)", attr, err)
	}
}
