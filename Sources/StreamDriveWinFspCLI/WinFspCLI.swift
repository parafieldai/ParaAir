import Foundation
import StreamDriveCore
import StreamDriveWinFsp

public enum WinFspCLICommand: Equatable, Sendable {
    case signIn(SignInRequest)
    case attach(AttachRequest)
    case mount(MountRequest)
    case service(MountRequest, serviceName: String)
    case status(stateDir: String?, json: Bool)
    case notice
    case version
    case help
}

public struct SignInRequest: Equatable, Sendable {
    public var issuer: String?
    public var stateDir: String?
    public var driveID: String?
    public var profileName: String?
    public var noBrowser: Bool

    public init(issuer: String? = nil,
                stateDir: String? = nil,
                driveID: String? = nil,
                profileName: String? = nil,
                noBrowser: Bool = false) {
        self.issuer = issuer
        self.stateDir = stateDir
        self.driveID = driveID
        self.profileName = profileName
        self.noBrowser = noBrowser
    }
}

public struct AttachRequest: Equatable, Sendable {
    public var driveID: String
    public var name: String?
    public var profileName: String?
    public var accountID: String?
    public var stateDir: String?
    public var replace: Bool

    public init(driveID: String,
                name: String? = nil,
                profileName: String? = nil,
                accountID: String? = nil,
                stateDir: String? = nil,
                replace: Bool = false) {
        self.driveID = driveID
        self.name = name
        self.profileName = profileName
        self.accountID = accountID
        self.stateDir = stateDir
        self.replace = replace
    }
}

public struct MountRequest: Equatable, Sendable {
    public var profile: String
    public var stateDir: String?
    public var mountPoint: String?
    public var volumePrefix: String?
    public var readOnly: Bool
    public var networkDrive: Bool
    public var threadCount: UInt32

    public init(profile: String,
                stateDir: String? = nil,
                mountPoint: String? = nil,
                volumePrefix: String? = nil,
                readOnly: Bool = false,
                networkDrive: Bool = false,
                threadCount: UInt32 = 0) {
        self.profile = profile
        self.stateDir = stateDir
        self.mountPoint = mountPoint
        self.volumePrefix = volumePrefix
        self.readOnly = readOnly
        self.networkDrive = networkDrive
        self.threadCount = threadCount
    }
}

