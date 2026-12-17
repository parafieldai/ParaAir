import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

/// A ParaAir Cloud client on the process's hardened URLSession for its configuration. Requests never follow
/// redirects, never use cookies, caches or stored credentials, and responses are
/// bounded. Blocking callers use `sendSync`; never call it from the main queue
/// of the app or from the delegate queue.
public final class ParaAirCloudHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public struct Request: Sendable {
        public var method: String
        /// Begins with "/"; only unreserved URL characters. Queries go in `query`.
        public var path: String
        public var query: [URLQueryItem] = []
        public var headers: [String: String] = [:]
        public var body: Data? = nil
        public var maxResponseBytes = 4 << 20
        /// Route template for logs, for example "GET /v1/drives/{d}/stat". Paths are never logged.
        public var route: String? = nil
        /// Idle timeout instead of the default (the configuration's, at most 30 s): shorter for calls on
        /// latency-sensitive queues, longer (up to `ParaAirCloudConfiguration.chunkUploadTimeout`) for chunk uploads.
        public var timeout: TimeInterval? = nil
        /// Stops the request when cancelled (ECANCELED); one started after the cancel is never sent.
        var cancellation: ParaAirCloudCancellation? = nil
        public init(method: String, path: String, query: [URLQueryItem] = [], headers: [String: String] = [:],
                    body: Data? = nil, maxResponseBytes: Int = 4 << 20, route: String? = nil) {
            self.method = method; self.path = path; self.query = query; self.headers = headers
            self.body = body; self.maxResponseBytes = maxResponseBytes; self.route = route
        }
    }
    public struct Response: Sendable {
        public let status: Int
        /// Header names are lowercased.
        public let headers: [String: String]
        public let body: Data
        public init(status: Int, headers: [String: String], body: Data) { self.status = status; self.headers = headers; self.body = body }
        public var requestID: String? { headers["x-request-id"].flatMap(ParaAirCloudErrorMap.validRequestID) }
    }

    public let baseURL: URL
    let policy: ParaAirCloudTransportPolicy
    /// The idle timeout of a request that doesn't ask for another: the configuration's, at most 30 s.
    let defaultTimeout: TimeInterval
    /// Fail-fast window after an offline-class transport failure; tests shorten it.
    var offlineBackoffInterval: TimeInterval = 5
    /// What the service said about this version of ParaAir; a refused call gets its 426 again without the network.
    var versionGate: ParaAirCloudVersionGate = .shared
    /// The shared session's delegate queue (`SharedSession`), also this client's path monitor's.
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let shared: SharedSession
    private var session: URLSession { shared.session }
    private var pending: [Int: Pending] = [:]
    private var closed = false
    private var offlineUntil: Date?
    private var probeInFlight = false
    private var monitor: PlatformPathMonitor?
    private var lastPathSatisfied: Bool?
    private static let logger = PlatformLogger(subsystem: "dev.streamdrive.cloud", category: "http")
    private static let signposter = PlatformSignposter(subsystem: "dev.streamdrive.cloud", category: "http")

    private final class Pending {
        let limit: Int
        let route: String
        /// For the version gate; never logged.
        let path: String
        let probe: Bool
        var cancellation: ParaAirCloudCancellation?
        /// For `invalidate`, which cancels only this client's requests on the shared session.
        weak var task: URLSessionTask?
        let started = DispatchTime.now()
        var response: HTTPURLResponse?
        var body = Data()
        var completion: ((Result<Response, DriveError>) -> Void)?
        /// Keeps the client alive until every started request has completed.
        var owner: ParaAirCloudHTTP?
        let signpost: PlatformSignposter.IntervalState
        init(limit: Int, route: String, path: String, probe: Bool, signpost: PlatformSignposter.IntervalState,
             completion: @escaping (Result<Response, DriveError>) -> Void) {
            self.limit = limit; self.route = route; self.path = path; self.probe = probe; self.signpost = signpost; self.completion = completion
        }
    }

    /// One URLSession per URL configuration object in the process, shared by every client made from it: each ParaAir
    /// Cloud session (every state folder and account, the renewal sweep, the plan summary, another folder's storage
    /// step) sends through the same pool of kept-alive connections instead of opening (and verifying) a new TLS
    /// connection for each short-lived client. Each client keeps its own requests, offline backoff and version gate;
    /// this only routes the session's callbacks to the client that started the task. It lives while its configuration
    /// does (the app's lives for the process).
    private final class SharedSession: NSObject, URLSessionDataDelegate {
        weak var configuration: URLSessionConfiguration?
        let queue = DispatchQueue(label: "dev.streamdrive.cloud.http")
        private(set) var session: URLSession!
        private let lock = NSLock()
        private struct Owner { weak var client: ParaAirCloudHTTP? }
        private var owners: [Int: Owner] = [:]

        init(configuration: URLSessionConfiguration, hardened: URLSessionConfiguration) {
            self.configuration = configuration
            super.init()
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue; delegateQueue.maxConcurrentOperationCount = 1
            session = URLSession(configuration: hardened, delegate: self, delegateQueue: delegateQueue)
        }

        func register(_ task: URLSessionTask, to client: ParaAirCloudHTTP) {
            lock.lock(); owners[task.taskIdentifier] = Owner(client: client); lock.unlock()
        }
        private func owner(_ task: URLSessionTask, finished: Bool = false) -> ParaAirCloudHTTP? {
            lock.lock(); defer { lock.unlock() }
            return finished ? owners.removeValue(forKey: task.taskIdentifier)?.client : owners[task.taskIdentifier]?.client
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let owner = owner(dataTask) else { completionHandler(.cancel); return }
            owner.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner(dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let owner = owner(task) else { completionHandler(nil); task.cancel(); return }
            owner.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner(task, finished: true)?.urlSession(session, task: task, didCompleteWithError: error)
        }
    }
    private static let sharedSessionsLock = NSLock()
    private static var sharedSessions: [ObjectIdentifier: SharedSession] = [:]

    /// The process's session for `configuration`; the identifier of a configuration that died may name a new one, so
    /// its session is let go (after its last task) when it is found dead.
    private static func sharedSession(for configuration: URLSessionConfiguration,
                                      hardened: () -> URLSessionConfiguration) -> SharedSession {
        sharedSessionsLock.lock(); defer { sharedSessionsLock.unlock() }
        for (key, entry) in sharedSessions where entry.configuration == nil {
            entry.session.finishTasksAndInvalidate()
            sharedSessions[key] = nil
        }
        let key = ObjectIdentifier(configuration)
        if let existing = sharedSessions[key], existing.configuration === configuration { return existing }
        let made = SharedSession(configuration: configuration, hardened: hardened())
        sharedSessions[key] = made
        return made
    }

    public init(baseURL: URL, policy: ParaAirCloudTransportPolicy = .current, configuration: URLSessionConfiguration = .ephemeral) throws {
        let issuer = try ParaAirCloudIssuer.validate(baseURL.absoluteString)
        try policy.validate(issuer)
        self.baseURL = issuer; self.policy = policy
        let defaultTimeout = min(configuration.timeoutIntervalForRequest, ParaAirCloudConfiguration.requestTimeout)
        self.defaultTimeout = defaultTimeout
        shared = Self.sharedSession(for: configuration) {
            let config = configuration.copy() as! URLSessionConfiguration
            config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
            config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            #if canImport(Darwin)
            config.waitsForConnectivity = false
            #endif
            // URLSession applies the shorter of the session's and the request's timeout, so the session allows the longest
            // any request asks for and every request sets its own (`start`).
            config.timeoutIntervalForRequest = max(defaultTimeout, ParaAirCloudConfiguration.chunkUploadTimeout)
            config.timeoutIntervalForResource = min(config.timeoutIntervalForResource, 600)
            config.httpMaximumConnectionsPerHost = 8
            return config
        }
        queue = shared.queue
        super.init()
        self.monitor = PlatformPathMonitor(queue: queue) { [weak self] satisfied in
            self?.pathChanged(satisfied: satisfied)
        }
    }
    /// The shared session stays for the other clients; every request of this one has completed (each holds it).
    deinit { monitor?.cancel() }

    /// The URLSession every request of this client goes through, shared with every client made from the same
    /// configuration object (tests check it).
    var urlSession: URLSession { session }

    /// A copy of this session's configuration (proxies, protocol classes), for a connection that needs its own session.
    var configuration: URLSessionConfiguration { session.configuration }

    public func sendSync(_ request: Request, bearer: String?) throws -> Response {
        if Self.forbidsMainThread { dispatchPrecondition(condition: .notOnQueue(.main)) }
        dispatchPrecondition(condition: .notOnQueue(queue))
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let task = start(request, bearer: bearer) { box.result = $0; semaphore.signal() }
        if semaphore.wait(timeout: .now() + 605) == .timedOut {
            task?.cancel()
            fail(task, DriveError(ETIMEDOUT, "ParaAir Cloud did not respond in time", disposition: .ambiguous))
            semaphore.wait()
        }
        return try box.result!.get()
    }

    public func send(_ request: Request, bearer: String?) async throws -> Response {
        let holder = TaskHolder()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Response, Error>) in
                holder.set(start(request, bearer: bearer) { continuation.resume(with: $0.mapError { $0 as Error }) })
            }
        }, onCancel: { holder.cancel() })
    }

    /// Cancels in-flight requests (they fail with EBADF) and rejects later calls with EBADF. Only this client's: the
    /// URLSession is shared.
    public func invalidate() {
        lock.lock(); closed = true; let running = pending.values.compactMap(\.task); lock.unlock()
        monitor?.cancel()
        for task in running { task.cancel() }
    }

    /// Strict query encoding: only `A–Z a–z 0–9 - . _ ~ /` stay literal; "+" is always %2B.
    static func encodeQuery(_ items: [URLQueryItem]) -> String {
        items.map { encodeComponent($0.name) + "=" + encodeComponent($0.value ?? "") }.joined(separator: "&")
    }
    static func encodeComponent(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if isUnreservedOrSlash(byte) { out.unicodeScalars.append(Unicode.Scalar(byte)) }
            else { out += "%" + String(byte, radix: 16, uppercase: true).leftPadded(to: 2) }
        }
        return out
    }
    /// `A–Z a–z 0–9 - . _ ~ /`, by byte. These checks don't use CharacterSet: in alpha.4's app (build 35) a static
    /// CharacterSet refused the constant path "/v1/me", which a test process accepted (fix/cloud-sign-in-state-folder).
    static func isUnreservedOrSlash(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E || byte == 0x2F
    }
    /// Nil for a path the client may send: it begins with one "/", has only unreserved characters and "/", and no
    /// "/../". Otherwise which rule it breaks, for the log: never the path itself.
    static func pathProblem(_ path: String) -> String? {
        let bytes = Array(path.utf8)
        guard bytes.first == 0x2F else { return "path doesn't start with / (\(bytes.count) bytes)" }
        if bytes.count > 1, bytes[1] == 0x2F { return "path starts with //" }
        if let index = bytes.firstIndex(where: { !isUnreservedOrSlash($0) }) {
            return "path byte \(index) of \(bytes.count) is 0x\(String(bytes[index], radix: 16, uppercase: true).leftPadded(to: 2))"
        }
        if path.contains("/../") || path.hasSuffix("/..") { return "path has /../" }
        return nil
    }
    /// The app's main thread must never wait on the network; the CLI and tests may.
    static var forbidsMainThread: Bool { ParaAirBundle.isApp }
    static let offlineClass: Set<Int32> = [ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNREFUSED, ECONNRESET, ETIMEDOUT, ENOTCONN]

    /// True while requests fail fast because the service looked unreachable.
    var inOfflineBackoff: Bool {
        lock.lock(); defer { lock.unlock() }
        return offlineUntil.map { Date() < $0 || probeInFlight } ?? false
    }

    private final class ResultBox: @unchecked Sendable { var result: Result<Response, DriveError>? }
    private final class TaskHolder: @unchecked Sendable {
        private let lock = NSLock(); private var task: URLSessionTask?; private var cancelled = false
        func set(_ task: URLSessionTask?) {
            lock.lock(); self.task = task; let cancel = cancelled; lock.unlock()
            if cancel { task?.cancel() }
        }
        func cancel() { lock.lock(); cancelled = true; let task = self.task; lock.unlock(); task?.cancel() }
    }

    @discardableResult
    private func start(_ request: Request, bearer: String?, completion: @escaping (Result<Response, DriveError>) -> Void) -> URLSessionTask? {
        let route = request.route ?? request.method
        // A request refused before it is sent names the check that refused it, in the log and the message, never a
        // value: such a refusal leaves no other trace.
        func refuse(_ check: String) -> URLSessionTask? {
            Self.logger.error("\(public: route) refused before sending: \(public: check)")
            completion(.failure(DriveError(EINVAL, "Invalid ParaAir Cloud request (\(check))", disposition: .attemptNotDispatched)))
            return nil
        }
        if let problem = Self.pathProblem(request.path) { return refuse(problem) }
        guard request.method.range(of: "^[A-Z]{3,7}$", options: .regularExpression) != nil else { return refuse("method") }
        guard request.maxResponseBytes > 0 else { return refuse("size") }
        if let bearer, !Self.validBearer(bearer) { return refuse(Self.bearerProblem(bearer)) }
        let query = request.query.isEmpty ? "" : "?" + Self.encodeQuery(request.query)
        guard let url = URL(string: baseURL.absoluteString + request.path + query) else { return refuse("address") }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = min(request.timeout ?? defaultTimeout, session.configuration.timeoutIntervalForRequest)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let clientHeader = ParaAirCloudConfiguration.clientHeader {
            urlRequest.setValue(clientHeader, forHTTPHeaderField: "X-ParaAir-Client")
        }
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if let bearer { urlRequest.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        }
        lock.lock()
        if closed {
            lock.unlock()
            completion(.failure(DriveError(EBADF, "The ParaAir Cloud connection is closed", disposition: .attemptNotDispatched))); return nil
        }
        if request.cancellation?.isCancelled == true {
            lock.unlock()
            completion(.failure(ParaAirCloudCancellation.stopped(disposition: .attemptNotDispatched))); return nil
        }
        // The service refused this version: the same answer, without asking again until the gate lets a call through.
        if !versionGate.admits(baseURL, path: request.path) {
            lock.unlock()
            Self.logger.debug("\(public: route) 426 without sending: this version is refused")
            completion(.success(ParaAirCloudVersionGate.refusedResponse)); return nil
        }
        var probe = false
        if let until = offlineUntil {
            if Date() < until || probeInFlight {
                lock.unlock()
                completion(.failure(DriveError(ENETDOWN, "ParaAir Cloud is unreachable; retrying shortly", disposition: .attemptNotDispatched)))
                return nil
            }
            probeInFlight = true; probe = true
        }
        let task = session.dataTask(with: urlRequest)
        let state = Self.signposter.beginInterval("request")
        let entry = Pending(limit: request.maxResponseBytes, route: route, path: request.path, probe: probe, signpost: state, completion: completion)
        entry.owner = self
        entry.cancellation = request.cancellation
        entry.task = task
        pending[task.taskIdentifier] = entry
        shared.register(task, to: self)
        lock.unlock()
        // A cancel from here on cancels the task, before or after it starts; its completion reports ECANCELED.
        request.cancellation?.register(task)
        task.resume()
        return task
    }

    private static func validBearer(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }
    /// Which rule a token breaks, for the log: its shape only, never its characters.
    static func bearerProblem(_ value: String) -> String {
        if value.isEmpty { return "token empty" }
        if value.utf8.count > 4096 { return "token longer than 4096 bytes" }
        if value.utf8.contains(where: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0a || $0 == 0x0d }) { return "token has whitespace (\(value.utf8.count) bytes)" }
        if value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }) { return "token has control characters (\(value.utf8.count) bytes)" }
        return "token has non-ASCII characters (\(value.utf8.count) bytes)"
    }

    private func take(_ task: URLSessionTask?) -> Pending? {
        guard let task else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let state = pending.removeValue(forKey: task.taskIdentifier), state.completion != nil else { return nil }
        state.cancellation?.unregister(task)
        return state
    }

    private func finish(_ state: Pending, _ result: Result<Response, DriveError>) {
        lock.lock()
        switch result {
        case .success:
            offlineUntil = nil; probeInFlight = false
        case .failure(let error):
            // Only connection-level failures (the request never reached the service) mean "offline".
            if error.disposition == .attemptNotDispatched, Self.offlineClass.contains(error.code) {
                offlineUntil = Date().addingTimeInterval(offlineBackoffInterval)
            }
            if state.probe { probeInFlight = false }
        }
        let completion = state.completion; state.completion = nil; state.owner = nil
        lock.unlock()
        if case .success(let response) = result { versionGate.answered(baseURL, path: state.path, status: response.status) }
        Self.signposter.endInterval("request", state.signpost)
        let milliseconds = (DispatchTime.now().uptimeNanoseconds - state.started.uptimeNanoseconds) / 1_000_000
        switch result {
        case .success(let response):
            Self.logger.debug("\(public: state.route) \(public: response.status) \(public: milliseconds)ms \(public: response.requestID ?? "-")")
        case .failure(let error):
            Self.logger.notice("\(public: state.route) failed errno \(public: error.code) after \(public: milliseconds)ms")
        }
        completion?(result)
    }

    private func fail(_ task: URLSessionTask?, _ error: DriveError) {
        guard let state = take(task) else { return }
        finish(state, .failure(error))
    }

    private func pathChanged(satisfied: Bool) {
        lock.lock()
        if satisfied, lastPathSatisfied == false { offlineUntil = nil; probeInFlight = false }
        lastPathSatisfied = satisfied
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let state = pending[dataTask.taskIdentifier]
        lock.unlock()
        guard let state else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); fail(dataTask, DriveError(EIO, "ParaAir Cloud returned an invalid response", disposition: .ambiguous)); return
        }
        guard http.expectedContentLength <= Int64(state.limit) else {
            completionHandler(.cancel); fail(dataTask, DriveError(EIO, "ParaAir Cloud response exceeded the permitted size", disposition: .ambiguous)); return
        }
        lock.lock(); state.response = http; lock.unlock()
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let state = pending[dataTask.taskIdentifier] else { lock.unlock(); return }
        let oversized = data.count > state.limit - state.body.count
        if !oversized { state.body.append(data) }
        lock.unlock()
        if oversized {
            dataTask.cancel()
            fail(dataTask, DriveError(EIO, "ParaAir Cloud response exceeded the permitted size", disposition: .ambiguous))
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward a bearer token (or a request body) to another address.
        completionHandler(nil)
        task.cancel()
        fail(task, DriveError(EIO, "ParaAir Cloud returned an unexpected redirect", disposition: .ambiguous))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = take(task) else { return }
        if let error {
            // Cancelled by its token (an upload stopped on purpose), not by closing the client.
            if (error as? URLError)?.code == .cancelled, state.cancellation?.isCancelled == true {
                finish(state, .failure(ParaAirCloudCancellation.stopped(disposition: .ambiguous))); return
            }
            finish(state, .failure(ParaAirCloudErrorMap.transport(error))); return
        }
        lock.lock(); let response = state.response, body = state.body; lock.unlock()
        guard let response else { finish(state, .failure(DriveError(EIO, "ParaAir Cloud returned an invalid response", disposition: .ambiguous))); return }
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields { if let key = key as? String { headers[key.lowercased()] = String(describing: value) } }
        finish(state, .success(Response(status: response.statusCode, headers: headers, body: body)))
    }
}

