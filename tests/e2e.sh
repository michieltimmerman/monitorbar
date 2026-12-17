#!/usr/bin/env bash
# End-to-end tests: the real MonitorBar binary (menu bar item and all) against
# screens that exist only in a JSON file (MONITORBAR_FAKE_DISPLAYS). The app
# reads its levels from that file and writes them back, so a test turns the
# brightness keys by editing the file and sees what the app set by reading it.
# Each scenario gets its own screens, state file and override folder; no real
# screen changes, and neither the real state file nor /Library/Displays is touched.
#
# Usage: tests/e2e.sh   (after packaging/build.sh; `mise run test` does both)
set -uo pipefail

APP_BIN="${APP_BIN:-$HOME/Applications/MonitorBar.app/Contents/MacOS/MonitorBar}"
REAL_STATE="$HOME/Library/Application Support/MonitorBar/state.json"
REAL_OVERRIDES=/Library/Displays/Contents/Resources/Overrides
BUILTIN=610-a04f-0
BIG=10ac-4288-0   # on HDMI, taken for a television
SIDE=10ac-a151-0
EMPTY='{}'
PASS=0
FAIL=0
PID=""

ok() { echo "  ok    $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }
expect() { local desc=$1; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }
not() { ! "$@"; }
# eventually <seconds> <desc> <cmd...>: poll until cmd succeeds. The cmd is re-run
# each poll, so it must be a function, not a "$(...)" baked in at call time.
eventually() {
    local secs=$1 desc=$2
    local end=$((SECONDS + secs))
    shift 2
    while ((SECONDS < end)); do
        if "$@"; then ok "$desc"; return 0; fi
        sleep 0.2
    done
    bad "$desc (not within ${secs}s)"
    return 1
}

logged() { grep -q -- "$1" "$T/app.log" 2>/dev/null; }
log_count() { local n; n=$(grep -c -- "$1" "$T/app.log" 2>/dev/null); echo "${n:-0}"; }
# level <screen> <control>: what the screens file holds now.
level() {
    python3 -c 'import json,sys
for s in json.load(open(sys.argv[1]))["screens"]:
    if s["key"] == sys.argv[2]: print(s["levels"].get(sys.argv[3], ""))' "$T/screens.json" "$1" "$2" 2>/dev/null
}
# level_is <screen> <control> <fraction>
level_is() {
    python3 -c 'import sys; v=sys.argv[1]; sys.exit(0 if v and abs(float(v) - float(sys.argv[2])) < 0.006 else 1)' \
        "$(level "$1" "$2")" "$3"
}
# turn <screen> <control> <fraction>: the level changes outside the app
# (brightness keys, the monitor's own buttons).
turn() {
    python3 -c 'import json,os,sys
p=sys.argv[1]; d=json.load(open(p))
for s in d["screens"]:
    if s["key"] == sys.argv[2]: s["levels"][sys.argv[3]] = float(sys.argv[4])
json.dump(d, open(p + ".tmp", "w")); os.replace(p + ".tmp", p)' "$T/screens.json" "$1" "$2" "$3"
}
points() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("points", [])))' "$T/state.json" 2>/dev/null; }
points_are() { test "$(points)" = "$1"; }
# st <key>: a value from the state file; state_has <key>: it is there.
st() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$T/state.json" "$1" 2>/dev/null; }
state_has() { test -n "$(st "$1")"; }
# hdr_of <screen>: whether the screens file says HDR is on.
hdr_of() { python3 -c 'import json,sys; print([s.get("hdr") for s in json.load(open(sys.argv[1]))["screens"] if s["key"] == sys.argv[2]][0])' "$T/screens.json" "$1" 2>/dev/null; }
follow_saved() { python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1])).get("follow")).lower())' "$T/state.json" 2>/dev/null; }
override() { /usr/libexec/PlistBuddy -c 'Print :DisplayIsTV' "$T/overrides/DisplayVendorID-10ac/DisplayProductID-4288" 2>/dev/null; }
override_is() { test "$(override)" = "$1"; }

# send <action>: hand the app one inbox action and wait until it has taken it.
send() {
    printf '%s\n' "$1" > "$T/inbox.tmp"
    mv "$T/inbox.tmp" "$T/inbox"
    local end=$((SECONDS + 5))
    while [ -e "$T/inbox" ] && ((SECONDS < end)); do sleep 0.1; done
}

