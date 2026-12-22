/*
 * InternetHealthCheck - ESP32 Wi-Fi Canary Probe
 * Hardware: ELEGOO ESP-32 USB-C (ESP-WROOM-32 / CP2102)
 *
 * Exposes read-only GET /status.json on port 80 for blackhole (192.168.1.2)
 * to poll every 5 minutes via --wifi-canary-url http://<esp32-ip>/status.json,
 * plus password-protected HTTP OTA on POST /update when OTA_PASSWORD is set.
 * Zero third-party libraries required (uses built-in WiFi, WebServer, WiFiUdp, Update).
 */

#include <WiFi.h>
#include <WebServer.h>
#include <WiFiUdp.h>
#include <Update.h>
#include <esp_system.h>
#include <esp_task_wdt.h>
#include <esp_timer.h>
#include <esp_idf_version.h>
#include <lwip/sockets.h>
#include <fcntl.h>
#include <errno.h>

#if __has_include("secrets.h")
  #include "secrets.h"
#else
  #error "Missing secrets.h — copy secrets.h.example to secrets.h and set WIFI_PASSWORD."
#endif

#ifndef OTA_USER
  #define OTA_USER "ota"
#endif
#ifndef OTA_PASSWORD
  #define OTA_PASSWORD ""
#endif
#ifndef OTA_ALLOWED_IP
  #define OTA_ALLOWED_IP ""
#endif
#ifndef STATUS_LED_PIN
  #define STATUS_LED_PIN 2
#endif
#ifndef STATUS_LED_ACTIVE_HIGH
  #define STATUS_LED_ACTIVE_HIGH 1
#endif

enum ProbeStatus : uint8_t {
  STATUS_BOOTING = 0,
  STATUS_HEALTHY,
  STATUS_DEGRADED,
  STATUS_OUTAGE
};

static const uint32_t PROBE_INTERVAL_MS      = 60000;
static const uint32_t WIFI_RETRY_BACKOFF_MS  = 60000;
static const uint32_t WIFI_RESTART_AFTER_MS  = 300000;
static const uint32_t WDT_TIMEOUT_S          = 30;
static const uint16_t DNS_TIMEOUT_MS         = 2000;
static const uint16_t TCP_TIMEOUT_MS         = 1500;
static const uint8_t  OTA_MAX_FAILURES       = 5;
static const uint32_t OTA_LOCKOUT_MS         = 300000;

WebServer server(80);
WiFiUDP udp;

static char cachedJson[1024] = "{\"schema_version\":1,\"host\":\"" CANARY_HOST "\",\"status\":\"Initializing\"}";
static uint32_t sampleSeq = 0;
static volatile uint32_t reconnectCount = 0;
static volatile bool everConnected = false;
static volatile bool gotIpPending = false;
static bool wifiDisconnected = false;
static uint32_t disconnectedSinceMs = 0;
static uint32_t lastRetryMs = 0;
static uint32_t lastProbeMs = 0;
static ProbeStatus currentStatus = STATUS_BOOTING;
static bool otaLedState = false;
static bool otaInProgress = false;

static void setLed(bool on) {
  digitalWrite(STATUS_LED_PIN, (on == (STATUS_LED_ACTIVE_HIGH != 0)) ? HIGH : LOW);
}

static void updateStatusLed(uint32_t now) {
  if (otaInProgress) {
    return; // Rapid flicker driven by handleOtaUpload()
  }
  if (WiFi.status() != WL_CONNECTED || currentStatus == STATUS_OUTAGE) {
    setLed(((now / 1000U) % 2U) == 0U); // Slow 1s blink on outage / Wi-Fi lost
  } else if (currentStatus == STATUS_DEGRADED) {
    uint32_t phase = now % 5000U;
    setLed(phase < 100U || (phase >= 250U && phase < 350U)); // Subtle double-blip every 5s
  } else {
    setLed(false); // Completely dark during normal Healthy operation
  }
}

static bool otaUploadStarted = false;
static bool otaAuthorized = false;
static bool otaWriteFailed = false;
static bool otaFirstChunk = true;
static bool otaSucceeded = false;
static char otaFailReason[96] = "";
static uint8_t otaAuthFailures = 0;
static bool otaLockoutActive = false;
static uint32_t otaLockoutUntilMs = 0;

static bool otaEnabled() {
  return strlen(OTA_PASSWORD) > 0 && strcmp(OTA_PASSWORD, "CHANGE_ME") != 0;
}

