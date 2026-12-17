// MonitorBar: a menu bar app that sets the brightness of every screen from one
// place, remembers which levels look the same across them, and lets the other
// screens follow the built-in display.
//
//   Displays.swift   the screens and the two ways to set them (macOS, DDC/CI)
//   DDC.swift        the monitor's own controls over the display cable
//   Matching.swift   match points and the line through them
//   Role.swift       television or computer monitor (Night Shift, True Tone)
//   HDR.swift        switching High Dynamic Range for a screen
//   Settings.swift   the Settings window
//   Arguments.swift  command-line arguments
//   Updates.swift    the daily look for a newer release
//
// Following is a poll: the built-in display's level is read a few times a
// second and, when it has moved (brightness keys, Control Centre, automatic
// brightness), every other screen is set to its matching level. macOS has a
// change notification for this, but it is private and a poll of one cheap call
// can't go stale.
//
// Monitor controls are slow (70 ms and up per value), so they are read and
// written on one background queue, never on the main thread, and writes to the
// same control are coalesced: dragging a slider sends the last value, not all
// of them.
import AppKit
import ServiceManagement
import SwiftUI

let appEnv = ProcessInfo.processInfo.environment
/// How often the built-in display's level is read.
let pollEvery: TimeInterval = 0.4
/// A level the user just set is not overwritten by a read for this long: the
/// read may predate the write.
let holdAfterSet: TimeInterval = 1.5
/// MONITORBAR_TIME_SCALE=1200 turns the hour between update checks into three
/// seconds (tests). It never speeds up the reading of the screens.
let timeScale = max(1, Double(appEnv["MONITORBAR_TIME_SCALE"] ?? "").flatMap { $0.isFinite ? $0 : nil } ?? 1)
let debugOn = appEnv["MONITORBAR_DEBUG"] == "1"

func debug(_ msg: @autoclosure () -> String) {
    guard debugOn else { return }
    FileHandle.standardError.write("[monitorbar] \(msg())\n".data(using: .utf8)!)
}

/// "14:05" today, "Tue 14:05" on another day.
func clock(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "EEE HH:mm"
    return f.string(from: date)
}

final class Locked<T> {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    /// A read-modify-write under one lock.
    func update<R>(_ change: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return change(&stored)
    }
}

// MARK: - Running a tool

struct Ran {
    var status: Int32 = -1
    var output = ""
    var timedOut = false
    var ok: Bool { status == 0 && !timedOut }
}

/// Runs a tool to completion, or kills it after `timeout`, capturing stdout and
/// stderr together. stdin is /dev/null.
func runTool(_ path: String, _ args: [String], timeout: TimeInterval) -> Ran {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    proc.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    let exited = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in exited.signal() }
    do { try proc.run() } catch {
        return Ran(output: error.localizedDescription)
    }
    let data = Locked(Data())
    let drained = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        data.value = pipe.fileHandleForReading.readDataToEndOfFile()
        drained.signal()
    }
    let killed = Locked(false)
    let killer = DispatchWorkItem {
        guard proc.isRunning else { return }
        killed.value = true
        proc.terminate()
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    exited.wait()
    killer.cancel()
    _ = drained.wait(timeout: .now() + 2)
    return Ran(status: proc.terminationStatus,
               output: String(decoding: data.value, as: UTF8.self),
               timedOut: killed.value)
}

// MARK: - State

/// What the app keeps: ~/Library/Application Support/MonitorBar/state.json.
struct State: Codable, Equatable {
    /// The other screens follow the built-in display.
    var follow = false
    var points: [MatchPoint] = []
    var checkUpdates = true
    var lastUpdateCheck: Date?
    var latestVersion: String?
    var latestPage: String?

    /// What the app acts on: an argument for this run wins over the saved setting.
    var checksUpdates: Bool { overrides.checkUpdates ?? checkUpdates }

    init() {}

    /// A state file from an older build lacks the newer keys: each falls back
    /// to its default rather than the whole file being dropped.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        follow = try c.decodeIfPresent(Bool.self, forKey: .follow) ?? false
        points = try c.decodeIfPresent([MatchPoint].self, forKey: .points) ?? []
        checkUpdates = try c.decodeIfPresent(Bool.self, forKey: .checkUpdates) ?? true
        lastUpdateCheck = try c.decodeIfPresent(Date.self, forKey: .lastUpdateCheck)
        latestVersion = try c.decodeIfPresent(String.self, forKey: .latestVersion)
        latestPage = try c.decodeIfPresent(String.self, forKey: .latestPage)
    }

    /// MONITORBAR_STATE points elsewhere (tests).
    static let url: URL = {
        if let path = appEnv["MONITORBAR_STATE"] { return URL(fileURLWithPath: path) }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MonitorBar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }()

    static func load() -> State {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    func save() {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: Self.url, options: .atomic)
    }
}

