#!/bin/bash
# =============================================================================
# tests/e2e_concrete.sh - Dual-plane E2E suite for La Roca Rules Engine.
#
# Validates three deployment shapes end to end:
#   1. Standalone REST mode            (CONCRETE_SHM unset)
#   2. Concrete SHM RPC mode           (mailbox + doorbell + accessors + @shm)
#   3. Simultaneous hybrid load        (HTTP clients + SHM mailbox clients)
#
# Also asserts the < 2 MiB RSS budget for the engine with the slab mapped.
# =============================================================================
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'
FAILED=0
ENGINE_PID=""
SLAB=""
WORK=""

pass() { echo -e "${GREEN}[PASS]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1"; FAILED=1; }

cleanup() {
    [ -n "$ENGINE_PID" ] && kill "$ENGINE_PID" > /dev/null 2>&1
    wait "$ENGINE_PID" 2>/dev/null
    [ -n "$WORK" ] && rm -rf "$WORK"
}
trap cleanup EXIT

wait_boot() {
    for _ in $(seq 1 50); do
        if curl -s -m 1 "http://localhost:$1/live" > /dev/null 2>&1; then return 0; fi
        sleep 0.1
    done
    return 1
}

start_engine() { # $1 = port, rest = env assignments
    local port=$1; shift
    env PORT="$port" "$@" ./bin/rules-engine > "$WORK/engine.log" 2>&1 &
    ENGINE_PID=$!
    wait_boot "$port" || { fail "engine did not boot on :$port"; cat "$WORK/engine.log"; exit 1; }
}

stop_engine() {
    [ -n "$ENGINE_PID" ] && kill -TERM "$ENGINE_PID" > /dev/null 2>&1
    wait "$ENGINE_PID" 2>/dev/null
    ENGINE_PID=""
}

http_eval() { # $1 = port, $2 = payload
    curl -s -m 2 -X POST --data-binary "$2" "http://localhost:$1/eval"
}

expect_http() { # port payload expected description
    local got
    got=$(http_eval "$1" "$2")
    if [ "$got" = "$3" ]; then pass "$4"; else fail "$4 (got '$got')"; fi
}

expect_shm() { # client-output-substring description
    if echo "$1" | grep -q "$2"; then pass "$3"; else fail "$3 (got '$1')"; fi
}

echo "🏗️  Building engine and example clients..."
make > /dev/null 2>&1 || { echo "build failed"; exit 1; }
WORK=$(mktemp -d /tmp/la-roca-e2e.XXXXXX)
go build -o "$WORK/client-go" examples/concrete-dual-plane/client.go || exit 1
cc -O2 -o "$WORK/client-c" examples/concrete-dual-plane/client.c || exit 1
nasm -f elf64 examples/concrete-dual-plane/client.asm -o "$WORK/client.o" \
    && ld -o "$WORK/client-asm" "$WORK/client.o" || exit 1

# The slab lives in tmpfs when available (mirrors emptyDir: Memory).
if [ -d /dev/shm ] && [ -w /dev/shm ]; then
    SLAB=/dev/shm/concrete.data
else
    SLAB="$WORK/concrete.data"
fi
# Always start from a zeroed slab (a previous run may leave blocks behind).
dd if=/dev/zero of="$SLAB" bs=4096 count=1 status=none 2>/dev/null \
    || truncate -s 4096 "$SLAB"

# =============================================================================
echo "--- 1. Standalone REST mode (no CONCRETE_SHM) ---"
start_engine 18090
expect_http 18090 "7>2" '{"result":true}' "REST /eval works standalone"
expect_http 18090 "3>8" '{"result":false}' "REST /eval false standalone"
expect_http 18090 "k=shm_f64(7,0)" 'Error' "SHM accessor rejected without CONCRETE_SHM"
[ "$(curl -s -m 2 http://localhost:18090/ready)" = "Ready" ] && pass "readiness OK" || fail "readiness"
stop_engine

# =============================================================================
echo "--- 2. Concrete SHM RPC mode ---"
start_engine 18091 CONCRETE_SHM="$SLAB" RULES_SHM_PORT=8082
export CONCRETE_SHM="$SLAB"

expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule '7>2')" "status=0 verdict=1" "Go SHM client: 7>2"
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule '3>8')" "status=0 verdict=0" "Go SHM client: 3>8"
expect_shm "$("$WORK/client-c" 'x=8,y=2
x>y')" "status=0 verdict=1" "C SHM client: context map"
expect_shm "$("$WORK/client-c" '5 $ 5')" "status=1" "C SHM client: parse error status"

# Mesh-backed context and live rules
python3 - "$SLAB" <<'EOF'
import mmap, os, struct, sys
fd = os.open(sys.argv[1], os.O_RDWR); m = mmap.mmap(fd, 4096)
m[7*64:7*64+8] = struct.pack("<d", 42.0)      # shm_f64(7, 0)
m[5*64:5*64+6] = b"10 > 4"                     # @shm:5
m.close(); os.close(fd)
EOF
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule 'shm_f64(7,0) > 40')" "status=0 verdict=1" "SHM context accessor shm_f64"
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule '@shm:5')" "status=0 verdict=1" "Live rule @shm:5"
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule 'shm_f64(0,0) > 0')" "status=1" "Block 0 accessor rejected"

