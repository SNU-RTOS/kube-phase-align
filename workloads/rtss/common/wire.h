#ifndef RTSS_WIRE_H
#define RTSS_WIRE_H
#include <stdint.h>
#define RTSS_SAMPLE_BYTES 256
#define RTSS_MAX_SOURCES 8
typedef struct __attribute__((packed)) {
 uint32_t current_task_id,payload_size;
 uint64_t sequence_number,timestamp;
 uint32_t num_sources,reserved1,reserved2;
} rtss_header;
typedef struct __attribute__((packed)) {
 uint32_t source_id,source_job_sequence;
 uint64_t release_time_us;
} rtss_source;
typedef struct __attribute__((packed)) {
 rtss_header header;
 rtss_source sources[RTSS_MAX_SOURCES];
 uint8_t data[92];
} rtss_sample;
// Evaluation UDP ABI; not required service inputs or a framework contribution.
typedef struct __attribute__((packed)) {
 uint32_t magic,sequence,type,reserved;
 union {
  struct __attribute__((packed)) {char task_name[32];uint32_t source_id;uint64_t task_id;double arrival,completion,response;uint8_t padding[172];} individual;
  struct __attribute__((packed)) {char task_name[32];uint32_t source_id;char measurement_type[16];uint64_t source_job_sequence;double arrival,completion,age;uint8_t padding[156];} e2e;
 } data;
} rtss_log;
_Static_assert(sizeof(rtss_header)==36,"sample header");
_Static_assert(sizeof(rtss_source)==16,"source provenance");
_Static_assert(sizeof(rtss_sample)==RTSS_SAMPLE_BYTES,"sample size");
_Static_assert(sizeof(rtss_log)==256,"UDP log ABI");
#endif
