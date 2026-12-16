"""Exercise the release hook against a local v2 boundary server on Linux."""

import mmap
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile


PROBE = r"""
#include <stdio.h>
#include <time.h>

int main(void) {
    struct timespec target;
    clock_gettime(CLOCK_MONOTONIC, &target);
    target.tv_nsec += 150000000;
    if (target.tv_nsec >= 1000000000) {
        target.tv_sec++;
        target.tv_nsec -= 1000000000;
    }
    puts("sleep"); fflush(stdout);
    if (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL)) return 1;
    puts("READ");
    return 0;
}
"""


def check(library, scenario):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        source = root / "probe.c"
        source.write_text(PROBE)
        subprocess.run(["cc", str(source), "-o", str(root / "probe")], check=True)
        signal_path, socket_path = root / "signal", root / "socket"
        signal_path.write_bytes(struct.pack("=Q", 50))
        with signal_path.open("r+b") as signal, mmap.mmap(
            signal.fileno(), 8
        ) as state, socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as server:
            env = dict(os.environ, LD_PRELOAD=str(library),
                       RTTC_BOUNDARY_SOCKET=str(socket_path),
                       RTTC_BOUNDARY_SIGNAL=str(signal_path),
                       RTTC_BOUNDARY_INITIAL="50")
            listening = scenario not in {"unavailable", "unchanged-offline"}
            if listening:
                server.bind(str(socket_path))
                server.listen()
                server.settimeout(3)
            if scenario in {"before", "reject", "unavailable"}:
                struct.pack_into("=Q", state, 0, 49)
            with subprocess.Popen([root / "probe"], env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as process:
                assert process.stdout.readline().strip() == "sleep", scenario
                if scenario == "during":
                    struct.pack_into("=Q", state, 0, 49)
                if scenario in {"before", "during", "reject"}:
                    with server.accept()[0] as peer:
                        assert peer.recv(1) == b"\x02", scenario
                        reply = b"\x00" if scenario == "reject" else struct.pack("<BQ", 2, 49)
                        peer.sendall(reply)
                stdout, stderr = process.communicate(timeout=4)
                failed = scenario in {"reject", "unavailable"}
                assert process.returncode == (125 if failed else 0), (scenario, stderr)
                assert ("READ" in stdout) != failed, scenario
            if listening:
                server.setblocking(False)
                try:
                    peer, _ = server.accept()
                except BlockingIOError:
                    pass
                else:
                    peer.close()
                    raise AssertionError(f"unexpected extra boundary request: {scenario}")


if __name__ == "__main__":
    library = Path(sys.argv[1]).resolve(strict=True)
    for scenario in ("unchanged", "unchanged-offline", "before", "during", "reject", "unavailable"):
        check(library, scenario)
        print(f"PASS {scenario}")
