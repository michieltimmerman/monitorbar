// The screens and what can be set on them. Two routes exist and a screen may
// have either or both:
//
//   system     macOS's own brightness (the private DisplayServices framework):
//              the built-in display always, and an external one while macOS
//              offers a brightness slider for it, which it does in HDR mode.
//   backlight  and the colour controls: the monitor's own settings over DDC/CI
//              (DDC.swift). A monitor in HDR mode may stop answering these.
//
// Every level is a fraction from 0 to 1, whatever the control counts in.
import AppKit
import CoreGraphics
import Foundation

enum Control: String, Codable, CaseIterable {
    case system, backlight, contrast, red, green, blue

    /// The DDC/CI code of a monitor control; nil for macOS's own brightness.
    var vcp: UInt8? {
        switch self {
        case .system: return nil
        case .backlight: return 0x10
        case .contrast: return 0x12
        case .red: return 0x16
        case .green: return 0x18
        case .blue: return 0x1A
        }
    }

    var label: String {
        switch self {
        case .system: return "Brightness (macOS)"
        case .backlight: return "Backlight (monitor)"
        case .contrast: return "Contrast"
        case .red: return "Red gain"
        case .green: return "Green gain"
        case .blue: return "Blue gain"
        }
    }

    static let gains: [Control] = [.red, .green, .blue]
}

struct Screen: Identifiable, Equatable {
    /// Vendor, model and serial in hex, as in "10ac-4288-0": stable across
    /// reconnects, which the display id macOS hands out is not.
    let key: String
    var id: String { key }
    var name: String
    var builtin = false
    var displayID: CGDirectDisplayID = 0
    var vendor = 0
    var model = 0
    /// "HDMI" or "DisplayPort"; nil for the built-in display.
    var transport: String?
    /// macOS is sending this screen HDR.
    var hdr = false
    /// macOS can switch HDR on and off for this screen (HDR.swift).
    var hdrSwitch = false
    /// The brightest the monitor says it can show, in nits.
    var peakNits: Double?
    /// macOS treats it as a television (and leaves it out of Night Shift and
    /// True Tone); nil until that is known.
    var television: Bool?
    /// What the override file says the screen is (Role.swift); nil without one.
    var roleOverride: Bool?
    /// The controls that answer, with their level.
    var levels: [Control: Double] = [:]
    /// How many steps a monitor control has (100 as a rule); a level is rounded to one.
    var steps: [Control: Int] = [:]

    /// The control "brightness" means for this screen: macOS's own where it
    /// exists (it works in HDR and follows the brightness keys), else the backlight.
    var primary: Control? {
        if levels[.system] != nil { return .system }
        if levels[.backlight] != nil { return .backlight }
        return nil
    }

    var summary: String {
        var parts: [String] = []
        if let transport { parts.append(transport) }
        if hdr, !builtin { parts.append("HDR") }
        if television == true { parts.append("seen as a television") }
        return parts.joined(separator: " · ")
    }
}

func percent(_ level: Double) -> String { "\(Int((level * 100).rounded()))%" }

protocol DisplayBackend: AnyObject {
    /// The screens, without levels. Main thread.
    func discover() -> [Screen]
    /// nil when the control doesn't exist or doesn't answer. A monitor control
    /// takes 70 ms and up: never on the main thread.
    func read(_ screen: Screen, _ control: Control) -> (level: Double, steps: Int?)?
    @discardableResult
    func write(_ screen: Screen, _ control: Control, _ level: Double) -> Bool
    /// Which screens macOS treats as a television, by vendor and model ("10ac-4288").
    /// Slow (system_profiler): never on the main thread.
    func televisions() -> [String: Bool]
    /// Switches HDR for a screen with `hdrSwitch`; false when macOS didn't
    /// take it. Main thread.
    func setHDR(_ screen: Screen, _ on: Bool) -> Bool
}

func makeBackend() -> DisplayBackend {
    if let path = appEnv["MONITORBAR_FAKE_DISPLAYS"] { return FakeDisplays(path: path) }
    return RealDisplays()
}