static bool otaClientAllowed() {
  IPAddress remote = server.client().remoteIP();
  IPAddress local = WiFi.localIP();
  IPAddress mask = WiFi.subnetMask();
  if (((uint32_t)remote & (uint32_t)mask) != ((uint32_t)local & (uint32_t)mask)) {
    return false; // Reject non-LAN / routed / VPN clients
  }
  if (strlen(OTA_ALLOWED_IP) == 0) {
    return true;
  }
  IPAddress allowed;
  if (!allowed.fromString(OTA_ALLOWED_IP)) {
    return false;
  }
  return remote == allowed;
}

static bool otaLockedOut() {
  if (!otaLockoutActive) {
    return false;
  }
  if ((int32_t)(millis() - otaLockoutUntilMs) >= 0) {
    otaLockoutActive = false;
    otaAuthFailures = 0;
    return false;
  }
  return true;
}

static void recordOtaAuthFailure() {
  if (otaAuthFailures < 255) {
    otaAuthFailures++;
  }
  if (otaAuthFailures >= OTA_MAX_FAILURES) {
    otaLockoutActive = true;
    otaLockoutUntilMs = millis() + OTA_LOCKOUT_MS;
    Serial.println("[OTA] Too many failed auth attempts; locking /update for 5m");
  }
}

static void resetOtaState() {
  otaInProgress = false;
  otaUploadStarted = false;
  otaAuthorized = false;
  otaWriteFailed = false;
  otaFirstChunk = true;
  otaSucceeded = false;
  otaFailReason[0] = '\0';
}

static const char* resetReasonStr(esp_reset_reason_t r) {
  switch (r) {
    case ESP_RST_POWERON:  return "POWERON";
    case ESP_RST_EXT:      return "EXT";
    case ESP_RST_SW:       return "SW";
    case ESP_RST_PANIC:    return "PANIC";
    case ESP_RST_INT_WDT:  return "INT_WDT";
    case ESP_RST_TASK_WDT: return "TASK_WDT";
    case ESP_RST_WDT:      return "WDT";
    case ESP_RST_BROWNOUT: return "BROWNOUT";
    default:               return "OTHER";
  }
}

// Keep event callback minimal and allocation-free (runs in arduino_events task).
static void onWiFiEvent(WiFiEvent_t event) {
  switch (event) {
    case ARDUINO_EVENT_WIFI_STA_GOT_IP:
      if (everConnected) {
        reconnectCount = reconnectCount + 1;
      }
      everConnected = true;
      gotIpPending = true;
      break;
    default:
      break;
  }
}

// Non-blocking LWIP TCP connect probe: returns latency in ms on SYN-ACK or active RST, -1 on timeout.
static int probeTcpPort(const char* host, uint16_t port, uint16_t timeoutMs) {
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons(port);
  if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
    return -1;
  }

  int fd = lwip_socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (fd < 0) {
    return -1;
  }

  int flags = lwip_fcntl(fd, F_GETFL, 0);
  if (flags < 0 || lwip_fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
    lwip_close(fd);
    return -1;
  }

  uint32_t startUs = (uint32_t)esp_timer_get_time();
  int rc = lwip_connect(fd, (struct sockaddr*)&addr, sizeof(addr));
  if (rc == 0) {
    int ms = (int)(((uint32_t)esp_timer_get_time() - startUs) / 1000U);
    lwip_close(fd);
    return ms < 1 ? 1 : ms;
  }
  if (errno != EINPROGRESS) {
    lwip_close(fd);
    return -1;
  }

  fd_set wfds;
  FD_ZERO(&wfds);
  FD_SET(fd, &wfds);
  struct timeval tv;
  tv.tv_sec = timeoutMs / 1000U;
  tv.tv_usec = (timeoutMs % 1000U) * 1000U;

  int sel = lwip_select(fd + 1, NULL, &wfds, NULL, &tv);
  if (sel <= 0) {
    lwip_close(fd);
    return -1;
  }

  int sockerr = 0;
  socklen_t slen = sizeof(sockerr);
  if (lwip_getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockerr, &slen) < 0) {
    lwip_close(fd);
    return -1;
  }
  lwip_close(fd);

  // Active RST (ECONNREFUSED) proves the host/gateway is alive at L3.
  if (sockerr == 0 || sockerr == ECONNREFUSED) {
    int ms = (int)(((uint32_t)esp_timer_get_time() - startUs) / 1000U);
    return ms < 1 ? 1 : ms;
  }
  return -1;
}

