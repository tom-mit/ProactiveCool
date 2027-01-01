#!/usr/bin/env bash
set -euo pipefail

LABEL="local.ProactiveCoolDaemon"
PLIST_PATH="/Library/LaunchDaemons/${LABEL}.plist"
BIN_PATH="/usr/local/bin/ProactiveCoolDaemon"
SOCK_PATH="/var/run/ProactiveCoolDaemon.sock"
LOG_PATH="/var/log/ProactiveCoolDaemon.log"

echo "Stopping and unloading ${LABEL}..."
sudo launchctl bootout system "${PLIST_PATH}" 2>/dev/null || true

echo "Removing daemon files..."
sudo rm -f "${PLIST_PATH}" "${BIN_PATH}" "${SOCK_PATH}" "${LOG_PATH}"

echo "Done. ${LABEL} has been completely removed."
