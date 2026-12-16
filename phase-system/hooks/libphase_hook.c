/* LD_PRELOAD interposer for phase alignment and release-boundary admission. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/syscall.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "phase_control.h"
#include "phase_daemon_client.h"

static __thread bool phase_aligned;
static __thread bool boundary_rephase;
static __thread int64_t release_shift_ns;
static __thread uint32_t applied_generation;
static __thread bool no_entry_cached;
static __thread uint32_t no_entry_generation;

typedef int (*clock_nanosleep_fn)(clockid_t, int, const struct timespec *,
                                  struct timespec *);
static clock_nanosleep_fn real_clock_nanosleep;
static pthread_once_t init_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t control_open_mutex = PTHREAD_MUTEX_INITIALIZER;
static bool control_available;
static const char *boundary_socket;
static const _Atomic uint64_t *pending_scheduling;
static uint64_t applied_scheduling;

static void initialize_hook(void) {
    real_clock_nanosleep =
        (clock_nanosleep_fn)dlsym(RTLD_NEXT, "clock_nanosleep");
    if (real_clock_nanosleep == NULL) {
        CRITICAL_LOG("FATAL: dlsym(clock_nanosleep) failed: %s\n", dlerror());
        _exit(127);
    }
    control_available = phase_control_open();
    boundary_socket = getenv("RTTC_BOUNDARY_SOCKET");
    if (boundary_socket != NULL) {
        const char *signal = getenv("RTTC_BOUNDARY_SIGNAL");
        const char *initial = getenv("RTTC_BOUNDARY_INITIAL");
        int fd = signal ? open(signal, O_RDONLY | O_CLOEXEC) : -1;
        struct stat st;
        if (fd >= 0) {
            if (initial && fstat(fd, &st) == 0 && st.st_size == sizeof(uint64_t)) {
                void *mapping = mmap(NULL, sizeof(uint64_t), PROT_READ, MAP_SHARED, fd, 0);
                if (mapping != MAP_FAILED) {
                    pending_scheduling = mapping;
                    applied_scheduling = strtoull(initial, NULL, 10);
                }
            }
            close(fd);
        }
    }
}

static int sleep_on_existing_grid(clockid_t clock_id, int flags,
                                  const struct timespec *request,
                                  struct timespec *remain) {
    if (!phase_aligned) {
        return real_clock_nanosleep(clock_id, flags, request, remain);
    }
    struct timespec adjusted;
    phase_time_shift_ns(request, release_shift_ns, &adjusted);
    return real_clock_nanosleep(clock_id, flags, &adjusted, remain);
}

static int phase_sleep(clockid_t clock_id, int flags,
                    const struct timespec *request,
                    struct timespec *remain, bool force_alignment) {
    pthread_once(&init_once, initialize_hook);
    if (clock_id != CLOCK_MONOTONIC || !(flags & TIMER_ABSTIME) ||
        request == NULL) {
        return real_clock_nanosleep(clock_id, flags, request, remain);
    }

    /* Normal deployments create control.v1 before managed tasks are bound.
     * This bounded recovery path also handles a daemon/control-file restart:
     * once mmap succeeds it adds no lock or open syscall to later releases. */
    if (!control_available) {
        pthread_mutex_lock(&control_open_mutex);
        if (!control_available) {
            control_available = phase_control_open();
        }
        pthread_mutex_unlock(&control_open_mutex);
    }

    uint32_t observed_generation = 0;
    bool have_generation =
        control_available && phase_control_generation(&observed_generation);
    bool generation_changed =
        phase_aligned && have_generation &&
        observed_generation != applied_generation;
    if (phase_aligned && !generation_changed && !force_alignment) {
        return sleep_on_existing_grid(clock_id, flags, request, remain);
    }

    const char *task_name = getenv("TASK_NAME");
    if (task_name == NULL || task_name[0] == '\0') {
        CRITICAL_LOG("WARNING: TASK_NAME not set; phasing skipped\n");
        return sleep_on_existing_grid(clock_id, flags, request, remain);
    }
    phase_alignment_result_t result;
    if (!force_alignment && have_generation && no_entry_cached && observed_generation == no_entry_generation) {
        return sleep_on_existing_grid(clock_id, flags, request, remain);
    }
    int query = phase_daemon_query(task_name, NULL, &result);
    if (query == PHASE_QUERY_NO_ENTRY) {
        no_entry_cached = have_generation;
        no_entry_generation = observed_generation;
        return sleep_on_existing_grid(clock_id, flags, request, remain);
    }
    if (query != 0) {
        CRITICAL_LOG("WARNING: daemon query failed for %s; retaining current grid\n",
                     task_name);
        return sleep_on_existing_grid(clock_id, flags, request, remain);
    }
    no_entry_cached = false;

    int64_t candidate_shift_ns = phase_time_diff_ns(&result.t0, request);
    int ret = real_clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME,
                                   &result.t0, remain);
    if (ret == 0) {
        release_shift_ns = candidate_shift_ns;
        applied_generation = result.generation;
        phase_aligned = true;
        DEBUG_LOG("Committed task=%s generation=%u shift=%ld ns\n",
                  task_name, applied_generation, release_shift_ns);
    } else {
        CRITICAL_LOG("WARNING: T0 sleep failed for %s: %s; state not committed\n",
                     task_name, strerror(ret));
    }
    return ret;
}

