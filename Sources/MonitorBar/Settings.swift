// The Settings window. A plain window rather than SwiftUI's Settings scene: a
// menu-bar-only app has no app menu to open that from, and since macOS 14 it can't
// be opened programmatically.
//
// Everything here is saved in the state file, except the screens' own levels,
// which live in the screens, and the role override, which is a file macOS reads
// (Role.swift).
import AppKit
import SwiftUI

final class SettingsWindow: ObservableObject {
    static let shared = SettingsWindow()
    @Published var tab = "general"
    private var window: NSWindow?

    func show(tab: String? = nil) {
        if let tab { self.tab = tab }
        if window == nil {
            let w = NSWindow(contentViewController:
                NSHostingController(rootView: SettingsView(monitor: .shared, window: self)))
            w.title = "MonitorBar Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        Monitor.shared.discover()
        debug("settings window: \(self.tab) tab, visible \(window?.isVisible ?? false)")
    }
}

struct SettingsView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var window: SettingsWindow

    var body: some View {
        TabView(selection: $window.tab) {
            GeneralSettings(monitor: monitor)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            ScreenSettings(monitor: monitor)
                .tabItem { Label("Screens", systemImage: "display.2") }
                .tag("screens")
        }
        // A grouped Form scrolls and has no ideal height of its own; without a
        // fixed size the window shrinks to the tab bar.
        .frame(width: 560, height: 640)
        .padding(.top, 8)
    }
}

/// The saved setting, or the command-line argument that overrides it for this
/// run (the control is then disabled).
private func effective<T>(_ override: T?, _ saved: Binding<T>) -> Binding<T> {
    guard let override else { return saved }
    return Binding(get: { override }, set: { _ in })
}

private struct ArgumentNote: View {
    let flag: String
    let active: Bool

    var body: some View {
        if active {
            Text("Set by \(flag) for this run.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct GeneralSettings: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Form {
            Section {
                Toggle("Let the other screens follow the built-in display",
                       isOn: effective(overrides.follow, $monitor.state.follow))
                    .disabled(overrides.follow != nil)
                ArgumentNote(flag: "--follow", active: overrides.follow != nil)
                Text("""
                When the built-in display gets brighter or dimmer (brightness keys, Control \
                Centre, automatic brightness), every other screen moves to the level that \
                matches it. A screen follows once it has at least one match point.
                """)
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Match points") {
                if monitor.state.points.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(monitor.state.points) { point in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Built-in \(percent(point.leader))")
                            Text(monitor.describe(point)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Show") { monitor.applyPoint(point) }
                        Button("Delete") { monitor.removePoint(point.id) }
                    }
                }
                Button("Save the current levels as a match point") { monitor.savePoint() }
                    .disabled(monitor.leader == nil || monitor.followers.isEmpty)
                Text("""
                Set every screen until they look equally bright, then save. Do it at a few \
                levels, for instance dim, normal and bright: between two points the screens \
                move in step, below the lowest they dim to zero together, and above the \
                highest they keep the last ratio. Saving again near an existing point \
                replaces it.
                """)
                .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { monitor.launchAtLogin },
                    set: { monitor.setLaunchAtLogin($0) }
                ))
                if let note = monitor.launchAtLoginNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Updates") {
                Toggle("Check for updates", isOn: effective(overrides.checkUpdates, $monitor.state.checkUpdates))
                    .disabled(overrides.checkUpdates != nil)
                ArgumentNote(flag: "--check-updates", active: overrides.checkUpdates != nil)
                LabeledContent("MonitorBar \(Updates.currentVersion)") {
                    HStack {
                        Text(monitor.updateStatus ?? monitor.availableUpdate.map { "\($0.version) is available" }
                             ?? monitor.state.lastUpdateCheck.map { "Checked \(clock($0))" } ?? "Not checked yet")
                            .foregroundStyle(.secondary)
                        if let u = monitor.availableUpdate {
                            Button("Release page") { Updates.open(u.page) }
                        }
                        Button("Check now") { monitor.checkForUpdates() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ScreenSettings: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Form {
            ForEach(monitor.screens) { screen in
                Section(screen.name) {
                    if !screen.summary.isEmpty {
                        LabeledContent("Connection", value: screen.summary)
                    }
                    if screen.levels.isEmpty {
                        Text("No control answers. A monitor in HDR mode may ignore its own controls.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Control.allCases, id: \.self) { control in
                        if screen.levels[control] != nil { level(screen, control) }
                    }
                    if Control.gains.contains(where: { screen.levels[$0] != nil }) {
                        Button("Reset the colour gains to full") { monitor.resetGains(screen.key) }
                    }
                    if !screen.builtin, screen.vendor != 0 { role(screen) }
                }
            }
            if let note = monitor.roleNote {
                Section { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private func level(_ screen: Screen, _ control: Control) -> some View {
        Group {
            LabeledContent(control.label) {
                HStack {
                    Slider(value: Binding(
                        get: { monitor.screens.first { $0.key == screen.key }?.levels[control] ?? 0 },
                        set: { monitor.set(screen.key, control, $0) }
                    ), in: 0...1)
                    .frame(width: 220)
                    Text(percent(screen.levels[control] ?? 0)).monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
            if monitor.refused.contains(Matching.slot(screen.key, control)) {
                Text("The screen ignored that. A monitor in HDR mode often locks this control.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// 0 automatic, 1 computer monitor, 2 television.
    private func role(_ screen: Screen) -> some View {
        Group {
            Picker("macOS treats it as", selection: Binding(
                get: { screen.roleOverride.map { $0 ? 2 : 1 } ?? 0 },
                set: { monitor.setRole(screen.key, television: $0 == 0 ? nil : $0 == 2) }
            )) {
                Text(screen.television.map { "Automatic (now: \($0 ? "television" : "computer monitor"))" }
                    ?? "Automatic").tag(0)
                Text("Computer monitor").tag(1)
                Text("Television").tag(2)
            }
            Text("""
            macOS leaves a television out of Night Shift and True Tone, and often takes a \
            monitor on HDMI for one. Changing this asks for an administrator and applies to \
            every screen of this model.
            """)
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}
