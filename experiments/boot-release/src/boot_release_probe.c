#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define SCHEMA_VERSION 2
#define DEFAULT_CPU 63
#define DEFAULT_PERIOD_MS 500
#define DEFAULT_OUTPUT_DIR "/results"
#define HOST_CPU_CGROUP "/host-cgroup"
#define HOST_KERNEL_SYS "/host-proc-sys-kernel"
#define RT_CGROUP_NAME "rtacc-tasks"
#define PREFAULT_BYTES (64U * 1024U)

struct measurement {
    uint64_t launcher_entry_ns;
    uint64_t cgroup_ready_ns;
    uint64_t affinity_ready_ns;
    uint64_t pre_exec_ns;
    uint64_t main_entry_ns;
    uint64_t memory_ready_ns;
    uint64_t fifo_ready_ns;
    uint64_t first_release_ns;
    uint64_t realtime_at_release_ns;
    uint64_t monotonic_after_realtime_ns;
    uint64_t next_target_ns;
    uint64_t second_wakeup_ns;
    uint64_t clock_resolution_ns;
    uint64_t period_ns;
    int target_cpu;
    int observed_cpu;
    int affinity_cpu_count;
    int scheduler_policy;
    int scheduler_priority;
    int cgroup_ok;
    int launcher_affinity_ok;
    int memory_lock_ok;
    int prefault_checksum;
    int sched_set_errno;
    int sched_getscheduler_errno;
    int sched_getparam_errno;
    int sleep_result;
    int valid;
    char invalid_reason[256];
};

static uint64_t timespec_to_ns(const struct timespec *ts)
{
    return (uint64_t)ts->tv_sec * 1000000000ULL + (uint64_t)ts->tv_nsec;
}

static struct timespec ns_to_timespec(uint64_t ns)
{
    struct timespec ts;
    ts.tv_sec = (time_t)(ns / 1000000000ULL);
    ts.tv_nsec = (long)(ns % 1000000000ULL);
    return ts;
}

static uint64_t read_clock_ns(clockid_t clock_id)
{
    struct timespec ts;
    if (clock_gettime(clock_id, &ts) != 0) {
        return 0;
    }
    return timespec_to_ns(&ts);
}

/*
 * musl 1.2.5 on this target returns ENOSYS from its three scheduler wrappers
 * even with an unconfined privileged OCI process. The underlying arm64 Linux
 * syscalls are available, so use them directly and record errno explicitly.
 */
static int rt_sched_setscheduler(pid_t pid, int policy,
                                 const struct sched_param *param)
{
    return (int)syscall(SYS_sched_setscheduler, pid, policy, param);
}

static int rt_sched_getscheduler(pid_t pid)
{
    return (int)syscall(SYS_sched_getscheduler, pid);
}

static int rt_sched_getparam(pid_t pid, struct sched_param *param)
{
    return (int)syscall(SYS_sched_getparam, pid, param);
}

static int parse_int(const char *value, int fallback)
{
    char *end = NULL;
    long parsed;

    if (value == NULL || *value == '\0') {
        return fallback;
    }
    errno = 0;
    parsed = strtol(value, &end, 10);
    if (errno != 0 || end == value || *end != '\0' || parsed < 0 ||
        parsed > 1000000) {
        return fallback;
    }
    return (int)parsed;
}

static uint64_t parse_u64(const char *value)
{
    char *end = NULL;
    unsigned long long parsed;

    if (value == NULL || *value == '\0') {
        return 0;
    }
    errno = 0;
    parsed = strtoull(value, &end, 10);
    if (errno != 0 || end == value || *end != '\0') {
        return 0;
    }
    return (uint64_t)parsed;
}

static void append_reason(struct measurement *m, const char *reason)
{
    size_t used = strlen(m->invalid_reason);
    size_t available = sizeof(m->invalid_reason) - used;

    if (available <= 1) {
        return;
    }
    if (used > 0) {
        strncat(m->invalid_reason, ";", available - 1);
        used = strlen(m->invalid_reason);
        available = sizeof(m->invalid_reason) - used;
    }
    if (available > 1) {
        strncat(m->invalid_reason, reason, available - 1);
    }
}

static int write_text_file(const char *path, const char *value)
{
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    size_t length;
    ssize_t written;
    int saved_errno;

    if (fd < 0) {
        return -1;
    }
    length = strlen(value);
    written = write(fd, value, length);
    saved_errno = errno;
    close(fd);
    errno = saved_errno;
    return written == (ssize_t)length ? 0 : -1;
}

