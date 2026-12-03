// swift-tools-version: 6.0
import PackageDescription

// App uses Kit; the run tool uses Kit; nothing depends on App.
//   PBSMackupKit    configuration, Keychain, APFS snapshot, client invocation, run state
//   pbs-mackup-run  performs one backup run and exits; started by launchd or by hand
//   PBSMackup       the menu bar app; reads the state file the run tool writes
// Sparkle (in-app updates) is linked into the app as the prebuilt framework that
// Scripts/sparkle.sh puts into .build/sparkle; run it once before building. It is not a package
// dependency on purpose: the release job that signs the app builds only this repository's code
// (see release.yml), and resolving a package would run that package's manifest there.
let sparkle = Context.packageDirectory + "/.build/sparkle"

let package = Package(
    name: "pbs-mackup",
    // Keep in sync with LSMinimumSystemVersion in Scripts/bundle.sh.
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "PBSMackup", targets: ["App"]),
        .executable(name: "pbs-mackup-run", targets: ["RunTool"]),
        .library(name: "PBSMackupKit", targets: ["PBSMackupKit"]),
    ],
    targets: [
        .target(name: "PBSMackupKit"),
        .executableTarget(name: "RunTool", dependencies: ["PBSMackupKit"]),
        .executableTarget(
            name: "App",
            dependencies: ["PBSMackupKit"],
            swiftSettings: [.unsafeFlags(["-F", sparkle])],
            linkerSettings: [
                // In the bundle the framework is in Contents/Frameworks. Debug builds and tests
                // also find it where the script put it; release binaries carry no build path.
                .unsafeFlags(["-F", sparkle, "-framework", "Sparkle", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", sparkle], .when(configuration: .debug)),
            ]),
        // RunTool so pbs-mackup-run is built before the tests that launch it.
        .testTarget(name: "PBSMackupKitTests", dependencies: ["PBSMackupKit", "RunTool"]),
        .testTarget(name: "AppTests", dependencies: ["App", "PBSMackupKit"], swiftSettings: [.unsafeFlags(["-F", sparkle])]),
    ],
    swiftLanguageModes: [.v5]
)