// MARK: The real screens

private enum DisplayServices {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias Can = @convention(c) (CGDirectDisplayID) -> Bool

    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let get = dlsym(handle, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
    private static let set = dlsym(handle, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: Set.self) }
    private static let can = dlsym(handle, "DisplayServicesCanChangeBrightness").map { unsafeBitCast($0, to: Can.self) }

    static func brightness(_ id: CGDirectDisplayID) -> Double? {
        guard let get, let can, can(id) else { return nil }
        var value: Float = 0
        guard get(id, &value) == 0, value.isFinite else { return nil }
        return Double(min(1, max(0, value)))
    }

    static func setBrightness(_ id: CGDirectDisplayID, _ level: Double) -> Bool {
        guard let set, let can, can(id) else { return false }
        return set(id, Float(min(1, max(0, level)))) == 0
    }
}

final class RealDisplays: DisplayBackend {
    private let services = Locked<[String: CFTypeRef]>([:])

    init() {
        // macOS's display objects describe the screens as they were.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in HDRMode.forget() }
    }

    func setHDR(_ screen: Screen, _ on: Bool) -> Bool { HDRMode.set(screen.displayID, on) }

    func discover() -> [Screen] {
        let ports = DDC.ports()
        let hdr = HDRMode.states()
        var taken = Set<Int>()
        var seen: [String: Int] = [:]
        var found: [String: CFTypeRef] = [:]
        var screens: [Screen] = []
        for ns in NSScreen.screens {
            guard let number = ns.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { continue }
            let id = number.uint32Value
            let vendor = Int(CGDisplayVendorNumber(id)), model = Int(CGDisplayModelNumber(id))
            let serial = Int(CGDisplaySerialNumber(id))
            var key = String(format: "%x-%x-%x", vendor, model, serial)
            // Two monitors of one model that report no serial: told apart by order.
            seen[key, default: 0] += 1
            if let n = seen[key], n > 1 { key += "#\(n)" }
            var screen = Screen(key: key, name: ns.localizedName)
            screen.displayID = id
            screen.vendor = vendor
            screen.model = model
            screen.builtin = CGDisplayIsBuiltin(id) != 0
            // What macOS says it sends where it can be switched; else what the
            // screen can show (the built-in display has no HDR mode to switch).
            screen.hdrSwitch = hdr[id] != nil
            screen.hdr = hdr[id] ?? (ns.maximumPotentialExtendedDynamicRangeColorComponentValue > 1)
            if !screen.builtin {
                let free = ports.indices.filter { !taken.contains($0) && ports[$0].vendor == vendor && ports[$0].model == model }
                if let i = free.first(where: { ports[$0].serial == serial }) ?? free.first {
                    taken.insert(i)
                    screen.transport = ports[i].transport
                    screen.peakNits = ports[i].peakNits
                    found[key] = ports[i].service
                }
            }
            screen.roleOverride = Role.override(vendor: vendor, model: model)
            screens.append(screen)
        }
        services.value = found
        return screens.sorted { $0.builtin && !$1.builtin }
    }

    func read(_ screen: Screen, _ control: Control) -> (level: Double, steps: Int?)? {
        guard let code = control.vcp else {
            return DisplayServices.brightness(screen.displayID).map { ($0, nil) }
        }
        guard let service = services.value[screen.key], let v = DDC.read(service, code) else { return nil }
        return (min(1, Double(v.current) / Double(v.max)), v.max)
    }

    func write(_ screen: Screen, _ control: Control, _ level: Double) -> Bool {
        guard let code = control.vcp else {
            return DisplayServices.setBrightness(screen.displayID, level)
        }
        guard let service = services.value[screen.key] else { return false }
        let steps = screen.steps[control] ?? 100
        let wanted = Int((level * Double(steps)).rounded())
        guard DDC.write(service, code, wanted) else { return false }
        // A monitor acknowledges nothing, and some ignore a control in certain
        // modes (a Dell U2520D its backlight while in HDR): only reading the
        // value back says whether it took. A slow monitor gets a second look.
        for _ in 0..<2 {
            if DDC.read(service, code)?.current == wanted { return true }
            usleep(150_000)
        }
        return false
    }

