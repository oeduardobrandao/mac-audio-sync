// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MacAudioSync",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MacAudioSync", targets: ["MacAudioSync"]),
        // Linked by the App Store app target (AppStore/project.yml).
        .library(name: "MacAudioSyncKit", targets: ["MacAudioSyncKit"]),
    ],
    targets: [
        // Real-time audio + clock code in C: ring buffer, resampler, renderer, UDP time sync.
        .target(
            name: "SyncCore",
            path: "Sources/SyncCore",
            cSettings: [.unsafeFlags(["-O3"])],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        // Everything except the entry point, so tests can import it.
        .target(
            name: "MacAudioSyncKit",
            dependencies: ["SyncCore"],
            path: "Sources/MacAudioSyncKit",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Network"),
            ]
        ),
        .executableTarget(
            name: "MacAudioSync",
            dependencies: ["MacAudioSyncKit"],
            path: "Sources/MacAudioSync",
            linkerSettings: [
                // Embed Info.plist so TCC (local network, system audio capture) works even for the bare binary.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                              "-Xlinker", "Resources/Info.plist"]),
            ]
        ),
        .testTarget(
            name: "MacAudioSyncTests",
            dependencies: ["MacAudioSyncKit", "SyncCore"],
            path: "Tests/MacAudioSyncTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
