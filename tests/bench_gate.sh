#!/bin/bash
# =============================================================================
# tests/bench_gate.sh - Performance regression gate.
#
# Starts the engine locally, runs a short benchmark and compares throughput
# against a baseline. Prints the RPS/latency delta for every PR.
#
# Env:
#   BENCH_MODE        benchmark mode (default: simple)
#   BENCH_DURATION    seconds (default: 5)
#   BENCH_BASELINE    baseline RPS (default: tests/bench_baseline.txt)
#   BENCH_TOLERANCE   allowed regression fraction (default: 0.40)
#   PORT              engine port (default: 18081)
# =============================================================================
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

MODE="${BENCH_MODE:-simple}"
DURATION="${BENCH_DURATION:-5}"
PORT="${PORT:-18081}"
BASELINE_FILE="${BENCH_BASELINE:-tests/bench_baseline.txt}"
TOLERANCE="${BENCH_TOLERANCE:-0.40}"

BASELINE_RPS=0
if [ -f "$BASELINE_FILE" ]; then
    BASELINE_RPS=$(tr -dc '0-9' < "$BASELINE_FILE")
fi

echo "🏗️  Building engine..."
make > /dev/null 2>&1 || { echo "build failed"; exit 1; }

PORT="$PORT" ./bin/rules-engine > /tmp/la-roca-bench.log 2>&1 &
ENGINE_PID=$!
trap 'kill $ENGINE_PID > /dev/null 2>&1' EXIT
sleep 0.5

echo "🔥 Running benchmark ($MODE, ${DURATION}s)..."
OUT=$(BENCH_ADDR="localhost:$PORT" BENCH_DURATION="$DURATION" BENCH_JSON=1 \
      go run tests/bench.go "$MODE" 2>/dev/null)
RPS=$(echo "$OUT" | sed -n 's/.*"rps":\([0-9]*\).*/\1/p')
P99=$(echo "$OUT" | sed -n 's/.*"p99_us":\([0-9]*\).*/\1/p')
ERRS=$(echo "$OUT" | sed -n 's/.*"errors":\([0-9]*\).*/\1/p')

if [ -z "$RPS" ]; then
    echo "❌ Benchmark produced no result: $OUT"
    exit 1
fi

echo "---------------------------------------------------------"
echo " Mode:      $MODE"
echo " RPS:       $RPS"
echo " p99:       ${P99:-?} µs"
echo " Errors:    ${ERRS:-?}"
if [ "$BASELINE_RPS" -gt 0 ]; then
    DELTA=$(( (RPS - BASELINE_RPS) * 100 / BASELINE_RPS ))
    echo " Baseline:  $BASELINE_RPS RPS (${DELTA}% delta)"
    MIN=$(python3 -c "print(int($BASELINE_RPS * (1 - $TOLERANCE)))")
    if [ "$RPS" -lt "$MIN" ]; then
        echo "❌ Regression: $RPS RPS < gate $MIN RPS"
        exit 1
    fi
    echo " ✅ Performance gate passed (min $MIN RPS)"
else
    echo " Baseline:  none ($BASELINE_FILE missing) - reporting only"
fi
echo "---------------------------------------------------------"
