import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
import WinSDK
#endif

/// Which service addresses this build may contact. Release builds reach HTTPS only;
/// loopback HTTP exists for `wrangler dev` and is opted into per build.
public struct ParaAirCloudTransportPolicy: Sendable, Hashable {
    public var allowsLoopbackHTTP: Bool
    public init(allowsLoopbackHTTP: Bool) { self.allowsLoopbackHTTP = allowsLoopbackHTTP }

    /// Info.plist `ParaAirCloudAllowLoopbackHTTP == true`; in DEBUG builds also
    /// the environment variable `PARAAIR_CLOUD_ALLOW_LOOPBACK_HTTP == "1"`.
    public static var current: ParaAirCloudTransportPolicy {
        current(info: Bundle.main.infoDictionary ?? [:], environment: ProcessInfo.processInfo.environment)
    }
    static func current(info: [String: Any], environment: [String: String]) -> ParaAirCloudTransportPolicy {
        var allowed = (info["ParaAirCloudAllowLoopbackHTTP"] as? Bool) == true
        #if DEBUG
        if environment["PARAAIR_CLOUD_ALLOW_LOOPBACK_HTTP"] == "1" { allowed = true }
        #endif
        return ParaAirCloudTransportPolicy(allowsLoopbackHTTP: allowed)
    }

    /// https with a host, or (when allowed) `http://127.0.0.1:<port>`; never
    /// credentials, a query or a fragment; the path is empty or "/".
    public func validate(_ url: URL) throws {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, c.percentEncodedPath.isEmpty || c.percentEncodedPath == "/",
              (c.scheme == "https" && !(c.host ?? "").isEmpty)
                || (allowsLoopbackHTTP && c.scheme == "http" && c.host == "127.0.0.1" && c.port != nil) else {
            throw DriveError(EACCES, "This ParaAir build can’t reach that service address")
        }
    }
}

public enum ParaAirCloudIssuer {
    /// Syntactic only and independent of the build's transport policy:
    /// `https://host[:port]` or `http://127.0.0.1:port`, with no trailing slash.
    public static func validate(_ value: String) throws -> URL {
        let pattern = "^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$|^http://127\\.0\\.0\\.1:[0-9]{2,5}$"
        guard value.utf8.count <= 300, value.range(of: pattern, options: .regularExpression) != nil,
              let url = URL(string: value), let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = c.host, !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(".."),
              c.port.map({ (1...65535).contains($0) }) ?? true, c.percentEncodedPath.isEmpty else {
            throw DriveError(EINVAL, "Invalid ParaAir Cloud service address")
        }
        return url
    }
}

public enum ParaAirCloudConfiguration {
    /// Production ParaAir Cloud service origin used on platforms without a macOS Info.plist bundle.
    public static let defaultServiceURL = URL(string: "https://cloud.parafield.ai")!

    /// Platform prefix sent in `X-ParaAir-Client: <platform>/<version>`.
    public static var clientPlatform: String {
        #if os(Windows)
        return "win"
        #elseif os(Linux)
        return "linux"
        #else
        return "mac"
        #endif
    }

    /// Public OAuth client identifier. On macOS this is always `paraair-macos`. On Windows/Linux
    /// it currently defaults to `paraair-macos` for compatibility with live `cloud.parafield.ai`
    /// until `paraair-windows` / `paraair-linux` are enabled on the service, and can be overridden
    /// via `PARAAIR_CLOUD_CLIENT_ID`.
    public static var clientID: String {
        #if os(macOS)
        return "paraair-macos"
        #else
        if let override = ProcessInfo.processInfo.environment["PARAAIR_CLOUD_CLIENT_ID"],
           !override.isEmpty, override.count <= 64,
           override.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil {
            return override
        }
        return "paraair-macos"
        #endif
    }

    /// Full `X-ParaAir-Client` header value: `mac/<version>` on macOS. Windows sends `win/<version>` once the service
    /// accepts it (`serviceAcceptsWindowsHeader`), so the service's version floors can stop a broken Windows build too
    /// (audit 2026-12-15 AB-2). Linux, which ships nothing yet, sends none.
    public static var clientHeader: String? {
        clientHeader(platform: clientPlatform, version: clientVersion, environment: ProcessInfo.processInfo.environment)
    }

    /// Whether `cloud.parafield.ai` accepts `X-ParaAir-Client: win/<version>`. Its `checkClient` refuses every prefix but
    /// `mac/` with 400 and accepts a request without the header, so until the service change that accepts `win/` (with
    /// its own Windows version floor) is deployed, Windows sends none. Turn this on in the release after that deploy.
    static let serviceAcceptsWindowsHeader = false

