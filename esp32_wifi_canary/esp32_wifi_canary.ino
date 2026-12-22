/*
 * InternetHealthCheck - ESP32 Wi-Fi Canary Probe
 * Hardware: ELEGOO ESP-32 USB-C (ESP-WROOM-32 / CP2102)
 *
 * Exposes read-only GET /status.json on port 80 for blackhole (192.168.1.2)
 * to poll every 5 minutes via --wifi-canary-url http://<esp32-ip>/status.json.
 * Zero third-party libraries required (uses built-in WiFi, WebServer, WiFiUdp).
 */

#include <WiFi.h>
#include <WebServer.h>
#include <WiFiUdp.h>
#include <Update.h>
#include <esp_system.h>
#include <esp_task_wdt.h>
#include <esp_timer.h>
#include <esp_idf_version.h>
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

static const uint32_t PROBE_INTERVAL_MS      = 60000;
static const uint32_t WIFI_RETRY_BACKOFF_MS  = 60000;
static const uint32_t WIFI_RESTART_AFTER_MS  = 300000;
static const uint32_t WDT_TIMEOUT_S          = 30;
static const uint16_t DNS_TIMEOUT_MS         = 2000;
static const uint16_t TCP_TIMEOUT_MS         = 1500;

WebServer server(80);
WiFiUDP udp;

static char cachedJson[1024] = "{\"schema_version\":1,\"host\":\"" CANARY_HOST "\",\"status\":\"Initializing\"}";
static uint32_t sampleSeq = 0;
static uint32_t reconnectCount = 0;
static bool everConnected = false;
static uint32_t disconnectedSinceMs = 0;
static uint32_t lastRetryMs = 0;
static uint32_t lastProbeMs = 0;
static bool otaInProgress = false;
static bool otaAuthorized = false;
static bool otaSucceeded = false;

