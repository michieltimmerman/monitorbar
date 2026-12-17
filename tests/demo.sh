#!/usr/bin/env bash
# Start MonitorBar with demo data, for screenshots: three made-up screens (a
# built-in display and two monitors), two match points, following on. No real
# screen changes and MonitorBar's own state file is left alone. Quit your own
# MonitorBar first if you don't want two icons. Ctrl-C ends the demo.
#
# Usage: tests/demo.sh [extra MonitorBar arguments]
#   APP_BIN=.../MonitorBar.app/Contents/MacOS/MonitorBar   another build
set -euo pipefail

APP_BIN="${APP_BIN:-$HOME/Applications/MonitorBar.app/Contents/MacOS/MonitorBar}"
[ -x "$APP_BIN" ] || { echo "demo: no MonitorBar at $APP_BIN; run packaging/build.sh first" >&2; exit 2; }

T=$(mktemp -d "${TMPDIR:-/tmp}/monitorbar-demo.XXXXXX")
PID=""
cleanup() {
    if [ -n "$PID" ]; then kill "$PID" 2> /dev/null || true; wait "$PID" 2> /dev/null || true; fi
    rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

mkdir "$T/overrides"
cat > "$T/screens.json" <<'JSON'
{"screens": [
  {"key": "610-a04f-0", "name": "Built-in Retina Display", "builtin": true, "vendor": 1552, "model": 41039,
   "levels": {"system": 0.6}},
  {"key": "10ac-4288-0", "name": "Studio 32", "vendor": 4268, "model": 17032, "transport": "HDMI",
   "television": true, "levels": {"backlight": 0.48, "contrast": 0.75, "red": 1.0, "green": 1.0, "blue": 1.0}},
  {"key": "10ac-a151-0", "name": "Side 25", "vendor": 4268, "model": 41297, "transport": "DisplayPort",
   "hdr": true, "hdrSwitch": true, "peakNits": 418, "levels": {"system": 0.42}}
]}
JSON
cat > "$T/state.json" <<'JSON'
{"follow": true, "points": [
  {"id": "6F1B6C1E-0000-4000-8000-0000000000A1", "leader": 0.3, "levels": {"10ac-4288-0:backlight": 0.2, "10ac-a151-0:system": 0.2}},
  {"id": "6F1B6C1E-0000-4000-8000-0000000000A2", "leader": 0.6, "levels": {"10ac-4288-0:backlight": 0.48, "10ac-a151-0:system": 0.42}}
]}
JSON

echo "MonitorBar demo running (three made-up screens). Click its menu bar item; Ctrl-C to stop."
# Backgrounded and waited for, so the trap stops the app however this script ends.
env -i HOME="$HOME" USER="${USER:-$(id -un)}" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin \
    MONITORBAR_FAKE_DISPLAYS="$T/screens.json" MONITORBAR_STATE="$T/state.json" \
    MONITORBAR_OVERRIDES_DIR="$T/overrides" MONITORBAR_TEST_INBOX="$T/inbox" \
    "$APP_BIN" --check-updates off "$@" &
PID=$!
wait "$PID" || true
PID=""