/// Stops work on purpose: an upload whose file was deleted, or every call of a drive being unmounted. Cancelling
/// cancels the requests registered with it and with its children, wakes `wait`, and refuses requests started later.
/// Its own lock is never held while a task is cancelled, and it never takes the HTTP client's lock.
public final class ParaAirCloudCancellation: @unchecked Sendable {
    private let condition = NSCondition()
    private var cancelled = false
    private var tasks: [Int: URLSessionTask] = [:]
    private var children: [ObjectIdentifier: Weak] = [:]
    private struct Weak { weak var value: ParaAirCloudCancellation? }

    public init() {}

    /// The error of a request this stopped. Not sent: nothing reached the service. Cut off: it may have.
    static func stopped(disposition: CommitDisposition) -> DriveError {
        DriveError(ECANCELED, "The upload was stopped", disposition: disposition)
    }

    var isCancelled: Bool { condition.lock(); defer { condition.unlock() }; return cancelled }

    /// A token cancelled with this one (already cancelled if this one is) that can also be cancelled on its own.
    func child() -> ParaAirCloudCancellation {
        let made = ParaAirCloudCancellation()
        adopt(made)
        return made
    }

    /// A token cancelled with this one or with `other`, whichever is first.
    func child(alsoCancelledBy other: ParaAirCloudCancellation) -> ParaAirCloudCancellation {
        let made = child()
        other.adopt(made)
        return made
    }

