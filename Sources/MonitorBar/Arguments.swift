// Command-line arguments. A setting given here holds for one run —
// `open -a MonitorBar --args --follow on`, or the binary itself — and wins over
// the Settings window. Arguments are never saved: for a lasting change, use
// Settings.
import Foundation

/// Settings given on the command line; nil means "not given".
struct Overrides {
    var follow: Bool?
    var checkUpdates: Bool?
}

struct Arguments {
    enum Command: Equatable {
        case run, help, version, status
    }

    var command = Command.run
    var overrides = Overrides()

    struct Invalid: Error { let message: String }

    static let options: [(flag: String, value: String, help: String)] = [
        ("--follow", "on|off", "let the other screens follow the built-in display"),
        ("--check-updates", "on|off", "look for a newer MonitorBar once a day"),
    ]

    static let usage: String = {
        let width = options.map { $0.flag.count + $0.value.count + 1 }.max() ?? 0
        let lines = options.map { o -> String in
            let left = "\(o.flag) \(o.value)"
            return "  \(left)\(String(repeating: " ", count: width - left.count + 2))\(o.help)"
        }
        return """
        Usage: MonitorBar [options]
               MonitorBar --status | --version | --help

        Settings for this run (they win over the Settings window and are not saved):
        \(lines.joined(separator: "\n"))

        Commands:
          --status   the screens MonitorBar sees, what it can set on each and the
                     saved match points (exit 1 when it sees no screen)
          --version  print the version
          --help     this text
        """
    }()

    /// Parses `CommandLine.arguments` (the executable path first). Cocoa's own
    /// `-Key value` pairs are skipped.
    static func parse(_ argv: [String]) throws -> Arguments {
        var a = Arguments()
        var rest = Array(argv.dropFirst())
        while !rest.isEmpty {
            var arg = rest.removeFirst()
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg != "-h" {
                if let next = rest.first, !next.hasPrefix("-") { rest.removeFirst() }
                continue
            }
            var inline: String?
            if let eq = arg.firstIndex(of: "=") {
                inline = String(arg[arg.index(after: eq)...])
                arg = String(arg[..<eq])
            }
            func value() throws -> String {
                if let inline { return inline }
                guard let v = rest.first, !v.hasPrefix("--") else {
                    throw Invalid(message: "\(arg) needs a value")
                }
                rest.removeFirst()
                return v
            }
            switch arg {
            case "--help", "-h": a.command = .help
            case "--version": a.command = .version
            case "--status": a.command = .status
            case "--follow": a.overrides.follow = try bool(value(), arg)
            case "--check-updates": a.overrides.checkUpdates = try bool(value(), arg)
            default: throw Invalid(message: "unknown option \(arg)")
            }
        }
        return a
    }

    private static func bool(_ v: String, _ flag: String) throws -> Bool {
        switch v.lowercased() {
        case "on", "true", "yes", "1": return true
        case "off", "false", "no", "0": return false
        default: throw Invalid(message: "\(flag) takes on or off, not \(v)")
        }
    }
}

/// This run's arguments; parsed first thing at launch.
var launchArguments = Arguments()
var overrides: Overrides { launchArguments.overrides }