/* The workload cannot enter its next READ until the node has acknowledged
 * both scheduler settings for the current boundary. On uncertainty terminate
 * the process rather than letting a late NRI request change it mid-job. */
static int admit_release(const char *path) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    size_t length = strlen(path);
    if (length >= sizeof(address.sun_path)) return 0;
    memcpy(address.sun_path, path, length + 1);

    int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return 0;
    int accepted = 0;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0) {
        const unsigned char version = 2;
        if (send(fd, &version, sizeof(version), MSG_NOSIGNAL) == sizeof(version)) {
            struct pollfd reply = {.fd = fd, .events = POLLIN};
            unsigned char packet[9];
            if (poll(&reply, 1, 2000) > 0 &&
                recv(fd, packet, sizeof(packet), MSG_TRUNC) == sizeof(packet) &&
                (packet[0] == 1 || packet[0] == 2)) {
                uint64_t token = 0;
                for (unsigned i = 0; i < 8; ++i)
                    token |= (uint64_t)packet[i + 1] << (8 * i);
                applied_scheduling = token;
                accepted = packet[0];
            }
        }
    }
    close(fd);
    return accepted;
}

static int check_pending_scheduling(void) {
    if (!pending_scheduling)
        return 0;
    int result = 1;
    while (atomic_load_explicit(pending_scheduling, memory_order_acquire) != applied_scheduling) {
        int accepted = admit_release(boundary_socket);
        if (accepted == 0)
            return 0;
        if (accepted == 2)
            result = 2;
    }
    return result;
}

int clock_nanosleep(clockid_t clock_id, int flags,
                    const struct timespec *request, struct timespec *remain) {
    bool release_call = clock_id == CLOCK_MONOTONIC && (flags & TIMER_ABSTIME) && request;
    pthread_once(&init_once, initialize_hook);
    const char *boundary = release_call ? boundary_socket : NULL;
    if (boundary && syscall(SYS_gettid) != getpid()) {
        pthread_once(&init_once, initialize_hook);
        return real_clock_nanosleep(clock_id, flags, request, remain);
    }
    if (!boundary)
        return phase_sleep(clock_id, flags, request, remain, false);

    int ready = check_pending_scheduling();
    if (ready == 0) goto reject;
    boundary_rephase = boundary_rephase || ready == 2;
    for (;;) {
        int status = phase_sleep(clock_id, flags, request, remain, boundary_rephase);
        if (status != 0) return status;
        boundary_rephase = false;
        ready = check_pending_scheduling();
        if (ready == 0) goto reject;
        if (ready == 1) return 0;
        /* A CR seen during sleep can reach the application only at a future
         * phase point after both new settings have been confirmed. */
        boundary_rephase = true;
    }
reject:
    CRITICAL_LOG("Release boundary failed; ending this execution instance\n");
    _exit(125);
}
