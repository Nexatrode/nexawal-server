#!/usr/bin/env bash
set -euo pipefail
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
binary="${1:-$repo_dir/.build/debug/NexaWalRates}"
test_dir="$(mktemp -d /tmp/nexawal-rates-lifecycle.XXXXXX)"
port="${NEXAWAL_TEST_PORT:-18080}"
pid=""
cleanup() {
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

for signal in INT TERM; do
  PORT="$port" RATE_SNAPSHOT_PATH="$test_dir/rates.json" "$binary" serve > "$test_dir/$signal.log" 2>&1 &
  pid=$!
  ready=0
  for attempt in {1..100}; do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    if [[ "$(curl --silent --max-time 1 "http://127.0.0.1:$port/healthz" || true)" == ok ]]; then
      ready=1
      break
    fi
    sleep 0.1
  done
  if [[ "$ready" != 1 ]]; then
    echo "Server did not become healthy; diagnostics: $test_dir/$signal.log" >&2
    exit 1
  fi
  kill -"$signal" "$pid"
  for attempt in {1..100}; do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "Server did not exit on SIG$signal; diagnostics: $test_dir/$signal.log" >&2
    exit 1
  fi
  wait "$pid"
  pid=""
  echo "SIG$signal: healthy startup and clean shutdown passed"
done
