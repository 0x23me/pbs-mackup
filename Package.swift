// swift-tools-version: 6.0
import PackageDescription

// App uses Kit; the run tool uses Kit; nothing depends on App.
//   PBSMackupKit    configuration, Keychain, APFS snapshot, client invocation, run state
//   pbs-mackup-run  performs one backup run and exits; started by launchd or by hand
//   PBSMackup       the menu bar app; reads the state file the run tool writes
let package = Package(
    name: "pbs-mackup",
    // Keep in sync with LSMinimumSystemVersion in Scripts/bundle.sh.
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "PBSMackup", targets: ["App"]),
        .executable(name: "pbs-mackup-run", targets: ["RunTool"]),
        .library(name: "PBSMackupKit", targets: ["PBSMackupKit"]),
    ],
    targets: [
        .target(name: "PBSMackupKit"),
        .executableTarget(name: "RunTool", dependencies: ["PBSMackupKit"]),
        .executableTarget(name: "App", dependencies: ["PBSMackupKit"]),
        // RunTool so pbs-mackup-run is built before the tests that launch it.
        .testTarget(name: "PBSMackupKitTests", dependencies: ["PBSMackupKit", "RunTool"]),
        .testTarget(name: "AppTests", dependencies: ["App", "PBSMackupKit"]),
    ],
    swiftLanguageModes: [.v5]
)