// MARK: - Monitor

final class Monitor: ObservableObject {
    static let shared = Monitor()

    @Published var screens: [Screen] = []
    @Published var state = State.load() {
        didSet {
            guard state != oldValue else { return }
            state.save()
            if state.follow != oldValue.follow || state.points != oldValue.points { applyFollow() }
        }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var launchAtLoginNote: String?
    /// The outcome of the last role change, shown in Settings.
    @Published var roleNote: String?
    /// Controls (by slot) whose last write the screen ignored.
    @Published var refused: Set<String> = []
    /// Screens whose HDR switch macOS didn't take.
    @Published var hdrRefused: Set<String> = []
    /// The outcome of the last update check, shown in Settings.
    @Published var updateStatus: String?
    @Published var whiteScreens = false {
        didSet {
            guard whiteScreens != oldValue else { return }
            if whiteScreens { WhiteScreens.shared.show() } else { WhiteScreens.shared.hide() }
        }
    }

    let backend = makeBackend()
    /// One queue for everything that talks to a monitor: DDC is slow and two
    /// conversations on one cable garble each other.
    private let io = DispatchQueue(label: "monitorbar.displays", qos: .userInitiated)
    private let pending = Locked<[String: Double]>([:])
    private var held: [String: Date] = [:]
    private var scan = 0
    private var timer: Timer?
    private var rescan: DispatchWorkItem?
    private var sigterm: DispatchSourceSignal?
    private var checkingUpdates = false
    private var updateRetryAt: Date?

    /// What the app acts on: an argument for this run wins over the saved setting.
    var follows: Bool { overrides.follow ?? state.follow }
    /// The screen the others follow: the built-in display. With the lid closed
    /// there is none and nothing follows.
    var leader: Screen? { screens.first { $0.builtin && $0.levels[.system] != nil } }
    var followers: [Screen] { screens.filter { !$0.builtin && $0.primary != nil } }

    func start() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.discoverSoon() }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.discoverSoon()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.discoverSoon()
        }
        // Screens left white would outlive the app otherwise only until it exits,
        // but a SIGTERM should still end cleanly.
        signal(SIGTERM, SIG_IGN)
        sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm?.setEventHandler { exit(0) }
        sigterm?.resume()

        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            launchAtLoginNote = "Move MonitorBar to Applications to enable Launch at login"
        }
        discover()
        timer = Timer.scheduledTimer(withTimeInterval: pollEvery, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    // MARK: Finding the screens

    /// A screen that was plugged in, woke up or changed mode reports several
    /// changes in a row and needs a moment before DDC answers.
    private func discoverSoon() {
        rescan?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.discover() }
        rescan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Lists the screens, then reads every control in the background. A scan
    /// overtaken by a newer one is dropped.
    func discover() {
        scan += 1
        let this = scan
        var found = backend.discover()
        // Until the levels are in, keep what was known: a rescan must not blank the sliders.
        for i in found.indices {
            if let old = screens.first(where: { $0.key == found[i].key }) {
                found[i].levels = old.levels
                found[i].steps = old.steps
                found[i].television = old.television
            }
        }
        if found != screens { screens = found }
        let backend = self.backend
        io.async { [weak self] in
            var read = found
            for i in read.indices {
                read[i].levels = [:]
                read[i].steps = [:]
                for control in Control.allCases {
                    // A monitor that doesn't answer for its backlight doesn't for
                    // the rest either, and each unanswered read costs 0.3 s.
                    if control.vcp != nil, control != .backlight, read[i].levels[.backlight] == nil { continue }
                    if read[i].builtin, control.vcp != nil { continue }
                    guard let value = backend.read(read[i], control) else { continue }
                    read[i].levels[control] = value.level
                    if let steps = value.steps { read[i].steps[control] = steps }
                }
            }
            DispatchQueue.main.async {
                guard let self, this == self.scan else { return }
                self.merge(read)
                debug("screens: " + self.screens.map { s in
                    "\(s.key) \(s.name) [" + Control.allCases.compactMap { c in
                        s.levels[c].map { "\(c.rawValue) \(percent($0))" }
                    }.joined(separator: ", ") + "]"
                }.joined(separator: "; "))
                self.applyFollow()
            }
            let televisions = backend.televisions()
            DispatchQueue.main.async {
                guard let self, this == self.scan else { return }
                for i in self.screens.indices {
                    let model = String(format: "%x-%x", self.screens[i].vendor, self.screens[i].model)
                    let tv = self.screens[i].builtin ? false : televisions[model]
                    if self.screens[i].television != tv { self.screens[i].television = tv }
                }
            }
        }
    }

    /// Takes over what a scan read, except a level the user set a moment ago.
    private func merge(_ read: [Screen]) {
        var next = read
        let now = Date()
        for i in next.indices {
            guard let old = screens.first(where: { $0.key == next[i].key }) else { continue }
            next[i].television = old.television
            for (control, level) in old.levels {
                if let until = held[Matching.slot(old.key, control)], until > now, next[i].levels[control] != nil {
                    next[i].levels[control] = level
                }
            }
        }
        if next != screens { screens = next }
    }

    // MARK: Setting a level

    /// Sets a control and shows it at once; the write itself follows in the background.
    func set(_ key: String, _ control: Control, _ level: Double, byUser: Bool = true) {
        guard let i = screens.firstIndex(where: { $0.key == key }), screens[i].levels[control] != nil else { return }
        let level = min(1, max(0, level))
        let slot = Matching.slot(key, control)
        screens[i].levels[control] = level
        held[slot] = Date().addingTimeInterval(holdAfterSet)
        let screen = screens[i]
        pending.update { $0[slot] = level }
        let backend = self.backend
        io.async { [pending, weak self] in
            // Whatever was asked last for this control; an earlier block may
            // already have sent it.
            guard let latest = pending.update({ $0.removeValue(forKey: slot) }) else { return }
            let ok = backend.write(screen, control, latest)
            // A screen that ignored the write keeps its level; show that one.
            let actual = ok ? nil : backend.read(screen, control)?.level
            debug("set \(key) \(control.rawValue) \(percent(latest))"
                + (ok ? "" : " (refused, stays at \(actual.map(percent) ?? "?"))"))
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    if self.refused.contains(slot) { self.refused.remove(slot) }
                } else {
                    self.refused.insert(slot)
                    self.held[slot] = nil
                    if let actual, let i = self.screens.firstIndex(where: { $0.key == key }),
                       self.screens[i].levels[control] != nil {
                        self.screens[i].levels[control] = actual
                    }
                }
            }
        }
        if byUser, screen.builtin, control == .system { applyFollow() }
    }

    /// Sets every following screen to its matching level for the leader's
    /// current one. A screen without a match point for its control is left alone.
    func applyFollow() {
        guard follows, let leader, let at = leader.levels[.system] else { return }
        for screen in followers {
            guard let control = screen.primary, let now = screen.levels[control],
                  let target = Matching.level(slot: Matching.slot(screen.key, control), leader: at,
                                              points: state.points) else { continue }
            // A monitor counts in steps: no write for a change it can't show.
            let steps = Double(screen.steps[control] ?? 1000)
            guard (target * steps).rounded() != (now * steps).rounded() else { continue }
            debug("follow: \(screen.key) \(control.rawValue) -> \(percent(target)) (built-in at \(percent(at)))")
            set(screen.key, control, target, byUser: false)
        }
    }

    private func tick() {
        readInbox()
        // macOS's own level moves without the app: brightness keys, Control
        // Centre, automatic brightness. Reading it is one cheap call per screen.
        var leaderMoved = false
        let now = Date()
        for i in screens.indices where screens[i].levels[.system] != nil {
            let slot = Matching.slot(screens[i].key, .system)
            if let until = held[slot], until > now { continue }
            guard let level = backend.read(screens[i], .system)?.level,
                  let known = screens[i].levels[.system], abs(level - known) > 0.002 else { continue }
            screens[i].levels[.system] = level
            if screens[i].builtin { leaderMoved = true }
        }
        if leaderMoved { applyFollow() }
        if state.checksUpdates, updateRetryAt.map({ now >= $0 }) ?? true,
           state.lastUpdateCheck.map({ now.timeIntervalSince($0) >= updateCheckEvery }) ?? true {
            checkForUpdates()
        }
    }

    // MARK: Updates

    /// A newer release than this build, from the last update check.
    var availableUpdate: Release? {
        guard let v = state.latestVersion, Updates.isNewer(v, than: Updates.currentVersion),
              let page = state.latestPage.flatMap(URL.init(string:)) else { return nil }
        return Release(version: v, page: page)
    }

    /// Daily, and from Settings → Check now; a check that failed (offline at
    /// login, say) is tried again after `updateRetryEvery`. A newer version
    /// shows in the panel and in Settings; nothing is downloaded.
    func checkForUpdates() {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateStatus = "Checking…"
        Updates.fetchLatest { [weak self] result in
            guard let self else { return }
            self.checkingUpdates = false
            switch result {
            case .failure(let e):
                debug("update check failed: \(e.localizedDescription)")
                self.updateStatus = "Check failed: \(e.localizedDescription)"
                self.updateRetryAt = Date().addingTimeInterval(updateRetryEvery)
            case .success(let r):
                debug("update check: latest \(r.version), running \(Updates.currentVersion)")
                self.updateRetryAt = nil
                self.state.lastUpdateCheck = Date()
                self.state.latestVersion = r.version
                self.state.latestPage = r.page.absoluteString
                self.updateStatus = self.availableUpdate.map { "MonitorBar \($0.version) is available" }
                    ?? "Up to date (\(Updates.currentVersion))"
            }
        }
    }

    // MARK: Match points

    /// The levels as they are now, saved as looking the same.
    func savePoint() {
        guard let leader, let at = leader.levels[.system] else { return }
        var levels: [String: Double] = [:]
        for screen in followers {
            guard let control = screen.primary, let level = screen.levels[control] else { continue }
            levels[Matching.slot(screen.key, control)] = level
        }
        guard !levels.isEmpty else { return }
        debug("point saved: built-in \(percent(at)) = " + levels.sorted { $0.key < $1.key }
            .map { "\($0.key) \(percent($0.value))" }.joined(separator: ", "))
        state.points = Matching.adding(MatchPoint(leader: at, levels: levels), to: state.points)
    }

    func removePoint(_ id: UUID) {
        state.points.removeAll { $0.id == id }
    }

    /// Sets every screen to a saved point, to look at it again.
    func applyPoint(_ point: MatchPoint) {
        if let leader { set(leader.key, .system, point.leader, byUser: false) }
        for screen in followers {
            guard let control = screen.primary,
                  let level = point.levels[Matching.slot(screen.key, control)] else { continue }
            set(screen.key, control, level, byUser: false)
        }
    }

    /// What a point says about a screen, for the list in Settings.
    func describe(_ point: MatchPoint) -> String {
        point.levels.sorted { $0.key < $1.key }.map { slot, level in
            let key = slot.split(separator: ":").first.map(String.init) ?? slot
            let name = screens.first { $0.key == key }?.name ?? key
            let viaBacklight = slot.hasSuffix(":\(Control.backlight.rawValue)")
            return "\(name) \(percent(level))\(viaBacklight ? " backlight" : "")"
        }.joined(separator: " · ")
    }

    // MARK: Colour and role

    /// Full red, green and blue gain: the monitor's own white, no tint.
    func resetGains(_ key: String) {
        for control in Control.gains { set(key, control, 1) }
    }

    /// television: true or false writes the override, nil removes it.
    /// As the switch in System Settings → Displays. The screen then changes the
    /// control its brightness goes through, so it is read again.
    func setHDR(_ key: String, _ on: Bool) {
        guard let i = screens.firstIndex(where: { $0.key == key }), screens[i].hdrSwitch else { return }
        let took = backend.setHDR(screens[i], on)
        debug("hdr \(key) \(on ? "on" : "off"): \(took ? "switched" : "refused")")
        if took {
            hdrRefused.remove(key)
            screens[i].hdr = on
        } else {
            hdrRefused.insert(key)
        }
        discoverSoon()
    }

    func setRole(_ key: String, television: Bool?) {
        guard let screen = screens.first(where: { $0.key == key }) else { return }
        roleNote = "Waiting for an administrator…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failure = Role.set(vendor: screen.vendor, model: screen.model, television: television)
            DispatchQueue.main.async {
                debug("role \(key) \(television.map { $0 ? "television" : "monitor" } ?? "automatic"): \(failure ?? "written")")
                self?.roleNote = failure.map { "Not changed: \($0)" }
                    ?? "Saved. macOS picks it up when the screen reconnects (unplug it or restart)."
                self?.discover()
            }
        }
    }

    // MARK: Launch at login

    /// The system owns this state; the toggle snaps back to what is registered,
    /// and Settings says why when macOS refused.
    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLoginNote = nil
        } catch {
            launchAtLoginNote = "Launch at login: \(error.localizedDescription)"
        }
        if SMAppService.mainApp.status == .requiresApproval {
            launchAtLoginNote = "Allow MonitorBar under Login Items in System Settings"
            SMAppService.openSystemSettingsLoginItems()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Test hook

    /// tests/e2e.sh drives the app through MONITORBAR_TEST_INBOX: a file of
    /// actions, read and removed on every poll.
    private func readInbox() {
        guard let path = appEnv["MONITORBAR_TEST_INBOX"],
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(atPath: path)
        for line in text.split(separator: "\n") {
            debug("inbox: \(line)")
            let words = line.split(separator: " ").map(String.init)
            switch words.first {
            case "set" where words.count == 4:
                if let control = Control(rawValue: words[2]), let pct = Double(words[3]) {
                    set(words[1], control, pct / 100)
                }
            case "save": savePoint()
            case "follow" where words.count == 2: state.follow = words[1] == "on"
            case "apply" where words.count == 2:
                if let i = Int(words[1]), state.points.indices.contains(i) { applyPoint(state.points[i]) }
            case "delete" where words.count == 2:
                if let i = Int(words[1]), state.points.indices.contains(i) { removePoint(state.points[i].id) }
            case "reset-gains" where words.count == 2: resetGains(words[1])
            case "role" where words.count == 3:
                setRole(words[1], television: words[2] == "tv" ? true : words[2] == "monitor" ? false : nil)
            case "hdr" where words.count == 3: setHDR(words[1], words[2] == "on")
            case "white" where words.count == 2: whiteScreens = words[1] == "on"
            case "rescan": discover()
            case "check-updates": checkForUpdates()
            case "open-update": availableUpdate.map { Updates.open($0.page) }
            case "settings": SettingsWindow.shared.show()
            default: break
            }
        }
    }
}

