// swift-tools-version: 5.9
// The Swift target builds only the bare executable; packaging/build.sh wraps it
// into MonitorBar.app (Info.plist, icon, codesign).
import PackageDescription

let package = Package(
    name: "MonitorBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MonitorBar")
    ]
)
