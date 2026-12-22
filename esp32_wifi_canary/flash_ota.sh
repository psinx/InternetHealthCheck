#!/usr/bin/env bash
set -euo pipefail

# Flash esp32_wifi_canary directly over LAN HTTP OTA (POST /update) without leaking OTA_PASSWORD to ps/history.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="192.168.1.9"
FQBN="esp32:esp32:esp32:PartitionScheme=min_spiffs"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Compile esp32_wifi_canary (via arduino-cli or PlatformIO) and push an OTA update directly over LAN HTTP (/update).

Options:
  --host IP_OR_HOST  ESP32 IP or hostname (default: 192.168.1.9)
  --fqbn FQBN        Board FQBN for arduino-cli (default: esp32:esp32:esp32:PartitionScheme=min_spiffs)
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

PIO_CLI=""
if [[ -z "$ARDUINO_CLI" ]] && command -v pio >/dev/null 2>&1 && [[ -f "$SCRIPT_DIR/platformio.ini" ]]; then
    PIO_CLI="$(command -v pio)"
fi

if [[ -z "$ARDUINO_CLI" && -z "$PIO_CLI" ]]; then
    echo "Error: neither arduino-cli nor pio (PlatformIO) found." >&2
    if [[ "$(uname -s)" == "Darwin" ]]; then
        echo "Install with: brew install arduino-cli" >&2
    else
        echo "Install PlatformIO (pio) or arduino-cli." >&2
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
cleanup() {
    rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

if [[ -n "$ARDUINO_CLI" ]]; then
    echo "[BUILD] Compiling $SCRIPT_DIR via arduino-cli ($FQBN)..."
    "$ARDUINO_CLI" compile --fqbn "$FQBN" --build-path "$BUILD_DIR/build" --output-dir "$BUILD_DIR" "$SCRIPT_DIR"
    BIN_FILE="$BUILD_DIR/esp32_wifi_canary.ino.bin"
else
    echo "[BUILD] Compiling $SCRIPT_DIR via PlatformIO (esp32dev)..."
    "$PIO_CLI" run -d "$SCRIPT_DIR" -e esp32dev
    BIN_FILE="$SCRIPT_DIR/.pio/build/esp32dev/firmware.bin"
fi

if [[ ! -f "$BIN_FILE" ]]; then
    echo "Error: Expected firmware binary not found at $BIN_FILE" >&2
    exit 1
fi

TARGET_BASE="http://${HOST}"
CURL_ARGS=(--noproxy '*' --http1.1 -H "Expect:" --connect-timeout 5 --max-time 60)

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
