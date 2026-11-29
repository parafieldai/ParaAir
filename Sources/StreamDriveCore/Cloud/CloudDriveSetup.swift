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

/// Creates or attaches the one ParaAir Cloud drive of a state folder.
public enum CloudDriveSetup {
    public static let blockSize = 4_194_304
    public static let defaultFinderName = "ParaAir Cloud"
    static let pendingFile = "cloud-pending-drive.json"

    /// `<appSupport>/ParaAir/Cloud Drives/<accountID>/`
    public static func defaultStateRoot(accountID: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        cloudDrivesFolder(home: home).appendingPathComponent(accountID, isDirectory: true)
    }
    /// `<appSupport>/ParaAir/Cloud Drives` on macOS 26+ (and Windows/Linux), or `<groupContainer>/Cloud Drives` on
    /// macOS 15 so the sandboxed FSKit extension can read/write it.
    public static func cloudDrivesFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if StandInDiskConfig.usesAppGroupDefaultRoot {
            return StandInDiskConfig.groupContainerURL(home: home).appendingPathComponent("Cloud Drives", isDirectory: true)
        }
        return PlatformFS.defaultCloudDrivesFolder(home: home)
    }

    /// All candidate `Cloud Drives` parent folders on this machine (primary creation folder first, plus any historical
    /// macOS 15 app-group or macOS 26 Application Support location so OS upgrades keep discovering existing drives).
    public static func allCloudDrivesFolders(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var candidates = [cloudDrivesFolder(home: home).standardizedFileURL]
        #if os(macOS)
        for extra in [
            PlatformFS.defaultCloudDrivesFolder(home: home).standardizedFileURL,
            StandInDiskConfig.groupContainerURL(home: home).appendingPathComponent("Cloud Drives", isDirectory: true).standardizedFileURL
        ] where !candidates.contains(extra) {
            candidates.append(extra)
        }
        #endif
        return candidates
    }

    /// Every real folder of this user directly inside any "Cloud Drives" parent (no links), whether or not the app has
    /// learned it: where `connect --new-state-folder` puts extra drives, which `setup-status` reads too. Sign-out keeps
    /// the copies of the account there in step across macOS 15 ↔ 26 upgrades.
    public static func ownedCloudDriveFolders(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var seen = Set<String>(), results: [URL] = []
        for parent in allCloudDrivesFolders(home: home) {
            guard PlatformFS.isDirectoryOwnedByCurrentUser(parent),
                  let children = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { continue }
            for child in children.map(\.standardizedFileURL)
            where PlatformFS.isDirectoryOwnedByCurrentUser(child) && seen.insert(child.path).inserted {
                results.append(child)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    /// A new, empty state folder for one more drive of `account`, signed in in another folder: `Cloud Drives/<uuid>/`
    /// with a copy of the account's public record (CloudAccountStore.share), so the folder needs no sign-in of its own.
    /// The folder is removed again if the record can't be saved.
    public static func newStateRoot(sharing account: CloudAccount, vault: any ConnectionVault,
                                    parent: URL? = nil,
                                    home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        let parent = parent ?? cloudDrivesFolder(home: home)
        try PlatformFS.createDirectoryHierarchy(parent)
        let root = parent.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try PlatformFS.createDirectoryPrivate(root)
        do { try CloudAccountStore(root: root).share(account, vault: vault) }
        catch { try? FileManager.default.removeItem(at: root); throw error }
        return root.standardizedFileURL
    }

    /// The drive of a state folder another app asks ParaAir to learn (a mount request for a folder it doesn't know yet),
    /// or an error saying why not. Only what the paraair CLI makes qualifies, never a folder a web page could have put
    /// on this machine: a real folder (no link) directly inside "Cloud Drives", owned by this user, holding exactly one valid
    /// ParaAir Cloud profile, whose account record there is signed in and is the same sign-in (id, issuer and binding)
    /// as one in a folder ParaAir already knows.
    public static func adoptableProfile(_ folder: URL, knownRoots: [URL], home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> DriveProfile {
        let refused = { (reason: String) in DriveError(EACCES, "ParaAir can’t add this folder: " + reason) }
        let root = folder.standardizedFileURL
        let allowedParents = allCloudDrivesFolders(home: home).map(\.path)
        let parent = root.deletingLastPathComponent().standardizedFileURL
        guard allowedParents.contains(parent.path) else { throw refused("it isn’t a ParaAir Cloud Drives folder") }
        for url in [parent, root] {
            guard PlatformFS.isDirectoryOwnedByCurrentUser(url) else {
                throw refused("it isn’t a folder of this user")
            }
        }
        let profiles = try ProfileStore(root: root).list()
        guard profiles.count == 1, let profile = profiles.first, profile.backend == .paraairCloud, (try? profile.validate()) != nil,
              let accountID = profile.cloudAccountID else { throw refused("it doesn’t hold exactly one ParaAir Cloud drive") }
        guard let account = try? CloudAccountStore(root: root).load(accountID), account.state == .signedIn,
              account.issuer == profile.cloudIssuer else { throw refused("its ParaAir Cloud account isn’t signed in") }
        let known = knownRoots.map(\.standardizedFileURL).filter { $0.path != root.path }
        guard known.contains(where: { other in
            (try? CloudAccountStore(root: other).load(accountID)).map {
                $0.state == .signedIn && $0.binding == account.binding && $0.issuer == account.issuer
            } ?? false
        }) else { throw refused("its account isn’t one ParaAir is signed in to") }
        return profile
    }

    /// Verifies the drive with `GET /v1/drives/{id}` before saving the profile.
    /// `name` defaults to a slug of `finderName`; `replace` allows replacing a profile of that name.
    public static func attach(driveID: String, finderName: String, name: String? = nil, accountID: String, stateRoot: URL,
                              replace: Bool = false, cancellation: ParaAirCloudCancellation? = nil,
                              dependencies: EngineOpenDependencies = .live) throws -> DriveProfile {
        guard ParaAirCloudIDs.isDriveID(driveID) else { throw DriveError(ENXIO, "Invalid ParaAir Cloud drive") }
        let name = name ?? profileName(for: finderName)
        try requireEmptyFolder(stateRoot, replacing: replace ? name : nil)
        let (account, api) = try connect(accountID: accountID, stateRoot: stateRoot, dependencies: dependencies)
        api.cancellation = cancellation
        let detail = try api.drive(driveID)
        guard detail.drive.id == driveID else { throw DriveError(ENXIO, "ParaAir Cloud returned a different drive") }
        let value = profile(issuer: account.issuer, accountID: account.id, driveID: driveID, finderName: finderName,
                            stateRoot: stateRoot, freeBytes: try freeBytes(stateRoot), name: name, workspaceID: detail.drive.workspaceId)
        try ProfileStore(root: stateRoot).save(value, overwrite: replace)
        return value
    }

    /// The idempotency key is persisted before the request, so a retry after a crash
    /// or a lost reply returns the same drive instead of creating another.
    public static func create(workspaceID: String, name: String, finderName: String, profileName: String? = nil, accountID: String,
                              stateRoot: URL, dependencies: EngineOpenDependencies = .live) throws -> DriveProfile {
        let slug = profileName ?? self.profileName(for: finderName)
        try requireEmptyFolder(stateRoot, replacing: nil)
        let (account, api) = try connect(accountID: accountID, stateRoot: stateRoot, dependencies: dependencies)
        let file = stateRoot.appendingPathComponent(pendingFile)
        var pending = PendingDrive(idempotencyKey: UUID(), workspaceID: workspaceID, name: name)
        if let saved = loadPending(file), saved.workspaceID == workspaceID, saved.name == name { pending = saved }
        else { try DurableIO.write(JSONEncoder().encode(pending), to: file) }
        let drive = try api.createDrive(workspaceID: workspaceID, name: name, idempotencyKey: pending.idempotencyKey)
        let value = profile(issuer: account.issuer, accountID: account.id, driveID: drive.id, finderName: finderName,
                            stateRoot: stateRoot, freeBytes: try freeBytes(stateRoot), name: slug, workspaceID: drive.workspaceId)
        try ProfileStore(root: stateRoot).save(value)
        try? FileManager.default.removeItem(at: file)
        return value
    }

    static func profile(issuer: String, accountID: String, driveID: String, finderName: String, stateRoot: URL, freeBytes: Int64,
                        name: String? = nil, workspaceID: String? = nil) -> DriveProfile {
        let name = name ?? profileName(for: finderName)
        func clamp(_ value: Int64, _ low: Int64, _ high: Int64) -> Int64 { min(max(value, low), high) }
        let gib: Int64 = 1 << 30
        return DriveProfile(name: name, backend: .paraairCloud, mountPoint: nil,
                            cacheLimitBytes: clamp(freeBytes / 10, 2 * gib, 20 * gib), minFreeBytes: 5 * gib,
                            blockSize: blockSize, maxJournalBytes: clamp(freeBytes / 5, 4 * gib, 50 * gib),
                            displayName: finderName == name ? nil : finderName,
                            cloudIssuer: issuer, cloudAccountID: accountID, cloudDriveID: driveID,
                            cloudWorkspaceID: workspaceID.flatMap { ParaAirCloudIDs.isWorkspaceID($0) ? $0 : nil })
    }

    /// The same slug rule as the app's `DriveNaming.profileName`.
    public static func profileName(for finderName: String) -> String {
        var slug = ""
        for scalar in finderName.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if CharacterSet.whitespaces.contains(scalar), !slug.isEmpty, !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        while let first = slug.unicodeScalars.first, !CharacterSet.alphanumerics.contains(first) { slug.removeFirst() }
        slug = String(slug.prefix(64))
        while slug.hasSuffix("-") || slug.hasSuffix(".") || slug.hasSuffix("_") { slug.removeLast() }
        return slug.isEmpty ? "ParaAir" : slug
    }

    private struct PendingDrive: Codable { var idempotencyKey: UUID; var workspaceID: String; var name: String }

    private static func loadPending(_ file: URL) -> PendingDrive? {
        guard let info = try? PlatformFS.lstatInfo(file), info.isRegular, info.size <= 4096,
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(PendingDrive.self, from: data)
    }

    private static func requireEmptyFolder(_ stateRoot: URL, replacing name: String?) throws {
        let profiles = try ProfileStore(root: stateRoot).list()
        guard profiles.isEmpty || (name != nil && profiles.map(\.name) == [name!]) else {
            throw DriveError(EEXIST, "This Finder state folder already has a drive. Choose another state folder for another drive (paraair connect --new-state-folder).")
        }
    }

    /// Opens an authenticated `ParaAirCloudAPI` client for a signed-in account in `stateRoot`.
    public static func api(accountID: String, stateRoot: URL, dependencies: EngineOpenDependencies = .live) throws -> (CloudAccount, ParaAirCloudAPI) {
        try connect(accountID: accountID, stateRoot: stateRoot, dependencies: dependencies)
    }

    private static func connect(accountID: String, stateRoot: URL, dependencies: EngineOpenDependencies) throws -> (CloudAccount, ParaAirCloudAPI) {
        let account = try CloudAccountStore(root: stateRoot).load(accountID)
        guard account.state == .signedIn else { throw DriveError(EACCES, "Sign in to ParaAir Cloud") }
        let session = try ParaAirCloudSession.shared(root: stateRoot, accountID: accountID, vault: dependencies.cloudVault,
                                                     configuration: dependencies.cloudConfiguration, policy: dependencies.cloudPolicy,
                                                     options: dependencies.cloudSessionOptions)
        return (account, ParaAirCloudAPI(http: try session.http(), tokens: session))
    }

    private static func freeBytes(_ stateRoot: URL) throws -> Int64 {
        try DurableIO.directory(stateRoot)
        return try DurableIO.freeBytes(stateRoot)
    }
}