    func televisions() -> [String: Bool] {
        let ran = runTool("/usr/sbin/system_profiler", ["SPDisplaysDataType", "-json"], timeout: 30)
        guard ran.ok, let data = ran.output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cards = root["SPDisplaysDataType"] as? [[String: Any]] else { return [:] }
        var result: [String: Bool] = [:]
        for card in cards {
            for display in card["spdisplays_ndrvs"] as? [[String: Any]] ?? [] {
                guard let vendor = display["_spdisplays_display-vendor-id"] as? String,
                      let model = display["_spdisplays_display-product-id"] as? String else { continue }
                result["\(vendor)-\(model)"] = display["spdisplays_television"] as? String == "spdisplays_yes"
            }
        }
        return result
    }
}

// MARK: Screens from a file (tests, demo)

/// MONITORBAR_FAKE_DISPLAYS names a JSON file that stands in for the hardware:
/// levels are read from it on every poll and written back to it, so a test can
/// turn a brightness key by editing the file and see what the app set by reading it.
final class FakeDisplays: DisplayBackend {
    struct File: Codable {
        struct Item: Codable {
            var key: String
            var name: String
            var builtin: Bool?
            var vendor: Int?
            var model: Int?
            var transport: String?
            var hdr: Bool?
            /// macOS can switch HDR for it.
            var hdrSwitch: Bool?
            var peakNits: Double?
            var television: Bool?
            var levels: [String: Double]
            /// Controls that answer but ignore being set, as a monitor in HDR
            /// does with its backlight.
            var locked: [String]?
        }
        var screens: [Item]
    }

    private let path: String
    private let lock = NSLock()

    init(path: String) { self.path = path }

    private func load() -> File? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(File.self, from: data)
    }

    func discover() -> [Screen] {
        lock.lock()
        defer { lock.unlock() }
        return (load()?.screens ?? []).map { item in
            var screen = Screen(key: item.key, name: item.name)
            screen.builtin = item.builtin ?? false
            screen.vendor = item.vendor ?? 0
            screen.model = item.model ?? 0
            screen.transport = item.transport
            screen.hdr = item.hdr ?? false
            screen.hdrSwitch = item.hdrSwitch ?? false
            screen.peakNits = item.peakNits
            screen.roleOverride = Role.override(vendor: screen.vendor, model: screen.model)
            return screen
        }
    }

    func read(_ screen: Screen, _ control: Control) -> (level: Double, steps: Int?)? {
        lock.lock()
        defer { lock.unlock() }
        guard let item = load()?.screens.first(where: { $0.key == screen.key }),
              let level = item.levels[control.rawValue] else { return nil }
        return (level, control == .system ? nil : 100)
    }

    func write(_ screen: Screen, _ control: Control, _ level: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var file = load(), let i = file.screens.firstIndex(where: { $0.key == screen.key }),
              file.screens[i].levels[control.rawValue] != nil,
              !(file.screens[i].locked ?? []).contains(control.rawValue) else { return false }
        file.screens[i].levels[control.rawValue] = control == .system ? level : (level * 100).rounded() / 100
        return save(file)
    }

    private func save(_ file: File) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(file) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    func setHDR(_ screen: Screen, _ on: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var file = load(), let i = file.screens.firstIndex(where: { $0.key == screen.key }),
              file.screens[i].hdrSwitch == true else { return false }
        file.screens[i].hdr = on
        return save(file)
    }

    func televisions() -> [String: Bool] {
        lock.lock()
        defer { lock.unlock() }
        var result: [String: Bool] = [:]
        for item in load()?.screens ?? [] {
            // The override file wins, as it does in macOS once the screen reconnects.
            let overridden = Role.override(vendor: item.vendor ?? 0, model: item.model ?? 0)
            result[String(format: "%x-%x", item.vendor ?? 0, item.model ?? 0)] = overridden ?? item.television ?? false
        }
        return result
    }
}
