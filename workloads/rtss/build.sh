#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
for task in 2d-perception 3d-perception perception-fusion tracking prediction localization planning control; do
 docker build --build-arg "TASK=$task" -t "rtss-$task:runtime-20261214" -f workloads/rtss/Dockerfile .
done
for task in perception-fusion prediction; do
 docker build --build-arg "TASK=$task" --build-arg WORK_MULTIPLIER=2 -t "rtss-$task:runtime-20261214-v2" -f workloads/rtss/Dockerfile .
done
docker build -t rtss-shm-init:task-api-v1 -f workloads/rtss/Dockerfile.init .
docker build -t rtss-logger:task-api-v1 -f workloads/rtss/Dockerfile.logger .
