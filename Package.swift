// swift-tools-version:5.10
import Foundation
import PackageDescription

// scripts/fetch-cef.sh links .cef to the shared CEF cache. SwiftPM runs compilers from other directories, so the
// paths must be absolute.
let cef = Context.packageDirectory + "/.cef"
let cefCFlags: [CXXSetting] = [.unsafeFlags(["-I", cef])]
// The framework itself is not linked: CefScopedLibraryLoader loads it at runtime, as CEF requires on macOS.
let cefLink: [LinkerSetting] = [
    .unsafeFlags([cef + "/build/libcef_dll_wrapper/libcef_dll_wrapper.a"]),
    .linkedFramework("AppKit"),
    .linkedLibrary("c++"),
]

let cefTargets: [Target] = [
    .target(name: "CEFBridge", cxxSettings: cefCFlags, linkerSettings: cefLink),
    .executableTarget(name: "CEFHelper", cxxSettings: cefCFlags, linkerSettings: cefLink),
    .executableTarget(name: "AutowebApp", dependencies: ["CEFBridge", "AutowebCore"]),
]

// Pure Swift: the CLI and its unit tests must build and run on a machine or worktree without a CEF checkout.
let coreTargets: [Target] = [
    .executableTarget(name: "EmbedAssetsTool", path: "Sources/EmbedAssetsTool"),
    .plugin(name: "EmbedAssets", capability: .buildTool(), dependencies: ["EmbedAssetsTool"], path: "Plugins/EmbedAssets"),
    .target(name: "AutowebCore", plugins: [.plugin(name: "EmbedAssets")]),
    .executableTarget(name: "autoweb", dependencies: ["AutowebCore"]),
    .testTarget(name: "AutowebCoreTests", dependencies: ["AutowebCore"]),
    // Drives a built test copy of Autoweb.app from outside; scripts/selftest.sh builds the app and then this.
    .executableTarget(name: "selftest", dependencies: ["AutowebCore"], path: "scripts/selftest", exclude: ["extension"]),
]

// `swift test` builds every target in the package. Without .cef the C++ targets cannot compile, so they are left
// out instead of failing the pure Swift build; scripts/fetch-cef.sh brings them back.
let hasCEF = FileManager.default.fileExists(atPath: cef + "/include/cef_app.h")

let package = Package(
    name: "autoweb",
    // Tools 5.10 has no .v15 constant.
    platforms: [.macOS("15.0")],
    targets: (hasCEF ? cefTargets : []) + coreTargets,
    cxxLanguageStandard: .cxx20
)