# Mesh update simulation: change the blocks and the same query must flip.
python3 - "$SLAB" <<'EOF'
import mmap, os, struct, sys
fd = os.open(sys.argv[1], os.O_RDWR); m = mmap.mmap(fd, 4096)
m[7*64:7*64+8] = struct.pack("<d", 0.25)      # shm_f64(7, 0) now below 40
m[5*64:5*64+7] = b"10 > 40"                    # @shm:5 now false
m.close(); os.close(fd)
EOF
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule 'shm_f64(7,0) > 40')" "status=0 verdict=0" "Block update flips shm_f64 verdict"
expect_shm "$("$WORK/client-go" -path "$SLAB" -port 8082 -rule '@shm:5')" "status=0 verdict=0" "Block update flips @shm live rule"

if [ "$SLAB" = "/dev/shm/concrete.data" ]; then
    expect_shm "$("$WORK/client-asm")" "verdict: true" "ASM SHM client: 7>2"
else
    echo "[SKIP] ASM client (slab not at /dev/shm/concrete.data)"
fi

# Block configuration must fail fast
if CONCRETE_SHM="$SLAB" CONCRETE_REQ_BLOCK=0 PORT=18099 timeout 2 ./bin/rules-engine > "$WORK/bad.log" 2>&1; then
    fail "Block 0 configuration was accepted"
else
    grep -q "config_error" "$WORK/bad.log" && pass "Block 0 rejected at boot with a config error" \
        || fail "Block 0 rejection message missing: $(cat "$WORK/bad.log")"
fi

# =============================================================================
echo "--- 3. Hybrid load (HTTP + SHM simultaneously) ---"
"$WORK/client-go" -path "$SLAB" -port 8082 -bench -n 20000 > "$WORK/bench.out" 2>&1 &
BENCH_PID=$!
HTTP_ERRORS=0
for _ in $(seq 1 60); do
    r=$(http_eval 18091 "x=8,y=2
x>y")
    [ "$r" = '{"result":true}' ] || HTTP_ERRORS=$((HTTP_ERRORS+1))
done
wait $BENCH_PID || fail "SHM bench client failed"
[ "$HTTP_ERRORS" -eq 0 ] && pass "Hybrid load: 0 HTTP errors during 20k SHM queries" \
    || fail "Hybrid load: $HTTP_ERRORS HTTP errors"
SHM_BENCH=$(cat "$WORK/bench.out")
echo "       $SHM_BENCH"
expect_shm "$SHM_BENCH" "req/s" "SHM benchmark completed"

# =============================================================================
echo "--- 4. RSS budget with the slab mapped ---"
RSS_KB=$(awk '/VmRSS/ {print $2}' "/proc/$ENGINE_PID/status")
if [ "$RSS_KB" -lt 2048 ]; then
    pass "Combined engine+slab RSS ${RSS_KB} KiB < 2048 KiB"
else
    fail "RSS ${RSS_KB} KiB exceeds the 2 MiB budget"
fi

# =============================================================================
echo "--- 5. Metrics and drain ---"
curl -s -m 2 http://localhost:18091/metrics | grep -q "la_roca_shm_requests_total" \
    && pass "/metrics exposes SHM counters" || fail "/metrics SHM counters"

# Drain under load: requests already queued on keep-alive connections when
# SIGTERM arrives must still be answered (regression: drain closed unread conns).
python3 - "$ENGINE_PID" <<'EOF'
import os, signal, socket, sys
pid, port = int(sys.argv[1]), 18091
def req(b):
    bb = b.encode()
    return (f"POST /eval HTTP/1.1\r\nHost: x\r\nContent-Length: {len(bb)}\r\n"
            "Connection: keep-alive\r\n\r\n").encode() + bb
socks = [socket.create_connection(("127.0.0.1", port), timeout=3) for _ in range(3)]
for s in socks:
    s.sendall(req("(5 + 5) = 10"))
os.kill(pid, signal.SIGTERM)
answered = 0
for s in socks:
    s.settimeout(3)
    data = b""
    try:
        while b'"result":true' not in data:
            d = s.recv(4096)
            if not d:
                break
            data += d
    except OSError:
        pass
    answered += b'"result":true' in data
    s.close()
sys.exit(0 if answered == len(socks) else 1)
EOF
[ $? -eq 0 ] && pass "Drain under load: 3/3 queued evaluations answered" \
            || fail "Drain under load dropped in-flight evaluations"

sleep 0.3
CODE=$(curl -s -m 2 -o /dev/null -w '%{http_code}' http://localhost:18091/ready)
[ "$CODE" = "503" ] && pass "/ready flips to 503 while draining" || fail "/ready during drain (got $CODE)"
wait "$ENGINE_PID" 2>/dev/null
ENGINE_PID=""

stop_engine
unset CONCRETE_SHM

echo "-----------------------------------------------------------------"
if [ "$FAILED" -eq 0 ]; then
    echo -e "${GREEN}✅ DUAL-PLANE E2E: ALL CHECKS PASSED${NC}"
else
    echo -e "${RED}❌ DUAL-PLANE E2E: FAILURES DETECTED${NC}"
fi
exit "$FAILED"