    private func adopt(_ token: ParaAirCloudCancellation) {
        condition.lock()
        let already = cancelled
        if !already {
            children = children.filter { $0.value.value != nil }
            children[ObjectIdentifier(token)] = Weak(value: token)
        }
        condition.unlock()
        if already { token.cancel() }
    }

    private static let scopeKey = "dev.streamdrive.cloud.cancellation-scope"

    /// The token `withScope` set on this thread: ParaAir Cloud calls made inside it stop when it is cancelled, on top of
    /// their API's own token. The drive engine uses it to stop a readahead fetch the reader no longer needs, without a
    /// cancellation parameter on every storage backend.
    static var scoped: ParaAirCloudCancellation? { Thread.current.threadDictionary[scopeKey] as? ParaAirCloudCancellation }

    /// Runs `body` with `token` as this thread's `scoped` token.
    public static func withScope<T>(_ token: ParaAirCloudCancellation, _ body: () throws -> T) rethrows -> T {
        let values = Thread.current.threadDictionary, previous = values[scopeKey]
        values[scopeKey] = token
        defer { values[scopeKey] = previous }
        return try body()
    }

    public func cancel() {
        condition.lock()
        guard !cancelled else { condition.unlock(); return }
        cancelled = true
        let running = Array(tasks.values), descendants = children.values.compactMap(\.value)
        tasks = [:]; children = [:]
        condition.broadcast()
        condition.unlock()
        for task in running { task.cancel() }
        for child in descendants { child.cancel() }
    }

