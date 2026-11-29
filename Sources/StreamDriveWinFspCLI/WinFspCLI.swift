import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif
import StreamDriveCore
import StreamDriveWinFsp

public enum WinFspCLICommand: Equatable, Sendable {
    case signIn(SignInRequest)
    case attach(AttachRequest)
    case plan(PlanRequest)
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

public struct PlanRequest: Equatable, Sendable {
    public var profile: String?
    public var workspaceID: String?
    public var accountID: String?
    public var interval: ParaAirCloudBilling.Interval
    public var seats: Int?
    public var stateDir: String?
    public var agree: Bool
    public var disclosureVersion: String?
    public var trialDays: Int?
    public var noBrowser: Bool

    public init(profile: String? = nil,
                workspaceID: String? = nil,
                accountID: String? = nil,
                interval: ParaAirCloudBilling.Interval = .month,
                seats: Int? = nil,
                stateDir: String? = nil,
                agree: Bool = false,
                disclosureVersion: String? = nil,
                trialDays: Int? = nil,
                noBrowser: Bool = false) {
        self.profile = profile
        self.workspaceID = workspaceID
        self.accountID = accountID
        self.interval = interval
        self.seats = seats
        self.stateDir = stateDir
        self.agree = agree
        self.disclosureVersion = disclosureVersion
        self.trialDays = trialDays
        self.noBrowser = noBrowser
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
        case "plan", "trial", "checkout":
            return .plan(try parsePlanRequest(rest))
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

    private static func parsePlanRequest(_ args: [String]) throws -> PlanRequest {
        var req = PlanRequest()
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
                req.profile = try nextValue(arg)
            case "--workspace":
                req.workspaceID = try nextValue(arg)
            case "--account":
                req.accountID = try nextValue(arg)
            case "--interval":
                let raw = try nextValue(arg).lowercased()
                guard let parsed = ParaAirCloudBilling.Interval(rawValue: raw) else {
                    throw WinFspCLIUsageError("--interval must be 'month' or 'year'")
                }
                req.interval = parsed
            case "--seats":
                let raw = try nextValue(arg)
                guard let parsed = Int(raw), (1...ParaAirCloudBillingCatalog.maxSeats).contains(parsed) else {
                    throw WinFspCLIUsageError("--seats must be an integer between 1 and \(ParaAirCloudBillingCatalog.maxSeats)")
                }
                req.seats = parsed
            case "--state-dir":
                req.stateDir = try nextValue(arg)
            case "--agree":
                req.agree = true
            case "--disclosure-version":
                req.disclosureVersion = try nextValue(arg)
            case "--trial-days":
                let raw = try nextValue(arg)
                guard let parsed = Int(raw), (0...365).contains(parsed) else {
                    throw WinFspCLIUsageError("--trial-days must be an integer between 0 and 365")
                }
                req.trialDays = parsed
            case "--no-browser":
                req.noBrowser = true
            default:
                throw WinFspCLIUsageError("Unknown plan option: \(arg)")
            }
            i += 1
        }
        return req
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
    public struct Dependencies: @unchecked Sendable {
        public var cloud: EngineOpenDependencies
        public var isWinFspAvailable: Bool
        public var openBrowser: @Sendable (URL) throws -> Void

        public init(cloud: EngineOpenDependencies = .live,
                    isWinFspAvailable: Bool = WinFspHost.isWinFspAvailable,
                    openBrowser: @escaping @Sendable (URL) throws -> Void = { try PlatformBrowser.open($0) }) {
            self.cloud = cloud
            self.isWinFspAvailable = isWinFspAvailable
            self.openBrowser = openBrowser
        }

        public static var live: Dependencies { Dependencies() }
    }

