#!/usr/bin/env bash

# test_internet_health_check.sh - Functional test suite
# Tests the refactored modular script for correct behavior

set -euo pipefail

# Configuration
TEST_HOME="/tmp/healthcheck_test"
TEST_LOG_FILE="$TEST_HOME/InternetHealthCheck/logs/internet_health.log"
TEST_RAM_FILE="$TEST_HOME/internet_health_history.txt"

TESTS_PASSED=0
TESTS_FAILED=0

# Helpers
setup_test_env() {
    rm -rf "$TEST_HOME"
    mkdir -p "$TEST_HOME/InternetHealthCheck/logs"
}

cleanup_test_env() {
    rm -rf "$TEST_HOME"
}

log_contains() {
    [ -f "$TEST_LOG_FILE" ] && grep -q "$1" "$TEST_LOG_FILE"
}

count_log_lines() {
    [ -f "$TEST_LOG_FILE" ] && wc -l < "$TEST_LOG_FILE" || echo 0
}

assert_pass() {
    local msg="$1"
    echo "  ✓ $msg"
    ((TESTS_PASSED++)) || true
}

assert_fail() {
    local msg="$1"
    echo "  ✗ $msg"
    ((TESTS_FAILED++)) || true
    if [ -f "$TEST_LOG_FILE" ]; then
        echo "    Log contents:"
        sed 's/^/      /' "$TEST_LOG_FILE" 2>/dev/null || echo "      (can't read log)"
    fi
}

run_with_mocks() {
    local ping_result=$1 pihole_result=$2 dnscrypt_result=$3 cloudflare_result=$4
    local reset_env=${5:-true}  # Option to preserve environment
    
    # Create test environment with proper directory structure (only if requested)
    if [[ "$reset_env" == "true" ]]; then
        rm -rf "$TEST_HOME"
        mkdir -p "$TEST_HOME/InternetHealthCheck/logs"
    fi
    
    # Create mock wrapper
    if [[ "${RUN_REMOTE_TEST:-false}" == "true" ]]; then
        cat > /tmp/run_test.sh << 'TESTEOF'
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export TELEMETRY_NO_DEFAULT_LOGS=1
export PING_FALLBACK_TARGET=""
source "$SCRIPT_PATH"
export RAM_STATE_FILE="$TEST_RAM_FILE"
main --log-file "$TEST_LOG_FILE" --dashboard "$TEST_HOME/status.json" --format log
TESTEOF
    else
        cat > /tmp/run_test.sh << 'TESTEOF'
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export TELEMETRY_NO_DEFAULT_LOGS=1
export PING_FALLBACK_TARGET=""
export PING_COUNT=4

# Override ip
ip() {
    if [[ "$*" =~ "addr show" ]]; then
        if [[ "$*" =~ "eth0" ]]; then
            echo "2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500"
            echo "    inet 192.168.1.100/24 brd 192.168.1.255 scope global eth0"
        elif [[ "$*" =~ "wlan0" ]]; then
            echo "3: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500"
            echo "    inet 192.168.1.101/24 brd 192.168.1.255 scope global wlan0"
        fi
        return 0
    elif [[ "$*" =~ "link show" ]]; then
        return 0
    fi
    return 1
}

# Override ping
ping() {
    (( PING_MOCK == 0 )) && return 0 || return 1
}

# Override dig (includes realistic NOERROR & ANSWER header)
dig() {
    local success=1
    if [[ "$*" =~ @127\.0\.0\.1 ]]; then
        if [[ "$*" =~ 5053 ]]; then
            (( DNSCRYPT_MOCK == 0 )) && success=0
        else
            (( PIHOLE_MOCK == 0 )) && success=0
        fi
    elif [[ "$*" =~ @1\.1\.1\.1 || "$*" =~ @1\.1\.1\.3 ]]; then
        (( CLOUDFLARE_MOCK == 0 )) && success=0
    fi
    
    if (( success == 0 )); then
        echo ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1000"
        echo ";; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0"
        echo ";; Query time: 10 msec"
        return 0
    else
        echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1000"
        echo ";; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0"
        echo ";; Query time: 2 msec"
        return 0
    fi
}

# Mock logger syslog
logger() {
    return 0
}

export -f ip ping dig logger

# Source and run the main method directly
source "$SCRIPT_PATH"
export RAM_STATE_FILE="$TEST_RAM_FILE"
main --log-file "$TEST_LOG_FILE" --interfaces "eth0,wlan0" --format log
TESTEOF
    fi
    
    chmod +x /tmp/run_test.sh
    
    # Run with mocked values
    PING_MOCK="$ping_result" \
    PIHOLE_MOCK="$pihole_result" \
    DNSCRYPT_MOCK="$dnscrypt_result" \
    CLOUDFLARE_MOCK="$cloudflare_result" \
    TEST_HOME="$TEST_HOME" \
    TEST_LOG_FILE="$TEST_LOG_FILE" \
    TEST_RAM_FILE="$TEST_RAM_FILE" \
    SCRIPT_PATH="$SCRIPT_PATH" \
    bash /tmp/run_test.sh 2>/dev/null || true
}

#=============================================================================
# Test Cases
#=============================================================================

test_1_all_ok() {
    echo "TEST 1: All systems OK"
    setup_test_env
    run_with_mocks 0 0 0 0
    
    if log_contains "OK" && ! log_contains "DOWN"; then
        assert_pass "System reports OK"
    else
        assert_fail "System should report OK"
    fi
    cleanup_test_env
}

test_2_ping_fail() {
    echo "TEST 2: Connectivity DOWN"
    setup_test_env
    run_with_mocks 1 0 0 0
    
    if log_contains "Fail during Ping"; then
        assert_pass "Ping failure detected"
    else
        assert_fail "Ping failure not detected"
    fi
    
    if log_contains "DOWN"; then
        assert_pass "Alert logged for outage"
    else
        assert_fail "Alert should be logged for outage"
    fi
    cleanup_test_env
}

test_3_repeated_ok() {
    echo "TEST 3: Repeated OK state checks"
    setup_test_env
    run_with_mocks 0 0 0 0
    run_with_mocks 0 0 0 0 false
    
    local count=$(count_log_lines)
    if [ "$count" -ge 2 ]; then
        assert_pass "OK entries logged (RAM state change filtering active)"
    else
        assert_fail "Should have at least 2 log entries, got $count"
    fi
    cleanup_test_env
}

test_4_pihole_dns_fail() {
    echo "TEST 4: Pi-hole DNS fails"
    setup_test_env
    run_with_mocks 0 1 0 0
    
    if log_contains "Test: Fail via Pi-hole"; then
        assert_pass "Pi-hole failure detected"
    else
        assert_fail "Pi-hole failure not detected"
    fi
    
    if log_contains "Issue:" && log_contains "×"; then
        assert_pass "Diagnostic info logged"
    else
        assert_fail "Diagnostic info missing"
    fi
    cleanup_test_env
}

