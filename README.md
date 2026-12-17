# MonitorBar

A macOS menu bar app for a desk with more than one screen. It sets the
brightness of every screen from one panel, remembers which levels look the same
across them, and lets the other screens follow the built-in display: turn the
MacBook's brightness up or down and the monitors move to the level that matches.

It also shows and sets a monitor's contrast and colour gains, and can tell
macOS that a monitor it took for a television is a computer monitor, which
brings Night Shift and True Tone back to it.

## Requirements

- macOS 14 or later on Apple silicon.
- For a monitor's own controls: a monitor that speaks DDC/CI, on
  USB-C/DisplayPort or the Mac's HDMI port. DisplayLink docks and most adapters
  that convert the signal don't pass it on.

## Install

### Download

1. Download **MonitorBar.zip** from the [latest release](../../releases/latest).
2. Unzip it and move **MonitorBar.app** to `/Applications` (or `~/Applications`).
3. Open it. If the release notes say the build isn't notarized, macOS refuses
   the first launch. Go to **System Settings → Privacy & Security**, click
   **Open Anyway** once, or run:
   ```sh
   xattr -dr com.apple.quarantine /Applications/MonitorBar.app
   ```
4. Turn on **Launch at login** in its Settings. This only works while the app
   is in an Applications folder.

### Build from source

```sh
git clone https://github.com/michieltimmerman/monitorbar.git && cd monitorbar
packaging/build.sh                 # or: mise run build
open ~/Applications/MonitorBar.app
```

`build.sh` installs into `~/Applications`. If your keychain has an Apple
Development or Developer ID identity it signs with that, otherwise ad-hoc; both
run fine when built locally.

## What the panel shows

Click the sun in the menu bar. Each screen has its name, how it is connected,
and one brightness slider.

| Item | What it does |
|---|---|
| Brightness slider | Sets the screen's brightness: through macOS where macOS can set it, else the monitor's backlight |
| Follow the built-in display | The other screens move with the built-in display's brightness |
| Save as match point | Records the current levels as looking the same |
| White screens, to compare | Covers every screen in plain white; click any of them to end it |
| Settings… | Match points, launch at login, and each screen's own controls |

The sun is filled while following is on.

## Match points and following

Two screens at "50%" are rarely equally bright, and no formula says what
matches what. So you set it by eye:

1. Switch on **White screens, to compare**.
2. Move the sliders until every screen looks equally bright.
3. Click **Save as match point**.
4. Repeat at a few levels, for instance dim, normal and bright.

With **Follow the built-in display** on, MonitorBar reads the built-in
display's level a few times a second. When it has moved (brightness keys,
Control Centre, automatic brightness), every other screen is set to its
matching level:

- between two match points, the line between them;
- below the lowest point, the line down to zero, so the screens reach their
  dimmest together;
- above the highest point, the last line carries on, which keeps the ratio you
  last confirmed and never jumps to full.

