// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "amanu",
    platforms: [.macOS("14.2")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.7.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "amanu",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
                "WhisperFramework",
                "TranscribeCppFramework",
            ],
            // Sparkle is a framework, and `make app` puts it in
            // Contents/Frameworks. SwiftPM builds a bare executable and has no
            // idea a bundle is coming, so the search path it would need at
            // runtime has to be stated here.
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        // Official b5130 (927cfce) has a Metal residency-set teardown
        // assertion that aborts the application on Quit. MyWio rebuilds its
        // macOS slice with the reviewed upstream cleanup backport while
        // retaining the official C ABI and other platform slices.
        // Immutable prerelease: scripts/build-patched-whisper-xcframework.sh
        // Provenance, test procedure: docs/whisper-metal-teardown.md
        .binaryTarget(
            name: "WhisperFramework",
            url: "https://github.com/mywio/amanu/releases/download/whisper-b5130-metal-teardown-p1/whisper-b5130-metal-teardown-p1-xcframework.zip",
            checksum: "ce0a6695b429326af947d77e09744b7dae4d3f5c2e4d4152eb4c84041b5d6bd8"
        ),
        // Handy's native ggml runtime. It supports GigaAM-v3 GGUF models on
        // Metal and CPU without embedding Python, PyTorch or ONNX Runtime.
        .binaryTarget(
            name: "TranscribeCppFramework",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.2.0/TranscribeCpp.xcframework.zip",
            checksum: "5fffd4557d561ab6e45edd2445978682a513c1cd030c5a330c8519c5b27b64d9"
        ),
        .testTarget(
            name: "amanuTests",
            dependencies: ["amanu"]
        ),
    ]
)