public struct WinFspCLIUsageError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum WinFspCLIParser {
    public static func parse(_ args: [String]) throws -> WinFspCLICommand {
        guard let first = args.first else { return .help }
        let rest = Array(args.dropFirst())
        switch first {
        case "help", "-h", "--help":
            return .help
        case "version", "-v", "--version":
            return .version
        case "notice", "license":
            return .notice
        case "sign-in", "login":
            return .signIn(try parseSignInRequest(rest))
        case "attach":
            return .attach(try parseAttachRequest(rest))
        case "status":
            var stateDir: String?
            var json = false
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "--state-dir":
                    i += 1
                    guard i < rest.count else { throw WinFspCLIUsageError("--state-dir requires a path") }
                    stateDir = rest[i]
                case "--json":
                    json = true
                default:
                    throw WinFspCLIUsageError("Unknown status option: \(rest[i])")
                }
                i += 1
            }
            return .status(stateDir: stateDir, json: json)
        case "mount":
            let req = try parseMountRequest(rest, allowServiceName: false).request
            return .mount(req)
        case "service":
            let parsed = try parseMountRequest(rest, allowServiceName: true)
            return .service(parsed.request, serviceName: parsed.serviceName ?? "ParaAir")
        default:
            throw WinFspCLIUsageError("Unknown command '\(first)'. Run 'paraair-winfsp help' for usage.")
        }
    }

    private static func parseSignInRequest(_ args: [String]) throws -> SignInRequest {
        var req = SignInRequest()
        var i = 0
        while i < args.count {
            let arg = args[i]
            func nextValue(_ flag: String) throws -> String {
                i += 1
                guard i < args.count else { throw WinFspCLIUsageError("\(flag) requires a value") }
                return args[i]
            }
            switch arg {
            case "--issuer":
                req.issuer = try nextValue(arg)
            case "--state-dir":
                req.stateDir = try nextValue(arg)
            case "--drive":
                req.driveID = try nextValue(arg)
            case "--profile", "-p":
                req.profileName = try nextValue(arg)
            case "--no-browser":
                req.noBrowser = true
            default:
                throw WinFspCLIUsageError("Unknown sign-in option: \(arg)")
            }
            i += 1
        }
        return req
    }

    private static func parseAttachRequest(_ args: [String]) throws -> AttachRequest {
        var driveID: String?
        var name: String?
        var profileName: String?
        var accountID: String?
        var stateDir: String?
        var replace = false
        var i = 0
        while i < args.count {
            let arg = args[i]
            func nextValue(_ flag: String) throws -> String {
                i += 1
                guard i < args.count else { throw WinFspCLIUsageError("\(flag) requires a value") }
                return args[i]
            }
            switch arg {
            case "--drive":
                driveID = try nextValue(arg)
            case "--name":
                name = try nextValue(arg)
            case "--profile", "-p":
                profileName = try nextValue(arg)
            case "--account":
                accountID = try nextValue(arg)
            case "--state-dir":
                stateDir = try nextValue(arg)
            case "--replace":
                replace = true
            default:
                throw WinFspCLIUsageError("Unknown attach option: \(arg)")
            }
            i += 1
        }
        guard let driveID, !driveID.isEmpty else {
            throw WinFspCLIUsageError("--drive <drive-id> is required")
        }
        return AttachRequest(driveID: driveID, name: name, profileName: profileName,
                             accountID: accountID, stateDir: stateDir, replace: replace)
    }

    private static func parseMountRequest(_ args: [String], allowServiceName: Bool) throws -> (request: MountRequest, serviceName: String?) {
        var profile: String?
        var stateDir: String?
        var mountPoint: String?
        var volumePrefix: String?
        var readOnly = false
        var networkDrive = false
        var threadCount: UInt32 = 0
        var serviceName: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            func nextValue(_ flag: String) throws -> String {
                i += 1
                guard i < args.count else { throw WinFspCLIUsageError("\(flag) requires a value") }
                return args[i]
            }
            switch arg {
            case "--profile", "-p":
                profile = try nextValue(arg)
            case "--state-dir":
                stateDir = try nextValue(arg)
            case "--mount-point", "-m":
                mountPoint = try nextValue(arg)
            case "--volume-prefix":
                volumePrefix = try nextValue(arg)
                networkDrive = true
            case "--read-only":
                readOnly = true
            case "--network":
                networkDrive = true
            case "--threads":
                let raw = try nextValue(arg)
                guard let parsed = UInt32(raw), parsed <= 64 else {
                    throw WinFspCLIUsageError("--threads must be an integer between 0 and 64")
                }
                threadCount = parsed
            case "--service-name" where allowServiceName:
                serviceName = try nextValue(arg)
            default:
                throw WinFspCLIUsageError("Unknown option: \(arg)")
            }
            i += 1
        }
        guard var profileName = profile, !profileName.isEmpty else {
            throw WinFspCLIUsageError("--profile <name> is required")
        }
        // WinFsp.Launcher substitutes the complete UNC prefix (\ParaAir\<profile>) into %1
        // when invoked via `net use P: \\ParaAir\<profile>`. Extract the share component as the
        // profile name and mount in network mode with the original UNC volume prefix.
        if profileName.hasPrefix("\\") {
            let trimmed = profileName.trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
            let parts = trimmed.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty else {
                throw WinFspCLIUsageError("UNC launcher prefix '\(profileName)' must have the form \\ParaAir\\<profile>")
            }
            if volumePrefix == nil {
                volumePrefix = "\\" + parts[0] + "\\" + parts[1]
            }
            networkDrive = true
            profileName = parts[1]
        }
        if let mountPoint {
            try validateMountPoint(mountPoint)
        }
        if networkDrive, let prefix = volumePrefix, !prefix.hasPrefix("\\") {
            throw WinFspCLIUsageError("--volume-prefix must start with a backslash (for example \\paraair\\drive)")
        }
        return (MountRequest(profile: profileName, stateDir: stateDir, mountPoint: mountPoint,
                             volumePrefix: volumePrefix, readOnly: readOnly,
                             networkDrive: networkDrive, threadCount: threadCount), serviceName)
    }

    /// Validates a Windows mount point: either a drive letter (`P:` or `P:\`), an absolute path, or `*`.
    public static func validateMountPoint(_ value: String) throws {
        guard !value.isEmpty, !value.contains("\0") else {
            throw WinFspCLIUsageError("Invalid mount point")
        }
        if value == "*" { return }
        let scalars = Array(value.unicodeScalars)
        if scalars.count == 2 || (scalars.count == 3 && scalars[2] == "\\") {
            let first = scalars[0].value
            let isLetter = (first >= 65 && first <= 90) || (first >= 97 && first <= 122)
            if isLetter && scalars[1] == ":" { return }
        }
        if scalars.count >= 3 && ((scalars[0].value >= 65 && scalars[0].value <= 90) || (scalars[0].value >= 97 && scalars[0].value <= 122)) && scalars[1] == ":" && (scalars[2] == "\\" || scalars[2] == "/") {
            return
        }
        throw WinFspCLIUsageError("Mount point must be a drive letter (e.g. P:), an absolute Windows directory path, or * for automatic assignment")
    }
}

