#!/bin/sh

set -eu

if [ "${1:-}" != "--i-understand-this-enables-a-reboot-service" ]; then
    echo "explicit acknowledgement required" >&2
    echo "usage: $0 --i-understand-this-enables-a-reboot-service" >&2
    exit 64
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BASE_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SOURCE="$BASE_DIR/systemd/boot-release-controller.service"
DESTINATION="/etc/systemd/system/boot-release-controller.service"

install -m 0644 "$SOURCE" "$DESTINATION"
systemctl daemon-reload
systemctl enable boot-release-controller.service
echo "installed and enabled, but not started or armed"