// Raw RFC 1035 UDP/53 DNS query builder & validator.
// If allowNxdomain is true, RCODE 0 (NOERROR) or 3 (NXDOMAIN) counts as valid server response.
static int probeDnsUdp53(const char* serverIp, const char* qname, bool allowNxdomain) {
  uint8_t pkt[128];
  memset(pkt, 0, sizeof(pkt));

  uint16_t txid = (uint16_t)(esp_random() & 0xFFFF);
  pkt[0] = (uint8_t)(txid >> 8);
  pkt[1] = (uint8_t)(txid & 0xFF);
  pkt[2] = 0x01; // RD=1
  pkt[5] = 0x01; // QDCOUNT=1

  size_t pos = 12;
  const char* p = qname;
  while (*p && pos + 6 < sizeof(pkt)) {
    const char* dot = strchr(p, '.');
    size_t len = dot ? (size_t)(dot - p) : strlen(p);
    if (len == 0 || len > 63 || pos + 1 + len >= sizeof(pkt) - 5) {
      return -1;
    }
    pkt[pos++] = (uint8_t)len;
    memcpy(pkt + pos, p, len);
    pos += len;
    if (!dot) break;
    p = dot + 1;
  }
  pkt[pos++] = 0x00; // Root label
  pkt[pos++] = 0x00; pkt[pos++] = 0x01; // QTYPE A
  pkt[pos++] = 0x00; pkt[pos++] = 0x01; // QCLASS IN

  udp.stop();
  if (!udp.begin(0)) return -1;

  uint32_t startUs = (uint32_t)esp_timer_get_time();
  if (!udp.beginPacket(serverIp, 53)) {
    udp.stop();
    return -1;
  }
  udp.write(pkt, pos);
  if (!udp.endPacket()) {
    udp.stop();
    return -1;
  }

  uint32_t deadline = millis() + DNS_TIMEOUT_MS;
  while ((int32_t)(millis() - deadline) < 0) {
    int packetSize = udp.parsePacket();
    if (packetSize > 0 && packetSize < 12) {
      udp.flush();
    } else if (packetSize >= 12) {
      uint8_t resp[256];
      int rlen = udp.read(resp, sizeof(resp));
      if (rlen >= 12) {
        uint16_t rxid = ((uint16_t)resp[0] << 8) | resp[1];
        bool isResp = (resp[2] & 0x80) != 0;
        uint8_t rcode = resp[3] & 0x0F;
        uint16_t ancount = ((uint16_t)resp[6] << 8) | resp[7];
        if (rxid == txid && isResp) {
          udp.stop();
          bool ok = allowNxdomain ? (rcode == 0 || rcode == 3) : (rcode == 0 && ancount >= 1);
          if (!ok) return -1;
          int ms = (int)(((uint32_t)esp_timer_get_time() - startUs) / 1000U);
          return ms < 1 ? 1 : ms;
        }
      }
    }
    delay(5);
  }
  udp.stop();
  return -1;
}

static void jsonEscape(const char* src, char* dst, size_t dstLen) {
  size_t j = 0;
  for (size_t i = 0; src[i] != '\0' && j + 2 < dstLen; i++) {
    char c = src[i];
    if (c == '"' || c == '\\') {
      dst[j++] = '\\';
      dst[j++] = c;
    } else if ((uint8_t)c >= 0x20) {
      dst[j++] = c;
    }
  }
  dst[j] = '\0';
}

static void formatIp(IPAddress ip, char* dst, size_t dstLen) {
  snprintf(dst, dstLen, "%u.%u.%u.%u", ip[0], ip[1], ip[2], ip[3]);
}

static void formatBssid(const uint8_t* bssid, char* dst, size_t dstLen) {
  if (!bssid) {
    dst[0] = '\0';
    return;
  }
  snprintf(dst, dstLen, "%02X:%02X:%02X:%02X:%02X:%02X",
           bssid[0], bssid[1], bssid[2], bssid[3], bssid[4], bssid[5]);
}

