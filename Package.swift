// swift-tools-version:5.10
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

let package = Package(
    name: "autoweb",
    // Tools 5.10 has no .v15 constant.
    platforms: [.macOS("15.0")],
    targets: [
        .target(name: "CEFBridge", cxxSettings: cefCFlags, linkerSettings: cefLink),
        .executableTarget(name: "CEFHelper", cxxSettings: cefCFlags, linkerSettings: cefLink),
        .executableTarget(name: "AutowebApp", dependencies: ["CEFBridge"]),
    ],
    cxxLanguageStandard: .cxx20
)
