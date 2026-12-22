#!/usr/bin/env bash
set -euo pipefail

# Flash esp32_wifi_canary over USB (macOS / Linux) using arduino-cli.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FQBN="esp32:esp32:esp32:PartitionScheme=min_spiffs"
PORT=""
MONITOR=false
ESPRESSIF_URL="https://espressif.github.io/arduino-esp32/package_esp32_index.json"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Compile and flash esp32_wifi_canary over USB.

Options:
  --port DEVICE    Serial port (auto-detected if omitted, e.g. /dev/cu.usbserial-0001)
  --fqbn FQBN      Board FQBN (default: esp32:esp32:esp32:PartitionScheme=min_spiffs)
  --monitor        Open serial monitor at 115200 baud after upload
  -h, --help       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --port)
            [[ $# -ge 2 ]] || { echo "Error: --port requires a device path" >&2; exit 1; }
            PORT="$2"
            shift 2
            ;;
        --fqbn)
            [[ $# -ge 2 ]] || { echo "Error: --fqbn requires a value" >&2; exit 1; }
            FQBN="$2"
            shift 2
            ;;
        --monitor)
            MONITOR=true
            shift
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

# 1. Resolve arduino-cli (PATH or macOS Arduino IDE 2 / Homebrew locations)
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

# 2. Check secrets.h (POSIX [[:space:]] for macOS BSD grep compatibility)
SECRETS_FILE="$SCRIPT_DIR/secrets.h"
if [[ ! -f "$SECRETS_FILE" ]]; then
    echo "Error: Missing $SECRETS_FILE" >&2
    echo "Run: cp \"$SCRIPT_DIR/secrets.h.example\" \"$SECRETS_FILE\" and set WIFI_PASSWORD." >&2
    exit 1
fi

if ! grep -qE '^[[:space:]]*#define[[:space:]]+WIFI_PASSWORD[[:space:]]+"[^"]+"' "$SECRETS_FILE" || \
   grep -qE '^[[:space:]]*#define[[:space:]]+WIFI_PASSWORD[[:space:]]+"CHANGE_ME"' "$SECRETS_FILE"; then
    echo "Error: WIFI_PASSWORD in $SECRETS_FILE is missing, empty, or still CHANGE_ME." >&2
    exit 1
fi

if ! grep -qE '^[[:space:]]*#define[[:space:]]+OTA_PASSWORD[[:space:]]+"[^"]+"' "$SECRETS_FILE" || \
   grep -qE '^[[:space:]]*#define[[:space:]]+OTA_PASSWORD[[:space:]]+"(|CHANGE_ME)"' "$SECRETS_FILE"; then
    echo "[WARN] OTA_PASSWORD is unset or CHANGE_ME in secrets.h — remote /update OTA will stay disabled."
fi

# 3. Ensure esp32:esp32 core is installed
if ! "$ARDUINO_CLI" core list | grep -qE '^esp32:esp32[[:space:]]'; then
    echo "[SETUP] Installing esp32:esp32 core..."
    "$ARDUINO_CLI" config init >/dev/null 2>&1 || true
    "$ARDUINO_CLI" config add board_manager.additional_urls "$ESPRESSIF_URL" >/dev/null 2>&1 || true
    "$ARDUINO_CLI" core update-index
    "$ARDUINO_CLI" core install esp32:esp32
fi

# 4. Auto-detect USB serial port if not provided
if [[ -z "$PORT" ]]; then
    candidates=()
    shopt -s nullglob
    for p in /dev/cu.usbserial* /dev/cu.SLAB_USBtoUART* /dev/cu.wchusbserial* /dev/ttyUSB* /dev/ttyACM*; do
        candidates+=("$p")
    done
    shopt -u nullglob

    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo "Error: No ESP32 USB serial port detected." >&2
        echo "Check: (1) cable supports data (not charge-only), (2) Silicon Labs CP210x driver is installed." >&2
        exit 1
    elif [[ ${#candidates[@]} -gt 1 ]]; then
        echo "Error: Multiple serial ports found; pass --port explicitly:" >&2
        printf '  %s\n' "${candidates[@]}" >&2
        exit 1
    fi
    PORT="${candidates[0]}"
fi

echo "[FLASH] Port: $PORT | FQBN: $FQBN"
"$ARDUINO_CLI" compile --fqbn "$FQBN" "$SCRIPT_DIR"
"$ARDUINO_CLI" upload -p "$PORT" --fqbn "$FQBN" "$SCRIPT_DIR"
echo "[DONE] Upload complete."

if [[ "$MONITOR" == "true" ]]; then
    echo "[MONITOR] Opening 115200 baud serial monitor (Ctrl-C to exit)..."
    exec "$ARDUINO_CLI" monitor -p "$PORT" -c baudrate=115200
fi