A screen follows once it has at least one match point. Saving again close to
an existing point (within 2% of the built-in display's level) replaces it.

A match point belongs to the control it was made with. A monitor that is dimmed
through its backlight in SDR and through macOS in HDR has two different scales,
so it needs points for each.

## Settings

**General** holds the follow switch, the list of match points (Show sets every
screen to a point, Delete removes it), Launch at login and the update check.

**Screens** lists, per screen, every control that answers: brightness through
macOS, the monitor's backlight, contrast, and the red, green and blue gains,
with a button that puts the gains back to full. If a screen ignores a setting,
it says so under the slider.

A screen macOS can send HDR to also has a **High Dynamic Range** switch, the
same one as in System Settings → Displays. Under it MonitorBar says what the
monitor reports as its peak brightness. Below 500 nits HDR adds little: the
highlights are hardly brighter than the monitor's ordinary white, while a
monitor in HDR often locks its own picture settings and can show ordinary
colours too saturated. Switching HDR changes the way the screen's brightness
is set, so it needs match points for each state.

Settings are kept in `~/Library/Application Support/MonitorBar/state.json`.

### Command-line arguments

```
Usage: MonitorBar [options]
       MonitorBar --status | --version | --help
```

| Argument | Meaning |
|---|---|
| `--follow on\|off` | Follow the built-in display, for this run only; wins over Settings and is not saved |
| `--check-updates on\|off` | Look for a newer MonitorBar once a day, for this run only |
| `--status` | Print the screens, what can be set on each and the match points; exit 1 when there is no screen |
| `--version` | Print the version |
| `--help` | Print the usage |

## Television or computer monitor

macOS often takes a monitor on HDMI for a television, and leaves televisions
out of Night Shift and True Tone. Under **Settings → Screens**, "macOS treats
it as" can be set to Computer monitor.

MonitorBar then writes a display override, the same kind of file macOS ships
for its own displays:

```
/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<vendor>/DisplayProductID-<model>
```

with `DisplayIsTV` set to false. The folder belongs to root, so macOS asks for
an administrator password in its own dialog; MonitorBar never sees it. The
change applies to every screen of that model and takes effect when the screen
reconnects. "Automatic" removes the setting again.

## How the screens are controlled

| Route | Used for | How |
|---|---|---|
| macOS brightness | The built-in display, and an external screen while macOS offers a brightness slider for it (it does in HDR mode) | The private DisplayServices framework |
| DDC/CI | A monitor's backlight, contrast and colour gains | IOKit's `IOAVService`, over the display cable |
| HDR switch | An external screen macOS has HDR modes for | The private MonitorPanel framework, which System Settings uses |

All three are looked up at runtime. If a macOS update removes one, MonitorBar
loses that route and says the screen can't be set, or drops the HDR switch;
nothing else breaks.

What is known about HDR, from a Dell G3223Q and a Dell U2520D on macOS 27.2:

- With HDR on, macOS can set the brightness of both.
- The G3223Q stops answering DDC/CI altogether in HDR.
- The U2520D still answers, and takes contrast and colour changes, but ignores
  its backlight. MonitorBar reads every monitor setting back after writing it,
  so it notices.

## Updates

Once a day MonitorBar asks GitHub for its latest release and compares the
version with its own. A newer one shows in the panel and under **Settings →
General**, with a button that opens the release page. Nothing is downloaded or
installed. Switch it off there, or with `--check-updates off`.

## Privacy

The update check is MonitorBar's only network connection: one request to
`api.github.com` that carries the app's version and nothing else. Otherwise it
reads the list of displays, their brightness and their own settings, and
writes only its state file and, when you ask, the display override described
above.

## Development and tests

```bash
mise run test     # build, then the end-to-end suite
mise run status   # what the app sees on this Mac
mise run demo     # the app with three made-up screens, for screenshots
```

The end-to-end suite runs the real app against screens that exist only in a
JSON file (`MONITORBAR_FAKE_DISPLAYS`), so no real screen changes and it needs
no monitor. It does cover every real screen in white for a moment, in the
white-screens test.

| Variable | Effect |
|---|---|
| `MONITORBAR_FAKE_DISPLAYS` | A JSON file that stands in for the screens |
| `MONITORBAR_STATE` | Another state file |
| `MONITORBAR_OVERRIDES_DIR` | Another folder for display overrides |
| `MONITORBAR_TEST_INBOX` | A file of actions the app carries out (see `readInbox` in `MonitorBar.swift`) |
| `MONITORBAR_UPDATE_URL` | Another address for the update check (tests: a `file://` JSON) |
| `MONITORBAR_OPEN_DRY_RUN=1` | Log the release page instead of opening it |
| `MONITORBAR_TIME_SCALE` | Shorten the wait between update checks |
| `MONITORBAR_DEBUG=1` | Log to stderr what the app reads and sets |

## Releasing

Releases are cut from a clean, pushed `main`. Both tasks first run the build
and the end-to-end suite.

```sh
mise run release 1.2.0         # tag v1.2.0 and push it; GitHub Actions builds and publishes
mise run release-local 1.2.0   # build here and publish with gh (no Actions)
```

The scripts, `release-secrets.sh` included, use the remote whose URL contains
github.com, whatever its name, or `REMOTE=<name>` (`release-secrets.sh` also
takes `REPO=owner/name`).

- **`release`** triggers `.github/workflows/release.yml`. On macOS runners it
  builds the app and attaches `MonitorBar.zip` and a SHA-256 checksum to the
  release. The fixed file name keeps `releases/latest/download/MonitorBar.zip`
  a stable link.
- **Signing and notarization:** the build is signed with a Developer ID and
  notarized, so it opens without the Gatekeeper step, when the repository has
  these secrets:
  - `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`, `MACOS_SIGNING_IDENTITY`
  - `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`

  Without them, the build is ad-hoc signed and the release notes explain the
  "Open Anyway" step. `mise run release-secrets` asks for each value and passes
  it straight to `gh secret set`, without writing anything to disk.
- **`release-local`** signs with a Developer ID from your keychain if you have
  one, and ad-hoc otherwise. It never uses an Apple Development certificate,
  because that would put your personal Apple ID in every download.
- **CI:** `.github/workflows/ci.yml` builds the app, runs its `--version`,
  `--help` and `--status` (against screens in a file) and the end-to-end suite
  on every push and pull request to `main`.

## License

MIT, see [LICENSE](LICENSE).
