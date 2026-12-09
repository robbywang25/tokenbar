#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
log=$(mktemp "${TMPDIR:-/tmp}/tokenbar-perf.XXXXXX")
trap 'rm -f "$log"' EXIT
# Same machine/toolchain/configuration and fixture size are required for before/after comparisons.
# bytesWritten/writes are totals over measured iterations, excluding the single warmup.
printf 'PERF_CONTEXT revision=%s configuration=release architecture=%s\n' "$(git rev-parse HEAD)" "$(uname -m)"
swift --version
TOKENBAR_PERF=1 swift test --disable-sandbox -c release --filter PerformanceBaselineTests 2>&1 | tee "$log"
printf '\n| name | iterations | median ms | p95 ms | bytes written (total) | writes (total) |\n'
printf '| --- | ---: | ---: | ---: | ---: | ---: |\n'
awk '/^PERF name=/ {
    for (i = 2; i <= NF; i++) { split($i, field, "="); value[field[1]] = field[2] }
    printf "| %s | %s | %s | %s | %s | %s |\n", value["name"], value["iterations"], value["medianMs"], value["p95Ms"], value["bytesWritten"], value["writes"]
    found++
} END { if (!found) exit 1 }' "$log"
printf '\n'
grep -E '^PERF_(FIXTURE|MODEL|REQUESTS) ' "$log"
