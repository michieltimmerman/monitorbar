# Working on MonitorBar

MonitorBar follows the conventions of its siblings, GcloudBar and CacheBar
(`../gcloudbar`, `../cachebar`); CacheBar's `AGENTS.md` is the fuller rule book.
This file holds what is specific to MonitorBar.

Facts below were established on real hardware and carry their date. When one
turns out wrong, correct it in place and keep what was believed before, marked
`Superseded: until YYYY-MM-DD …`.

## Architecture rules

1. **Levels are fractions.** Every level is 0 to 1, whatever the control
   counts in. A monitor control is rounded to one of its steps only when it is
   written.
2. **Two routes, chosen per screen.** macOS's own brightness (DisplayServices)
   where it exists, else the monitor's backlight (DDC/CI). `Screen.primary`
   decides; nothing else should.
3. **Private symbols are looked up at runtime** (`dlsym`), never linked. A
   missing symbol costs one route, not the app.
4. **Monitor controls never run on the main thread.** A DDC read takes 70 ms
   when the monitor answers and 0.3 s when it doesn't. Everything goes through
   `Monitor.io`, one serial queue: two conversations on one cable garble each
   other. Writes to one control are coalesced.
5. **A write is read back.** A monitor acknowledges nothing. `RealDisplays.write`
   reads the value back and reports a refusal; the slider then returns to the
   real level and Settings says the screen ignored it.
6. **Following is a poll** of the built-in display's level (`pollEvery`). No
   private change notification.
7. **A match point belongs to a slot**: screen key plus control
   (`Matching.slot`). A screen without a point for its current control is left
   alone, never guessed.
8. **The eye is the measurement.** No nits, no published curves, no camera.
   See "What was tried" below before proposing one.
9. **Settings precedence: argument > Settings.** Arguments are never saved.
10. **mise is the task runner**
    (`mise run app|build|test|status|state|demo|dist|icon|release|release-local|release-secrets`).
    Relaunch with plain `open`, never `open -n`.
11. **The password is macOS's business.** The display override is written
    through `osascript … with administrator privileges`; the shell script
    travels as an argument, never spliced into AppleScript.
12. **The update check is the only network call.** `Updates.swift`, the
    release scripts and both workflows are GcloudBar's with the names changed;
    keep them in step with it rather than letting them drift. A newer release
    shows in the panel and in Settings; there is no notification.
13. **Tests never reach the network.** `tests/e2e.sh` points
    `MONITORBAR_UPDATE_URL` at a file and sets `MONITORBAR_OPEN_DRY_RUN`.
14. **CI compiles with an older Swift than this Mac.** The `macos-15` runner
    used Xcode 16.4 (Swift 6.1) on 2026-12-15 and gave up type-checking a
    `Binding(get:set:)` written inline in a view builder, which Swift 6.4
    compiles. Bindings and computed labels go in typed helpers outside the
    builder.
15. **HDR is switched the way System Settings does it**: the private
    MonitorPanel framework's display objects (`HDR.swift`), found at runtime.
    Only a screen macOS reports HDR modes for gets the switch. What HDR is
    worth is said from the monitor's own reported peak, never measured.

## Testing without touching the real screens

`tests/e2e.sh` runs the built app with `MONITORBAR_FAKE_DISPLAYS` (screens in a
JSON file), its own state file and its own override folder, and drives it
through `MONITORBAR_TEST_INBOX`. Its last check is that the real state file and
`/Library/Displays` are unchanged. `tests/demo.sh` is the worked example of the
fake-screens file.

Trying something on the real screens: start the binary with `MONITORBAR_STATE`
and `MONITORBAR_TEST_INBOX` pointed at a temporary folder, note every level
first and put it back afterwards.

## Platform facts

Established 2026-12-14/15 on a MacBook Pro 14-inch 2021 (M1 Pro), macOS 27.2,
with a Dell G3223Q on the Mac's HDMI port and a Dell U2520D on USB-C.

- `IOAVServiceCreateWithService`, `IOAVServiceReadI2C` and `IOAVServiceWriteI2C`
  exist in IOKit and work for both the HDMI port and USB-C. The registry lists
  each external framebuffer (`AppleCLCD2`) before its `DCPAVServiceProxy`; they
  are paired in traversal order, as MonitorControl and m1ddc do.
- `DisplayServicesCanChangeBrightness` is true for the built-in display and,
  with HDR switched on in System Settings, for both Dells.
- HDR on: the G3223Q stops answering DDC altogether. The U2520D answers and
  takes contrast and gain writes but ignores backlight writes (m1ddc sees the
  same).
- `MPDisplayMgr` (MonitorPanel) lists one `MPDisplay` per screen;
  `hasHDRModes` is true for both Dells and false for the built-in display,
  and `setPreferHDRModes:` switched the U2520D's HDR off and on (2026-12-17),
  taking effect within a second. Creating the manager takes 0.1 to 0.2 s.
  `SLSDisplaySetHDRModeEnabled` also exists but its signature is unknown.
- A monitor's peak brightness is in the registry whether HDR is on or off:
  `DisplayAttributes → Luminance → Max`, 16.16 fixed point. G3223Q 604 nits,
  U2520D 418. `NSScreen`'s potential EDR headroom is that figure over 100,
  but reads 1 while HDR is off.
- In HDR the Dells showed ordinary colours too saturated. On the G3223Q the
  monitor's own "Smart HDR: Desktop" setting cured it; the U2520D locks its
  colour presets in HDR.
- Switching HDR on changed the order in which the screens are listed. Screens
  are identified by vendor, model and serial (`Screen.key`), never by position.
- macOS classed the G3223Q on HDMI as a television and left it out of Night
  Shift. A display override with `DisplayIsTV` false fixed that; it took effect
  when the screen reconnected, without a restart, and Night Shift then worked
  with HDR on. Apple's own override files only ever set the key to true.
- `system_profiler SPDisplaysDataType -json` is the only place found that says
  whether macOS treats a screen as a television (`spdisplays_television`).

## What was tried and dropped

- **Matching by webcam.** A Logitech C615 rated the G3223Q far brighter than it
  is: viewing angle, different tints and the camera's tone curve all distort a
  comparison across screens. It contradicted both the eye and review data.
- **Matching by published curves.** No review publishes a full brightness
  curve for either Dell, and none exists for the MacBook's slider. Two-point
  interpolation from review figures gave "U2520D 40% ≈ G3223Q 53%", with a
  margin of several points.

## Not built yet

- No notification of any kind (GcloudBar announces a new release with one).
- No Developer ID secrets on the repository: a release is ad-hoc signed until
  `mise run release-secrets` has been run.
- `packaging/build.sh` falls back to version `0.0.0-dev` without a git tag,
  which is what CI builds.