// MARK: - White screens

/// Every screen covered in plain white, to compare their brightness and tint
/// without changing the wallpaper. A click on any of them ends it.
final class WhiteScreens {
    static let shared = WhiteScreens()
    private var windows: [NSWindow] = []

    private final class Sheet: NSView {
        override func mouseDown(with event: NSEvent) { Monitor.shared.whiteScreens = false }
    }

    func show() {
        hide()
        for screen in NSScreen.screens {
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered,
                                  defer: false)
            window.isReleasedWhenClosed = false
            window.backgroundColor = .white
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.contentView = Sheet()
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            windows.append(window)
        }
        debug("white screens: \(windows.count) shown")
    }

    func hide() {
        guard !windows.isEmpty else { return }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        debug("white screens: hidden")
    }
}

// MARK: - CLI

/// `MonitorBar --status`: what the app sees, read once. Exit 1 with no screen.
private func printStatus() -> Int32 {
    let backend = makeBackend()
    var screens = backend.discover()
    let televisions = backend.televisions()
    for i in screens.indices {
        for control in Control.allCases where !(screens[i].builtin && control.vcp != nil) {
            if control.vcp != nil, control != .backlight, screens[i].levels[.backlight] == nil { continue }
            if let value = backend.read(screens[i], control) { screens[i].levels[control] = value.level }
        }
        if !screens[i].builtin {
            screens[i].television = televisions[String(format: "%x-%x", screens[i].vendor, screens[i].model)]
        }
    }
    print("MonitorBar \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
    for s in screens {
        print("\n\(s.name)\(s.builtin ? " (built-in, the others follow it)" : "")")
        print("  id          \(s.key)")
        if !s.summary.isEmpty { print("  connection  \(s.summary)") }
        if s.hdrSwitch || s.peakNits != nil {
            var parts: [String] = []
            if s.hdrSwitch { parts.append(s.hdr ? "on" : "off") }
            if let peak = s.peakNits {
                parts.append("the monitor reports a peak of \(Int(peak.rounded())) nits"
                    + (peak < HDRMode.littleToGainBelow ? " (little to gain)" : ""))
            }
            print("  HDR         \(parts.joined(separator: ", "))")
        }
        if !s.builtin {
            let role = s.television.map { $0 ? "television" : "computer monitor" } ?? "unknown"
            let override = s.roleOverride.map { " (override file: \($0 ? "television" : "computer monitor"))" } ?? ""
            print("  macOS role  \(role)\(override)")
        }
        if s.levels.isEmpty { print("  no control answers") }
        for control in Control.allCases {
            guard let level = s.levels[control] else { continue }
            let mark = control == s.primary ? "  ← brightness" : ""
            print("  \(control.label.padding(toLength: 20, withPad: " ", startingAt: 0)) \(percent(level))\(mark)")
        }
    }
    let state = State.load()
    print("\nFollowing the built-in display: \((overrides.follow ?? state.follow) ? "on" : "off")")
    print("Match points: \(state.points.count)")
    for p in state.points {
        let rest = p.levels.sorted { $0.key < $1.key }.map { "\($0.key) \(percent($0.value))" }
        print("  built-in \(percent(p.leader)) = \(rest.joined(separator: ", "))")
    }
    return screens.isEmpty ? 1 : 0
}

// MARK: - App

/// One screen in the panel: its name, what macOS makes of it, and its brightness.
private struct ScreenRow: View {
    @ObservedObject var monitor: Monitor
    let screen: Screen

    /// Typed and outside the view builder: Swift 6.1 is slow on it inline.
    private func binding(_ control: Control) -> Binding<Double> {
        Binding<Double>(
            get: { () -> Double in
                let current = monitor.screens.first { $0.key == screen.key }
                return current?.levels[control] ?? 0
            },
            set: { (level: Double) in monitor.set(screen.key, control, level) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(screen.name).fontWeight(.medium)
                Spacer()
                if let control = screen.primary, let level = screen.levels[control] {
                    Text(percent(level)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if !screen.summary.isEmpty {
                Text(screen.summary).font(.caption).foregroundStyle(.secondary)
            }
            if let control = screen.primary {
                Slider(value: binding(control), in: 0...1)
                .controlSize(.small)
            } else {
                Text("Its brightness can't be set from here")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct Panel: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if monitor.screens.isEmpty { Text("No screen found").foregroundStyle(.secondary) }
            ForEach(monitor.screens) { ScreenRow(monitor: monitor, screen: $0) }
            Divider()
            Toggle("Follow the built-in display", isOn: Binding(
                get: { monitor.follows },
                set: { monitor.state.follow = $0 }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(overrides.follow != nil || monitor.leader == nil)
            if monitor.leader == nil {
                Text("No built-in display to follow").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save as match point") { monitor.savePoint() }
                    .disabled(monitor.leader == nil || monitor.followers.isEmpty)
                Spacer()
                Text("\(monitor.state.points.count) saved").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("White screens, to compare", isOn: $monitor.whiteScreens)
                .toggleStyle(.switch)
                .controlSize(.small)
            Divider()
            if let u = monitor.availableUpdate {
                Button("MonitorBar \(u.version) is available…") { Updates.open(u.page) }
                    .buttonStyle(.link)
            }
            HStack {
                Button("Settings…") { SettingsWindow.shared.show() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(12)
        .frame(width: 300)
        // The monitors' own buttons change levels behind the app's back.
        .onAppear { monitor.discover() }
    }
}

@main
struct MonitorBarApp: App {
    @StateObject private var monitor = Monitor.shared

    init() {
        do {
            launchArguments = try Arguments.parse(CommandLine.arguments)
        } catch let e as Arguments.Invalid {
            FileHandle.standardError.write("MonitorBar: \(e.message)\n\n\(Arguments.usage)\n".data(using: .utf8)!)
            exit(2)
        } catch {
            exit(2)
        }
        switch launchArguments.command {
        case .help:
            print(Arguments.usage)
            exit(0)
        case .version:
            print(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
            exit(0)
        case .status:
            exit(printStatus())
        case .run:
            Monitor.shared.start()
        }
    }

    var body: some Scene {
        // A window rather than a menu: a menu can't hold sliders.
        MenuBarExtra {
            Panel(monitor: monitor)
        } label: {
            Image(systemName: monitor.follows ? "sun.max.fill" : "sun.max")
        }
        .menuBarExtraStyle(.window)
    }
}