public struct WinFspCLIOutput: Equatable, Sendable {
    public var stdout: String
    public var stderr: String
    public var exitCode: Int32
    public init(stdout: String = "", stderr: String = "", exitCode: Int32 = 0) {
        self.stdout = stdout; self.stderr = stderr; self.exitCode = exitCode
    }
}

public enum WinFspCLI {
    public static let helpText = """
    Usage: paraair-winfsp <command> [options]

    Sign in to ParaAir Cloud and mount streaming drives on Windows using WinFsp.

    Commands:
      sign-in  [--issuer <https://cloud.parafield.ai>] [--drive <id>]
               [--profile <name>] [--state-dir <path>] [--no-browser]
      attach   --drive <id> [--name <display-name>] [--profile <name>]
               [--account <id>] [--state-dir <path>] [--replace]
      mount    --profile <name> [--mount-point <P:>] [--state-dir <path>]
               [--read-only] [--network] [--volume-prefix <\\paraair\\drive>]
               [--threads <N>]
      service  --profile <name> [--service-name <ParaAir>] [--mount-point <P:>]
               [--state-dir <path>] [--read-only] [--network]
      status   [--state-dir <path>] [--json]
      notice   Show Apache-2.0 and WinFsp FLOSS attribution notice
      version  Show client platform and version
      help     Show this message
    """

    public static func execute(_ args: [String],
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> WinFspCLIOutput {
        let command: WinFspCLICommand
        do { command = try WinFspCLIParser.parse(args) }
        catch { return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 2) }

        switch command {
        case .help:
            return WinFspCLIOutput(stdout: helpText + "\n")
        case .version:
            return WinFspCLIOutput(stdout: "paraair-winfsp \(ParaAirCloudConfiguration.clientPlatform)/\(ParaAirCloudConfiguration.clientVersion)\n")
        case .notice:
            return WinFspCLIOutput(stdout: WinFspLicenseNotice.text + "\n")
        case .status(let stateDir, let asJSON):
            return runStatus(stateDir: stateDir, asJSON: asJSON, environment: environment)
        case .signIn(let request):
            return runSignIn(request, environment: environment)
        case .attach(let request):
            return runAttach(request, environment: environment)
        case .mount(let request):
            return runMount(request, serviceName: "ParaAir", environment: environment)
        case .service(let request, let serviceName):
            return runMount(request, serviceName: serviceName, environment: environment)
        }
    }

    private struct StatusReport: Codable {
        var platform: String
        var clientVersion: String
        var winfspAvailable: Bool
        var stateRoot: String
        var profiles: [String]
    }

