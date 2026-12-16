#ifndef RTSS_CHANNEL_H
#define RTSS_CHANNEL_H
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#define RTSS_CHANNEL_ABI UINT32_C(0x52545331)
// A single producer publishes one complete sample per job. Init runs before jobs.
typedef struct {
 _Atomic int32_t current_idx;
 uint32_t abi;
 uint64_t sample_size;
 unsigned char data[];
} rtss_channel;
_Static_assert(offsetof(rtss_channel,data)==16,"SHM header ABI");
_Static_assert(ATOMIC_INT_LOCK_FREE==2,"interprocess index must be lock free");
#endif
