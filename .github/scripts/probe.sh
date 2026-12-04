#!/usr/bin/env bash
# Temporary: finds where a one-at-a-time test run stops on this runner. Not for merge.
set -uo pipefail
runs="${1:-10}"; tmp="${RUNNER_TEMP:-/tmp}"; idle_limit="${PROBE_IDLE:-90}"
echo "cores $(sysctl -n hw.ncpu), memory $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, macOS $(sw_vers -productVersion)"
threads() { (sample "$1" 2 -mayDie 2>/dev/null || sudo -n sample "$1" 2 -mayDie 2>/dev/null) | awk '/^Call graph:/{p=1} /^Total number in stack/{p=0} p' | cut -c1-230 | head -700; }
hangs=0
for n in $(seq 1 "$runs"); do
  log="$tmp/test-$n.log"; : > "$log"; start=$(date +%s)
  swift test --skip-build --force-resolved-versions --no-parallel --filter '^PoolKitTests\.' > "$log" 2>&1 &
  pid=$!; hung=0; size=0; changed=$start
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; now=$(date +%s); new=$(wc -c < "$log" | tr -d ' ')
    [ "$new" != "$size" ] && { size=$new; changed=$now; }
    limit=300; grep -q "Test run started" "$log" && limit=$idle_limit
    if [ $(( now - changed )) -ge "$limit" ]; then
      hung=1; hangs=$(( hangs + 1 )); helper="$(pgrep -f swiftpm-testing-helper | head -1)"
      echo "--- run $n: no output for $(( now - changed ))s; last lines:"; tail -6 "$log" | cut -c1-200
      echo "--- run $n: tests started and not finished:"
      grep -E ' Test .* started\.$' "$log" | grep -v 'Test run started' | sed -E 's/^.* Test (.*) started\.$/\1/' | while read -r t; do grep -qF "Test $t passed" "$log" || grep -qF "Test $t failed" "$log" || echo "    $t"; done
      [ -n "$helper" ] && { echo "--- run $n: threads of the test process $helper"; threads "$helper"; }
      pkill -9 -f swiftpm-testing-helper; sleep 2; kill -9 "$pid" 2>/dev/null; break
    fi
  done
  wait "$pid" 2>/dev/null; status=$?
  echo "=== run $n: status $status, hung $hung, $(( $(date +%s) - start ))s, $(grep -E 'Test run with' "$log" | cut -c1-120 | tail -1)"
  grep -E 'recorded an issue' "$log" | cut -c1-200 | head -10
  [ "$hangs" -ge 2 ] && break
done
exit 0
