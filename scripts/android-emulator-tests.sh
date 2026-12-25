#!/bin/sh
# Runs SwiftMCP's packaged tests on the booted Android emulator, on a clock set
# to this machine's.
#
#     scripts/android-emulator-tests.sh <packaged-tests-dir> <test-runner>
#
# An emulator can come up on a clock weeks out of date and correct it while the
# tests run. Whatever they timed by the wall clock then expires at once:
# sessions, subscriptions, signatures, replayed events (#403). So nothing may
# set the clock during the run; it is set to this machine's, checked right
# before the first test and checked again after the last.
#
# Android reports that it has booted while it is still busy starting services and
# apps. The tests would share its two processors with that, so they start once it
# has settled.
#
# `adb` must reach the emulator (ANDROID_SERIAL picks one of several). Setting
# the time needs `su`, as on the debuggable `default` system images.
set -eu

tests=$1
runner=$2
remote=/data/local/tmp/$(basename "$tests")
max_offset=5   # seconds
max_load=20    # percent
max_wait=180   # seconds
iso='+%Y-%m-%dT%H:%M:%SZ'

# Prints the emulator's clock minus this machine's, in seconds.
offset() {
  emulator=$(adb shell date +%s | tr -d '\r')
  case $emulator in
    '' | *[!0-9]*)
      echo "::error::Could not read the emulator's clock (got '$emulator')." >&2
      return 1 ;;
  esac
  echo $((emulator - $(date +%s)))
}

# Fails unless the emulator's clock is within max_offset seconds of this machine's.
check_clock() {
  now=$(offset) || return 1
  echo "Emulator clock $1: $(adb shell date -u "$iso" | tr -d '\r')," \
    "runner $(date -u "$iso"), ${now}s apart"
  if [ "${now#-}" -gt "$max_offset" ]; then
    echo "::error::The emulator's clock is ${now}s off the runner's $1 (${max_offset}s allowed)."
    return 1
  fi
}

# Prints how busy the emulator is over the next 10 seconds, in percent of its
# processors. Time spent waiting for the disk counts as busy.
load() {
  adb shell 'cat /proc/stat; sleep 10; cat /proc/stat' | awk '
    $1 == "cpu" {   # user nice system idle iowait irq softirq steal
      total = 0
      for (i = 2; i <= 9; i++) total += $i
      if (before && total > before) printf "%d\n", 100 * (total - before - $5 + idle) / (total - before)
      before = total
      idle = $5
    }'
}

# Returns after 10 seconds with less than max_load percent of load, or with a
# warning after max_wait seconds: a busy emulator is no reason to skip the tests.
wait_until_settled() {
  for _ in $(seq $((max_wait / 10))); do
    busy=$(load)
    echo "Emulator load: ${busy:-unknown}%"
    if [ "${busy:-100}" -lt "$max_load" ]; then
      return
    fi
  done
  echo "::warning::The emulator has not settled in ${max_wait}s (load ${busy:-unknown}%). The tests start anyway."
}

at_boot=$(offset)
echo "Emulator clock at boot: ${at_boot}s off the runner's"
# No network or NITZ time update may move the clock while the tests run.
adb shell settings put global auto_time 0
# `-u`: Android 9's toybox date takes even an @epoch time as local time otherwise.
if ! adb shell su 0 date -u "@$(date +%s)" > /dev/null; then
  echo "::error::Could not set the emulator's clock: 'su 0 date' failed on the device."
  exit 1
fi

adb push "$tests" "$(dirname "$remote")"
wait_until_settled
check_clock "before the tests"
status=0
# XCTest first, then Swift Testing. Flags go to the second only: XCTest rejects
# --verbose before Swift Testing can run.
adb shell "cd $remote && ./$runner && ./$runner --testing-library swift-testing" || status=$?
check_clock "after the tests" || status=1
exit "$status"
