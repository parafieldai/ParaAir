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

#if os(Windows)
coreLinkerSettings += [
    .linkedLibrary("advapi32"),
    .linkedLibrary("bcrypt"),
    .linkedLibrary("crypt32"),
    .linkedLibrary("shell32"),
    .linkedLibrary("ws2_32"),
    .linkedLibrary("sqlite3")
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
        name: "StreamDriveWinFsp",
        dependencies: ["StreamDriveCore", "CWinFspBridge"]
    ),
    .executableTarget(
        name: "StreamDriveCLI",
        dependencies: ["StreamDriveCore"]
    ),
    .executableTarget(
        name: "StreamDriveWinFspCLI",
        dependencies: ["StreamDriveWinFsp", "StreamDriveCore"]
    ),
    .testTarget(
        name: "StreamDriveWinFspTests",
        dependencies: ["StreamDriveWinFsp", "StreamDriveWinFspCLI", "StreamDriveCore", "CWinFspBridge"]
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
    products: [
        .library(name: "StreamDriveCore", targets: ["StreamDriveCore"]),
        .library(name: "StreamDriveWinFsp", targets: ["StreamDriveWinFsp"]),
        .executable(name: "paraair", targets: ["StreamDriveCLI"]),
        .executable(name: "streamdrive", targets: ["StreamDriveCLI"]),
        .executable(name: "paraair-winfsp", targets: ["StreamDriveWinFspCLI"])
    ],
    dependencies: packageDependencies,
    targets: packageTargets,
    swiftLanguageModes: [.v5]
)
