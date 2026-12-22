#!/usr/bin/env bash
set -euo pipefail

# Flash esp32_wifi_canary wirelessly over HTTP OTA (POST /update) without leaking OTA_PASSWORD to ps/history.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="192.168.1.9"
FQBN="esp32:esp32:esp32:PartitionScheme=min_spiffs"
VIA_SSH=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Compile esp32_wifi_canary and push an OTA update over HTTP (/update).

Options:
  --host IP_OR_HOST  ESP32 IP or hostname (default: 192.168.1.9)
  --fqbn FQBN        Board FQBN (default: esp32:esp32:esp32:PartitionScheme=min_spiffs)
  --via-ssh TARGET   Tunnel HTTP through an SSH jump host (e.g. prateek@192.168.1.2)
  -h, --help         Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --host)
            [[ $# -ge 2 ]] || { echo "Error: --host requires an IP or hostname" >&2; exit 1; }
            HOST="$2"
            shift 2
            ;;
        --fqbn)
            [[ $# -ge 2 ]] || { echo "Error: --fqbn requires a value" >&2; exit 1; }
            FQBN="$2"
            shift 2
            ;;
        --via-ssh)
            [[ $# -ge 2 ]] || { echo "Error: --via-ssh requires user@host" >&2; exit 1; }
            VIA_SSH="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

ARDUINO_CLI=""
if command -v arduino-cli >/dev/null 2>&1; then
    ARDUINO_CLI="$(command -v arduino-cli)"
else
    for candidate in \
        "/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli" \
        "$HOME/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli" \
        "/opt/homebrew/bin/arduino-cli" \
        "/usr/local/bin/arduino-cli"; do
        if [[ -x "$candidate" ]]; then
            ARDUINO_CLI="$candidate"
            break
        fi
    done
fi

if [[ -z "$ARDUINO_CLI" ]]; then
    echo "Error: arduino-cli not found on PATH or inside Arduino IDE.app." >&2
    if [[ "$(uname -s)" == "Darwin" ]]; then
        echo "Install with: brew install arduino-cli" >&2
    else
        echo "Install from: https://arduino.github.io/arduino-cli/latest/installation/" >&2
    fi
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "Error: curl is required but not installed." >&2
    exit 1
fi

if [[ -z "${ARDUINO_DIRECTORIES_DATA:-}" && -d "/opt/arduino15" ]]; then
    export ARDUINO_DIRECTORIES_DATA="/opt/arduino15"
fi

SECRETS_FILE="$SCRIPT_DIR/secrets.h"
if [[ ! -f "$SECRETS_FILE" ]]; then
    echo "Error: Missing $SECRETS_FILE" >&2
    exit 1
fi

extract_macro() {
    local name="$1"
    sed -nE "s/^[[:space:]]*#define[[:space:]]+${name}[[:space:]]+\"([^\"]*)\".*/\1/p" "$SECRETS_FILE" | head -n1
}

OTA_USER_VAL=$(extract_macro "OTA_USER")
[[ -z "$OTA_USER_VAL" ]] && OTA_USER_VAL="ota"
OTA_PASS_VAL=$(extract_macro "OTA_PASSWORD")

if [[ -z "$OTA_PASS_VAL" || "$OTA_PASS_VAL" == "CHANGE_ME" ]]; then
    echo "Error: OTA_PASSWORD in $SECRETS_FILE is missing, empty, or CHANGE_ME." >&2
    exit 1
fi

BUILD_DIR=$(mktemp -d)
SSH_PID=""
cleanup() {
    if [[ -n "$SSH_PID" ]]; then
        kill "$SSH_PID" 2>/dev/null || true
        wait "$SSH_PID" 2>/dev/null || true
    fi
    rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

echo "[BUILD] Compiling $SCRIPT_DIR ($FQBN)..."
"$ARDUINO_CLI" compile --fqbn "$FQBN" --build-path "$BUILD_DIR/build" --output-dir "$BUILD_DIR" "$SCRIPT_DIR"

BIN_FILE="$BUILD_DIR/esp32_wifi_canary.ino.bin"
if [[ ! -f "$BIN_FILE" ]]; then
    echo "Error: Expected firmware binary not found at $BIN_FILE" >&2
    exit 1
fi

TARGET_BASE="http://${HOST}"
CURL_ARGS=(--http1.1 -H "Expect:" --connect-timeout 5 --max-time 60)
if [[ -n "$VIA_SSH" ]]; then
    LOCAL_PORT=18089
    if command -v python3 >/dev/null 2>&1; then
        LOCAL_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
    fi
    echo "[SSH] Tunneling 127.0.0.1:${LOCAL_PORT} -> ${HOST}:80 via ${VIA_SSH}..."
    ssh -N -o ExitOnForwardFailure=yes -o ConnectTimeout=5 -o BatchMode=yes \
        -L "127.0.0.1:${LOCAL_PORT}:${HOST}:80" "$VIA_SSH" </dev/null >/dev/null 2>&1 &
    SSH_PID=$!

    tunnel_ready=false
    for _ in $(seq 1 25); do
        if ! kill -0 "$SSH_PID" 2>/dev/null; then
            echo "Error: SSH tunnel to $VIA_SSH exited unexpectedly." >&2
            exit 1
        fi
        if env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
            curl --noproxy '*' -sS --connect-timeout 1 --max-time 2 "http://127.0.0.1:${LOCAL_PORT}/status.json" >/dev/null 2>&1; then
            tunnel_ready=true
            break
        fi
        sleep 0.2
    done
    if [[ "$tunnel_ready" != "true" ]]; then
        echo "Error: Timed out waiting for SSH tunnel on 127.0.0.1:${LOCAL_PORT}." >&2
        exit 1
    fi
    TARGET_BASE="http://127.0.0.1:${LOCAL_PORT}"
    CURL_ARGS+=(--noproxy '*')
fi

echo "[OTA] Uploading $BIN_FILE to ${TARGET_BASE}/update ..."
# Pass credentials via stdin (-K -) so OTA_PASSWORD never appears in ps or shell history.
printf 'user = "%s:%s"\n' "$OTA_USER_VAL" "$OTA_PASS_VAL" | \
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    curl -fsS "${CURL_ARGS[@]}" -K - \
    -F "firmware=@${BIN_FILE}" "${TARGET_BASE}/update"

echo "[WAIT] Waiting for ESP32 to reboot and rejoin Wi-Fi..."
sleep 4
for _ in $(seq 1 15); do
    if status_json=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        curl -fsS "${CURL_ARGS[@]}" --connect-timeout 2 --max-time 4 "${TARGET_BASE}/status.json" 2>/dev/null); then
        echo "[DONE] ESP32 back online: $status_json"
        exit 0
    fi
    sleep 2
done

echo "[WARN] OTA upload succeeded, but /status.json did not respond within 34s." >&2
exit 1