# Three screens: the built-in display, a big monitor on HDMI whose own controls
# answer, and a side monitor in HDR that only macOS can dim.
SCREENS='{"screens": [
  {"key": "610-a04f-0", "name": "Built-in Retina Display", "builtin": true, "vendor": 1552, "model": 41039,
   "levels": {"system": 0.5}},
  {"key": "10ac-4288-0", "name": "DELL G3223Q", "vendor": 4268, "model": 17032, "transport": "HDMI",
   "television": true,
   "levels": {"backlight": 0.4, "contrast": 0.75, "red": 1.0, "green": 0.9, "blue": 0.8}},
  {"key": "10ac-a151-0", "name": "DELL U2520D", "vendor": 4268, "model": 41297, "transport": "DisplayPort",
   "hdr": true, "hdrSwitch": true, "peakNits": 417.7, "levels": {"system": 0.3}}
]}'

scenario() { # scenario <title> [state.json] [screens.json]
    echo "• $1"
    T=$(mktemp -d)
    printf '%s' "${2:-$EMPTY}" > "$T/state.json"
    printf '%s' "${3:-$SCREENS}" > "$T/screens.json"
    mkdir "$T/overrides"
}

# exec: `start` backgrounds this function, so without it $PID would be a subshell
# and `kill $PID` would leave the app running.
run_app() {
    exec env -i HOME="$HOME" USER="$USER" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin \
        MONITORBAR_FAKE_DISPLAYS="$T/screens.json" MONITORBAR_STATE="$T/state.json" \
        MONITORBAR_OVERRIDES_DIR="$T/overrides" MONITORBAR_TEST_INBOX="$T/inbox" MONITORBAR_DEBUG=1 \
        MONITORBAR_UPDATE_URL="${UPDATE_URL:-file://$T/no-such-release.json}" MONITORBAR_OPEN_DRY_RUN=1 \
        MONITORBAR_TIME_SCALE="${SCALE:-1}" \
        "$APP_BIN" "$@"
}
start() {
    run_app "$@" 2> "$T/app.log" &
    PID=$!
    eventually 10 "starts and reads the screens" logged "screens: "
}
stop() {
    if [ -n "$PID" ]; then kill "$PID" 2> /dev/null; wait "$PID" 2> /dev/null; fi
    PID=""
    rm -rf "$T"
}
trap '[ -n "$PID" ] && kill "$PID" 2> /dev/null' EXIT

[ -x "$APP_BIN" ] || { echo "e2e: no MonitorBar at $APP_BIN; run packaging/build.sh first" >&2; exit 2; }
snapshot() { { cat "$REAL_STATE" 2> /dev/null; find "$REAL_OVERRIDES" -type f -exec shasum {} + 2> /dev/null; } | shasum; }
REAL_BEFORE=$(snapshot)

scenario "command line"
expect "--version prints something" test -n "$(run_app --version 2> /dev/null)"
expect "--help names the options" bash -c "'$APP_BIN' --help | grep -q -- '--follow on|off'"
expect "  … --check-updates among them" bash -c "'$APP_BIN' --help | grep -q -- '--check-updates on|off'"
"$APP_BIN" --no-such-option > /dev/null 2>&1
expect "an unknown option exits 2" test $? -eq 2
"$APP_BIN" --follow maybe > /dev/null 2>&1
expect "--follow takes on or off only" test $? -eq 2
STATUS=$(run_app --status 2> /dev/null)
expect "--status lists every screen" bash -c "grep -c 'id          ' <<< '$STATUS' | grep -qx 3"
expect "  … says which control is the brightness" bash -c "grep -q 'Backlight (monitor)  40%  ← brightness' <<< '$STATUS'"
expect "  … whether HDR is on, and what the monitor says it is worth" bash -c "grep -q 'HDR         on, the monitor reports a peak of 418 nits (little to gain)' <<< '$STATUS'"
expect "  … and what macOS takes the HDMI monitor for" bash -c "grep -q 'macOS role  television' <<< '$STATUS'"
printf '{"screens": []}' > "$T/screens.json"
(run_app --status > /dev/null 2>&1)   # a subshell: run_app execs
expect "--status exits 1 with no screen" test $? -eq 1
rm -rf "$T"

scenario "sees the screens and sets a level"
start
expect "the monitor's own controls were read" logged "10ac-4288-0 DELL G3223Q \[backlight 40%, contrast 75%, red 100%, green 90%, blue 80%\]"
expect "a screen only macOS can dim is read through macOS" logged "10ac-a151-0 DELL U2520D \[system 30%\]"
send "set $BIG backlight 55"
eventually 3 "a level set in the app reaches the screen" level_is $BIG backlight 0.55
send "set $BIG contrast 60"
eventually 3 "so does a colour control" level_is $BIG contrast 0.60
send "set $SIDE backlight 50"
sleep 0.6
expect "a control the screen doesn't have is not invented" test -z "$(level $SIDE backlight)"
send "reset-gains $BIG"
eventually 3 "resetting the gains sets green to full" level_is $BIG green 1
expect "  … and blue" level_is $BIG blue 1
expect "  … and leaves the contrast alone" level_is $BIG contrast 0.60
stop