static int configure_rt_cgroup(void)
{
    static const char *runtime_paths[] = {
        HOST_KERNEL_SYS "/sched_rt_runtime_us",
        HOST_CPU_CGROUP "/cpu.rt_runtime_us",
        HOST_CPU_CGROUP "/kubepods.slice/cpu.rt_runtime_us",
        HOST_CPU_CGROUP "/kubepods.slice/kubepods-besteffort.slice/cpu.rt_runtime_us",
    };
    const char *parent =
        HOST_CPU_CGROUP "/kubepods.slice/kubepods-besteffort.slice";
    char cgroup_path[512];
    char procs_path[512];
    char runtime_path[512];
    char pid_text[32];
    size_t i;

    for (i = 0; i < sizeof(runtime_paths) / sizeof(runtime_paths[0]); ++i) {
        if (write_text_file(runtime_paths[i], "-1\n") != 0) {
            return -1;
        }
    }

    if (snprintf(cgroup_path, sizeof(cgroup_path), "%s/%s", parent,
                 RT_CGROUP_NAME) >= (int)sizeof(cgroup_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    if (mkdir(cgroup_path, 0755) != 0 && errno != EEXIST) {
        return -1;
    }
    if (snprintf(runtime_path, sizeof(runtime_path), "%s/cpu.rt_runtime_us",
                 cgroup_path) >= (int)sizeof(runtime_path) ||
        write_text_file(runtime_path, "-1\n") != 0) {
        return -1;
    }
    if (snprintf(procs_path, sizeof(procs_path), "%s/cgroup.procs",
                 cgroup_path) >= (int)sizeof(procs_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    snprintf(pid_text, sizeof(pid_text), "%ld\n", (long)getpid());
    return write_text_file(procs_path, pid_text);
}

static int pin_to_cpu(int cpu)
{
    cpu_set_t set;

    if (cpu < 0 || cpu >= CPU_SETSIZE) {
        errno = EINVAL;
        return -1;
    }
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    return sched_setaffinity(0, sizeof(set), &set);
}

static void export_u64(const char *name, uint64_t value)
{
    char text[32];
    snprintf(text, sizeof(text), "%llu", (unsigned long long)value);
    if (setenv(name, text, 1) != 0) {
        _exit(70);
    }
}

static void export_int(const char *name, int value)
{
    char text[32];
    snprintf(text, sizeof(text), "%d", value);
    if (setenv(name, text, 1) != 0) {
        _exit(70);
    }
}

static int launcher_mode(const char *self)
{
    uint64_t launcher_entry_ns = read_clock_ns(CLOCK_MONOTONIC);
    uint64_t cgroup_ready_ns;
    uint64_t affinity_ready_ns;
    uint64_t pre_exec_ns;
    int cpu = parse_int(getenv("BR_TARGET_CPU"), DEFAULT_CPU);
    int cgroup_ok = configure_rt_cgroup() == 0;
    int affinity_ok;
    char *const args[] = {(char *)self, (char *)"--probe", NULL};

    cgroup_ready_ns = read_clock_ns(CLOCK_MONOTONIC);
    affinity_ok = pin_to_cpu(cpu) == 0;
    affinity_ready_ns = read_clock_ns(CLOCK_MONOTONIC);
    pre_exec_ns = read_clock_ns(CLOCK_MONOTONIC);

    export_u64("BR_LAUNCHER_ENTRY_NS", launcher_entry_ns);
    export_u64("BR_CGROUP_READY_NS", cgroup_ready_ns);
    export_u64("BR_AFFINITY_READY_NS", affinity_ready_ns);
    export_u64("BR_PRE_EXEC_NS", pre_exec_ns);
    export_int("BR_CGROUP_OK", cgroup_ok);
    export_int("BR_LAUNCHER_AFFINITY_OK", affinity_ok);

    execv(self, args);
    return 71;
}

static int read_boot_id(char *buffer, size_t size)
{
    int fd;
    ssize_t length;

    if (size < 37) {
        errno = EINVAL;
        return -1;
    }
    fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }
    length = read(fd, buffer, size - 1);
    close(fd);
    if (length <= 0) {
        return -1;
    }
    buffer[length] = '\0';
    buffer[strcspn(buffer, "\r\n")] = '\0';
    return strlen(buffer) == 36 ? 0 : -1;
}

static int make_directory(const char *path)
{
    if (mkdir(path, 0755) == 0 || errno == EEXIST) {
        return 0;
    }
    return -1;
}

static int valid_identifier(const char *value)
{
    const unsigned char *cursor = (const unsigned char *)value;

    if (value == NULL || *value == '\0' || strlen(value) > 96) {
        return 0;
    }
    for (; *cursor != '\0'; ++cursor) {
        if (!((*cursor >= 'a' && *cursor <= 'z') ||
              (*cursor >= 'A' && *cursor <= 'Z') ||
              (*cursor >= '0' && *cursor <= '9') ||
              *cursor == '-' || *cursor == '_')) {
            return 0;
        }
    }
    return 1;
}

static int persist_measurement(const struct measurement *m)
{
    const char *output_dir = getenv("BR_OUTPUT_DIR");
    const char *experiment_id = getenv("BR_EXPERIMENT_ID");
    const char *requested_run_id = getenv("BR_RUN_ID");
    const char *run_id;
    char raw_dir[512];
    char boot_id[64];
    char temporary[768];
    char final_path[768];
    char data[4096];
    int fd;
    int dir_fd;
    int length;
    ssize_t written;

    if (output_dir == NULL || *output_dir == '\0') {
        output_dir = DEFAULT_OUTPUT_DIR;
    }
    if (read_boot_id(boot_id, sizeof(boot_id)) != 0) {
        return -1;
    }
    run_id = requested_run_id != NULL && *requested_run_id != '\0'
                 ? requested_run_id
                 : boot_id;
    if (!valid_identifier(run_id) ||
        (experiment_id != NULL && *experiment_id != '\0' &&
         !valid_identifier(experiment_id))) {
        errno = EINVAL;
        return -1;
    }
    if (experiment_id == NULL || *experiment_id == '\0') {
        experiment_id = "unspecified";
    }
    if (make_directory(output_dir) != 0 ||
        snprintf(raw_dir, sizeof(raw_dir), "%s/raw", output_dir) >=
            (int)sizeof(raw_dir) ||
        make_directory(raw_dir) != 0) {
        return -1;
    }
    if (snprintf(temporary, sizeof(temporary), "%s/%s.record.tmp.%ld",
                 raw_dir, run_id, (long)getpid()) >= (int)sizeof(temporary) ||
        snprintf(final_path, sizeof(final_path), "%s/%s.record", raw_dir,
                 run_id) >= (int)sizeof(final_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }

    length = snprintf(
        data, sizeof(data),
        "schema_version=%d\n"
        "boot_id=%s\n"
        "run_id=%s\n"
        "experiment_id=%s\n"
        "valid=%d\n"
        "invalid_reason=%s\n"
        "period_ns=%llu\n"
        "launcher_entry_ns=%llu\n"
        "cgroup_ready_ns=%llu\n"
        "affinity_ready_ns=%llu\n"
        "pre_exec_ns=%llu\n"
        "main_entry_ns=%llu\n"
        "memory_ready_ns=%llu\n"
        "fifo_ready_ns=%llu\n"
        "first_release_ns=%llu\n"
        "realtime_at_release_ns=%llu\n"
        "monotonic_after_realtime_ns=%llu\n"
        "next_target_ns=%llu\n"
        "second_wakeup_ns=%llu\n"
        "second_lateness_ns=%llu\n"
        "clock_resolution_ns=%llu\n"
        "target_cpu=%d\n"
        "observed_cpu=%d\n"
        "affinity_cpu_count=%d\n"
        "scheduler_policy=%d\n"
        "scheduler_priority=%d\n"
        "cgroup_ok=%d\n"
        "launcher_affinity_ok=%d\n"
        "memory_lock_ok=%d\n"
        "prefault_bytes=%u\n"
        "prefault_checksum=%d\n"
        "sched_set_errno=%d\n"
        "sched_getscheduler_errno=%d\n"
        "sched_getparam_errno=%d\n"
        "sleep_result=%d\n",
        SCHEMA_VERSION, boot_id, run_id, experiment_id, m->valid,
        m->invalid_reason,
        (unsigned long long)m->period_ns,
        (unsigned long long)m->launcher_entry_ns,
        (unsigned long long)m->cgroup_ready_ns,
        (unsigned long long)m->affinity_ready_ns,
        (unsigned long long)m->pre_exec_ns,
        (unsigned long long)m->main_entry_ns,
        (unsigned long long)m->memory_ready_ns,
        (unsigned long long)m->fifo_ready_ns,
        (unsigned long long)m->first_release_ns,
        (unsigned long long)m->realtime_at_release_ns,
        (unsigned long long)m->monotonic_after_realtime_ns,
        (unsigned long long)m->next_target_ns,
        (unsigned long long)m->second_wakeup_ns,
        (unsigned long long)(m->second_wakeup_ns > m->next_target_ns
                                 ? m->second_wakeup_ns - m->next_target_ns
                                 : 0),
        (unsigned long long)m->clock_resolution_ns, m->target_cpu,
        m->observed_cpu, m->affinity_cpu_count, m->scheduler_policy,
        m->scheduler_priority, m->cgroup_ok, m->launcher_affinity_ok,
        m->memory_lock_ok, PREFAULT_BYTES, m->prefault_checksum,
        m->sched_set_errno, m->sched_getscheduler_errno,
        m->sched_getparam_errno,
        m->sleep_result);
    if (length <= 0 || length >= (int)sizeof(data)) {
        errno = EOVERFLOW;
        return -1;
    }

    fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) {
        return -1;
    }
    written = write(fd, data, (size_t)length);
    if (written != length || fsync(fd) != 0) {
        int saved_errno = errno;
        close(fd);
        unlink(temporary);
        errno = saved_errno;
        return -1;
    }
    if (close(fd) != 0 || rename(temporary, final_path) != 0) {
        int saved_errno = errno;
        unlink(temporary);
        errno = saved_errno;
        return -1;
    }
    dir_fd = open(raw_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir_fd >= 0) {
        (void)fsync(dir_fd);
        close(dir_fd);
    }
    return 0;
}

static int probe_mode(uint64_t main_entry_ns)
{
    struct measurement m;
    struct sched_param fifo_param = {.sched_priority = 99};
    struct sched_param observed_param;
    struct sched_param normal_param = {.sched_priority = 0};
    struct timespec resolution;
    struct timespec next_target;
    cpu_set_t affinity;
    int expected_cpu;
    int period_ms;
    volatile unsigned char prefault[PREFAULT_BYTES];
    size_t offset;

    memset(&m, 0, sizeof(m));
    m.main_entry_ns = main_entry_ns;
    m.launcher_entry_ns = parse_u64(getenv("BR_LAUNCHER_ENTRY_NS"));
    m.cgroup_ready_ns = parse_u64(getenv("BR_CGROUP_READY_NS"));
    m.affinity_ready_ns = parse_u64(getenv("BR_AFFINITY_READY_NS"));
    m.pre_exec_ns = parse_u64(getenv("BR_PRE_EXEC_NS"));
    m.cgroup_ok = parse_int(getenv("BR_CGROUP_OK"), 0);
    m.launcher_affinity_ok =
        parse_int(getenv("BR_LAUNCHER_AFFINITY_OK"), 0);
    expected_cpu = parse_int(getenv("BR_TARGET_CPU"), DEFAULT_CPU);
    period_ms = parse_int(getenv("BR_PERIOD_MS"), DEFAULT_PERIOD_MS);
    m.target_cpu = expected_cpu;
    m.period_ns = (uint64_t)period_ms * 1000000ULL;

    m.memory_lock_ok = mlockall(MCL_CURRENT | MCL_FUTURE) == 0;
    for (offset = 0; offset < sizeof(prefault); offset += 4096U) {
        prefault[offset] = (unsigned char)(offset / 4096U);
        m.prefault_checksum += prefault[offset];
    }
    m.memory_ready_ns = read_clock_ns(CLOCK_MONOTONIC);

    CPU_ZERO(&affinity);
    if (sched_getaffinity(0, sizeof(affinity), &affinity) == 0) {
        m.affinity_cpu_count = CPU_COUNT(&affinity);
    } else {
        append_reason(&m, "sched_getaffinity_failed");
    }
    if (!m.cgroup_ok) {
        append_reason(&m, "rt_cgroup_setup_failed");
    }
    if (!m.launcher_affinity_ok || !CPU_ISSET(expected_cpu, &affinity) ||
        m.affinity_cpu_count != 1) {
        append_reason(&m, "single_cpu_affinity_failed");
    }
    if (!m.memory_lock_ok) {
        append_reason(&m, "mlockall_failed");
    }

    if (clock_getres(CLOCK_MONOTONIC, &resolution) == 0) {
        m.clock_resolution_ns = timespec_to_ns(&resolution);
    }
    if (rt_sched_setscheduler(0, SCHED_FIFO, &fifo_param) != 0) {
        m.sched_set_errno = errno;
        append_reason(&m, "sched_fifo_failed");
    }
    m.fifo_ready_ns = read_clock_ns(CLOCK_MONOTONIC);

    /*
     * This is the measurement definition: there is deliberately no operation
     * between entering the first loop iteration and sampling CLOCK_MONOTONIC.
     */
    while (1) {
        m.first_release_ns = read_clock_ns(CLOCK_MONOTONIC);
        m.next_target_ns = m.first_release_ns + m.period_ns;
        next_target = ns_to_timespec(m.next_target_ns);

        m.realtime_at_release_ns = read_clock_ns(CLOCK_REALTIME);
        m.monotonic_after_realtime_ns = read_clock_ns(CLOCK_MONOTONIC);

        m.sleep_result = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME,
                                        &next_target, NULL);
        m.second_wakeup_ns = read_clock_ns(CLOCK_MONOTONIC);
        break;
    }

    m.observed_cpu = sched_getcpu();
    m.scheduler_policy = rt_sched_getscheduler(0);
    if (m.scheduler_policy < 0) {
        m.sched_getscheduler_errno = errno;
    }
    memset(&observed_param, 0, sizeof(observed_param));
    if (rt_sched_getparam(0, &observed_param) == 0) {
        m.scheduler_priority = observed_param.sched_priority;
    } else {
        m.sched_getparam_errno = errno;
    }
    if (m.first_release_ns == 0 ||
        m.monotonic_after_realtime_ns < m.first_release_ns) {
        append_reason(&m, "clock_sample_failed");
    }
    if (m.sleep_result != 0 ||
        m.second_wakeup_ns < m.next_target_ns) {
        append_reason(&m, "absolute_sleep_failed");
    }
    if (m.observed_cpu != expected_cpu) {
        append_reason(&m, "observed_cpu_mismatch");
    }
    if (m.scheduler_policy != SCHED_FIFO ||
        m.scheduler_priority != fifo_param.sched_priority) {
        append_reason(&m, "scheduler_validation_failed");
    }
    m.valid = m.invalid_reason[0] == '\0';

    /* No disk access occurs until the real-time measurement is complete. */
    (void)rt_sched_setscheduler(0, SCHED_OTHER, &normal_param);
    if (persist_measurement(&m) != 0) {
        return 74;
    }

    for (;;) {
        pause();
    }
}

static int compare_u64(const void *left, const void *right)
{
    uint64_t a = *(const uint64_t *)left;
    uint64_t b = *(const uint64_t *)right;
    return (a > b) - (a < b);
}

static int clock_bench_mode(int iterations)
{
    uint64_t *samples;
    int i;

    if (iterations < 1000) {
        iterations = 1000;
    }
    samples = calloc((size_t)iterations, sizeof(*samples));
    if (samples == NULL) {
        return 75;
    }
    for (i = 0; i < iterations; ++i) {
        uint64_t before = read_clock_ns(CLOCK_MONOTONIC_RAW);
        (void)read_clock_ns(CLOCK_MONOTONIC);
        uint64_t after = read_clock_ns(CLOCK_MONOTONIC_RAW);
        samples[i] = after >= before ? after - before : 0;
    }
    qsort(samples, (size_t)iterations, sizeof(*samples), compare_u64);
    printf("iterations,min_ns,median_ns,p99_ns,max_ns\n");
    printf("%d,%llu,%llu,%llu,%llu\n", iterations,
           (unsigned long long)samples[0],
           (unsigned long long)samples[iterations / 2],
           (unsigned long long)samples[(iterations * 99) / 100],
           (unsigned long long)samples[iterations - 1]);
    free(samples);
    return 0;
}

int main(int argc, char **argv)
{
    uint64_t main_entry_ns = read_clock_ns(CLOCK_MONOTONIC);

    if (argc >= 2 && strcmp(argv[1], "--probe") == 0) {
        return probe_mode(main_entry_ns);
    }
    if (argc >= 2 && strcmp(argv[1], "--clock-bench") == 0) {
        int iterations = argc >= 3 ? parse_int(argv[2], 100000) : 100000;
        return clock_bench_mode(iterations);
    }
    return launcher_mode(argv[0]);
}