    private static func runStatus(stateDir: String?, asJSON: Bool, environment: [String: String]) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: stateDir, environment: environment)
        let profiles = (try? ProfileStore(root: root).list().map(\.name)) ?? []
        let report = StatusReport(
            platform: ParaAirCloudConfiguration.clientPlatform,
            clientVersion: ParaAirCloudConfiguration.clientVersion,
            winfspAvailable: WinFspHost.isWinFspAvailable,
            stateRoot: root.path,
            profiles: profiles
        )
        if asJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = (try? encoder.encode(report)) ?? Data()
            return WinFspCLIOutput(stdout: String(decoding: data, as: UTF8.self) + "\n")
        }
        let lines = [
            "Platform: \(report.platform)/\(report.clientVersion)",
            "WinFsp available: \(report.winfspAvailable ? "yes" : "no")",
            "State root: \(report.stateRoot)",
            "Profiles: \(profiles.isEmpty ? "(none)" : profiles.joined(separator: ", "))"
        ]
        return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
    }

    private static func runSignIn(_ request: SignInRequest, environment: [String: String]) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        let policy = ParaAirCloudTransportPolicy.current
        let issuerURL: URL
        do {
            if let raw = request.issuer {
                issuerURL = try ParaAirCloudIssuer.validate(raw)
            } else if let configured = ParaAirCloudConfiguration.baseURL(stateRoot: root, policy: policy) {
                issuerURL = configured
            } else {
                issuerURL = ParaAirCloudConfiguration.defaultServiceURL
            }
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }

        final class Box: @unchecked Sendable { var result: Result<ParaAirCloudSignIn.Result, Error>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let noBrowser = request.noBrowser

        Task.detached {
            do {
                let signedIn = try await ParaAirCloudSignIn.run(
                    issuer: issuerURL,
                    currentStateRoot: root,
                    policy: policy
                ) { authURL in
                    let line = "Open this URL to sign in to ParaAir Cloud:\n\(authURL.absoluteString)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                    if !noBrowser {
                        try? PlatformBrowser.open(authURL)
                    }
                }
                box.result = .success(signedIn)
            } catch {
                box.result = .failure(error)
            }
            done.signal()
        }
        done.wait()

        guard let outcome = box.result else {
            return WinFspCLIOutput(stderr: "paraair-winfsp: Sign-in did not complete\n", exitCode: 1)
        }
        switch outcome {
        case .failure(let error):
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        case .success(let signedIn):
            var lines: [String] = [
                "Signed in as \(signedIn.account.email) (account \(signedIn.account.id)).",
                "State folder: \(signedIn.stateRoot.path)"
            ]
            let chosenDrive: ParaAirCloudDrive?
            if let wanted = request.driveID {
                chosenDrive = signedIn.drives.first { $0.id == wanted }
            } else if signedIn.drives.count == 1 {
                chosenDrive = signedIn.drives.first
            } else {
                chosenDrive = nil
            }
            if let drive = chosenDrive {
                do {
                    let profile = try CloudDriveSetup.attach(
                        driveID: drive.id,
                        finderName: drive.name,
                        name: request.profileName,
                        accountID: signedIn.account.id,
                        stateRoot: signedIn.stateRoot,
                        replace: true
                    )
                    lines.append("Attached drive '\(drive.name)' as profile '\(profile.name)'.")
                    lines.append("Mount it with:")
                    lines.append("  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(signedIn.stateRoot.path)\"")
                } catch {
                    lines.append("Signed in, but could not auto-attach drive '\(drive.name)': \(error.localizedDescription)")
                }
            } else if signedIn.drives.isEmpty {
                lines.append("No drives found yet. Create a drive at https://cloud.parafield.ai/account, then run 'paraair-winfsp attach --drive <id>'.")
            } else {
                lines.append("Available drives:")
                for drive in signedIn.drives {
                    lines.append("  \(drive.id)  \(drive.name) (\(drive.role))")
                }
                lines.append("Attach a drive with:")
                lines.append("  paraair-winfsp attach --drive <id> --state-dir \"\(signedIn.stateRoot.path)\"")
            }
            return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
        }
    }

    private static func runAttach(_ request: AttachRequest, environment: [String: String]) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        let accounts = CloudAccountStore(root: root).list().accounts.filter { $0.state == .signedIn }
        let account: CloudAccount
        if let wantedID = request.accountID {
            guard let found = accounts.first(where: { $0.id == wantedID }) else {
                return WinFspCLIOutput(stderr: "paraair-winfsp: Signed-in account '\(wantedID)' not found in \(root.path)\n", exitCode: 1)
            }
            account = found
        } else if let first = accounts.first {
            account = first
        } else {
            return WinFspCLIOutput(stderr: "paraair-winfsp: No signed-in ParaAir Cloud account in \(root.path). Run 'paraair-winfsp sign-in' first.\n", exitCode: 1)
        }
        do {
            let displayName = request.name ?? CloudDriveSetup.defaultFinderName
            let profile = try CloudDriveSetup.attach(
                driveID: request.driveID,
                finderName: displayName,
                name: request.profileName,
                accountID: account.id,
                stateRoot: root,
                replace: request.replace
            )
            let lines = [
                "Attached drive \(request.driveID) as profile '\(profile.name)'.",
                "Mount it with:",
                "  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(root.path)\""
            ]
            return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }
    }

    private static func runMount(_ request: MountRequest,
                                 serviceName: String,
                                 environment: [String: String]) -> WinFspCLIOutput {
        guard WinFspHost.isWinFspAvailable else {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(WinFspHostError.winFspUnavailable.localizedDescription)\n", exitCode: 1)
        }
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        do {
            let profile = try ProfileStore(root: root).load(request.profile)
            let engine = try Engine.open(profile: profile, stateRoot: root)
            defer { engine.close() }
            let volConfig = WinFspVolume.Configuration(
                volumeLabel: profile.finderName,
                readOnly: request.readOnly
            )
            let volume = WinFspVolume(engine: engine, configuration: volConfig)
            let effectiveMountPoint = (request.mountPoint == "*") ? nil : (request.mountPoint ?? profile.mountPoint)
            let prefix: String? = request.networkDrive
                ? (request.volumePrefix ?? "\\paraair\\\(profile.name)")
                : nil
            let mountOptions = WinFspMountOptions(
                mountPoint: effectiveMountPoint,
                volumePrefix: prefix,
                filesystemName: "ParaAir",
                readOnly: request.readOnly,
                networkDrive: request.networkDrive,
                threadCount: request.threadCount
            )
            let host = WinFspHost(volume: volume, options: mountOptions)
            let code = WinFspServiceRunner.run(serviceName: serviceName, host: host) { active in
                let message = "ParaAir mounted '\(profile.finderName)' at \(active)\n"
                FileHandle.standardOutput.write(Data(message.utf8))
            }
            return WinFspCLIOutput(exitCode: code)
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }
    }
}
