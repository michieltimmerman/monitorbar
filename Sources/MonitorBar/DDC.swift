// DDC/CI: the monitor's own controls (backlight, contrast, colour gains), spoken
// over the display cable. On Apple silicon the only way in is IOKit's
// IOAVService, which is public by symbol but has no header; the three functions
// are looked up at runtime, so a macOS that drops them costs the DDC controls and
// nothing else.
//
// A monitor in HDR mode may stop answering altogether (a Dell G3223Q does); the
// caller then falls back to macOS's own brightness (Displays.swift).
import Foundation
import IOKit

enum DDC {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2C = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static let create = dlsym(iokit, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: Create.self) }
    private static let writeI2C = dlsym(iokit, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: I2C.self) }
    private static let readI2C = dlsym(iokit, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: I2C.self) }

    /// An external screen as the display driver lists it, with the service DDC goes through.
    struct Port {
        var name = ""
        var vendor = 0
        var model = 0
        var serial = 0
        /// "HDMI" or "DisplayPort": what the cable carries at the monitor's end.
        var transport: String?
        /// The brightest the monitor says it can show, in nits; nil when it
        /// reports none.
        var peakNits: Double?
        var service: CFTypeRef?
    }

    /// The registry lists each external framebuffer (AppleCLCD2) before the AV
    /// service that belongs to it, so the two are paired in traversal order.
    static func ports() -> [Port] {
        guard let create else { return [] }
        var iterator = io_iterator_t()
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                       IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [Port] = []
        var pending: Port?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            switch name(entry) {
            case "AppleCLCD2", "IOMobileFramebufferShim":
                pending = nil
                guard let attributes = property(entry, "DisplayAttributes") as? [String: Any],
                      let product = attributes["ProductAttributes"] as? [String: Any] else { continue }
                var port = Port()
                port.name = product["ProductName"] as? String ?? ""
                port.vendor = product["LegacyManufacturerID"] as? Int ?? 0
                port.model = product["ProductID"] as? Int ?? 0
                port.serial = product["SerialNumber"] as? Int ?? 0
                // 16.16 fixed point, from the monitor's HDR metadata.
                if let luminance = attributes["Luminance"] as? [String: Any],
                   let peak = luminance["Max"] as? Int, peak > 0 {
                    port.peakNits = Double(peak) / 65536
                }
                if let transport = property(entry, "Transport") as? [String: Any],
                   let end = transport["Downstream"] as? String {
                    port.transport = end == "DP" ? "DisplayPort" : end
                }
                pending = port
            case "DCPAVServiceProxy":
                guard property(entry, "Location") as? String == "External", var port = pending else { continue }
                port.service = create(kCFAllocatorDefault, entry)?.takeRetainedValue()
                found.append(port)
                pending = nil
            default:
                break
            }
        }
        return found
    }

    /// The current and the maximum value of a VCP code; nil when the monitor
    /// doesn't answer or doesn't know the code. About 70 ms when it answers,
    /// 0.3 s when it doesn't.
    static func read(_ service: CFTypeRef, _ code: UInt8) -> (current: Int, max: Int)? {
        guard let writeI2C, let readI2C else { return nil }
        var packet: [UInt8] = [0x82, 0x01, code, 0]
        packet[3] = 0x6E ^ packet[0] ^ packet[1] ^ packet[2]
        for _ in 0..<4 {
            usleep(10_000)
            guard writeI2C(service, 0x37, 0x51, &packet, UInt32(packet.count)) == KERN_SUCCESS else {
                usleep(20_000)
                continue
            }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 11)
            if readI2C(service, 0x37, 0, &reply, UInt32(reply.count)) == KERN_SUCCESS,
               reply[0..<10].reduce(0x50, ^) == reply[10], reply[2] == 0x02, reply[4] == code {
                // reply[3] is the result code: 1 says the monitor doesn't have this control.
                guard reply[3] == 0 else { return nil }
                let max = Int(reply[6]) << 8 | Int(reply[7])
                return max > 0 ? (Int(reply[8]) << 8 | Int(reply[9]), max) : nil
            }
            usleep(20_000)
        }
        return nil
    }

    /// Monitors drop a write now and then without saying so; sending it twice is
    /// what MonitorControl and m1ddc settled on.
    @discardableResult
    static func write(_ service: CFTypeRef, _ code: UInt8, _ value: Int) -> Bool {
        guard let writeI2C else { return false }
        var packet: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF), 0]
        packet[5] = packet[0..<5].reduce(0x6E ^ 0x51, ^)
        var sent = false
        for _ in 0..<2 {
            usleep(10_000)
            if writeI2C(service, 0x37, 0x51, &packet, UInt32(packet.count)) == KERN_SUCCESS { sent = true }
        }
        return sent
    }

    private static func name(_ entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        IORegistryEntryGetName(entry, &buffer)
        return String(cString: buffer)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
