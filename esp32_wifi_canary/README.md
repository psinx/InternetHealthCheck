# ESP32 Wi-Fi Canary (`TINDA`)

Standalone read-only Wi-Fi probe for **ELEGOO ESP-32 USB-C (CP2102)** that tests 2.4 GHz Wi-Fi signal/reconnects, router gateway (`192.168.1.1`), Pi-hole DNS (`192.168.1.2:53`), and upstream WAN (`1.1.1.1` / `9.9.9.9`), serving `GET /status.json` for `blackhole` to poll every 5 minutes.

## 1. Configure Wi-Fi Credentials

```bash
cp esp32_wifi_canary/secrets.h.example esp32_wifi_canary/secrets.h
# Edit esp32_wifi_canary/secrets.h and set WIFI_PASSWORD and OTA_PASSWORD (never committed)
```

## 2. Flash from macOS (`flash_usb.sh`, `arduino-cli`, or Arduino IDE)

### Option A: One-command USB script (recommended)
```bash
./esp32_wifi_canary/flash_usb.sh --monitor
```
Auto-detects the CP2102 serial port, installs the `esp32:esp32` core if missing, validates `secrets.h`, compiles, flashes, and opens the `115200` baud serial monitor. Pass `--port /dev/cu.usbserial-0001` if multiple serial devices are attached.

### Option B: Manual `arduino-cli`
```bash
brew install arduino-cli
arduino-cli config init
arduino-cli config add board_manager.additional_urls https://espressif.github.io/arduino-esp32/package_esp32_index.json
arduino-cli core update-index
arduino-cli core install esp32:esp32

# Find the CP2102 USB serial port (e.g. /dev/cu.usbserial-0001)
ls /dev/cu.usbserial* /dev/cu.SLAB_USBtoUART*

# Compile & upload
arduino-cli compile --fqbn esp32:esp32:esp32:PartitionScheme=min_spiffs esp32_wifi_canary
arduino-cli upload -p /dev/cu.usbserial-0001 --fqbn esp32:esp32:esp32:PartitionScheme=min_spiffs esp32_wifi_canary

# Watch boot log to grab MAC & assigned IP
arduino-cli monitor -p /dev/cu.usbserial-0001 -c baudrate=115200
```

### Option C: Arduino IDE
1. Add `https://espressif.github.io/arduino-esp32/package_esp32_index.json` in **Settings → Additional Boards Manager URLs**, then install **esp32 by Espressif Systems**.
2. Open `esp32_wifi_canary/esp32_wifi_canary.ino`.
3. Select **Board: ESP32 Dev Module** and your **CP2102 Port** (`/dev/cu.usbserial-*`), then click **Upload**.
4. Open **Serial Monitor** (`115200` baud) to see the MAC address and IP.

*(If upload stalls on `Connecting...`, hold the **BOOT** button on the ELEGOO board for 1 second as upload begins.)*

## 3. Pin IP on EdgeRouter X & Enable Polling on `blackhole`

1. On your ER-X (`192.168.1.1`), reserve a static DHCP lease (e.g. `192.168.1.9`) for the ESP32's MAC address.
2. Plug the ESP32 into your dedicated Apple 5W USB-A cube (USB-A to USB-C cable).
3. Verify `curl http://192.168.1.9/status.json` returns valid JSON, then add `--wifi-canary-url http://192.168.1.9/status.json` to `blackhole`'s `*/5` and `@reboot` cron lines.

## 4. Remote OTA Updates (Wi-Fi)

After **one USB flash** (`./esp32_wifi_canary/flash_usb.sh --monitor`) with `OTA_PASSWORD` set in `esp32_wifi_canary/secrets.h`, future firmware updates can be pushed wirelessly over HTTP (`POST /update`) without unplugging the board:

```bash
# Recommended: compiles to a temp dir, reads OTA_PASSWORD from secrets.h via stdin, and verifies reboot
./esp32_wifi_canary/flash_ota.sh --host 192.168.1.9

# From inside an isolated container (tunneled through blackhole):
./esp32_wifi_canary/flash_ota.sh --host 192.168.1.9 --via-ssh prateek@192.168.1.2
```

Or manually (prompts for the password without saving it in shell history):
```bash
arduino-cli compile --fqbn esp32:esp32:esp32:PartitionScheme=min_spiffs --output-dir /tmp/esp32_build esp32_wifi_canary
curl -fsS --http1.1 -H "Expect:" --connect-timeout 5 --max-time 60 -u ota \
  -F "firmware=@/tmp/esp32_build/esp32_wifi_canary.ino.bin" \
  http://192.168.1.9/update
```

Leaving `OTA_PASSWORD` empty or `"CHANGE_ME"` keeps `/update` disabled (`403`). A failed or aborted upload leaves the running partition untouched; however, stock `arduino-esp32` bootloaders do not auto-rollback on bad `WIFI_PASSWORD` or post-boot crashes (use `flash_usb.sh` for USB recovery if needed).

## 5. Status LED (`GPIO 2`, Blue — Dark When Healthy)

*(Note: the red LED on the ELEGOO ESP-32 is hardwired to 3.3V power and always stays on.)*

| State | Blue LED (`GPIO 2`) |
|---|---|
| **Healthy** | **Off** (completely dark) |
| **Boot / Joining Wi-Fi** | Fast blink (`200ms`) until connected |
| **OTA Update (`/update`)** | Rapid flicker during upload |
| **Degraded** *(weak RSSI, slow DNS, or WAN fail)* | Double-blip every `5s` |
| **Outage / Wi-Fi lost** | Slow steady blink (`1s on / 1s off`) |