    /// Cancels `task` now if this is already cancelled, so its completion reports the stop.
    func register(_ task: URLSessionTask) {
        condition.lock()
        if cancelled { condition.unlock(); task.cancel(); return }
        tasks[task.taskIdentifier] = task
        condition.unlock()
    }

    func unregister(_ task: URLSessionTask) {
        condition.lock(); tasks[task.taskIdentifier] = nil; condition.unlock()
    }

    /// Runs `body` on another thread and waits for it, or until this is cancelled (ECANCELED, nothing sent): for a step
    /// that can block without a request of its own to cancel, such as a token refresh other callers share. A cancelled
    /// wait leaves `body` running to its end, and its result is dropped.
    func waitFor<T>(_ body: @escaping () throws -> T) throws -> T {
        let outcome = WaitOutcome<T>()
        condition.lock()
        if cancelled { condition.unlock(); throw Self.stopped(disposition: .attemptNotDispatched) }
        condition.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = Result { try body() }
            condition.lock(); outcome.value = result; condition.broadcast(); condition.unlock()
        }
        condition.lock(); defer { condition.unlock() }
        while outcome.value == nil, !cancelled { condition.wait() }
        if let value = outcome.value { return try value.get() }
        throw Self.stopped(disposition: .attemptNotDispatched)
    }

    /// Sleeps up to `seconds`; false when cancelled before or during the wait.
    func wait(_ seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(max(0, seconds))
        condition.lock(); defer { condition.unlock() }
        while !cancelled, Date() < deadline { _ = condition.wait(until: deadline) }
        return !cancelled
    }
}

/// What `ParaAirCloudCancellation.waitFor` waits for; guarded by the cancellation's condition.
private final class WaitOutcome<T>: @unchecked Sendable { var value: Result<T, Error>? }

/// UI code runs blocking ParaAir Cloud calls here so the cooperative pool never blocks.
public enum ParaAirCloudBlocking {
    private static let queue = DispatchQueue(label: "dev.streamdrive.cloud.blocking", qos: .userInitiated, attributes: .concurrent)
    public static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }
}

private extension String {
    func leftPadded(to width: Int) -> String { count >= width ? self : String(repeating: "0", count: width - count) + self }
}