    /// Off macOS, `PARAAIR_CLOUD_CLIENT_HEADER` replaces the header for testing against another service build: `none` or
    /// empty sends none, `auto` sends this build's own `<platform>/<version>`, anything else is sent as given.
    static func clientHeader(platform: String, version: String, environment: [String: String],
                             windowsAccepted: Bool = serviceAcceptsWindowsHeader) -> String? {
        let own = "\(platform)/\(version)"
        if platform != "mac", let override = environment["PARAAIR_CLOUD_CLIENT_HEADER"] {
            if override.lowercased() == "none" || override.isEmpty { return nil }
            return override.lowercased() == "auto" ? own : override
        }
        if platform == "mac" || (platform == "win" && windowsAccepted) { return own }
        return nil
    }

    public static let scopes = ["drive", "offline_access"]
    public static let chunkSize = 4_194_304
    static let developerOverrideFile = "paraair-cloud-service.json"
    /// Idle timeout of a request unless it asks for another (`ParaAirCloudHTTP.Request.timeout`).
    static let requestTimeout: TimeInterval = 30
    /// Idle timeout of a chunk PUT. The service stops a PUT whose body hasn't moved for 60 s and then frees the chunk
    /// (cloud `B2Store.putIdleTimeoutMs`), so the Mac waits longer than that: when it gives up, the service has too, and a
    /// new PUT of the chunk isn't refused as busy. A slow or buffering uplink can hold a 4 MiB body well past 30 s.
    static let chunkUploadTimeout: TimeInterval = 75
    /// The longest the client waits out a run of `chunk_busy` answers, and the cap on its busy-retry backoff. The service's
    /// own lease after a PUT that stopped without an answer is shorter (`LEASE_MS`, 15 s; 90 s for a slow PUT): see
    /// `ParaAirCloudBackend.serviceChunkLease`.
    static let chunkLease: TimeInterval = 120

    /// Sent as `X-ParaAir-Client: mac/<version>` (or `win/<version>`). The service accepts `major[.minor[.patch]]` (up to 6 digits each) and
    /// refuses anything older than its `MIN_CLIENT_VERSION` (426 `client_too_old`), comparing the three numbers in order.
    /// Every 0.1.0 alpha sent `mac/0.1.0`, so the service couldn't tell them apart. The third number is now the build
    /// (`CFBundleVersion`), which grows with every release whatever the marketing version: `mac/0.1.72` is 0.1.x build
    /// 72, and `MIN_CLIENT_VERSION=0.1.73` refuses that build and every earlier alpha. Without a build of up to 6 digits
    /// the marketing version is sent as before; anything else is sent as `dev`, which only a dev-mode service accepts.
    public static var clientVersion: String { clientVersion(info: VersionInfo.current) }

    /// The Info.plist values `clientVersion` reads: the main bundle's, unless a test set others to check the header
    /// that requests really carry.
    enum VersionInfo {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var replacement: [String: String]?
        #if os(Windows)
        static var current: [String: Any] { lock.withLock { replacement } ?? executable }
        /// Windows has no Info.plist: the executable's VERSIONINFO, read once.
        private static let executable: [String: String] = windowsInfo(productVersion: ParaAirCloudConfiguration.windowsProductVersion())
        #else
        static var current: [String: Any] { lock.withLock { replacement } ?? Bundle.main.infoDictionary ?? [:] }
        #endif
        static func replace(_ value: [String: String]?) { lock.withLock { replacement = value } }

        /// The Info.plist keys `clientVersion(info:)` reads, from a Windows executable's four-part product version.
        /// `scripts/windows/build.ps1` writes the release's major.minor.patch and then the build number, the commit count
        /// (as the Mac's `CFBundleVersion`), for every build: `0.1.0-alpha.23` built at commit 140 is 0.1.0.140 and
        /// sends `win/0.1.140`, and every later build sends a larger version whatever its marketing or prerelease
        /// number. A fourth number of 0 (a hand build without git history) sends the first three. No VERSIONINFO (a
        /// plain `swift build`) is `dev`, as on the Mac.
        static func windowsInfo(productVersion: [Int]?) -> [String: String] {
            guard let v = productVersion, v.count == 4, v.allSatisfy({ (0...65_535).contains($0) }) else { return [:] }
            var info = ["CFBundleShortVersionString": "\(v[0]).\(v[1]).\(v[2])"]
            if v[3] > 0 { info["CFBundleVersion"] = "\(v[3])" }
            return info
        }
    }

