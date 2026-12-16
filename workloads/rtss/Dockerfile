FROM gcc:12 AS builder
WORKDIR /build
COPY workloads/rtss/ ./
ARG TASK
ARG WORK_MULTIPLIER=1
RUN mkdir bin && \
    case "$WORK_MULTIPLIER" in 1|2) ;; *) exit 2;; esac && \
    gcc -O2 -std=gnu11 -Wall -Wextra -Werror -Wno-misleading-indentation -DRTSS_WORK_MULTIPLIER=$WORK_MULTIPLIER -I. \
    "tasks/$TASK.c" common/task.c -o bin/task

FROM debian:bookworm-slim
WORKDIR /app
COPY --from=builder /build/bin/task /app/task
RUN mkdir -p /dev/shm/rtacc/inputs /dev/shm/rtacc/outputs
ENTRYPOINT ["/app/task"]