    public static let helpText = """
    Usage: paraair-winfsp <command> [options]

    Sign in to ParaAir Cloud, start your free trial or plan, and mount streaming drives on Windows using WinFsp.

    Commands:
      sign-in  [--issuer <https://cloud.parafield.ai>] [--drive <id>]
               [--profile <name>] [--state-dir <path>] [--no-browser]
      attach   --drive <id> [--name <display-name>] [--profile <name>]
               [--account <id>] [--state-dir <path>] [--replace]
      plan     [--profile <name>] [--workspace <id>] [--account <id>]
               [--interval month|year] [--seats <N>] [--state-dir <path>]
               [--agree --trial-days <N> --disclosure-version <ver>] [--no-browser]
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
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               dependencies: Dependencies = .live) -> WinFspCLIOutput {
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
            return runStatus(stateDir: stateDir, asJSON: asJSON, environment: environment, dependencies: dependencies)
        case .signIn(let request):
            return runSignIn(request, environment: environment, dependencies: dependencies)
        case .attach(let request):
            return runAttach(request, environment: environment, dependencies: dependencies)
        case .plan(let request):
            return runPlan(request, environment: environment, dependencies: dependencies)
        case .mount(let request):
            return runMount(request, serviceName: "ParaAir", environment: environment, dependencies: dependencies)
        case .service(let request, let serviceName):
            return runMount(request, serviceName: serviceName, environment: environment, dependencies: dependencies)
        }
    }

    private struct ProfileStorageStatus: Codable, Equatable {
        var profile: String
        var workspaceId: String
        var step: String
        var trialDays: Int?
        var planUrl: String?
    }

    private struct StatusReport: Codable {
        var platform: String
        var clientVersion: String
        var winfspAvailable: Bool
        var stateRoot: String
        var profiles: [String]
        var storageSteps: [ProfileStorageStatus]?
    }

    /// Resolves a cloud profile's workspace ID: uses `cloudWorkspaceID` when stored, or queries `/v1/drives/{id}` for
    /// older profiles saved before workspace IDs were recorded. Never guesses another workspace.
    private static func resolveProfileWorkspaceID(profile: DriveProfile, api: ParaAirCloudAPI) throws -> String? {
        if let wsID = profile.cloudWorkspaceID { return wsID }
        if let driveID = profile.cloudDriveID { return try api.drive(driveID).drive.workspaceId }
        return nil
    }

    private static func runStatus(stateDir: String?, asJSON: Bool, environment: [String: String], dependencies: Dependencies) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: stateDir, environment: environment)
        let storedProfiles = (try? ProfileStore(root: root).list()) ?? []
        let profiles = storedProfiles.map(\.name)
        var storageSteps: [ProfileStorageStatus] = []
        var meCache: [String: (issuer: URL, api: ParaAirCloudAPI, me: ParaAirCloudMe)] = [:]
        for profile in storedProfiles where profile.backend == .paraairCloud {
            guard let accountID = profile.cloudAccountID else { continue }
            let cached: (issuer: URL, api: ParaAirCloudAPI, me: ParaAirCloudMe)?
            if let existing = meCache[accountID] {
                cached = existing
            } else if let (account, api) = try? CloudDriveSetup.api(accountID: accountID, stateRoot: root, dependencies: dependencies.cloud),
                      let issuer = try? ParaAirCloudIssuer.validate(account.issuer),
                      let me = try? api.me() {
                let entry = (issuer, api, me)
                meCache[accountID] = entry
                cached = entry
            } else {
                cached = nil
            }
            guard let cached,
                  let resolvedWS = try? resolveProfileWorkspaceID(profile: profile, api: cached.api),
                  let workspace = cached.me.workspaces.first(where: { $0.id == resolvedWS }) else { continue }
            let step = ParaAirCloudStorageStep.of(workspace)
            guard let wsID = step.workspaceID else { continue }
            let stepName: String
            let planURL: String?
            switch step {
            case .ready: continue
            case .startTrial(let id, _):
                stepName = "start_trial"
                planURL = ParaAirCloudStorageStep.planPage(issuer: cached.issuer, workspaceID: id).absoluteString
            case .choosePlan(let id):
                stepName = "choose_plan"
                planURL = ParaAirCloudStorageStep.planPage(issuer: cached.issuer, workspaceID: id).absoluteString
            case .askOwner:
                stepName = "ask_owner"
                planURL = nil
            case .planUnavailable:
                stepName = "plan_unavailable"
                planURL = nil
            }
            storageSteps.append(ProfileStorageStatus(profile: profile.name, workspaceId: wsID, step: stepName,
                                                     trialDays: step.trialDays, planUrl: planURL))
        }
        let report = StatusReport(
            platform: ParaAirCloudConfiguration.clientPlatform,
            clientVersion: ParaAirCloudConfiguration.clientVersion,
            winfspAvailable: dependencies.isWinFspAvailable,
            stateRoot: root.path,
            profiles: profiles,
            storageSteps: storageSteps.isEmpty ? nil : storageSteps
        )
        if asJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = (try? encoder.encode(report)) ?? Data()
            return WinFspCLIOutput(stdout: String(decoding: data, as: UTF8.self) + "\n")
        }
        var lines = [
            "Platform: \(report.platform)/\(report.clientVersion)",
            "WinFsp available: \(report.winfspAvailable ? "yes" : "no")",
            "State root: \(report.stateRoot)",
            "Profiles: \(profiles.isEmpty ? "(none)" : profiles.joined(separator: ", "))"
        ]
        for entry in storageSteps {
            if let days = entry.trialDays {
                lines.append("Setup needed (\(entry.profile)): no storage yet — start your \(days)-day free trial with 'paraair-winfsp plan --profile \(entry.profile) --state-dir \"\(root.path)\"'")
            } else if entry.step == "choose_plan" {
                lines.append("Setup needed (\(entry.profile)): no storage yet — choose a plan with 'paraair-winfsp plan --profile \(entry.profile) --state-dir \"\(root.path)\"'")
            } else if entry.step == "plan_unavailable" {
                lines.append("Setup needed (\(entry.profile)): no storage yet — plans aren't available for this workspace right now")
            } else {
                lines.append("Setup needed (\(entry.profile)): no storage yet — ask the workspace owner to choose a plan")
            }
        }
        return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
    }

    private static func runSignIn(_ request: SignInRequest, environment: [String: String], dependencies: Dependencies) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        let policy = dependencies.cloud.cloudPolicy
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
        let cloudDeps = dependencies.cloud
        let openBrowser = dependencies.openBrowser

        Task.detached {
            do {
                let signedIn = try await ParaAirCloudSignIn.run(
                    issuer: issuerURL,
                    currentStateRoot: root,
                    policy: policy,
                    vault: cloudDeps.cloudVault,
                    configuration: cloudDeps.cloudConfiguration
                ) { authURL in
                    let line = "Open this URL to sign in to ParaAir Cloud:\n\(authURL.absoluteString)\n"
                    FileHandle.standardOutput.write(Data(line.utf8))
                    if !noBrowser {
                        try? openBrowser(authURL)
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
                        replace: true,
                        dependencies: dependencies.cloud
                    )
                    lines.append("Attached drive '\(drive.name)' as profile '\(profile.name)'.")
                    appendPostSetupLines(
                        &lines,
                        profile: profile,
                        stateRoot: signedIn.stateRoot,
                        issuer: issuerURL,
                        me: signedIn.me,
                        accountID: signedIn.account.id,
                        dependencies: dependencies
                    )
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

    private static func runAttach(_ request: AttachRequest, environment: [String: String], dependencies: Dependencies) -> WinFspCLIOutput {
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
                replace: request.replace,
                dependencies: dependencies.cloud
            )
            var lines = [
                "Attached drive \(request.driveID) as profile '\(profile.name)'."
            ]
            if let issuer = try? ParaAirCloudIssuer.validate(account.issuer),
               let (_, api) = try? CloudDriveSetup.api(accountID: account.id, stateRoot: root, dependencies: dependencies.cloud),
               let me = try? api.me() {
                appendPostSetupLines(
                    &lines,
                    profile: profile,
                    stateRoot: root,
                    issuer: issuer,
                    me: me,
                    accountID: account.id,
                    dependencies: dependencies
                )
            } else {
                lines.append("Mount it with:")
                lines.append("  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(root.path)\"")
            }
            return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }
    }

    /// Appends setup instructions after a drive is attached: when the workspace has no storage yet, offers the free
    /// trial or plan before mounting so Windows never mounts an empty 0-byte drive.
    private static func appendPostSetupLines(_ lines: inout [String],
                                             profile: DriveProfile,
                                             stateRoot: URL,
                                             issuer: URL,
                                             me: ParaAirCloudMe,
                                             accountID: String,
                                             dependencies: Dependencies) {
        let mountCmd = "  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(stateRoot.path)\""
        let apiPair = try? CloudDriveSetup.api(accountID: accountID, stateRoot: stateRoot, dependencies: dependencies.cloud)
        let resolvedWS = profile.cloudWorkspaceID ?? (apiPair.flatMap { try? resolveProfileWorkspaceID(profile: profile, api: $0.1) })
        guard let resolvedWS, let workspace = me.workspaces.first(where: { $0.id == resolvedWS }) else {
            lines.append("Mount it with:")
            lines.append(mountCmd)
            return
        }
        let step = ParaAirCloudStorageStep.of(workspace)
        switch step {
        case .ready:
            lines.append("Mount it with:")
            lines.append(mountCmd)
        case .askOwner, .planUnavailable:
            if let text = step.instruction(issuer: issuer) { lines.append(text) }
            lines.append("Mount it (read-only until the workspace has a plan) with:")
            lines.append(mountCmd)
        case .startTrial(let wsID, _), .choosePlan(let wsID):
            lines.append("")
            if let text = step.instruction(issuer: issuer) { lines.append(text) }
            if let (_, api) = apiPair {
                let planKind: ParaAirCloudBilling.Plan = workspace.kind == "team" ? .team : .personal
                let seats = planKind == .team ? max(1, workspace.plan?.seats ?? 1) : 1
                let selection = ParaAirCloudOfferRequest(plan: planKind, interval: .month, seats: seats, workspaceID: wsID)
                if let offer = try? api.billingOffer(selection),
                   let quote = offer.quote,
                   let terms = ParaAirCloudCheckoutTerms(quote) {
                    let offeredTrialDays = quote.trialDays ?? 0
                    let seatsOpt = planKind == .team ? " --seats \(seats)" : ""
                    lines.append("")
                    if terms.summary.isEmpty {
                        lines.append("  \(terms.heading)")
                        lines.append("  \(terms.priceLine)")
                        for bullet in terms.bullets {
                            lines.append("    - \(bullet)")
                        }
                    } else {
                        for line in terms.summary {
                            lines.append("  \(line)")
                        }
                    }
                    lines.append("")
                    lines.append("Consent: \(terms.consent)")
                    lines.append("")
                    lines.append("To agree to the terms above and open checkout directly (no second sign-in):")
                    lines.append("  paraair-winfsp plan --profile \(profile.name) --account \(accountID) --workspace \(wsID) --interval month\(seatsOpt) --state-dir \"\(stateRoot.path)\" --agree --trial-days \(offeredTrialDays) --disclosure-version \(offer.disclosureVersion)")
                } else {
                    lines.append("Review plan terms and start your trial from the command line:")
                    lines.append("  paraair-winfsp plan --profile \(profile.name) --state-dir \"\(stateRoot.path)\"")
                }
            }
            lines.append("")
            lines.append("Once your trial or plan starts, mount the drive with:")
            lines.append(mountCmd)
        }
    }

    private static func runPlan(_ request: PlanRequest, environment: [String: String], dependencies: Dependencies) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        let storedProfiles = (try? ProfileStore(root: root).list()) ?? []
        let chosenProfile: DriveProfile?
        if let wanted = request.profile {
            do {
                let loaded = try ProfileStore(root: root).load(wanted)
                guard loaded.backend == .paraairCloud else {
                    return WinFspCLIOutput(stderr: "paraair-winfsp: Profile '\(wanted)' is not a ParaAir Cloud drive\n", exitCode: 1)
                }
                chosenProfile = loaded
            } catch {
                return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
            }
        } else if request.workspaceID == nil && request.accountID == nil {
            chosenProfile = storedProfiles.first { $0.backend == .paraairCloud }
        } else {
            chosenProfile = nil
        }

        let accounts = CloudAccountStore(root: root).list().accounts.filter { $0.state == .signedIn }
        let accountID = request.accountID ?? chosenProfile?.cloudAccountID ?? accounts.first?.id
        guard let accountID else {
            return WinFspCLIOutput(stderr: "paraair-winfsp: No signed-in ParaAir Cloud account in \(root.path). Run 'paraair-winfsp sign-in' first.\n", exitCode: 1)
        }

        do {
            let (account, api) = try CloudDriveSetup.api(accountID: accountID, stateRoot: root, dependencies: dependencies.cloud)
            let issuer = try ParaAirCloudIssuer.validate(account.issuer)
            let me = try api.me()
            let targetWorkspaceID: String?
            if let explicitWS = request.workspaceID {
                targetWorkspaceID = explicitWS
            } else if let profile = chosenProfile {
                guard let resolved = try resolveProfileWorkspaceID(profile: profile, api: api) else {
                    return WinFspCLIOutput(
                        stderr: "paraair-winfsp: Could not determine the workspace for profile '\(profile.name)'. Pass --workspace <id>.\n",
                        exitCode: 1
                    )
                }
                targetWorkspaceID = resolved
            } else {
                targetWorkspaceID = nil
            }
            let workspace: ParaAirCloudMe.Workspace?
            if let targetWorkspaceID {
                workspace = me.workspaces.first { $0.id == targetWorkspaceID }
                if workspace == nil {
                    return WinFspCLIOutput(stderr: "paraair-winfsp: Workspace '\(targetWorkspaceID)' not found for account \(account.email)\n", exitCode: 1)
                }
            } else {
                workspace = me.workspaces.first { $0.kind == "personal" } ?? me.workspaces.first
            }
            guard let workspace else {
                return WinFspCLIOutput(stderr: "paraair-winfsp: Account \(account.email) has no workspaces\n", exitCode: 1)
            }

            if workspace.billing?.checkoutAvailable != true {
                if workspace.billing?.status == .active || workspace.billing?.status == .pastDue {
                    let bytes = workspace.plan?.storageLimitBytes ?? 0
                    let tb = bytes >= 1_000_000_000_000 ? "\(bytes / 1_000_000_000_000) TB" : "\(bytes) bytes"
                    var lines = ["Workspace '\(workspace.name)' already has an active ParaAir Cloud plan (\(tb) of storage)."]
                    if let profile = chosenProfile {
                        lines.append("Mount it with:")
                        lines.append("  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(root.path)\"")
                    }
                    return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
                }
                if workspace.role != "owner" {
                    return WinFspCLIOutput(stderr: "paraair-winfsp: Only the workspace owner can choose a plan for workspace '\(workspace.name)'.\n", exitCode: 1)
                }
                return WinFspCLIOutput(stderr: "paraair-winfsp: Paid plans aren't available for workspace '\(workspace.name)' right now.\n", exitCode: 1)
            }

            let planKind: ParaAirCloudBilling.Plan = workspace.kind == "team" ? .team : .personal
            let seats = planKind == .team ? (request.seats ?? max(1, workspace.plan?.seats ?? 1)) : 1
            let selection = ParaAirCloudOfferRequest(plan: planKind, interval: request.interval, seats: seats, workspaceID: workspace.id)
            let offer = try api.billingOffer(selection)
            guard let quote = offer.quote, let terms = ParaAirCloudCheckoutTerms(quote) else {
                return WinFspCLIOutput(stderr: "paraair-winfsp: ParaAir Cloud did not return plan terms for '\(workspace.name)'. Try again later.\n", exitCode: 1)
            }

            let offeredTrialDays = quote.trialDays ?? 0
            let webPlanURL = ParaAirCloudStorageStep.planPage(issuer: issuer, workspaceID: workspace.id)
            let profileOpt = chosenProfile.map { " --profile \($0.name)" } ?? ""
            let seatsOpt = planKind == .team ? " --seats \(seats)" : ""
            let agreeCmd = "  paraair-winfsp plan\(profileOpt) --account \(account.id) --workspace \(workspace.id) --interval \(request.interval.rawValue)\(seatsOpt) --state-dir \"\(root.path)\" --agree --trial-days \(offeredTrialDays) --disclosure-version \(offer.disclosureVersion)"

            func renderDisclosure() -> String {
                var out: [String] = [
                    terms.heading,
                    terms.priceLine,
                    ""
                ]
                if !terms.summary.isEmpty {
                    for line in terms.summary { out.append(line) }
                    out.append("")
                }
                out.append("Terms:")
                for bullet in terms.bullets { out.append("  - \(bullet)") }
                out.append("")
                out.append("Consent:")
                out.append("  \(terms.consent)")
                out.append("")
                out.append("To agree to the automatic renewal and terms above and open checkout:")
                out.append(agreeCmd)
                out.append("")
                out.append("Have a promo code? Start your trial on the web instead:")
                out.append("  \(webPlanURL.absoluteString)")
                return out.joined(separator: "\n") + "\n"
            }

            guard request.agree else {
                return WinFspCLIOutput(stdout: renderDisclosure())
            }
            guard let agreedVersion = request.disclosureVersion, !agreedVersion.isEmpty,
                  let agreedTrialDays = request.trialDays else {
                return WinFspCLIOutput(
                    stdout: renderDisclosure(),
                    stderr: "paraair-winfsp: Read the plan terms above and pass --trial-days \(offeredTrialDays) --disclosure-version \(offer.disclosureVersion) with --agree to confirm.\n",
                    exitCode: 2
                )
            }
            guard agreedVersion == offer.disclosureVersion, agreedTrialDays == offeredTrialDays else {
                let reason = agreedVersion != offer.disclosureVersion
                    ? "The plan terms changed (now \(offer.disclosureVersion))."
                    : "The offered free trial changed (was \(agreedTrialDays) days, now \(offeredTrialDays) days)."
                return WinFspCLIOutput(
                    stdout: renderDisclosure(),
                    stderr: "paraair-winfsp: \(reason) Review the updated terms above and pass --trial-days \(offeredTrialDays) --disclosure-version \(offer.disclosureVersion).\n",
                    exitCode: 1
                )
            }

            let checkoutURL = try api.billingCheckout(ParaAirCloudCheckoutRequest(
                workspaceID: workspace.id,
                plan: planKind,
                interval: request.interval,
                seats: seats,
                consent: ParaAirCloudCheckoutConsent(disclosureVersion: agreedVersion, autoRenew: true, terms: true),
                trialDays: offeredTrialDays
            ))
            if !request.noBrowser {
                try? dependencies.openBrowser(checkoutURL)
            }
            var lines: [String] = []
            if offeredTrialDays > 0 {
                lines.append("Start your \(offeredTrialDays)-day free trial in your browser (nothing is charged before it ends):")
            } else {
                lines.append("Complete your ParaAir Cloud plan in your browser:")
            }
            lines.append("  \(checkoutURL.absoluteString)")
            if let profile = chosenProfile {
                lines.append("Once completed, mount your drive with:")
                lines.append("  paraair-winfsp mount --profile \(profile.name) --mount-point P: --state-dir \"\(root.path)\"")
            }
            return WinFspCLIOutput(stdout: lines.joined(separator: "\n") + "\n")
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }
    }

    /// Before mounting a writable ParaAir Cloud drive, checks whether its workspace still has 0 storage and offers a
    /// trial or plan. If so, returns an explanation rather than mounting an empty 0-byte drive. Offline / transient
    /// errors or unresolved workspace IDs let the mount proceed so cached files remain readable.
    private static func unpaidMountRefusal(profile: DriveProfile, root: URL, dependencies: EngineOpenDependencies) throws -> String? {
        guard profile.backend == .paraairCloud, let accountID = profile.cloudAccountID else { return nil }
        let (account, api) = try CloudDriveSetup.api(accountID: accountID, stateRoot: root, dependencies: dependencies)
        let me: ParaAirCloudMe
        let resolvedWS: String?
        do {
            me = try api.me()
            resolvedWS = try resolveProfileWorkspaceID(profile: profile, api: api)
        } catch let error as DriveError {
            if error.code == EACCES || error.code == EXDEV || error.code == ENOTSUP {
                throw error
            }
            return nil
        } catch {
            return nil
        }
        guard let resolvedWS, let workspace = me.workspaces.first(where: { $0.id == resolvedWS }) else { return nil }
        let step = ParaAirCloudStorageStep.of(workspace)
        guard step.offersCheckout else { return nil }
        let issuer = (try? ParaAirCloudIssuer.validate(account.issuer)) ?? ParaAirCloudConfiguration.defaultServiceURL
        let lead = step.instruction(issuer: issuer) ?? "This ParaAir Cloud workspace has no storage yet."
        return "\(lead)\nRun 'paraair-winfsp plan --profile \(profile.name) --state-dir \"\(root.path)\"' to review the terms and start your free trial (or open the link above if you have a promo code), then run 'paraair-winfsp mount' again."
    }

    private static func runMount(_ request: MountRequest,
                                 serviceName: String,
                                 environment: [String: String],
                                 dependencies: Dependencies) -> WinFspCLIOutput {
        let root = ProfileStore.resolveRoot(explicit: request.stateDir, environment: environment)
        let profile: DriveProfile
        do {
            profile = try ProfileStore(root: root).load(request.profile)
            if !request.readOnly, let refusal = try unpaidMountRefusal(profile: profile, root: root, dependencies: dependencies.cloud) {
                return WinFspCLIOutput(stderr: "paraair-winfsp: \(refusal)\n", exitCode: 1)
            }
        } catch {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(error.localizedDescription)\n", exitCode: 1)
        }
        guard dependencies.isWinFspAvailable else {
            return WinFspCLIOutput(stderr: "paraair-winfsp: \(WinFspHostError.winFspUnavailable.localizedDescription)\n", exitCode: 1)
        }
        do {
            let engine = try Engine.open(profile: profile, stateRoot: root, dependencies: dependencies.cloud)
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