    #if os(Windows)
    /// The running executable's VERSIONINFO product version (`VS_FIXEDFILEINFO`), or nil without one.
    fileprivate static func windowsProductVersion() -> [Int]? {
        var path = [WCHAR](repeating: 0, count: 32_768)
        let length = Int(GetModuleFileNameW(nil, &path, DWORD(path.count)))
        guard length > 0, length < path.count else { return nil }
        var ignored: DWORD = 0
        let size = GetFileVersionInfoSizeW(path, &ignored)
        guard size > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: Int(size))
        return data.withUnsafeMutableBytes { raw -> [Int]? in
            guard GetFileVersionInfoW(path, 0, size, raw.baseAddress) else { return nil }
            var value: LPVOID?
            var valueLength: UINT = 0
            let root = Array("\\".utf16) + [0]
            guard VerQueryValueW(raw.baseAddress, root, &value, &valueLength), let block = value,
                  Int(valueLength) >= MemoryLayout<VS_FIXEDFILEINFO>.size else { return nil }
            let fixed = block.assumingMemoryBound(to: VS_FIXEDFILEINFO.self).pointee
            guard fixed.dwSignature == 0xFEEF_04BD else { return nil }
            return [Int(fixed.dwProductVersionMS >> 16), Int(fixed.dwProductVersionMS & 0xFFFF),
                    Int(fixed.dwProductVersionLS >> 16), Int(fixed.dwProductVersionLS & 0xFFFF)]
        }
    }
    #endif

    static func clientVersion(info: [String: Any]) -> String {
        guard let marketing = info["CFBundleShortVersionString"] as? String,
              marketing.range(of: "^[0-9]{1,6}(\\.[0-9]{1,6}){0,2}$", options: .regularExpression) != nil else { return "dev" }
        guard let build = (info["CFBundleVersion"] as? String).flatMap({ $0.range(of: "^[0-9]{1,6}$", options: .regularExpression) == nil ? nil : Int($0) })
        else { return marketing }
        let parts = marketing.split(separator: ".").compactMap { Int($0) }
        return "\(parts[0]).\(parts.count > 1 ? parts[1] : 0).\(build)"
    }

    /// The developer override `<stateRoot>/paraair-cloud-service.json` is read only
    /// when the policy allows loopback HTTP; otherwise Info.plist `ParaAirCloudBaseURL`;
    /// on Windows and Linux (which have no Info.plist bundle), falls back to `PARAAIR_CLOUD_BASE_URL`
    /// and then `defaultServiceURL` (`https://cloud.parafield.ai`).
    public static func baseURL(stateRoot: URL, policy: ParaAirCloudTransportPolicy = .current,
                               info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> URL? {
        if policy.allowsLoopbackHTTP, let override = developerBaseURL(stateRoot: stateRoot, policy: policy) { return override }
        if let value = info["ParaAirCloudBaseURL"] as? String, let url = try? ParaAirCloudIssuer.validate(value),
           (try? policy.validate(url)) != nil {
            return url
        }
        #if !os(macOS)
        if let envValue = ProcessInfo.processInfo.environment["PARAAIR_CLOUD_BASE_URL"],
           let url = try? ParaAirCloudIssuer.validate(envValue),
           (try? policy.validate(url)) != nil {
            return url
        }
        return defaultServiceURL
        #else
        return nil
        #endif
    }

    public static func saveDeveloperBaseURL(_ url: URL, stateRoot: URL, policy: ParaAirCloudTransportPolicy) throws {
        guard policy.allowsLoopbackHTTP else { throw DriveError(EACCES, "This ParaAir build has no developer service address") }
        let issuer = try ParaAirCloudIssuer.validate(url.absoluteString)
        try policy.validate(issuer)
        try DurableIO.directory(stateRoot)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try DurableIO.write(encoder.encode(["baseURL": issuer.absoluteString]), to: stateRoot.appendingPathComponent(developerOverrideFile))
    }

    public static func oauthConfiguration(issuer: URL, policy: ParaAirCloudTransportPolicy) throws -> OAuthConfiguration {
        let issuer = try ParaAirCloudIssuer.validate(issuer.absoluteString)
        try policy.validate(issuer)
        return try OAuthConfiguration(authorizationEndpoint: issuer.appendingPathComponent("oauth/authorize"),
                                      tokenEndpoint: issuer.appendingPathComponent("oauth/token"), clientID: clientID,
                                      redirectURI: URL(string: "http://127.0.0.1:0/oauth/callback")!, scopes: scopes,
                                      expectedIssuer: issuer, allowsLoopbackHTTP: policy.allowsLoopbackHTTP)
    }

    private static func developerBaseURL(stateRoot: URL, policy: ParaAirCloudTransportPolicy) -> URL? {
        let file = stateRoot.appendingPathComponent(developerOverrideFile)
        guard let info = try? PlatformFS.lstatInfo(file), info.isRegular, info.size <= 4096,
              let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode([String: String].self, from: data)["baseURL"],
              let url = try? ParaAirCloudIssuer.validate(value), (try? policy.validate(url)) != nil else { return nil }
        return url
    }
}
