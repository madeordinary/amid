// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Amid",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Amid", targets: ["AmidApp"]),
        .executable(name: "amid-probe", targets: ["AmidProbe"]),
        .library(name: "AmidCore", targets: ["AmidCore"])
    ],
    targets: [
        // Amid's only runtime dependency: Sparkle verifies and installs updates after the person asks. Pinned by checksum.
        .binaryTarget(name: "Sparkle",
                      url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
                      checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"),
        .target(name: "CAmid", publicHeadersPath: "include"),
        .target(name: "AmidCore", dependencies: ["CAmid"]),
        .executableTarget(name: "AmidApp", dependencies: ["AmidCore", "Sparkle"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .executableTarget(name: "AmidProbe", dependencies: ["AmidCore"]),
        .testTarget(name: "AmidCoreTests", dependencies: ["AmidCore"]),
        .testTarget(name: "AmidAppTests", dependencies: ["AmidApp", "AmidCore"])
    ]
)
