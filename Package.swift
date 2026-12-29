// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "moblog-swift",
    // macOS is for the tests, which run on a Mac without a simulator: it isn't supported in an app.
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "Moblog", targets: ["Moblog"])],
    targets: [
        .target(name: "Moblog", resources: [.copy("PrivacyInfo.xcprivacy")], linkerSettings: [.linkedLibrary("z")]),
    ]
)
