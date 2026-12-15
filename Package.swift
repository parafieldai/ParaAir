// swift-tools-version: 6.0
import PackageDescription

var packageDependencies: [Package.Dependency] = []
var coreDependencies: [Target.Dependency] = ["CSQLite"]

#if !os(macOS)
// Apple platforms ship CryptoKit in the OS SDK; Windows and Linux use swift-crypto's identical API.
packageDependencies.append(
    .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0")
)
coreDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
#endif

var coreLinkerSettings: [LinkerSetting] = []
var winFspBridgeLinkerSettings: [LinkerSetting] = []
var winTrayUILinkerSettings: [LinkerSetting] = []
var winAppLinkerSettings: [LinkerSetting] = []

#if os(Windows)
coreLinkerSettings += [
    .linkedLibrary("advapi32"),
    .linkedLibrary("bcrypt"),
    .linkedLibrary("crypt32"),
    .linkedLibrary("shell32"),
    .linkedLibrary("ws2_32"),
    .linkedLibrary("sqlite3"),
    // GetFileVersionInfoW: the executable's version for X-ParaAir-Client (ParaAirCloudConfiguration).
    .linkedLibrary("version")
]
winTrayUILinkerSettings += [
    .linkedLibrary("user32"),
    .linkedLibrary("shell32"),
    .linkedLibrary("gdi32"),
    .linkedLibrary("comctl32"),
    .linkedLibrary("dwmapi"),
    .linkedLibrary("advapi32")
]
// ParaAir.exe is a native Windows GUI tray app (no console window flash on Start Menu launch).
winAppLinkerSettings += [
    .unsafeFlags(["-Xlinker", "/SUBSYSTEM:WINDOWS", "-Xlinker", "/ENTRY:mainCRTStartup"])
]
#if arch(arm64)
winFspBridgeLinkerSettings += [
    .linkedLibrary("advapi32"),
    .linkedLibrary("delayimp"),
    .linkedLibrary("winfsp-a64"),
    .unsafeFlags(["-Xlinker", "/DELAYLOAD:winfsp-a64.dll"])
]
#else
winFspBridgeLinkerSettings += [
    .linkedLibrary("advapi32"),
    .linkedLibrary("delayimp"),
    .linkedLibrary("winfsp-x64"),
    .unsafeFlags(["-Xlinker", "/DELAYLOAD:winfsp-x64.dll"])
]
#endif
#endif

var packageProducts: [Product] = [
    .library(name: "StreamDriveCore", targets: ["StreamDriveCore"]),
    .library(name: "StreamDriveWinFsp", targets: ["StreamDriveWinFsp"]),
    .executable(name: "paraair-winfsp", targets: ["StreamDriveWinFspCLI"])
]

#if os(Windows)
// On case-insensitive NTFS, name the GUI app ParaAir.exe and the CLI paraair-cli.exe so they never collide.
packageProducts += [
    .executable(name: "ParaAir", targets: ["StreamDriveWinApp"]),
    .executable(name: "paraair-cli", targets: ["StreamDriveCLI"])
]
#else
packageProducts += [
    .executable(name: "paraair", targets: ["StreamDriveCLI"]),
    .executable(name: "streamdrive", targets: ["StreamDriveCLI"]),
    .executable(name: "paraair-win-app", targets: ["StreamDriveWinApp"])
]
#endif

var packageTargets: [Target] = [
    .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
    .target(
        name: "StreamDriveCore",
        dependencies: coreDependencies,
        linkerSettings: coreLinkerSettings
    ),
    .target(
        name: "CWinFspBridge",
        publicHeadersPath: "include",
        linkerSettings: winFspBridgeLinkerSettings
    ),
    .target(
        name: "CWinTrayUI",
        publicHeadersPath: "include",
        linkerSettings: winTrayUILinkerSettings
    ),
    .target(
        name: "StreamDriveWinFsp",
        dependencies: ["StreamDriveCore", "CWinFspBridge", "CWinTrayUI"]
    ),
    .executableTarget(
        name: "StreamDriveCLI",
        dependencies: ["StreamDriveCore"]
    ),
    .executableTarget(
        name: "StreamDriveWinFspCLI",
        dependencies: ["StreamDriveWinFsp", "StreamDriveCore"]
    ),
    .executableTarget(
        name: "StreamDriveWinApp",
        dependencies: ["StreamDriveWinFsp", "StreamDriveCore"],
        linkerSettings: winAppLinkerSettings
    ),
    .testTarget(
        name: "StreamDriveWinFspTests",
        dependencies: ["StreamDriveWinFsp", "StreamDriveWinFspCLI", "StreamDriveCore", "CWinFspBridge", "CWinTrayUI"]
    )
]

#if os(macOS)
// StreamDriveCoreTests and StreamDriveCLITests currently exercise macOS-only Keychain/Darwin fixtures.
packageTargets += [
    .testTarget(name: "StreamDriveCoreTests", dependencies: ["StreamDriveCore", "StreamDriveCLI"]),
    .testTarget(name: "StreamDriveCLITests", dependencies: ["StreamDriveCLI", "StreamDriveCore"])
]
#endif

let package = Package(
    name: "ParaAir",
    platforms: [.macOS(.v14)],
    products: packageProducts,
    dependencies: packageDependencies,
    targets: packageTargets,
    swiftLanguageModes: [.v5]
)