static void runProbeCycle(bool serviceHttp) {
  esp_task_wdt_reset();
  sampleSeq++;

  bool wifiConn = (WiFi.status() == WL_CONNECTED);
  int rssi = wifiConn ? WiFi.RSSI() : 0;
  int channel = wifiConn ? WiFi.channel() : 0;

  char ipBuf[16] = "";
  char bssidBuf[18] = "";
  if (wifiConn) {
    formatIp(WiFi.localIP(), ipBuf, sizeof(ipBuf));
    formatBssid(WiFi.BSSID(), bssidBuf, sizeof(bssidBuf));
  }

  int gwMs = -1;
  int piMs = -1;
  int upMs = -1;
  int wanMs = -1;

  if (wifiConn) {
    gwMs = probeTcpPort(GATEWAY_IP, 80, TCP_TIMEOUT_MS);
    if (gwMs < 0) gwMs = probeTcpPort(GATEWAY_IP, 443, TCP_TIMEOUT_MS);
    esp_task_wdt_reset();
    if (serviceHttp) server.handleClient();

    char qname[64];
    snprintf(qname, sizeof(qname), "hc-%lu-%04lx.cloudflare.com",
             (unsigned long)sampleSeq, (unsigned long)(esp_random() & 0xFFFF));
    piMs = probeDnsUdp53(PIHOLE_IP, qname, true);
    esp_task_wdt_reset();
    if (serviceHttp) server.handleClient();

    upMs = probeDnsUdp53(UPSTREAM_IP, "cloudflare.com", false);
    if (upMs < 0) upMs = probeDnsUdp53(UPSTREAM_ALT_IP, "cloudflare.com", false);
    esp_task_wdt_reset();
    if (serviceHttp) server.handleClient();

    wanMs = probeTcpPort(UPSTREAM_IP, 443, TCP_TIMEOUT_MS);
    if (wanMs < 0) wanMs = probeTcpPort(UPSTREAM_ALT_IP, 443, TCP_TIMEOUT_MS);
    esp_task_wdt_reset();
  }

  bool gwOk = (gwMs >= 0);
  bool piOk = (piMs >= 0);
  bool upOk = (upMs >= 0);
  bool wanOk = (wanMs >= 0);

  const char* overallStatus = "Healthy";
  if (!wifiConn || !gwOk || !piOk || !wanOk) {
    overallStatus = (!wifiConn || !gwOk) ? "Outage" : "Degraded";
    currentStatus = (!wifiConn || !gwOk) ? STATUS_OUTAGE : STATUS_DEGRADED;
  } else if (rssi <= -76 || piMs >= 250 || upMs >= 200) {
    overallStatus = "Degraded";
    currentStatus = STATUS_DEGRADED;
  } else {
    currentStatus = STATUS_HEALTHY;
  }

  char safeSsid[64];
  jsonEscape(WIFI_SSID, safeSsid, sizeof(safeSsid));
  uint64_t uptimeS = (uint64_t)(esp_timer_get_time() / 1000000ULL);
  const char* rst = resetReasonStr(esp_reset_reason());
  uint32_t recCount = reconnectCount;

  static char nextJson[1024];
  int n = snprintf(
    nextJson, sizeof(nextJson),
    "{\"schema_version\":1,\"host\":\"%s\",\"status\":\"%s\","
    "\"uptime_s\":%llu,\"sample_seq\":%lu,\"reset_reason\":\"%s\",\"heap_free_bytes\":%lu,"
    "\"wifi\":{\"connected\":%s,\"ssid\":\"%s\",\"bssid\":\"%s\",\"ip\":\"%s\","
    "\"channel\":%d,\"rssi_dbm\":%d,\"reconnect_count\":%lu},"
    "\"probes\":{\"gateway_ip\":\"%s\",\"gateway_ok\":%s,\"gateway_ms\":%d,"
    "\"pihole_target\":\"%s:53\",\"pihole_dns_ok\":%s,\"pihole_dns_ms\":%d,"
    "\"upstream_target\":\"%s\",\"upstream_dns_ok\":%s,\"upstream_dns_ms\":%d,"
    "\"internet_ok\":%s,\"internet_ms\":%d}}",
    CANARY_HOST, overallStatus,
    (unsigned long long)uptimeS, (unsigned long)sampleSeq, rst, (unsigned long)ESP.getFreeHeap(),
    wifiConn ? "true" : "false", safeSsid, bssidBuf, ipBuf,
    channel, rssi, (unsigned long)recCount,
    GATEWAY_IP, gwOk ? "true" : "false", gwMs,
    PIHOLE_IP, piOk ? "true" : "false", piMs,
    UPSTREAM_IP, upOk ? "true" : "false", upMs,
    wanOk ? "true" : "false", wanMs
  );
  if (n > 0 && (size_t)n < sizeof(nextJson)) {
    memcpy(cachedJson, nextJson, (size_t)n + 1);
  }
}

