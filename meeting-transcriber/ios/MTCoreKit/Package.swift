// swift-tools-version: 5.10
// The iPhone app's pure logic: the rules of mt.py that the phone must follow byte for byte (transcript text, language
// choice, chunking, the made-up line filter), the speed check's choice, the model catalogue and the meeting folder.
// Foundation only, so it builds and tests on Linux as well as on iOS.
import PackageDescription

let package = Package(
    name: "MTCoreKit",
    platforms: [.iOS("26.0"), .macOS(.v14)],
    products: [
        .library(name: "MTCoreKit", targets: ["MTCoreKit"]),
    ],
    targets: [
        .target(name: "MTCoreKit"),
        // Reads meeting-transcriber/shared/*.json and ios/App/Resources/model_catalogue.json by a path computed from
        // #filePath.
        .testTarget(name: "MTCoreKitTests", dependencies: ["MTCoreKit"]),
    ],
    swiftLanguageVersions: [.version("6")]
)
