#!/usr/bin/env bash
# Builds the iPhone app's Foundation-only sources (the pipeline, the live track, the WAV writer and capture sink, the
# export folder, the model files) as a Swift package and runs App/Tests/AppTests with them: on Linux (CI's core-linux
# job) or on a Mac, without Xcode or the iOS SDK. The rest of the app needs Xcode (xcodebuild test on a simulator).
#
#   meeting-transcriber/ios/tools/core_tests.sh [scratch folder]
set -euo pipefail

ios=$(cd "$(dirname "$0")/.." && pwd)
work=${1:-$(mktemp -d)}
mkdir -p "$work/Sources/MeetingTranscriber" "$work/Tests/AppTests"

# The app's files that import Foundation and MTCoreKit only. A file added here must stay free of Apple frameworks.
core=(
    Engine/SpeechEngine.swift
    Engine/SpeechSpans.swift
    Engine/Pipeline.swift
    Engine/LiveWorker.swift
    Engine/ModelFiles.swift
    Audio/WavFileWriter.swift
    Audio/CaptureSink.swift
    Export/Exporter.swift
)
for f in "${core[@]}"; do
    ln -sf "$ios/App/Sources/$f" "$work/Sources/MeetingTranscriber/"
done
for f in "$ios"/App/Tests/AppTests/*.swift; do
    ln -sf "$f" "$work/Tests/AppTests/"
done

cat > "$work/Package.swift" <<EOF
// swift-tools-version: 5.10
// Made by meeting-transcriber/ios/tools/core_tests.sh; not part of the repository.
import PackageDescription

let package = Package(
    name: "AppCore",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "$ios/MTCoreKit")],
    targets: [
        .target(name: "MeetingTranscriber", dependencies: [.product(name: "MTCoreKit", package: "MTCoreKit")]),
        .testTarget(name: "AppTests", dependencies: ["MeetingTranscriber", .product(name: "MTCoreKit", package: "MTCoreKit")]),
    ],
    swiftLanguageVersions: [.version("6")]
)
EOF

swift build --package-path "$work" --build-tests -Xswiftc -warnings-as-errors
swift test --package-path "$work" --skip-build
