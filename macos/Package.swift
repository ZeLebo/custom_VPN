// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CustomVPNNative",
    defaultLocalization: "en",
    platforms: [.macOS(.v12)],
    products: [.executable(name: "CustomVPNNative", targets: ["NativeApp"])],
    targets: [
        .target(name: "NativeCore", path: "NativeClient/Core"),
        .executableTarget(
            name: "NativeApp", dependencies: ["NativeCore"], path: ".",
            exclude: ["Flutter", "Pods", "Podfile", "Podfile.lock", "Runner.xcodeproj", "Runner.xcworkspace", "RunnerTests",
                      "NativeClient/Core", "NativeClient/Tests", "NativeClient/AppInfo.plist", "Runner/Assets.xcassets",
                      "Runner/Base.lproj", "Runner/Configs", "Runner/Info.plist", "Runner/DebugProfile.entitlements",
                      "Runner/Release.entitlements", "Runner/AppDelegate.swift", "Runner/MainFlutterWindow.swift",
                      "Runner/NativeMenuHost.swift", "Runner/NativeSiteScanner.swift", "Runner/StatusBarController.swift"],
            sources: ["NativeClient/App", "Runner/NativeMenuState.swift", "Runner/NativeMenuView.swift", "Runner/NativeAppPicker.swift"]
        ),
        .testTarget(name: "NativeCoreTests", dependencies: ["NativeCore"], path: "NativeClient/Tests")
    ]
)
