#!/usr/bin/env bash
# Temporary: measures how the tests behave on this runner. Not for merge.
set -uo pipefail
cfg="$1"; tmp="${RUNNER_TEMP:-/tmp}"
echo "cores $(sysctl -n hw.ncpu), memory $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, macOS $(sw_vers -productVersion)"
flags=(--skip-build --force-resolved-versions)
[ "$cfg" = serial ] && flags+=(--no-parallel)
[ "$cfg" = photos ] && flags+=(--filter PoolPhotoLibraryTests)
threads() { (sample "$1" 2 -mayDie 2>/dev/null || sudo -n sample "$1" 2 -mayDie 2>/dev/null) | awk '/^Call graph:/{p=1} /^Total number in stack/{p=0} p' | grep -v __workq_kernreturn | grep -E 'Thread_|semaphore_wait|__semwait|nanosleep|workq_kernreturn|kevent|mach_msg2_trap|swift_task_|closure|Tests\.|PhotoLibrarySource' | cut -c1-190 | head -${2:-90}; }
for n in 1 2 3; do
  log="$tmp/test-$n.log"; : > "$log"; start=$(date +%s)
  swift test "${flags[@]}" > "$log" 2>&1 &
  pid=$!; sampled=0; hung=0; seen=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; now=$(( $(date +%s) - start ))
    helper="$(pgrep -f swiftpm-testing-helper | head -1)"
    [ -n "$helper" ] && [ "$seen" = 0 ] && seen=$now
    if [ "$cfg" = photos ] && [ "$sampled" = 0 ] && [ -n "$helper" ] && [ $(( now - seen )) -ge "${PROBE_SAMPLE_AFTER:-6}" ]; then
      sampled=1; echo "--- run $n: threads of the test process $(( now - seen ))s after it started"; threads "$helper"
    fi
    if [ "$now" -ge 300 ]; then
      hung=1; echo "--- run $n: STILL RUNNING after ${now}s; last test lines:"; grep -E 'started|passed|failed' "$log" | tail -12 | cut -c1-200
      [ -n "$helper" ] && { echo "--- threads"; threads "$helper" 140; }
      pkill -9 -f swiftpm-testing-helper; sleep 2; kill -9 "$pid" 2>/dev/null; break
    fi
  done
  wait "$pid" 2>/dev/null; status=$?
  echo "=== $cfg run $n: status $status, hung $hung, $(( $(date +%s) - start ))s, test runs $(grep -c 'Test run with' "$log"), failed runs $(grep -c 'Test run with.*failed' "$log")"
  grep -E 'recorded an issue|Test run with.*failed' "$log" | sed -E 's/(Expectation failed|Caught error|Time limit was exceeded).*/\1/' | cut -c1-230 | head -30
done
exit 0