static bool otaEnabled() {
  return strlen(OTA_PASSWORD) > 0 && strcmp(OTA_PASSWORD, "CHANGE_ME") != 0;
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

static void onWiFiEvent(WiFiEvent_t event) {
  switch (event) {
    case ARDUINO_EVENT_WIFI_STA_GOT_IP:
      if (everConnected) {
        reconnectCount++;
      }
      everConnected = true;
      disconnectedSinceMs = 0;
      Serial.printf("[WIFI] Connected IP=%s RSSI=%d dBm\n",
                    WiFi.localIP().toString().c_str(), WiFi.RSSI());
      break;
    case ARDUINO_EVENT_WIFI_STA_DISCONNECTED:
      if (disconnectedSinceMs == 0) {
        disconnectedSinceMs = millis();
      }
      break;
    default:
      break;
  }
}

// TCP connect probe: returns latency in ms if connected OR active RST (host alive), -1 on timeout.
static int probeTcpPort(const char* host, uint16_t port, uint16_t timeoutMs) {
  WiFiClient client;
  uint32_t startUs = (uint32_t)esp_timer_get_time();
  if (client.connect(host, port, timeoutMs)) {
    int ms = (int)(((uint32_t)esp_timer_get_time() - startUs) / 1000U);
    client.stop();
    return ms < 1 ? 1 : ms;
  }
  int elapsedMs = (int)(((uint32_t)esp_timer_get_time() - startUs) / 1000U);
  // Fast ECONNREFUSED/RST (< timeout/2) proves the host/gateway is reachable on L3.
  if (errno == ECONNREFUSED && elapsedMs < (int)(timeoutMs / 2)) {
    return elapsedMs < 1 ? 1 : elapsedMs;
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
    if (packetSize >= 12) {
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

static void runProbeCycle() {
  esp_task_wdt_reset();
  sampleSeq++;

  bool wifiConn = (WiFi.status() == WL_CONNECTED);
  int rssi = wifiConn ? WiFi.RSSI() : 0;
  int channel = wifiConn ? WiFi.channel() : 0;
  String ipStr = wifiConn ? WiFi.localIP().toString() : "";
  String bssidStr = wifiConn ? WiFi.BSSIDstr() : "";

  int gwMs = -1;
  int piMs = -1;
  int upMs = -1;
  int wanMs = -1;

  if (wifiConn) {
    gwMs = probeTcpPort(GATEWAY_IP, 80, TCP_TIMEOUT_MS);
    if (gwMs < 0) gwMs = probeTcpPort(GATEWAY_IP, 443, TCP_TIMEOUT_MS);
    esp_task_wdt_reset();

    char qname[64];
    snprintf(qname, sizeof(qname), "hc-%lu-%04lx.cloudflare.com",
             (unsigned long)sampleSeq, (unsigned long)(esp_random() & 0xFFFF));
    piMs = probeDnsUdp53(PIHOLE_IP, qname, true);
    esp_task_wdt_reset();

    upMs = probeDnsUdp53(UPSTREAM_IP, "cloudflare.com", false);
    if (upMs < 0) upMs = probeDnsUdp53(UPSTREAM_ALT_IP, "cloudflare.com", false);
    esp_task_wdt_reset();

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
  } else if (rssi <= -76 || piMs >= 250 || upMs >= 200) {
    overallStatus = "Degraded";
  }

  char safeSsid[64];
  jsonEscape(WIFI_SSID, safeSsid, sizeof(safeSsid));
  uint64_t uptimeS = (uint64_t)(esp_timer_get_time() / 1000000ULL);
  const char* rst = resetReasonStr(esp_reset_reason());

  snprintf(
    cachedJson, sizeof(cachedJson),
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
    wifiConn ? "true" : "false", safeSsid, bssidStr.c_str(), ipStr.c_str(),
    channel, rssi, (unsigned long)reconnectCount,
    GATEWAY_IP, gwOk ? "true" : "false", gwMs,
    PIHOLE_IP, piOk ? "true" : "false", piMs,
    UPSTREAM_IP, upOk ? "true" : "false", upMs,
    wanOk ? "true" : "false", wanMs
  );
}

static void handleStatusJson() {
  server.sendHeader("Cache-Control", "no-store, max-age=0");
  server.send(200, "application/json", cachedJson);
}

static void handleOtaUpload() {
  HTTPUpload& upload = server.upload();
  if (upload.status == UPLOAD_FILE_START) {
    otaAuthorized = false;
    otaSucceeded = false;
    if (!otaEnabled() || !server.authenticate(OTA_USER, OTA_PASSWORD)) {
      Serial.println("[OTA] Rejected unauthorized upload attempt");
      return;
    }
    otaAuthorized = true;
    otaInProgress = true;
    esp_task_wdt_reset();
    Serial.printf("[OTA] Receiving %s (%u bytes)...\n",
                  upload.filename.c_str(), (unsigned)upload.totalSize);
    if (!Update.begin(UPDATE_SIZE_UNKNOWN, U_FLASH)) {
      Update.printError(Serial);
      otaAuthorized = false;
      otaInProgress = false;
    }
  } else if (upload.status == UPLOAD_FILE_WRITE) {
    if (otaAuthorized) {
      esp_task_wdt_reset();
      if (Update.write(upload.buf, upload.currentSize) != upload.currentSize) {
        Update.printError(Serial);
      }
    }
  } else if (upload.status == UPLOAD_FILE_END) {
    if (otaAuthorized) {
      esp_task_wdt_reset();
      otaSucceeded = Update.end(true);
      if (!otaSucceeded) {
        Update.printError(Serial);
      }
    }
    otaInProgress = false;
  } else if (upload.status == UPLOAD_FILE_ABORTED) {
    if (otaAuthorized) {
      Update.abort();
      Serial.println("[OTA] Upload aborted");
    }
    otaInProgress = false;
  }
}

static void handleOtaComplete() {
  otaInProgress = false;
  if (!otaEnabled()) {
    server.send(403, "text/plain", "OTA disabled (set OTA_PASSWORD in secrets.h)\n");
    return;
  }
  if (!otaAuthorized) {
    server.requestAuthentication();
    return;
  }
  if (otaSucceeded && !Update.hasError()) {
    server.sendHeader("Connection", "close");
    server.send(200, "text/plain", "OTA OK - rebooting\n");
    Serial.println("[OTA] Flash succeeded, rebooting...");
    delay(300);
    ESP.restart();
  } else {
    server.send(500, "text/plain", String("OTA failed: ") + Update.errorString() + "\n");
  }
}

void setup() {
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
  esp_task_wdt_reconfigure(&wdtCfg);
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
    delay(250);
  }
  if (WiFi.status() != WL_CONNECTED) {
    disconnectedSinceMs = millis();
  }

  runProbeCycle();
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

  if (WiFi.status() != WL_CONNECTED) {
    if (disconnectedSinceMs == 0) disconnectedSinceMs = now;
    if ((now - disconnectedSinceMs) >= WIFI_RESTART_AFTER_MS) {
      Serial.println("[WIFI] Disconnected >5m, restarting ESP32...");
      delay(100);
      ESP.restart();
    }
    if ((now - lastRetryMs) >= WIFI_RETRY_BACKOFF_MS) {
      lastRetryMs = now;
      Serial.println("[WIFI] Reconnecting...");
      WiFi.disconnect(true);
      delay(50);
      WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
    }
  } else {
    disconnectedSinceMs = 0;
  }

  if (!otaInProgress && (now - lastProbeMs) >= PROBE_INTERVAL_MS) {
    lastProbeMs = now;
    runProbeCycle();
  }

  delay(10);
}
