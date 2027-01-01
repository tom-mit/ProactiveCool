#!/usr/bin/env bash
set -euo pipefail

LABEL="local.ProactiveCoolDaemon"
PLIST_PATH="/Library/LaunchDaemons/${LABEL}.plist"
BIN_PATH="/usr/local/bin/ProactiveCoolDaemon"
SOCK_PATH="/var/run/ProactiveCoolDaemon.sock"
LOG_PATH="/var/log/ProactiveCoolDaemon.log"
APP_PATH="/Applications/ProactiveCool.app"
DAEMON_BIN=""
OWNER_UID=""

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--owner-uid <UID>] [--app <PATH>] [--daemon-bin <PATH>]

Options:
  --owner-uid <UID>    Non-root UID allowed to talk to the daemon socket
  --app <PATH>         Path to ProactiveCool.app (default: /Applications/ProactiveCool.app)
  --daemon-bin <PATH>  Use a prebuilt ProactiveCoolDaemon binary instead of building with Xcode
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --owner-uid)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: Missing value for --owner-uid." >&2
                exit 1
            fi
            OWNER_UID="$2"
            shift 2
            ;;
        --app)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: Missing value for --app." >&2
                exit 1
            fi
            APP_PATH="$2"
            shift 2
            ;;
        --daemon-bin)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: Missing value for --daemon-bin." >&2
                exit 1
            fi
            DAEMON_BIN="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'." >&2
            usage >&2
            exit 1
            ;;
    esac
done

# Determine the non-root UID allowed to talk to the daemon socket
if [[ -z "${OWNER_UID}" ]]; then
    if [[ "${EUID}" -eq 0 && -n "${SUDO_USER:-}" ]]; then
        OWNER_UID="$(id -u "${SUDO_USER}")"
    elif [[ "${EUID}" -ne 0 ]]; then
        OWNER_UID="$(id -u)"
    else
        echo "Error: Could not determine non-root user UID. Pass --owner-uid <UID>." >&2
        exit 1
    fi
fi

# Inspect installed app bundle signature before building/installing the daemon
if [[ ! -d "${APP_PATH}" ]]; then
    echo "Error: App bundle not found at ${APP_PATH}." >&2
    echo "Build and install ProactiveCool.app to /Applications/ProactiveCool.app first, or pass --app <path>." >&2
    exit 1
fi

CODESIGN_INFO="$(codesign -dv --verbose=4 "${APP_PATH}" 2>&1 || true)"

if ! printf '%s\n' "${CODESIGN_INFO}" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*runtime[^)]*\)'; then
    echo "Error: ${APP_PATH} does not have a valid code signature with Hardened Runtime enabled." >&2
    echo "Rebuild ProactiveCool.app with ENABLE_HARDENED_RUNTIME=YES and try again." >&2
    exit 1
fi

CLIENT_BUNDLE_ID="$(printf '%s\n' "${CODESIGN_INFO}" | sed -n 's/^Identifier=//p' | head -n 1)"
CLIENT_TEAM_ID="$(printf '%s\n' "${CODESIGN_INFO}" | sed -n 's/^TeamIdentifier=//p' | head -n 1)"
CLIENT_CDHASH="$(printf '%s\n' "${CODESIGN_INFO}" | sed -n 's/^CDHash=//p' | head -n 1 | tr '[:upper:]' '[:lower:]')"

if [[ -z "${CLIENT_BUNDLE_ID}" ]]; then
    echo "Error: Could not determine code signing Identifier from ${APP_PATH}." >&2
    exit 1
fi

if [[ -n "${CLIENT_TEAM_ID}" && "${CLIENT_TEAM_ID}" != "not set" ]]; then
    AUTH_FLAG="--client-team-id"
    AUTH_VALUE="${CLIENT_TEAM_ID}"
    echo "Authorized client: bundle=${CLIENT_BUNDLE_ID}, team=${CLIENT_TEAM_ID} (Hardened Runtime verified)"
elif [[ "${CLIENT_CDHASH}" =~ ^[0-9a-f]{40}$ ]]; then
    AUTH_FLAG="--client-cdhash"
    AUTH_VALUE="${CLIENT_CDHASH}"
    echo "Authorized client: bundle=${CLIENT_BUNDLE_ID}, cdhash=${CLIENT_CDHASH} (ad-hoc, Hardened Runtime verified)"
    echo "Note: Ad-hoc builds change CDHash on every rebuild. Re-run ./scripts/install-daemon.sh after updating ProactiveCool.app."