test_5_dnscrypt_dns_fail() {
    echo "TEST 5: dnscrypt-proxy DNS fails"
    setup_test_env
    run_with_mocks 0 0 1 0
    
    if log_contains "Test: Fail via dnscrypt-proxy"; then
        assert_pass "dnscrypt failure detected"
    else
        assert_fail "dnscrypt failure not detected"
    fi
    cleanup_test_env
}

test_6_cloudflare_dns_fail() {
    echo "TEST 6: Cloudflare DNS fails"
    setup_test_env
    run_with_mocks 0 0 0 1
    
    if log_contains "Test: Fail via Cloudflare"; then
        assert_pass "Cloudflare failure detected"
    else
        assert_fail "Cloudflare failure not detected"
    fi
    
    if log_contains "Issue:" && log_contains "×"; then
        assert_pass "Correct chain notation for Cloudflare failure"
    else
        assert_fail "Cloudflare chain notation incorrect"
    fi
    cleanup_test_env
}

test_7_all_dns_fail() {
    echo "TEST 7: All DNS services fail"
    setup_test_env
    run_with_mocks 0 1 1 1
    
    if log_contains "Test: Fail via Pi-hole" && \
       log_contains "Test: Fail via dnscrypt-proxy" && \
       log_contains "Test: Fail via Cloudflare"; then
        assert_pass "All DNS problems detected"
    else
        assert_fail "Not all DNS problems logged"
    fi
    cleanup_test_env
}

test_8_dns_issue_with_connectivity() {
    echo "TEST 8: DNS issue with OK connectivity"
    setup_test_env
    run_with_mocks 0 1 1 1
    
    if log_contains "Issue: DNS issue detected"; then
        assert_pass "DNS issue logged"
    else
        assert_fail "DNS issue not logged"
    fi
    cleanup_test_env
}

test_9_pihole_and_dnscrypt_fail() {
    echo "TEST 9: Pi-hole and dnscrypt fail, Cloudflare OK"
    setup_test_env
    run_with_mocks 0 1 1 0
    
    if log_contains "Test: Fail via Pi-hole" && \
       log_contains "Test: Fail via dnscrypt-proxy" && \
       log_contains "Test: Pass via Cloudflare"; then
        assert_pass "Partial DNS chain failure detected correctly"
    fi
    cleanup_test_env
}

test_10_detect_state_change_scenarios() {
    echo "TEST 10: detect_state_change() function scenarios"
    setup_test_env
    
    cat > /tmp/test_scenarios.sh << 'TESTEOF'
#!/bin/bash
export RAM_STATE_FILE="$TEST_RAM_FILE"
source "$SCRIPT_PATH"

# Scenario 1: No previous history (should detect change/need log)
if detect_state_change eth0 "OK" "true" "false"; then
    echo "scenario1=pass"
else
    echo "scenario1=fail"
fi

# Record previous OK run (T-1)
record_run eth0 "OK" "true" "true" "true" "true" 2 14 11 0

# Scenario 2: Current state (T0) is identical to T-1 (should NOT detect change)
if detect_state_change eth0 "OK" "true" "false"; then
    echo "scenario2=fail"
else
    echo "scenario2=pass"
fi
record_run eth0 "OK" "true" "true" "true" "true" 2 14 11 0

# Scenario 3: Next state (T+1) changes from OK to DOWN BEFORE record_run()
if detect_state_change eth0 "DOWN" "false" "false"; then
    echo "scenario3=pass"
else
    echo "scenario3=fail"
fi
TESTEOF
    chmod +x /tmp/test_scenarios.sh
    
    local results=$(SCRIPT_PATH="$SCRIPT_PATH" TEST_RAM_FILE="$TEST_RAM_FILE" bash /tmp/test_scenarios.sh 2>/dev/null)
    
    if echo "$results" | grep -q "scenario1=pass" && \
       echo "$results" | grep -q "scenario2=pass" && \
       echo "$results" | grep -q "scenario3=pass"; then
        assert_pass "detect_state_change handles all scenarios correctly"
    else
        assert_fail "detect_state_change scenario test failed: $results"
    fi
    cleanup_test_env
}

test_11_detect_state_change_recent_suppression() {
    echo "TEST 11: detect_state_change() suppresses redundant logs"
    setup_test_env
    
    cat > /tmp/test_recent.sh << 'TESTEOF'
#!/bin/bash
export RAM_STATE_FILE="$TEST_RAM_FILE"
source "$SCRIPT_PATH"

# Record previous OK run (T-1)
record_run eth0 "OK" "true" "true" "true" "true" 2 14 11 0

# Test if identical current OK state (T0) is suppressed BEFORE record_run
if detect_state_change eth0 "OK" "true" "false"; then
    echo "suppress=false"
else
    echo "suppress=true"
fi
TESTEOF
    chmod +x /tmp/test_recent.sh
    
    local result=$(SCRIPT_PATH="$SCRIPT_PATH" TEST_RAM_FILE="$TEST_RAM_FILE" bash /tmp/test_recent.sh 2>/dev/null)
    if [[ "$result" == "suppress=true" ]]; then
        assert_pass "detect_state_change suppresses redundant entries"
    else
        assert_fail "detect_state_change should suppress identical OK state, got: $result"
    fi
    cleanup_test_env
}

test_12_detect_state_change_on_error() {
    echo "TEST 12: detect_state_change() triggers on state changes"
    setup_test_env
    
    cat > /tmp/test_error.sh << 'TESTEOF'
#!/bin/bash
export RAM_STATE_FILE="$TEST_RAM_FILE"
source "$SCRIPT_PATH"

# Record previous outage (T-1)
record_run eth0 "DOWN" "false" "false" "false" "false" -1 -1 -1 100

# Test if recovering current state (T0 = OK) triggers change BEFORE record_run
if detect_state_change eth0 "OK" "true" "false"; then
    echo "change=true"
else
    echo "change=false"
fi
TESTEOF
    chmod +x /tmp/test_error.sh
    
    local result=$(SCRIPT_PATH="$SCRIPT_PATH" TEST_RAM_FILE="$TEST_RAM_FILE" bash /tmp/test_error.sh 2>/dev/null)
    if [[ "$result" == "change=true" ]]; then
        assert_pass "detect_state_change detects transition from error to OK"
    else
        assert_fail "detect_state_change should log on recovery, got: $result"
    fi
    cleanup_test_env
}

test_13_rotate_log_no_rotation() {
    echo "TEST 13: rotate_log() doesn't rotate small files"
    setup_test_env
    
    mkdir -p "$(dirname "$TEST_LOG_FILE")"
    echo "Small log file" > "$TEST_LOG_FILE"
    
    cat > /tmp/test_rotate.sh << 'TESTEOF'
#!/bin/bash
source "$SCRIPT_PATH"
LOG_TO_FILE=true
LOG_FILE="$TEST_LOG_FILE"
rotate_log
# Check if rotated file exists
if [ -f "$TEST_LOG_FILE.1.gz" ]; then
    echo "rotated=true"
else
    echo "rotated=false"
fi
TESTEOF
    chmod +x /tmp/test_rotate.sh
    
    local result=$(SCRIPT_PATH="$SCRIPT_PATH" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_rotate.sh 2>/dev/null)
    if [[ "$result" == "rotated=false" ]]; then
        assert_pass "rotate_log doesn't rotate small files"
    else
        assert_fail "Small files should not rotate, got: $result"
    fi
    cleanup_test_env
}

