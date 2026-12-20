// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

let processInfo = ProcessInfo.processInfo
let env = processInfo.environment

enum PythonMode {
    case pip
    case android
    case development
    case normal
    
    static let shared = Self.current()
    
    static func current() -> Self {
        if env["PSK_DEVELOPMENT"] == "1" { return .development }
        if env["PIP_MODE"] == "1" { return .pip }
        if env["SWIFT_ANDROID_HOME"] != nil { return .android }
        return .normal
    }
    
    var cSettings: [CSetting] {
        switch self {
        case .pip:
            [.define("PIP_MODE")]
        case .normal:
            [.define("FRAMEWORK_MODE")]
        case .android:
            [.define("PIP_MODE")]
        case .development:
            []
        }
    }
    
    var linkerSettings: [LinkerSetting] {
        switch self {
        case .pip:
            []
        case .normal:
            [.linkedFramework("Python")]
        case .android:
            []
        case .development:
            []
        }
    }
}

enum BuildPlatform: String {
    case apple
    case linux
    case windows
    case android
    case webassembly
}

func getPlatform() -> BuildPlatform {
    // WebAssembly (`swift build --swift-sdk <version>_wasm`): the manifest
    // can't see the SDK, so it's an explicit opt-in, as in the Nucleant packages.
    if processInfo.environment["WASM_BUILD"] == "1" {
        return .webassembly
    }
    if processInfo.environment["SWIFT_ANDROID_HOME"] != nil {
        return .android
    }
    
    return .apple
}

// Find Android NDK sysroot for standard C headers
func findAndroidNDKSysroot() -> String? {
    // Check ANDROID_NDK_HOME first
    if let ndkHome = processInfo.environment["ANDROID_NDK_HOME"] {
        let sysroot = "\(ndkHome)/toolchains/llvm/prebuilt/darwin-x86_64/sysroot"
        if FileManager.default.fileExists(atPath: sysroot) {
            return sysroot
        }
    }
    
    // Check ANDROID_HOME/ndk
    if let androidHome = processInfo.environment["ANDROID_HOME"] {
        let ndkDir = "\(androidHome)/ndk"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: ndkDir) {
            // Sort to get the latest version
            if let latestVersion = versions.sorted().last {
                let sysroot = "\(ndkDir)/\(latestVersion)/toolchains/llvm/prebuilt/darwin-x86_64/sysroot"
                if FileManager.default.fileExists(atPath: sysroot) {
                    return sysroot
                }
            }
        }
    }
    
    // Default location on macOS
    let defaultNDK = ProcessInfo.processInfo.environment["HOME"].map { home in
        "\(home)/Library/Android/sdk/ndk"
    }
    if let ndkDir = defaultNDK, FileManager.default.fileExists(atPath: ndkDir) {
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: ndkDir) {
            if let latestVersion = versions.sorted().last {
                let sysroot = "\(ndkDir)/\(latestVersion)/toolchains/llvm/prebuilt/darwin-x86_64/sysroot"
                if FileManager.default.fileExists(atPath: sysroot) {
                    return sysroot
                }
            }
        }
    }
    
    return nil
}