scenario "following without a match point leaves every screen alone" '{"follow": true}'
start
turn $BUILTIN system 0.9
sleep 1.2
expect "the big monitor stays" level_is $BIG backlight 0.4
expect "the side monitor stays" level_is $SIDE system 0.3
stop

scenario "one match point: the screens keep its ratio"
start
send "save"
eventually 3 "the point is saved" points_are 1
expect "  … with each screen under the control that is its brightness" \
    logged "point saved: built-in 50% = 10ac-4288-0:backlight 40%, 10ac-a151-0:system 30%"
turn $BUILTIN system 0.25
sleep 1.2
expect "nothing follows while following is off" level_is $BIG backlight 0.4
send "follow on"
eventually 3 "switching it on brings the screens to the matching level" level_is $BIG backlight 0.2
expect "  … the side monitor too, through macOS" level_is $SIDE system 0.15
expect "  … and the setting is saved" test "$(follow_saved)" = true
turn $BUILTIN system 0.75
eventually 3 "brighter than the point: the same ratio carries on" level_is $BIG backlight 0.6
expect "  … on both" level_is $SIDE system 0.45
turn $BUILTIN system 1
eventually 3 "at full the big monitor is at 80%, not jumped to 100%" level_is $BIG backlight 0.8
turn $BUILTIN system 0
eventually 3 "at zero every screen is at zero" level_is $BIG backlight 0
expect "  … on both" level_is $SIDE system 0
stop

scenario "several match points: the line between them" '{"follow": true}'
start
send "save"
eventually 3 "first point at built-in 50%" points_are 1
turn $BUILTIN system 0.8
eventually 3 "the screens follow to 80%" level_is $BIG backlight 0.64
send "set $BIG backlight 90"
send "set $SIDE system 50"
eventually 3 "corrected by hand" level_is $BIG backlight 0.9
send "save"
eventually 3 "second point at built-in 80%" points_are 2
turn $BUILTIN system 0.65
eventually 3 "halfway between the points: halfway between their levels" level_is $BIG backlight 0.65
expect "  … for each screen on its own line" level_is $SIDE system 0.4
turn $BUILTIN system 0.9
eventually 3 "above the highest point the last line carries on" level_is $SIDE system 0.5667
turn $BUILTIN system 0.8
eventually 3 "back at the second point" level_is $BIG backlight 0.9
send "set $BIG backlight 85"
eventually 3 "a small correction there" level_is $BIG backlight 0.85
send "save"
sleep 0.6
expect "saving again at the same level replaces the point" points_are 2
turn $BUILTIN system 0.65
eventually 3 "the line now runs to the corrected level" level_is $BIG backlight 0.625
send "delete 1"
eventually 3 "a point can be deleted" points_are 1
eventually 3 "  … and the screens fall back on the one that is left" level_is $BIG backlight 0.52
send "apply 0"
eventually 3 "showing a point sets the built-in display to it" level_is $BUILTIN system 0.5
eventually 3 "  … and the other screens" level_is $BIG backlight 0.4
stop

scenario "--follow for one run wins over the saved setting and is not saved" \
    '{"follow": false, "points": [{"id": "6F1B6C1E-0000-4000-8000-000000000001", "leader": 0.5, "levels": {"10ac-4288-0:backlight": 0.4}}]}'
start --follow on
turn $BUILTIN system 0.25
eventually 3 "follows although the saved setting is off" level_is $BIG backlight 0.2
expect "the side monitor has no point and stays" level_is $SIDE system 0.3
expect "the saved setting is still off" test "$(follow_saved)" = false
stop

scenario "a screen that changes control needs points of its own" \
    '{"follow": true, "points": [{"id": "6F1B6C1E-0000-4000-8000-000000000002", "leader": 0.5, "levels": {"10ac-4288-0:backlight": 0.4}}]}' \
    '{"screens": [
  {"key": "610-a04f-0", "name": "Built-in Retina Display", "builtin": true, "levels": {"system": 0.5}},
  {"key": "10ac-4288-0", "name": "DELL G3223Q", "vendor": 4268, "model": 17032, "hdr": true, "levels": {"system": 0.8}}
]}'
start
turn $BUILTIN system 0.25
sleep 1.2
expect "in HDR the monitor is dimmed through macOS, and the backlight point doesn't apply" level_is $BIG system 0.8
stop

scenario "a state file from an older build" '{"points": []}'
start
send "follow on"
eventually 3 "missing keys take their defaults and the file is rewritten" test "$(follow_saved)" = true
stop

scenario "television or computer monitor"
start
send "role $BIG monitor"
eventually 5 "the override file says computer monitor" override_is false
eventually 3 "  … and the app reports it written" logged "role 10ac-4288-0 monitor: written"
send "role $BIG tv"
eventually 5 "it can say television" override_is true
send "role $BIG auto"
eventually 5 "automatic removes the file" not test -e "$T/overrides/DisplayVendorID-10ac/DisplayProductID-4288"
/usr/libexec/PlistBuddy -c 'Add :DisplayProductName string Kept' \
    "$T/overrides/DisplayVendorID-10ac/DisplayProductID-4288" > /dev/null