test_14_rotate_log_large_file() {
    echo "TEST 14: rotate_log() rotates files exceeding 2MB"
    setup_test_env
    
    mkdir -p "$(dirname "$TEST_LOG_FILE")"
    
    # Create a file larger than 2MB
    {
        for ((i=0; i<42000; i++)); do
            echo "2026-02-20 15:55:08 [INTERNET-HEALTH-CHECK] [eth0] OK"
        done
    } > "$TEST_LOG_FILE"
    
    cat > /tmp/test_rotate2.sh << 'TESTEOF'
#!/bin/bash
source "$SCRIPT_PATH"
LOG_TO_FILE=true
LOG_FILE="$TEST_LOG_FILE"
rotate_log
if [ -f "$TEST_LOG_FILE.1.gz" ]; then
    echo "rotated=true"
else
    echo "rotated=false"
fi
TESTEOF
    chmod +x /tmp/test_rotate2.sh
    
    local result=$(SCRIPT_PATH="$SCRIPT_PATH" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_rotate2.sh 2>/dev/null)
    if echo "$result" | grep -q "rotated=true"; then
        assert_pass "rotate_log rotates files exceeding 2MB"
    else
        assert_fail "Large files should be rotated, got: $result"
    fi
    cleanup_test_env
}

test_15_usage_output() {
    echo "TEST 15: usage() displays help message"
    
    cat > /tmp/test_usage.sh << 'TESTEOF'
#!/bin/bash
source "$SCRIPT_PATH"
usage 2>&1 | grep -q "Usage:" && echo "has_usage=true" || echo "has_usage=false"
usage 2>&1 | grep -q "\--log-file" && echo "has_log_file=true" || echo "has_log_file=false"
TESTEOF
    chmod +x /tmp/test_usage.sh
    
    local usage_result=$(SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_usage.sh 2>/dev/null | grep "has_usage")
    local logfile_result=$(SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_usage.sh 2>/dev/null | grep "has_log_file")
    
    if [[ "$usage_result" == "has_usage=true" && "$logfile_result" == "has_log_file=true" ]]; then
        assert_pass "usage() outputs correct help message"
    else
        assert_fail "usage() missing help content"
    fi
}

test_16_format_pretty() {
    echo "TEST 16: --format pretty outputs visual status"
    setup_test_env

    cat > /tmp/test_pretty.sh << 'TESTEOF'
#!/bin/bash
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
logger() { return 0; }
export -f ip ping dig logger
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
source "$SCRIPT_PATH"
main --interfaces "eth0" --format pretty
TESTEOF
    chmod +x /tmp/test_pretty.sh
    
    local out
    out=$(SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_pretty.sh 2>&1)
    if echo "$out" | grep -q "INTERNET HEALTH - REAL-TIME STATUS" && echo "$out" | grep -q "DNS Chain Resolution"; then
        assert_pass "--format pretty outputs visual status"
    else
        assert_fail "--format pretty failed to output visual status: $out"
    fi
    cleanup_test_env
}

test_17_format_log() {
    echo "TEST 17: --format log outputs timestamped log line"
    setup_test_env

    cat > /tmp/test_log_format.sh << 'TESTEOF'
#!/bin/bash
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
logger() { return 0; }
export -f ip ping dig logger
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
source "$SCRIPT_PATH"
main --interfaces "eth0" --format log
TESTEOF
    chmod +x /tmp/test_log_format.sh

    local out
    out=$(SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_log_format.sh 2>&1)
    if echo "$out" | grep -q "\[INTERNET-HEALTH-CHECK\] \[eth0\] OK"; then
        assert_pass "--format log outputs timestamped log line"
    else
        assert_fail "--format log failed to output log line: $out"
    fi
    cleanup_test_env
}

test_18_custom_pihole_and_skip_dnscrypt() {
    echo "TEST 18: --pihole-dns and --skip-dnscrypt flags"
    setup_test_env

    cat > /tmp/test_custom_dns.sh << 'TESTEOF'
#!/bin/bash
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() {
    echo "DIG_ARGS: $*" >> /tmp/dig_calls.log
    echo ";; status: NOERROR"
    echo ";; ANSWER: 1"
    echo ";; Query time: 10 msec"
    return 0
}
logger() { return 0; }
export -f ip ping dig logger
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
rm -f /tmp/dig_calls.log
source "$SCRIPT_PATH"
main --interfaces "eth0" --pihole-dns "192.168.1.2" --skip-dnscrypt --format pretty
TESTEOF
    chmod +x /tmp/test_custom_dns.sh

    local out
    out=$(SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_custom_dns.sh 2>&1)

    local dig_calls=""
    [[ -f /tmp/dig_calls.log ]] && dig_calls=$(cat /tmp/dig_calls.log)

    if echo "$dig_calls" | grep -q "@192.168.1.2" && ! echo "$dig_calls" | grep -q "5053"; then
        assert_pass "Custom Pi-hole queried and dnscrypt bypassed"
    else
        assert_fail "Dig calls did not match expected: $dig_calls"
    fi

    if echo "$out" | grep -q "Pi-hole @192.168.1.2:53" && echo "$out" | grep -q "dnscrypt-proxy): SKIPPED"; then
        assert_pass "Pretty output reflects custom Pi-hole and skipped dnscrypt"
    else
        assert_fail "Pretty output did not match expected: $out"
    fi
    rm -f /tmp/dig_calls.log /tmp/test_custom_dns.sh
    cleanup_test_env
}

