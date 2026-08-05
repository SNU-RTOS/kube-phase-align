#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
"$SCRIPT_DIR/reboot_controller.sh" --disarm
systemctl disable --now boot-release-controller.service 2>/dev/null || true
rm -f /etc/systemd/system/boot-release-controller.service
systemctl daemon-reload
echo "controller disarmed and systemd unit removed"