send "role $BIG monitor"
eventually 5 "an override file with other settings gets the role added" override_is false
send "role $BIG auto"
eventually 5 "  … and taken out again" not override_is false
expect "  … while the file and its other settings stay" bash -c \
    "/usr/libexec/PlistBuddy -c 'Print :DisplayProductName' '$T/overrides/DisplayVendorID-10ac/DisplayProductID-4288' | grep -qx Kept"
stop

scenario "a control the monitor ignores" "" '{"screens": [
  {"key": "610-a04f-0", "name": "Built-in Retina Display", "builtin": true, "levels": {"system": 0.5}},
  {"key": "10ac-a151-0", "name": "DELL U2520D", "vendor": 4268, "model": 41297, "hdr": true,
   "levels": {"system": 0.8, "backlight": 0.4, "contrast": 0.75}, "locked": ["backlight"]}
]}'
start
send "set $SIDE backlight 43"
eventually 3 "the app notices the monitor kept its level" logged "set 10ac-a151-0 backlight 43% (refused, stays at 40%)"
expect "  … and the monitor did keep it" level_is $SIDE backlight 0.4
send "set $SIDE contrast 70"
eventually 3 "a control that isn't locked still works" level_is $SIDE contrast 0.7
expect "  … and is not reported as refused" not logged "contrast 70% (refused"
stop

scenario "High Dynamic Range can be switched per screen"
start
send "hdr $SIDE off"
eventually 3 "HDR is switched off for the side monitor" logged "hdr $SIDE off: switched"
expect "  … at the screen" test "$(hdr_of $SIDE)" = "False"
send "hdr $SIDE on"
eventually 3 "and on again" logged "hdr $SIDE on: switched"
expect "  … at the screen" test "$(hdr_of $SIDE)" = "True"
send "hdr $BIG on"
sleep 1
expect "a screen macOS has no HDR switch for is left alone" not logged "hdr $BIG on: "
stop

scenario "the Settings window"
start
send "settings"
eventually 3 "opens" logged "settings window: general tab, visible true"
stop

scenario "update check: a newer release shows, and its page opens"
printf '{"tag_name": "v99.0.0", "html_url": "https://github.com/michieltimmerman/monitorbar/releases/tag/v99.0.0"}' \
    > "$T/release.json"
UPDATE_URL="file://$T/release.json" start
eventually 5 "looks up the latest release" logged "update check: latest 99.0.0"
eventually 2 "  … and remembers it" test "$(st latestVersion)" = "99.0.0"
send "open-update"
eventually 3 "its release page can be opened" logged "opening https://github.com/michieltimmerman/monitorbar/releases/tag/v99.0.0"
send "check-updates"
eventually 3 "Check now looks again" test "$(log_count 'update check: latest')" -ge 2
stop

scenario "update check: an older release is nothing new"
printf '{"tag_name": "v0.0.0", "html_url": "https://example.invalid/r"}' > "$T/release.json"
UPDATE_URL="file://$T/release.json" start
eventually 5 "an older release is looked up" logged "update check: latest 0.0.0"
send "open-update"
sleep 1
expect "  … and offers nothing to open" not logged "opening "
stop

scenario "update check: no answer, tried again within the hour, not the next day"
# 1200x: the hourly retry comes after 3 s.
SCALE=1200 UPDATE_URL="file://$T/release.json" start
eventually 5 "a failed check is logged" logged "update check failed"
expect "  … and not counted as today's check" not state_has lastUpdateCheck
printf '{"tag_name": "v0.0.0", "html_url": "https://example.invalid/r"}' > "$T/release.json"
eventually 8 "the retry gets its answer" logged "update check: latest 0.0.0"
expect "  … which is today's check" state_has lastUpdateCheck
stop

scenario "update check: switched off" '{"checkUpdates": false}'
start
sleep 2
expect "no update check" not logged "update check"
stop

scenario "update check: --check-updates off for one run is not saved"
start --check-updates off
sleep 2
expect "no update check" not logged "update check"
send "follow on"
eventually 3 "the saved setting is still on" test "$(st checkUpdates)" = "True"
stop

scenario "white screens"
start
send "white on"
eventually 3 "every screen is covered" logged "white screens: [1-9][0-9]* shown"
send "white off"
eventually 3 "and uncovered again" logged "white screens: hidden"
stop

echo "• leaves the real setup alone (all scenarios)"
expect "real state file and /Library/Displays untouched" test "$REAL_BEFORE" = "$(snapshot)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