func getTargets() -> [Target] {
    let platform = getPlatform()
    switch platform {
    case .android:
        switch PythonMode.shared {
        case .pip:
            // Android PIP_MODE: link against the running Python interpreter (for cibuildwheel).
            // No bundled headers — Python headers are located via the -Xcc -isystem flag.
            // PIP_MODE is defined so CPython.h skips the bundled-headers branch.
            // --allow-shlib-undefined lets the .so be built without linking libpython
            // (Python is already loaded in the interpreter process at import time).
            //
            // STDINT FIX: SPM adds the Swift toolchain's clang resource dir as a user -I
            // path (e.g. /lib/clang/21/include). When Xcode's clang processes
            // #include <stdint.h>, it finds clang/21/stdint.h first which sets the
            // __CLANG_STDINT_H guard and does #include_next — which finds Xcode's own
            // clang/17/stdint.h. That file's guard is ALREADY SET (same macro), so it
            // skips its #include_next to the NDK sysroot, and uint32_t is never defined.
            // Fix: add the NDK sysroot usr/include as an explicit user -I path (placed
            // first, before clang/21) so NDK's stdint.h is found and processed directly.
            let ndkSysrootInclude: String = {
                let home = processInfo.environment["HOME"] ?? ""
                let sdk  = processInfo.environment["SWIFT_SDK"] ?? ""
                let canonical = "\(home)/Library/org.swift.swiftpm/swift-sdks/\(sdk).artifactbundle/swift-android/ndk-sysroot/usr/include"
                if FileManager.default.fileExists(atPath: canonical) { return canonical }
                // Fallback: scan for any installed android SDK bundle.
                let sdkDir = "\(home)/Library/org.swift.swiftpm/swift-sdks"
                if let bundles = try? FileManager.default.contentsOfDirectory(atPath: sdkDir) {
                    for b in bundles.filter({ $0.contains("android") }) {
                        let p = "\(sdkDir)/\(b)/swift-android/ndk-sysroot/usr/include"
                        if FileManager.default.fileExists(atPath: p) { return p }
                    }
                }
                return ""
            }()
            var cflags: [CSetting] = [
                .define("PIP_MODE"),
            ]
            if !ndkSysrootInclude.isEmpty {
                cflags.append(.unsafeFlags(["-isystem", ndkSysrootInclude]))
            }
            return [
                .target(
                    name: "CPython",
                    path: "Sources/CPython",
                    publicHeadersPath: ".",
                    cSettings: cflags,
                    swiftSettings: [
                        //.swiftLanguageMode(.v5),
                        .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                    ],
                    linkerSettings: [
                        .unsafeFlags(["-Xlinker", "--allow-shlib-undefined"]),
                    ]
                )
            ]
        default:
            // Old Android setup: Swift SDK configured with NDK sysroot,
            // bundled PythonHeaders-android, explicit libpython linkage.
            // via: swift sdk configure <sdk-name> <triple> --sdk-root-path <ndk-sysroot-path>
            // But C compilation also needs the sysroot include path
            
            let cSettings: [CSetting] = [
                .define("PY_SSIZE_T_CLEAN"),
                // Use Android-specific Python headers
                .headerSearchPath("../../PythonHeaders-android"),
            ]
            
            // Note: Don't set -isysroot here - the Swift SDK for Android already configures
            // the sysroot correctly. Setting it again causes conflicts.
            
            return [
                .target(
                    name: "CPython",
                    path: "Sources/CPython",
                    publicHeadersPath: ".",
                    cSettings: cSettings,
                    swiftSettings: [
                        //.swiftLanguageMode(.v5)
                        .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                    ],
                    linkerSettings: [
                        .linkedLibrary("python3.13"),
                    ]
                )
            ]
        }
    case .webassembly:
        // Pyodide's Python (scripts/fetch_pyodide.py): CPython.h includes
        // PythonHeaders-pyodide/, nothing is linked. Pyodide/pyodide.asm.wasm
        // runs in the app's memory and table (Pyodide/pyodide.wasm-host.mjs,
        // shipped with the app's resources), so the app:
        //   - leaves Python's functions undefined — imports, which the host
        //     passes Pyodide's own for (python-functions.txt lists them);
        //   - defines Python's data: a zero-filled region the host loads
        //     Pyodide's data and stack into, with each data symbol at its
        //     address there (CPython+Pyodide.S), exported for the host;
        //   - imports its memory and table, which the host creates and loads
        //     Python into first, and exports the memory for the page;
        //   - declares a maximum memory, as Pyodide's does, and a table
        //     Python can grow;
        //   - allocates with Python's malloc (CPython+Wasm.c).
        let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        return [
            .target(
                name: "CPython",
                path: ".",
                sources: ["Sources/CPython"],
                resources: [.copy("Pyodide")],
                publicHeadersPath: "Sources/CPython",
                swiftSettings: [
                    //.swiftLanguageMode(.v5),
                    .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                ],
                linkerSettings: [
                    .unsafeFlags([
                        "-Xlinker", "--allow-undefined-file=\(packageDir)/PythonHeaders-pyodide/python-functions.txt",
                        "-Xlinker", "--export=__cpython_pyodide",
                        "-Xlinker", "--import-memory",
                        "-Xlinker", "--export-memory",
                        "-Xlinker", "--import-table",
                        "-Xlinker", "--growable-table",
                        "-Xlinker", "--max-memory=4294967296",
                    ]),
                ]
            )
        ]
    case .linux, .windows:
        fatalError("CPython package is not supported on \(platform) yet.")
    case .apple:
        switch PythonMode.shared {
        case .pip:
            // PIP_MODE: link against the running Python interpreter (for cibuildwheel / pip installs).
            // No xcframework embedded — Python symbols resolve via -undefined dynamic_lookup at load time.
            //
            // Python headers are located via the CPATH env var, which clang inherits for ALL
            // compilation units in the build — no per-target -I flag needed.
            // Set CPATH before invoking swift build, e.g. in setup.py:
            //   os.environ["CPATH"] = sysconfig.get_path("include")
            return [
                .target(
                    name: "CPython",
                    path: "Sources/CPython",
                    publicHeadersPath: ".",
                    swiftSettings: [
                        //.swiftLanguageMode(.v5),
                        .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                    ]
                    // Note: -undefined dynamic_lookup is passed by pyswiftkit-builder
                    // via `-Xlinker -undefined -Xlinker dynamic_lookup` on the swift build
                    // command line, so this package stays free of unsafeFlags and can be
                    // used as a remote SPM dependency.
                )
            ]
        case .normal:
            return [
                .target(
                    name: "CPython",
                    dependencies: [
                        //"Python"
                    ],
                    path: "Sources/CPython",
                    publicHeadersPath: ".",
                    swiftSettings: [
                        //.swiftLanguageMode(.v5)
                        .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                    ],
                    linkerSettings: PythonMode.shared.linkerSettings
                )
            ]
        default:
            // Normal mode: embed Python.xcframework (standard Swift package usage).
            let pythonBinaryTarget = Target.binaryTarget(
                name: "Python",
                path: "Frameworks/Python.xcframework"
            )
            return [
                .target(
                    name: "CPython",
                    dependencies: [
                        "Python"
                    ],
                    path: "Sources/CPython",
                    publicHeadersPath: ".",
                    swiftSettings: [
                        //.swiftLanguageMode(.v5)
                        .enableUpcomingFeature("NonisolatedNonsendingByDefault")
                    ]
                ),
                pythonBinaryTarget
            ]
        }
    }
}


// old target definition:
// let cPythonTarget = Target.target(
//     name: "CPython",
//     dependencies: [
//         "Python"
//     ],
//     path: "Sources/CPython",
//     publicHeadersPath: "."

// )



let package = Package(
    name: "CPython",
    products: [
        .library(
            name: "CPython",
            targets: [
                "CPython"
            ]
        )
    ],
    targets: getTargets()
)
