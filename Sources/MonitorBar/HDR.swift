// Switching High Dynamic Range for one screen, as System Settings → Displays
// does. macOS has no public call for it; the private MonitorPanel framework,
// which that settings pane uses itself, has one object per display with
// `hasHDRModes`, `preferHDRModes` and `setPreferHDRModes:`. The framework is
// loaded and the methods are looked up at runtime: when a macOS update takes
// them away the switch disappears from Settings and nothing else changes.
//
// The built-in display has no HDR modes to switch (it shows HDR content
// without one), so it never gets the switch.
//
// What HDR is worth on a monitor can be read from the monitor: it reports its
// peak brightness to macOS (DDC.Port.peakNits). A monitor whose peak is hardly
// above its ordinary white has little to show for HDR, and pays for it: in
// HDR a monitor often locks its own picture settings.
import AppKit

enum HDRMode {
    private static let loaded =
        dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_NOW) != nil
    private static let keys = ["displays", "displayID", "hasHDRModes", "preferHDRModes"]
    /// Creating the manager takes 0.1 to 0.2 s, so one is kept until the
    /// screens change (`forget`).
    private static var manager: NSObject?

    /// Below this peak a monitor's HDR highlights are hardly brighter than its
    /// ordinary white (DisplayHDR 400 and its like).
    static let littleToGainBelow = 500.0

    static func forget() { manager = nil }

    /// macOS's display objects, by display id. Main thread.
    private static func displays() -> [CGDirectDisplayID: NSObject] {
        guard loaded else { return [:] }
        if manager == nil, let type = NSClassFromString("MPDisplayMgr") as? NSObject.Type {
            let made = type.init()
            if made.responds(to: NSSelectorFromString("displays")) { manager = made }
        }
        guard let list = manager?.value(forKey: "displays") as? [NSObject] else { return [:] }
        var result: [CGDirectDisplayID: NSObject] = [:]
        for display in list {
            guard keys.dropFirst().allSatisfy({ display.responds(to: NSSelectorFromString($0)) }),
                  let id = display.value(forKey: "displayID") as? NSNumber else { continue }
            result[id.uint32Value] = display
        }
        return result
    }

    /// The screens macOS can switch HDR for, and whether it is on. Main thread.
    static func states() -> [CGDirectDisplayID: Bool] {
        var result: [CGDirectDisplayID: Bool] = [:]
        for (id, display) in displays() where (display.value(forKey: "hasHDRModes") as? Bool) == true {
            result[id] = (display.value(forKey: "preferHDRModes") as? Bool) ?? false
        }
        return result
    }

    /// Switches it and says whether macOS took it. The screen goes dark for a
    /// moment, as it does from System Settings. Main thread.
    static func set(_ id: CGDirectDisplayID, _ on: Bool) -> Bool {
        guard let display = displays()[id], (display.value(forKey: "hasHDRModes") as? Bool) == true,
              display.responds(to: NSSelectorFromString("setPreferHDRModes:")) else { return false }
        display.setValue(NSNumber(value: on), forKey: "preferHDRModes")
        let took = (display.value(forKey: "preferHDRModes") as? Bool) == on
        // The display objects describe the modes as they were.
        forget()
        return took
    }
}
