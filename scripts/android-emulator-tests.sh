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
# `adb` must reach the emulator (ANDROID_SERIAL picks one of several). Setting
# the time needs `su`, as on the debuggable `default` system images.
set -eu

tests=$1
runner=$2
remote=/data/local/tmp/$(basename "$tests")
max_offset=5   # seconds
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
check_clock "before the tests"
status=0
# XCTest first, then Swift Testing. Flags go to the second only: XCTest rejects
# --verbose before Swift Testing can run.
adb shell "cd $remote && ./$runner && ./$runner --testing-library swift-testing" || status=$?
check_clock "after the tests" || status=1
exit "$status"
