#ifndef RTSS_TASK_H
#define RTSS_TASK_H
#include <stdint.h>
#include <stddef.h>
#define RTSS_MAX_INPUTS 2
#ifndef RTSS_WORK_MULTIPLIER
#define RTSS_WORK_MULTIPLIER 1
#endif
typedef struct {
 const char *name;
 int cpu;
 int fifo_priority;
 uint64_t period_us;
 uint64_t work_ticks;
 const char *reads[RTSS_MAX_INPUTS];
 size_t num_reads;
 const char *writes;
} rtss_task;
// Compiled into each independent task binary; never mounted as a task runtime.
int rtss_run(const rtss_task *task);
#endif
