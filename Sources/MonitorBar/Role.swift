// Whether macOS treats a screen as a television or a computer monitor. A
// monitor on HDMI is often taken for a television, and macOS leaves televisions
// out of Night Shift and True Tone.
//
// macOS reads display overrides from /Library/Displays/Contents/Resources/Overrides,
// one file per model (DisplayVendorID-10ac/DisplayProductID-4288, hex without
// leading zeros), and `DisplayIsTV` in such a file settles the role. Apple's own
// files under /System only ever set it to true; false was found to work on
// macOS 27.2 with a Dell G3223Q on HDMI (2026-12-15): Night Shift reached the
// screen once it reconnected, no restart needed.
//
// The folder belongs to root, so writing asks for an administrator through
// macOS's own password dialog (osascript). The app never sees the password.
import Foundation

enum Role {
    /// MONITORBAR_OVERRIDES_DIR points elsewhere (tests: a folder of their own).
    static var folder: String {
        appEnv["MONITORBAR_OVERRIDES_DIR"] ?? "/Library/Displays/Contents/Resources/Overrides"
    }

    static func file(vendor: Int, model: Int) -> String {
        String(format: "%@/DisplayVendorID-%x/DisplayProductID-%x", folder, vendor, model)
    }

    /// true: television, false: computer monitor, nil: no override, macOS decides.
    static func override(vendor: Int, model: Int) -> Bool? {
        guard vendor != 0, let data = FileManager.default.contents(atPath: file(vendor: vendor, model: model)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["DisplayIsTV"] as? Bool
    }

    /// Writes the override, or removes it with nil. Other keys in the file are
    /// kept; the file goes when nothing is left in it. Returns what went wrong.
    static func set(vendor: Int, model: Int, television: Bool?) -> String? {
        let path = file(vendor: vendor, model: model)
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let buddy = "/usr/libexec/PlistBuddy"
        var script = "set -e; f=\(quoted); "
        if let television {
            script += "mkdir -p \"$(dirname \"$f\")\"; "
            script += "\(buddy) -c 'Delete :DisplayIsTV' \"$f\" > /dev/null 2>&1 || true; "
            script += "\(buddy) -c 'Add :DisplayIsTV bool \(television)' \"$f\"; chmod 644 \"$f\""
        } else {
            script += "[ -f \"$f\" ] || exit 0; "
            script += "\(buddy) -c 'Delete :DisplayIsTV' \"$f\" > /dev/null 2>&1 || true; "
            script += "if [ \"$(\(buddy) -c Print \"$f\" | grep -c ' = ')\" = 0 ]; then rm -f \"$f\"; fi"
        }
        let ran: Ran
        if writable(path) {
            ran = runTool("/bin/sh", ["-c", script], timeout: 30)
        } else {
            // The script travels as an argument, never spliced into AppleScript.
            ran = runTool("/usr/bin/osascript", [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with administrator privileges",
                "-e", "end run", "--", script,
            ], timeout: 300)
        }
        if ran.ok { return nil }
        if ran.output.contains("-128") { return "Cancelled" }
        let reason = ran.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? "The override could not be written" : reason
    }

    /// Can this user write the file, or create it under the nearest folder that exists?
    private static func writable(_ path: String) -> Bool {
        let fm = FileManager.default
        var at = path
        while !fm.fileExists(atPath: at), at != "/" {
            at = (at as NSString).deletingLastPathComponent
        }
        return fm.isWritableFile(atPath: at)
    }
}