else
    echo "Error: ${APP_PATH} has neither a TeamIdentifier nor a valid 40-char SHA-256 CDHash." >&2
    exit 1
fi

BUILD_DIR=""
trap '[[ -n "${BUILD_DIR}" ]] && rm -rf "${BUILD_DIR}"' EXIT

if [[ -n "${DAEMON_BIN}" ]]; then
    if [[ ! -x "${DAEMON_BIN}" ]]; then
        echo "Error: Prebuilt daemon binary not found or not executable: ${DAEMON_BIN}" >&2
        exit 1
    fi
    BUILT_BIN="${DAEMON_BIN}"
    echo "Using prebuilt daemon binary: ${BUILT_BIN}"
elif [[ -x "${SCRIPT_DIR}/ProactiveCoolDaemon" && ! -d "${REPO_ROOT}/ProactiveCool.xcodeproj" ]]; then
    BUILT_BIN="${SCRIPT_DIR}/ProactiveCoolDaemon"
    echo "Using prebuilt daemon binary: ${BUILT_BIN}"
elif [[ -d "${REPO_ROOT}/ProactiveCool.xcodeproj" ]]; then
    # Resolve xcodebuild even if xcode-select points to CommandLineTools
    if ! xcodebuild -version >/dev/null 2>&1; then
        if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
            export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
        else
            echo "Error: Full Xcode installation is required to build ProactiveCoolDaemon." >&2
            exit 1
        fi
    fi

    BUILD_DIR="$(mktemp -d)"

    echo "Building ProactiveCoolDaemon (Release)..."
    xcodebuild \
        -project "${REPO_ROOT}/ProactiveCool.xcodeproj" \
        -scheme ProactiveCoolDaemon \
        -configuration Release \
        -derivedDataPath "${BUILD_DIR}" \
        CODE_SIGN_STYLE=Manual \
        DEVELOPMENT_TEAM="" \
        CODE_SIGN_IDENTITY="-" \
        build >/dev/null

    BUILT_BIN="${BUILD_DIR}/Build/Products/Release/ProactiveCoolDaemon"
    if [[ ! -x "${BUILT_BIN}" ]]; then
        echo "Error: Built binary not found at ${BUILT_BIN}" >&2
        exit 1
    fi
else
    echo "Error: Neither a prebuilt ProactiveCoolDaemon binary nor ProactiveCool.xcodeproj was found." >&2
    echo "Pass --daemon-bin <path> or run this script from the repository root / extracted release folder." >&2
    exit 1
fi

echo "Installing ${BIN_PATH} (root:wheel, 0755)..."
sudo mkdir -p /usr/local/bin
sudo install -o root -g wheel -m 755 "${BUILT_BIN}" "${BIN_PATH}"
sudo xattr -dr com.apple.quarantine "${BIN_PATH}" 2>/dev/null || true

echo "Writing ${PLIST_PATH} for UID ${OWNER_UID} (${AUTH_FLAG} ${AUTH_VALUE})..."
cat <<EOF | sudo tee "${PLIST_PATH}" >/dev/null
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--owner-uid</string>
        <string>${OWNER_UID}</string>
        <string>--client-bundle-id</string>
        <string>${CLIENT_BUNDLE_ID}</string>
        <string>${AUTH_FLAG}</string>
        <string>${AUTH_VALUE}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF
sudo chown root:wheel "${PLIST_PATH}"
sudo chmod 644 "${PLIST_PATH}"

echo "Loading ${LABEL} via launchd..."
sudo launchctl bootout system "${PLIST_PATH}" 2>/dev/null || true
sudo launchctl bootstrap system "${PLIST_PATH}"

sleep 1
if [[ -S "${SOCK_PATH}" ]]; then
    echo "Done. Daemon socket is ready:"
    ls -la "${SOCK_PATH}"
else
    echo "Warning: Socket ${SOCK_PATH} not found yet. Check ${LOG_PATH}:" >&2
    cat "${LOG_PATH}" 2>/dev/null || true
    exit 1
fi