static void handleStatusJson() {
  server.sendHeader("Cache-Control", "no-store, max-age=0");
  server.send(200, "application/json", cachedJson);
}

static void handleOtaUpload() {
  // Always feed WDT during uploads so unauthenticated slow requests cannot trigger TASK_WDT.
  esp_task_wdt_reset();
  HTTPUpload& upload = server.upload();

  if (upload.status == UPLOAD_FILE_START) {
    resetOtaState();
    otaUploadStarted = true;

    if (!otaEnabled() || otaLockedOut() || !otaClientAllowed()) {
      Serial.println("[OTA] Rejected upload (disabled, locked out, or IP denied)");
      return;
    }
    if (!server.authenticate(OTA_USER, OTA_PASSWORD)) {
      Serial.println("[OTA] Rejected unauthorized upload attempt");
      return;
    }

    otaAuthorized = true;
    otaInProgress = true;
    Serial.printf("[OTA] Receiving %s...\n", upload.filename.c_str());
    if (!Update.begin(UPDATE_SIZE_UNKNOWN, U_FLASH)) {
      Update.printError(Serial);
      otaWriteFailed = true;
      snprintf(otaFailReason, sizeof(otaFailReason), "Update.begin failed");
      otaInProgress = false;
    }
  } else if (upload.status == UPLOAD_FILE_WRITE) {
    if (otaAuthorized && !otaWriteFailed && Update.isRunning()) {
      if (otaFirstChunk) {
        otaFirstChunk = false;
        if (upload.currentSize == 0 || upload.buf[0] != 0xE9) {
          Serial.println("[OTA] Invalid ESP32 firmware magic byte (expected 0xE9)");
          Update.abort();
          otaWriteFailed = true;
          snprintf(otaFailReason, sizeof(otaFailReason), "Invalid ESP32 firmware image");
          otaInProgress = false;
          return;
        }
      }
      if (Update.write(upload.buf, upload.currentSize) != upload.currentSize) {
        Update.printError(Serial);
        Update.abort();
        otaWriteFailed = true;
        snprintf(otaFailReason, sizeof(otaFailReason), "Flash write failed");
        otaInProgress = false;
      } else {
        otaLedState = !otaLedState;
        setLed(otaLedState);
      }
    }
  } else if (upload.status == UPLOAD_FILE_END) {
    if (otaAuthorized && !otaWriteFailed && Update.isRunning()) {
      otaSucceeded = Update.end(true);
      if (!otaSucceeded) {
        Update.printError(Serial);
        snprintf(otaFailReason, sizeof(otaFailReason), "Update.end failed");
      }
    }
    otaInProgress = false;
  } else if (upload.status == UPLOAD_FILE_ABORTED) {
    if (otaAuthorized && Update.isRunning()) {
      Update.abort();
      Serial.println("[OTA] Upload aborted");
    }
    otaWriteFailed = true;
    snprintf(otaFailReason, sizeof(otaFailReason), "Upload aborted");
    otaInProgress = false;
  }
}

static void handleOtaComplete() {
  if (!otaEnabled()) {
    resetOtaState();
    server.send(403, "text/plain", "OTA disabled (set OTA_PASSWORD in secrets.h)\n");
    return;
  }
  if (otaLockedOut()) {
    resetOtaState();
    server.send(429, "text/plain", "Too many failed OTA auth attempts; try again later\n");
    return;
  }
  if (!otaClientAllowed()) {
    resetOtaState();
    server.send(403, "text/plain", "OTA forbidden from this client IP\n");
    return;
  }
  // Re-verify authentication directly so non-multipart POSTs cannot reuse stale state.
  if (!server.authenticate(OTA_USER, OTA_PASSWORD)) {
    recordOtaAuthFailure();
    resetOtaState();
    server.requestAuthentication();
    return;
  }
  otaAuthFailures = 0;

  if (!otaUploadStarted) {
    resetOtaState();
    server.send(400, "text/plain", "Missing multipart firmware upload\n");
    return;
  }
  if (!otaWriteFailed && otaSucceeded && !Update.hasError()) {
    setLed(true);
    server.sendHeader("Connection", "close");
    server.send(200, "text/plain", "OTA OK - rebooting\n");
    server.client().flush();
    Serial.println("[OTA] Flash succeeded, rebooting...");
    delay(300);
    ESP.restart();
    return;
  }

  char errMsg[160];
  if (otaFailReason[0] != '\0') {
    snprintf(errMsg, sizeof(errMsg), "OTA failed: %s\n", otaFailReason);
  } else {
    snprintf(errMsg, sizeof(errMsg), "OTA failed: %s\n", Update.errorString());
  }
  resetOtaState();
  server.send(500, "text/plain", errMsg);
}