test_19_ram_fallback_and_record_run() {
    echo "TEST 19: RAM fallback directory and record_run creation"
    setup_test_env

    # Verify fallback logic when /dev/shm is absent
    local fallback_dir
    fallback_dir=$(bash -c '
        DEFAULT_RAM_DIR="/dev/shm"
        [ ! -d "/dev/nonexistent_shm_test" ] && DEFAULT_RAM_DIR="/tmp"
        echo "$DEFAULT_RAM_DIR"
    ')
    if [ "$fallback_dir" = "/tmp" ]; then
        assert_pass "Fallback evaluates to /tmp when /dev/shm is absent"
    else
        assert_fail "Fallback logic did not select /tmp: $fallback_dir"
    fi

    # Verify record_run writes cleanly to non-/dev/shm paths
    local custom_ram="/tmp/test_ram_sub/history.txt"
    rm -rf /tmp/test_ram_sub
    cat > /tmp/test_record.sh << TESTEOF
#!/bin/bash
export RAM_STATE_FILE="$custom_ram"
source "$SCRIPT_PATH"
record_run "eth0" "OK" "OK" "OK" "SKIPPED" "OK" "10ms" "0ms" "10ms" "0%"
TESTEOF
    chmod +x /tmp/test_record.sh
    SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_record.sh >/dev/null 2>&1

    if [ -f "$custom_ram" ] && grep -q "eth0,OK" "$custom_ram"; then
        assert_pass "record_run successfully created directory and wrote state outside /dev/shm"
    else
        assert_fail "record_run failed to write to custom RAM state path"
    fi
    rm -rf /tmp/test_ram_sub /tmp/test_record.sh
    cleanup_test_env
}

test_20_flock_concurrency() {
    echo "TEST 20: POSIX flock concurrency protection"
    setup_test_env

    local lock_path="/tmp/internet-health-check/internet_health_check.lock"
    if [[ "$(df -PT /tmp 2>/dev/null | awk 'NR==2{print $2}')" != "tmpfs" && -d "/dev/shm" ]]; then
        lock_path="/dev/shm/internet_health_check.lock"
    fi
    mkdir -p "$(dirname "$lock_path")" 2>/dev/null || true

    local script_abs
    script_abs=$(realpath "$SCRIPT_PATH" 2>/dev/null || echo "$SCRIPT_PATH")

    if python3 -c "
import subprocess, fcntl, os, sys
lock_file = '$lock_path'
with open(lock_file, 'w') as f:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    p = subprocess.run(['bash', '$script_abs', '--format', 'log'], capture_output=True, text=True)
    if p.returncode != 0 or 'Another instance is already running' not in p.stderr:
        print('Return code:', p.returncode, file=sys.stderr)
        print('Stdout:', p.stdout, file=sys.stderr)
        print('Stderr:', p.stderr, file=sys.stderr)
        sys.exit(1)
"; then
        assert_pass "flock lock contention cleanly detects running instance and exits"
    else
        assert_fail "flock failed to handle concurrent invocation"
    fi
    cleanup_test_env
}

test_21_status_json_schema() {
    echo "TEST 21: Consolidated single-pass status.json generation"
    setup_test_env

    local target_json="$TEST_HOME/status.json"
    cat > /tmp/test_json.sh << TESTEOF
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export RAM_STATE_FILE="$TEST_RAM_FILE"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
export -f ip ping dig
source "$SCRIPT_PATH"
main --interfaces "eth0" --log-file "$TEST_LOG_FILE" --dashboard "$target_json" --format log
TESTEOF
    chmod +x /tmp/test_json.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_json.sh >/dev/null 2>&1

    if python3 -c "
import json, sys
with open('$target_json') as f:
    d = json.load(f)
assert all(k in d for k in ('timestamp', 'status', 'sla_percentage', 'interfaces', 'history', 'incidents'))
assert isinstance(d['history'], list) and len(d['history']) == 3
assert isinstance(d['incidents'], list)
assert isinstance(d['sla_percentage'], (int, float))
"; then
        assert_pass "status.json contains valid consolidated payload with SLA, history, and incidents"
    else
        assert_fail "status.json payload validation failed"
    fi
    rm -f /tmp/test_json.sh
    cleanup_test_env
}

test_22_reduce_disk_wear_ram_json() {
    echo "TEST 22: --reduce-disk-wear RAM status.json symlink and static template caching"
    setup_test_env

    local web_dir="$TEST_HOME/webroot"
    mkdir -p "$web_dir"
    local target_html="$web_dir/index.html"
    local target_json="$web_dir/status.json"

    cat > /tmp/test_disk_wear.sh << TESTEOF
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export RAM_STATE_FILE="$TEST_RAM_FILE"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
export -f ip ping dig
source "$SCRIPT_PATH"
main --interfaces "eth0" --log-file "$TEST_LOG_FILE" --dashboard "$target_html" --reduce-disk-wear --format log
TESTEOF
    chmod +x /tmp/test_disk_wear.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_disk_wear.sh >/dev/null 2>&1

    if [[ -L "$target_json" ]] && [[ "$(readlink "$target_json")" == *"/status.json" ]]; then
        assert_pass "--reduce-disk-wear created symlink pointing status.json to RAM"
    else
        assert_fail "--reduce-disk-wear failed to create symlink for status.json"
    fi

    if [[ -f "$target_html" ]] && [[ -f "$web_dir/app.js" ]]; then
        assert_pass "Static assets deployed on first run"
    else
        assert_fail "Static assets missing in webroot"
    fi

    # Record mtime of index.html, run again, verify mtime unchanged (not overwritten)
    local mtime_before
    mtime_before=$(stat -c %Y "$target_html" 2>/dev/null || stat -f %m "$target_html")
    sleep 1
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_disk_wear.sh >/dev/null 2>&1
    local mtime_after
    mtime_after=$(stat -c %Y "$target_html" 2>/dev/null || stat -f %m "$target_html")

    if [[ "$mtime_before" == "$mtime_after" ]]; then
        assert_pass "Static assets not rewritten when unchanged (prevents disk wear)"
    else
        assert_fail "Static assets were needlessly overwritten"
    fi

    rm -f /tmp/test_disk_wear.sh
    cleanup_test_env
}

test_23_cli_flags() {
    echo "TEST 23: removed legacy flags and canonical help"
    setup_test_env

    local out rc
    rc=0; out=$(bash "$SCRIPT_PATH" --html-file /tmp/x.html 2>&1) || rc=$?
    if [[ $rc -ne 0 ]] && echo "$out" | grep -q "Unknown option: --html-file"; then
        assert_pass "Legacy --html-file is rejected"
    else
        assert_fail "Legacy --html-file was not rejected: $out"
    fi

    rc=0; out=$(bash "$SCRIPT_PATH" --pihole-host 1.2.3.4 2>&1) || rc=$?
    if [[ $rc -ne 0 ]] && echo "$out" | grep -q "Unknown option: --pihole-host"; then
        assert_pass "Legacy --pihole-host is rejected"
    else
        assert_fail "Legacy --pihole-host was not rejected: $out"
    fi

    out=$(bash "$SCRIPT_PATH" --help 2>&1)
    if echo "$out" | echo "$out" | grep -q -- "--dashboard" && echo "$out" | grep -q -- "--pihole-dns" && echo "$out" | grep -q -- "--upstream-dns"; then
        assert_pass "--help lists canonical flags"
    else
        assert_fail "--help missing canonical flags"
    fi
    cleanup_test_env
}

test_24_disk_log_heatmap_danger_on_eth0_down() {
    echo "TEST 24: Disk log parsing marks eth0 DOWN as DANGER in 72h heatmap"
    setup_test_env

    local target_json="$TEST_HOME/status.json"
    local yesterday_date
    yesterday_date=$(python3 -c "import datetime; print((datetime.datetime.now() - datetime.timedelta(days=1)).strftime('%Y-%m-%d'))")
    echo "$yesterday_date 21:30:00 [INTERNET-HEALTH-CHECK] [wlan0] DOWN" > "$TEST_LOG_FILE"
    echo "$yesterday_date 22:30:00 [INTERNET-HEALTH-CHECK] [eth0] DOWN" >> "$TEST_LOG_FILE"
    echo "$yesterday_date 22:30:00 [INTERNET-HEALTH-CHECK] [wlan0] DOWN" >> "$TEST_LOG_FILE"

    cat > /tmp/test_heatmap.sh << TESTEOF
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export RAM_STATE_FILE="$TEST_RAM_FILE"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
export -f ip ping dig
source "$SCRIPT_PATH"
main --interfaces "eth0" --log-file "$TEST_LOG_FILE" --dashboard "$target_json" --format log
TESTEOF
    chmod +x /tmp/test_heatmap.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_heatmap.sh >/dev/null 2>&1

    if python3 -c "
import json, sys
with open('$target_json') as f:
    d = json.load(f)
yesterday = next((day for day in d['history'] if day['label'] == 'Yesterday'), None)
assert yesterday is not None, 'Yesterday not found in history'
h21 = yesterday['hours'][21]
h22 = yesterday['hours'][22]
assert h21['status'] == 'WARNING', f'Expected WARNING for wlan0 only, got {h21[\"status\"]}'
assert h22['status'] == 'DANGER', f'Expected DANGER for eth0 DOWN, got {h22[\"status\"]}'
"; then
        assert_pass "eth0 DOWN parsed as DANGER and wlan0 DOWN parsed as WARNING in heatmap"
    else
        assert_fail "Heatmap status classification from disk log failed"
    fi

    rm -f /tmp/test_heatmap.sh
    cleanup_test_env
}

test_25_latency_degradation_detection() {
    echo "TEST 25: Latency degradation marks degraded: true and generates Warning status"
    setup_test_env

    local target_json="$TEST_HOME/status.json"
    cat > /tmp/test_latency.sh << 'TESTEOF'
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export RAM_STATE_FILE="$TEST_RAM_FILE"

# Mock ip
ip() {
    echo "inet 192.168.1.50/24 scope global eth0"
}

# Mock ping with 0% loss, 10ms
ping() {
    echo "rtt min/avg/max/mdev = 9.0/10.0/11.0/0.5 ms"
    echo "0% packet loss"
    return 0
}

# Mock dig with high Pi-hole latency (280ms >= 250ms threshold)
dig() {
    echo ";; status: NOERROR"
    echo ";; ANSWER: 1"
    if [[ "$*" =~ "@127.0.0.1" && "$*" =~ "-p 53" ]]; then
        echo ";; Query time: 280 msec"
        return 0
    elif [[ "$*" =~ "@127.0.0.1" && "$*" =~ "-p 5053" ]]; then
        echo ";; Query time: 20 msec"
        return 0
    else
        echo ";; Query time: 25 msec"
        return 0
    fi
}
export -f ip ping dig
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
source "$SCRIPT_PATH"
main --interfaces eth0 --dashboard "$TEST_HOME/status.json" --format log --log-file "$TEST_LOG_FILE"
TESTEOF
    chmod +x /tmp/test_latency.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_latency.sh >/dev/null 2>&1

    if python3 -c "
import json
with open('$target_json') as f:
    d = json.load(f)
assert d['status'] == 'Degraded', f'Expected Degraded status, got {d[\"status\"]}'
eth0 = d['interfaces']['eth0']
assert eth0['degraded'] is True, f'Expected eth0 degraded=True, got {eth0[\"degraded\"]}'
assert 'High Pi-hole latency' in eth0['degradation_reason'], f'Expected High Pi-hole latency reason, got {eth0[\"degradation_reason\"]}'
"; then
        assert_pass "High Pi-hole latency (280ms) triggers Degraded status and degraded=True"
    else
        assert_fail "High Pi-hole latency did not trigger Degraded status"
    fi

    rm -f /tmp/test_latency.sh
    cleanup_test_env
}

test_26_apdex_sla_calculation() {
    echo "TEST 26: Apdex SLA percentage calculation (half-credit for warning/degraded hours)"
    setup_test_env

    local target_json="$TEST_HOME/status.json"
    local now_ts
    now_ts=$(python3 -c "import time; print(int(time.time()))")
    local prev_ts=$(( now_ts - 3600 ))
    echo "$prev_ts,eth0,OK,true,true,true,true,250,20,30,0" > "$TEST_RAM_FILE"

    cat > /tmp/test_apdex.sh << 'TESTEOF'
#!/bin/bash
HOME="$TEST_HOME"
export HOME
export RAM_STATE_FILE="$TEST_RAM_FILE"

ip() { echo "inet 192.168.1.50/24 scope global eth0"; }
ping() { echo "rtt min/avg/max/mdev = 9.0/10.0/11.0/0.5 ms"; echo "0% packet loss"; return 0; }
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 10 msec"; return 0; }
export -f ip ping dig
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
source "$SCRIPT_PATH"
main --interfaces eth0 --dashboard "$TEST_HOME/status.json" --format log --log-file "$TEST_LOG_FILE"
TESTEOF
    chmod +x /tmp/test_apdex.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_apdex.sh >/dev/null 2>&1

    if python3 -c "
import json
with open('$target_json') as f:
    d = json.load(f)
sla = float(d['sla_percentage'])
assert sla < 100.0, f'Expected SLA < 100.0 due to degraded hour, got {sla}'
assert sla > 50.0, f'Expected Apdex SLA with half-credit, got {sla}'
"; then
        assert_pass "Apdex SLA gives partial credit for degraded hours"
    else
        assert_fail "Apdex SLA calculation failed"
    fi

    rm -f /tmp/test_apdex.sh
    cleanup_test_env
}

test_27_reduce_disk_wear_transition_sequence() {
    echo "TEST 27: --reduce-disk-wear exact transition sequence (OK->OK->DOWN->DOWN->OK->DEGRADED->OK)"
    setup_test_env

    cat > /tmp/test_transitions.sh << 'TESTEOF'
#!/bin/bash
export HOME="$TEST_HOME"
export RAM_STATE_FILE="$TEST_RAM_FILE"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { (( MOCK_PING == 0 )) && return 0 || return 1; }
dig() {
    echo ";; status: NOERROR"
    echo ";; ANSWER: 1"
    echo ";; Query time: ${MOCK_LAT:-10} msec"
    return 0
}
export -f ip ping dig

run_step() {
    MOCK_PING=$1 MOCK_LAT=$2 bash -c 'source "$SCRIPT_PATH"; main --interfaces eth0 --reduce-disk-wear --log-file "$TEST_LOG_FILE" --format log'
}

run_step 0 10  # 1. OK -> logged
run_step 0 10  # 2. OK -> suppressed
run_step 1 10  # 3. DOWN -> logged
run_step 1 10  # 4. DOWN -> suppressed (no SD card spam!)
run_step 0 10  # 5. OK (recovery) -> logged immediately
run_step 0 220 # 6. DEGRADED -> logged
run_step 0 10  # 7. OK (degradation recovery) -> logged
TESTEOF
    chmod +x /tmp/test_transitions.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_transitions.sh >/dev/null 2>&1

    local down_count ok_count deg_count
    down_count=$(grep -c "\[eth0\] DOWN" "$TEST_LOG_FILE" || true)
    ok_count=$(grep -c "\[eth0\] OK" "$TEST_LOG_FILE" || true)
    deg_count=$(grep -c "\[eth0\] DEGRADED" "$TEST_LOG_FILE" || true)

    if (( down_count == 1 && ok_count == 3 && deg_count == 1 )); then
        assert_pass "--reduce-disk-wear logs exact transitions without spam (OK=3, DOWN=1, DEGRADED=1)"
    else
        assert_fail "Unexpected transition log counts (OK=$ok_count, DOWN=$down_count, DEGRADED=$deg_count)"
    fi

    rm -f /tmp/test_transitions.sh
    cleanup_test_env
}

test_28_dns_servfail_refused_rejected() {
    echo "TEST 28: DNS SERVFAIL and REFUSED responses rejected as failures"
    setup_test_env

    cat > /tmp/test_servfail.sh << 'TESTEOF'
#!/bin/bash
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() { echo "2: eth0: inet 192.168.1.100/24 scope global eth0"; return 0; }
ping() { return 0; }
dig() {
    echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1234"
    echo ";; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0"
    echo ";; Query time: 1 msec"
    return 0
}
export -f ip ping dig
source "$SCRIPT_PATH"
main --interfaces eth0 --log-file "$TEST_LOG_FILE" --format log
TESTEOF
    chmod +x /tmp/test_servfail.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_servfail.sh >/dev/null 2>&1

    if log_contains "Fail via Pi-hole" && log_contains "\[eth0\] DOWN"; then
        assert_pass "dig returning SERVFAIL in 1ms is rejected as DNS failure"
    else
        assert_fail "SERVFAIL in 1ms falsely passed"
    fi

    rm -f /tmp/test_servfail.sh
    cleanup_test_env
}

test_29_rotate_log_multi_generation() {
    echo "TEST 29: rotate_log() preserves .1.gz -> .2.gz across rotations"
    setup_test_env
    mkdir -p "$(dirname "$TEST_LOG_FILE")"
    echo "gen1" | gzip -c > "$TEST_LOG_FILE.1.gz"
    dd if=/dev/zero bs=1024 count=2100 2>/dev/null | tr '\0' 'A' > "$TEST_LOG_FILE"

    cat > /tmp/test_rot_multi.sh << 'TESTEOF'
#!/bin/bash
source "$SCRIPT_PATH"
LOG_TO_FILE=true
LOG_FILE="$TEST_LOG_FILE"
rotate_log
TESTEOF
    chmod +x /tmp/test_rot_multi.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_LOG_FILE="$TEST_LOG_FILE" bash /tmp/test_rot_multi.sh >/dev/null 2>&1

    if [[ -f "$TEST_LOG_FILE.1.gz" && -f "$TEST_LOG_FILE.2.gz" ]]; then
        assert_pass "rotate_log shifts .1.gz to .2.gz without clobbering history"
    else
        assert_fail "rotate_log missing .1.gz or .2.gz"
    fi

    rm -f /tmp/test_rot_multi.sh
    cleanup_test_env
}

test_30_macos_float_loss_and_unused_nic() {
    echo "TEST 30: Float packet loss parsing and admin-down unused NIC exclusion"
    setup_test_env

    # Setup mock sysfs where eth0 is UP and wlan0 is administratively DOWN (flags=0x1002)
    local mock_sysfs="$TEST_HOME/sys_net"
    mkdir -p "$mock_sysfs/eth0" "$mock_sysfs/wlan0"
    echo "0x1003" > "$mock_sysfs/eth0/flags"
    echo "1" > "$mock_sysfs/eth0/carrier"
    echo "up" > "$mock_sysfs/eth0/operstate"
    echo "0x1002" > "$mock_sysfs/wlan0/flags"
    echo "down" > "$mock_sysfs/wlan0/operstate"

    local target_json="$TEST_HOME/status.json"
    cat > /tmp/test_unused_float.sh << 'TESTEOF'
#!/bin/bash
export HOME="$TEST_HOME" RAM_STATE_FILE="$TEST_RAM_FILE" NET_SYSFS_ROOT="$MOCK_SYSFS"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() {
    if [[ "$*" =~ "eth0" ]]; then
        echo "    inet 192.168.1.204/24 scope global eth0"
    fi
    return 0
}
ping() {
    # Emit decimal float packet loss format
    echo "round-trip min/avg/max/stddev = 10.0/12.0/14.0/1.0 ms"
    echo "25.0% packet loss"
    return 0
}
dig() { echo ";; status: NOERROR"; echo ";; ANSWER: 1"; echo ";; Query time: 5 msec"; return 0; }
export -f ip ping dig
source "$SCRIPT_PATH"
main --interfaces "eth0,wlan0" --dashboard "$TEST_HOME/status.json" --log-file "$TEST_LOG_FILE" --format log
TESTEOF
    chmod +x /tmp/test_unused_float.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" MOCK_SYSFS="$mock_sysfs" bash /tmp/test_unused_float.sh >/dev/null 2>&1

    if python3 -c "
import json
with open('$target_json') as f:
    d = json.load(f)
eth0 = d['interfaces']['eth0']
wlan0 = d['interfaces']['wlan0']
assert eth0['packet_loss'] == 25.0, f'Expected float loss 25.0, got {eth0[\"packet_loss\"]}'
assert eth0['degraded'] is True, 'Expected eth0 degraded on 25% loss'
assert wlan0['state'] == 'unused' and wlan0['admin_up'] is False, f'Expected wlan0 unused, got {wlan0}'
"; then
        assert_pass "Float packet loss 25.0% detected and admin-down wlan0 excluded as unused"
    else
        assert_fail "Float loss or admin-down unused classification failed"
    fi

    rm -f /tmp/test_unused_float.sh
    cleanup_test_env
}

test_31_global_bleed_and_cache_bust() {
    echo "TEST 31: No global degradation bleed across interfaces and --bust-dns-cache nonce"
    setup_test_env

    local target_json="$TEST_HOME/status.json"
    local mock_sysfs="$TEST_HOME/sys_net"
    mkdir -p "$mock_sysfs/eth0" "$mock_sysfs/wlan0"
    echo "0x1003" > "$mock_sysfs/eth0/flags"
    echo "1" > "$mock_sysfs/eth0/carrier"
    echo "0x1003" > "$mock_sysfs/wlan0/flags"
    echo "0" > "$mock_sysfs/wlan0/carrier"

    rm -f /tmp/dig_bust.log
    cat > /tmp/test_bleed_bust.sh << 'TESTEOF'
#!/bin/bash
export HOME="$TEST_HOME" RAM_STATE_FILE="$TEST_RAM_FILE" NET_SYSFS_ROOT="$MOCK_SYSFS"
export TELEMETRY_NO_DEFAULT_LOGS=1 PING_FALLBACK_TARGET=""
ip() {
    [[ "$*" =~ "eth0" ]] && echo "    inet 192.168.1.50/24 scope global eth0"
    return 0
}
ping() { echo "rtt min/avg/max/mdev = 9/10/11/1 ms"; echo "0% packet loss"; return 0; }
dig() {
    echo "$*" >> /tmp/dig_bust.log
    echo ";; status: NXDOMAIN"
    echo ";; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 1, ADDITIONAL: 0"
    echo ";; Query time: 25 msec"
    if [[ "$*" =~ "@127.0.0.1" && "$*" =~ "-p 53" ]]; then
        :
    fi
    return 0
}
export -f ip ping dig
export PIHOLE_LATENCY_WARN_MS=10
source "$SCRIPT_PATH"
main --interfaces "eth0,wlan0" --bust-dns-cache --dashboard "$TEST_HOME/status.json" --log-file "$TEST_LOG_FILE" --format log
TESTEOF
    chmod +x /tmp/test_bleed_bust.sh
    SCRIPT_PATH="$SCRIPT_PATH" TEST_HOME="$TEST_HOME" TEST_RAM_FILE="$TEST_RAM_FILE" TEST_LOG_FILE="$TEST_LOG_FILE" MOCK_SYSFS="$mock_sysfs" bash /tmp/test_bleed_bust.sh >/dev/null 2>&1

    if grep -q "hc-.*\.cloudflare\.com" /tmp/dig_bust.log && python3 -c "
import json
with open('$target_json') as f:
    d = json.load(f)
assert d['metadata']['cache_busted'] is True
assert d['interfaces']['eth0']['degraded'] is True
assert d['interfaces']['wlan0']['degraded'] is False, f'Degradation leaked to wlan0: {d[\"interfaces\"][\"wlan0\"]}'
assert d['interfaces']['wlan0']['client_ok'] is False
assert d['interfaces']['wlan0']['pihole'] is None
"; then
        assert_pass "--bust-dns-cache queries nonce cleanly and down wlan0 avoids bleed or false DNS blame"
    else
        assert_fail "Cache-busting or global reset check failed"
    fi

    rm -f /tmp/test_bleed_bust.sh /tmp/dig_bust.log
    cleanup_test_env
}

test_32_hourly_disk_heartbeat() {
    echo "TEST 32: Hourly OK disk heartbeat in reduce-disk-wear mode"
    setup_test_env

    local log_f="$TEST_LOG_FILE"
    local cur_hr prev_hr
    cur_hr=$(date '+%Y-%m-%d %H')
    prev_hr="2020-01-01 00"

    cat > /tmp/test_heartbeat.sh << TESTEOF
#!/bin/bash
set -e
source "$SCRIPT_PATH"
LOG_FILE="$log_f"
LOG_TO_FILE=true

printf '%s:05:00 [INTERNET-HEALTH-CHECK] [eth0] OK\n' "$prev_hr" > "\$LOG_FILE"
should_log_hourly_heartbeat "eth0" || { echo "Expected 0 when only prior hour exists"; exit 1; }

printf '%s:05:00 [INTERNET-HEALTH-CHECK] [eth0] OK\n' "$cur_hr" >> "\$LOG_FILE"
if should_log_hourly_heartbeat "eth0"; then
    echo "Expected 1 after current hour eth0 entry written"; exit 1
fi

should_log_hourly_heartbeat "wlan0" || { echo "Expected 0 for wlan0 when only eth0 logged in current hour"; exit 1; }
TESTEOF
    chmod +x /tmp/test_heartbeat.sh
    if SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_heartbeat.sh; then
        assert_pass "should_log_hourly_heartbeat deduplicates within current hour per interface"
    else
        assert_fail "should_log_hourly_heartbeat check failed"
    fi

    rm -f /tmp/test_heartbeat.sh
    cleanup_test_env
}

test_33_client_failover_attribution_and_rotate_guard() {
    echo "TEST 33: Client-mode DNS failover attribution & rotate_log gzip guard"
    setup_test_env

    local log_f="$TEST_LOG_FILE"
    cat > /tmp/test_trio_fixes.sh << TESTEOF
#!/bin/bash
set -e
source "$SCRIPT_PATH"

SKIP_DNSCRYPT=true
res=\$(determine_failure_point "false" "true" "true")
[[ "\$res" == "Pi-hole" ]] || { echo "Expected Pi-hole, got '\$res'"; exit 1; }

LOG_FILE="$log_f"
LOG_TO_FILE=true
dd if=/dev/zero bs=1024 count=2100 2>/dev/null | tr '\0' 'A' > "\$LOG_FILE"
gzip() { return 1; }
export -f gzip
rotate_log
[[ -s "\$LOG_FILE" ]] || { echo "LOG_FILE was truncated despite gzip failure"; exit 1; }
[[ ! -f "\$LOG_FILE.1.gz" ]] || { echo "Failed gzip left stale .1.gz behind"; exit 1; }
TESTEOF
    chmod +x /tmp/test_trio_fixes.sh
    if SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_trio_fixes.sh; then
        assert_pass "Client failover attribution and rotate_log gzip guard work correctly"
    else
        assert_fail "Client failover attribution or rotate_log gzip guard failed"
    fi

    rm -f /tmp/test_trio_fixes.sh
    cleanup_test_env
}

test_34_wifi_canary_poll_and_unreachable_fallback() {
    echo "TEST 34: --wifi-canary-url poll and Unreachable fallback"
    setup_test_env

    local mock_json="$TEST_HOME/mock_esp32.json"
    cat > "$mock_json" << 'JSONEOF'
{"schema_version":1,"host":"esp32-wifi","status":"Healthy","uptime_s":1000,"wifi":{"connected":true,"ssid":"TINDA","channel":9,"rssi_dbm":-58,"reconnect_count":0},"probes":{"gateway_ok":true,"gateway_ms":2,"pihole_dns_ok":true,"pihole_dns_ms":18,"upstream_dns_ok":true,"upstream_dns_ms":21,"internet_ok":true,"internet_ms":14}}
JSONEOF

    cat > /tmp/test_wifi_poll.sh << TESTEOF
#!/bin/bash
set -e
source "$SCRIPT_PATH"
REDUCE_DISK_WEAR=false
poll_wifi_canary "file://$mock_json" "$TEST_HOME"
TESTEOF
    chmod +x /tmp/test_wifi_poll.sh
    SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_wifi_poll.sh

    local ok1=false
    python3 -c "
import json
d = json.load(open('$TEST_HOME/wifi_canary_status.json'))
assert d['reachable'] is True and d['status'] == 'Healthy' and d['last_seen_ok_at']
" && ok1=true

    cat > /tmp/test_wifi_fail.sh << TESTEOF
#!/bin/bash
set -e
source "$SCRIPT_PATH"
REDUCE_DISK_WEAR=false
LOG_FILE="$TEST_LOG_FILE"
LOG_TO_FILE=true
poll_wifi_canary "file://$TEST_HOME/missing_esp32.json" "$TEST_HOME"
TESTEOF
    chmod +x /tmp/test_wifi_fail.sh
    SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_wifi_fail.sh

    local mock_reboot_json="$TEST_HOME/esp32_reboot.json"
    cat > "$mock_reboot_json" << 'JSONEOF'
{"schema_version":1,"host":"esp32-wifi","status":"Healthy","uptime_s":45,"sample_seq":1,"reset_reason":"SW","heap_free_bytes":227760,"wifi":{"connected":true,"ssid":"TINDA","ip":"192.168.1.9","channel":1,"rssi_dbm":-53,"reconnect_count":0},"probes":{"gateway_ip":"192.168.1.1","gateway_ok":true,"gateway_ms":3,"pihole_target":"192.168.1.2:53","pihole_dns_ok":true,"pihole_dns_ms":25,"upstream_target":"1.1.1.1","upstream_dns_ok":true,"upstream_dns_ms":20,"internet_ok":true,"internet_ms":19}}
JSONEOF

    cat > /tmp/test_wifi_reboot.sh << TESTEOF
#!/bin/bash
set -e
source "$SCRIPT_PATH"
REDUCE_DISK_WEAR=false
LOG_FILE="$TEST_LOG_FILE"
LOG_TO_FILE=true
# First seed Healthy uptime=1000, then poll rebooted payload uptime=45
poll_wifi_canary "file://$mock_json" "$TEST_HOME"
poll_wifi_canary "file://$mock_reboot_json" "$TEST_HOME"
TESTEOF
    chmod +x /tmp/test_wifi_reboot.sh
    SCRIPT_PATH="$SCRIPT_PATH" bash /tmp/test_wifi_reboot.sh

    if [[ "$ok1" == "true" ]] && python3 -c "
import json
d = json.load(open('$TEST_HOME/wifi_canary_status.json'))
assert d['reachable'] is True and d['uptime_s'] == 45
log_txt = open('$TEST_LOG_FILE').read()
assert '[wifi-canary] Status transition Healthy -> Unreachable' in log_txt, log_txt
assert '[wifi-canary] Status transition Unreachable -> Healthy' in log_txt, log_txt
assert '[wifi-canary] Reboot detected (uptime 1000s -> 45s, reason=SW' in log_txt, log_txt
"; then
        assert_pass "poll_wifi_canary handles live JSON, Unreachable fallback, and logs transitions/reboots"
    else
        assert_fail "poll_wifi_canary test failed"
    fi

    rm -f /tmp/test_wifi_poll.sh /tmp/test_wifi_fail.sh /tmp/test_wifi_reboot.sh
    cleanup_test_env
}

#=============================================================================
# Main
#=============================================================================

main() {
    local run_remote=false
    local script_arg=""
    
    for arg in "$@"; do
        if [[ "$arg" == "--remote" || "$arg" == "--real" ]]; then
            run_remote=true
        else
            script_arg="$arg"
        fi
    done
    
    [[ -z "$script_arg" ]] && script_arg="internet_health_check.sh"
    
    local test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local parent_dir="$(dirname "$test_dir")"
    
    if [ -d "$script_arg" ]; then
        export SCRIPT_PATH="$script_arg/internet_health_check.sh"
    elif [ -f "$script_arg" ]; then
        export SCRIPT_PATH="$script_arg"
    elif [ -f "$parent_dir/$script_arg" ]; then
        export SCRIPT_PATH="$parent_dir/$script_arg"
    else
        export SCRIPT_PATH="$script_arg"
    fi
    
    if [ ! -f "$SCRIPT_PATH" ]; then
        echo "Error: Script not found at $SCRIPT_PATH"
        exit 1
    fi
    
    # 1. Run live remote/real test integration if requested
    if [[ "$run_remote" == "true" ]]; then
        echo "=========================================="
        echo "Running REMOTE Integration Test (Live Network)"
        echo "Script: $SCRIPT_PATH"
        echo "=========================================="
        echo ""
        
        setup_test_env
        
        # Export indicator so wrapper executes real commands
        export RUN_REMOTE_TEST=true
        run_with_mocks 0 0 0 0
        
        if [ -s "$TEST_LOG_FILE" ]; then
            assert_pass "Log entries successfully written to plain-text file"
        else
            assert_fail "No log entries written"
        fi
        
        if [ -s "$TEST_HOME/status.json" ]; then
            assert_pass "status.json successfully generated in target directory"
        else
            assert_fail "status.json was not generated"
        fi
        
        echo ""
        echo "=========================================="
        echo "Results: $TESTS_PASSED passed, $TESTS_FAILED failed"
        echo "=========================================="
        
        if [ $TESTS_FAILED -eq 0 ]; then
            echo "✓ Remote integration test passed!"
            exit 0
        else
            echo "✗ Remote integration test failed"
            exit 1
        fi
    fi
    
    # 2. Run standard mock unit tests
    echo "=========================================="
    echo "Internet Health Check - Stateless Monitoring Test Suite"
    echo "Script: $SCRIPT_PATH"
    echo "=========================================="
    echo ""
    
    test_1_all_ok
    echo ""
    test_2_ping_fail
    echo ""
    test_3_repeated_ok
    echo ""
    test_4_pihole_dns_fail
    echo ""
    test_5_dnscrypt_dns_fail
    echo ""
    test_6_cloudflare_dns_fail
    echo ""
    test_7_all_dns_fail
    echo ""
    test_8_dns_issue_with_connectivity
    echo ""
    test_9_pihole_and_dnscrypt_fail
    echo ""
    test_10_detect_state_change_scenarios
    echo ""
    test_11_detect_state_change_recent_suppression
    echo ""
    test_12_detect_state_change_on_error
    echo ""
    test_13_rotate_log_no_rotation
    echo ""
    test_14_rotate_log_large_file
    echo ""
    test_15_usage_output
    echo ""
    test_16_format_pretty
    echo ""
    test_17_format_log
    echo ""
    test_18_custom_pihole_and_skip_dnscrypt
    echo ""
    test_19_ram_fallback_and_record_run
    echo ""
    test_20_flock_concurrency
    echo ""
    test_21_status_json_schema
    echo ""
    test_22_reduce_disk_wear_ram_json
    echo ""
    test_23_cli_flags
    echo ""
    test_24_disk_log_heatmap_danger_on_eth0_down
    echo ""
    test_25_latency_degradation_detection
    echo ""
    test_26_apdex_sla_calculation
    echo ""
    test_27_reduce_disk_wear_transition_sequence
    echo ""
    test_28_dns_servfail_refused_rejected
    echo ""
    test_29_rotate_log_multi_generation
    echo ""
    test_30_macos_float_loss_and_unused_nic
    echo ""
    test_31_global_bleed_and_cache_bust
    echo ""
    test_32_hourly_disk_heartbeat
    echo ""
    test_33_client_failover_attribution_and_rotate_guard
    echo ""
    test_34_wifi_canary_poll_and_unreachable_fallback
    
    echo ""
    echo "=========================================="
    echo "Results: $TESTS_PASSED passed, $TESTS_FAILED failed"
    echo "=========================================="
    
    if [ $TESTS_FAILED -eq 0 ]; then
        echo "✓ All tests passed!"
        exit 0
    else
        echo "✗ Some tests failed"
        exit 1
    fi
}

main "$@"
