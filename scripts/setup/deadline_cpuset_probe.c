#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef SCHED_DEADLINE
#define SCHED_DEADLINE 6
#endif

struct sched_attr_local {
    uint32_t size;
    uint32_t sched_policy;
    uint64_t sched_flags;
    int32_t sched_nice;
    uint32_t sched_priority;
    uint64_t sched_runtime;
    uint64_t sched_deadline;
    uint64_t sched_period;
};

static int64_t ns(const struct timespec *t) {
    return (int64_t)t->tv_sec * 1000000000LL + t->tv_nsec;
}

int main(int argc, char **argv) {
    const char *tasks = argc == 2 ? argv[1] :
        "/sys/fs/cgroup/cpuset/rtacc-deadline/cpu1/tasks";
    FILE *file = fopen(tasks, "w");
    if (file == NULL || fprintf(file, "%ld\n", (long)getpid()) < 0 || fclose(file) != 0) {
        fprintf(stderr, "cannot enter %s: %s\n", tasks, strerror(errno));
        return 1;
    }

    cpu_set_t allowed;
    CPU_ZERO(&allowed);
    if (sched_getaffinity(0, sizeof(allowed), &allowed) != 0) {
        perror("sched_getaffinity");
        return 1;
    }

    struct sched_attr_local attr = {0};
    attr.size = sizeof(attr);
    attr.sched_policy = SCHED_DEADLINE;
    attr.sched_runtime = 1000000;
    attr.sched_deadline = 10000000;
    attr.sched_period = 10000000;
    if (syscall(SYS_sched_setattr, 0, &attr, 0) != 0) {
        fprintf(stderr, "sched_setattr: %s\n", strerror(errno));
        return 1;
    }

    printf("pid=%ld policy=%d allowed_cpus=%d\n",
           (long)getpid(), sched_getscheduler(0), CPU_COUNT(&allowed));
    for (int cycle = 1; cycle <= 3; ++cycle) {
        struct timespec before, after;
        clock_gettime(CLOCK_MONOTONIC, &before);
        if (sched_yield() != 0) {
            perror("sched_yield");
            return 1;
        }
        clock_gettime(CLOCK_MONOTONIC, &after);
        printf("yield_cycle=%d blocked_ns=%ld\n", cycle,
               (long)(ns(&after) - ns(&before)));
    }
    return 0;
}