void setup() {
  pinMode(STATUS_LED_PIN, OUTPUT);
  setLed(false);
  Serial.begin(115200);
  delay(200);
  Serial.printf("\n[BOOT] InternetHealthCheck Wi-Fi Canary (%s) reset=%s\n",
                CANARY_HOST, resetReasonStr(esp_reset_reason()));

#if ESP_IDF_VERSION_MAJOR >= 5
  esp_task_wdt_config_t wdtCfg = {
    .timeout_ms = WDT_TIMEOUT_S * 1000,
    .idle_core_mask = 0,
    .trigger_panic = true,
  };
  if (esp_task_wdt_reconfigure(&wdtCfg) == ESP_ERR_INVALID_STATE) {
    esp_task_wdt_init(&wdtCfg);
  }
  esp_task_wdt_add(NULL);
#else
  esp_task_wdt_init(WDT_TIMEOUT_S, true);
  esp_task_wdt_add(NULL);
#endif

  WiFi.onEvent(onWiFiEvent);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false); // Disable modem sleep to prevent 100-300ms poll/ARP jitter
  WiFi.setAutoReconnect(true);
  WiFi.setHostname(CANARY_HOST);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

  Serial.printf("[WIFI] MAC=%s connecting to SSID=%s ...\n",
                WiFi.macAddress().c_str(), WIFI_SSID);

  uint32_t waitStart = millis();
  while (WiFi.status() != WL_CONNECTED && (millis() - waitStart) < 15000) {
    esp_task_wdt_reset();
    setLed(((millis() / 200U) % 2U) == 0U);
    delay(200);
  }
  setLed(false);
  if (WiFi.status() != WL_CONNECTED) {
    wifiDisconnected = true;
    disconnectedSinceMs = millis();
    lastRetryMs = disconnectedSinceMs;
  }

  runProbeCycle(false);
  lastProbeMs = millis();

  server.on("/status.json", HTTP_GET, handleStatusJson);
  server.on("/update", HTTP_POST, handleOtaComplete, handleOtaUpload);
  server.onNotFound([]() {
    server.send(404, "text/plain", "Not Found");
  });
  server.begin();
  Serial.printf("[HTTP] Listening on :80 (/status.json, OTA %s)\n",
                otaEnabled() ? "enabled on /update" : "disabled");
}

void loop() {
  esp_task_wdt_reset();
  server.handleClient();

  uint32_t now = millis();

  if (gotIpPending) {
    gotIpPending = false;
    WiFi.setSleep(false);
    char ipBuf[16];
    formatIp(WiFi.localIP(), ipBuf, sizeof(ipBuf));
    Serial.printf("[WIFI] Connected IP=%s RSSI=%d dBm\n", ipBuf, WiFi.RSSI());
  }

  if (WiFi.status() != WL_CONNECTED) {
    if (!wifiDisconnected) {
      wifiDisconnected = true;
      disconnectedSinceMs = now;
      lastRetryMs = now; // Give setAutoReconnect() a full backoff window first
    }
    if ((now - disconnectedSinceMs) >= WIFI_RESTART_AFTER_MS) {
      Serial.println("[WIFI] Disconnected >5m, restarting ESP32...");
      delay(100);
      ESP.restart();
    }
    if ((now - lastRetryMs) >= WIFI_RETRY_BACKOFF_MS) {
      lastRetryMs = now;
      Serial.println("[WIFI] Reconnecting...");
      WiFi.disconnect(false);
      delay(50);
      WiFi.setSleep(false);
      WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
    }
  } else {
    wifiDisconnected = false;
  }

  if (!otaInProgress && (now - lastProbeMs) >= PROBE_INTERVAL_MS) {
    lastProbeMs = now;
    runProbeCycle(true);
  }

  updateStatusLed(now);
  delay(10);
}
