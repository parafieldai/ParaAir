import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if !canImport(Network)
/// Cross-platform IPv4 loopback TCP listener for PKCE OAuth callbacks on Windows (WinSock2)
/// and Linux (POSIX BSD sockets). Matches the exact security and HTTP parsing contract of
/// `LoopbackOAuthListener` on macOS: binds strictly to `127.0.0.1`, rejects requests over 16 KiB,
/// enforces GET HTTP/1.1 + Host + exact state, caps concurrent connections at 8, and closes cleanly.
final class SocketLoopbackOAuthListener: @unchecked Sendable {
    #if os(Windows)
    private typealias SocketHandle = SOCKET
    private static let invalidSocket: SocketHandle = INVALID_SOCKET
    #else
    private typealias SocketHandle = Int32
    private static let invalidSocket: SocketHandle = -1
    #endif

    private let queue = DispatchQueue(label: "dev.streamdrive.oauth.loopback")
    private let acceptQueue = DispatchQueue(label: "dev.streamdrive.oauth.loopback.accept")
    private let configuredURI: URL
    private let timeout: TimeInterval
    private var listenSocket: SocketHandle = SocketLoopbackOAuthListener.invalidSocket
    private var redirectURI: URL?
    private var state: String?
    private var callbackWaiter: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private var timer: DispatchWorkItem?
    private var activeClients: Set<SocketHandle> = []

    init(redirectURI: URL, timeout: TimeInterval) {
        self.configuredURI = redirectURI
        self.timeout = timeout
    }

    deinit {
        closeSocket(listenSocket)
        for client in activeClients { closeSocket(client) }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard self.result == nil else { continuation.resume(throwing: CancellationError()); return }
                guard self.listenSocket == Self.invalidSocket else { continuation.resume(throwing: OAuthError.alreadyInProgress); return }
                #if os(Windows)
                var wsa = WSADATA()
                guard WSAStartup(WORD(0x0202), &wsa) == 0 else {
                    self.finish(.failure(OAuthError.listenerFailed))
                    continuation.resume(throwing: OAuthError.listenerFailed)
                    return
                }
                #endif
                let sock = self.createAndBindLoopback(port: UInt16(self.configuredURI.port ?? 0))
                guard sock.handle != Self.invalidSocket, sock.boundPort > 0 else {
                    self.finish(.failure(OAuthError.listenerFailed))
                    continuation.resume(throwing: OAuthError.listenerFailed)
                    return
                }
                var components = URLComponents(url: self.configuredURI, resolvingAgainstBaseURL: false)!
                components.port = Int(sock.boundPort)
                guard let uri = components.url else {
                    self.closeSocket(sock.handle)
                    self.finish(.failure(OAuthError.listenerFailed))
                    continuation.resume(throwing: OAuthError.listenerFailed)
                    return
                }
                self.listenSocket = sock.handle
                self.redirectURI = uri
                let timer = DispatchWorkItem { [weak self] in self?.finish(.failure(OAuthError.timedOut)) }
                self.timer = timer
                self.queue.asyncAfter(deadline: .now() + self.timeout, execute: timer)
                continuation.resume(returning: uri)
                self.acceptQueue.async { [weak self] in self?.acceptLoop(sock.handle) }
            }
        }
    }

    func expect(state: String) async {
        await withCheckedContinuation { continuation in
            queue.async { self.state = state; continuation.resume() }
        }
    }

    func callback() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let result = self.result { continuation.resume(with: result) }
                else if self.callbackWaiter != nil { continuation.resume(throwing: OAuthError.alreadyInProgress) }
                else { self.callbackWaiter = continuation }
            }
        }
    }

    func cancel() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

    private func finish(_ result: Result<URL, Error>, preserving accepted: SocketHandle? = nil) {
        guard self.result == nil else { return }
        self.result = result
        timer?.cancel(); timer = nil
        let sock = listenSocket
        listenSocket = Self.invalidSocket
        closeSocket(sock)
        // Only shut the other connections down: each one's `handleClient` thread still owns its handle and closes it when
        // it returns. Closing it here would let that thread send its 400 reply to a handle the system may already have
        // given to a new socket, such as the token exchange's (audit 2026-12-15 OAUTH-4).
        for client in activeClients where client != accepted {
            shutdownSocket(client)
        }
        let waiter = callbackWaiter; callbackWaiter = nil
        waiter?.resume(with: result)
        state = nil
    }

    private func createAndBindLoopback(port: UInt16) -> (handle: SocketHandle, boundPort: UInt16) {
        #if os(Windows)
        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue)
        guard sock != INVALID_SOCKET else { return (INVALID_SOCKET, 0) }
        var exclusive: Int32 = 1
        let soExclusiveAddrUse: Int32 = ~Int32(SO_REUSEADDR)
        _ = withUnsafePointer(to: &exclusive) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<Int32>.size) {
                setsockopt(sock, SOL_SOCKET, soExclusiveAddrUse, $0, Int32(MemoryLayout<Int32>.size))
            }
        }
        var addr = sockaddr_in()
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_port = htons(port)
        addr.sin_addr.S_un.S_addr = htonl(0x7F00_0001) // 127.0.0.1
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(sock, 8) == 0 else {
            closesocket(sock)
            return (INVALID_SOCKET, 0)
        }
        var bound = sockaddr_in()
        var len = Int32(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard nameRes == 0 else { closesocket(sock); return (INVALID_SOCKET, 0) }
        return (sock, ntohs(bound.sin_port))
        #else
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard sock >= 0 else { return (-1, 0) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(sock, 8) == 0 else {
            close(sock)
            return (-1, 0)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard nameRes == 0 else { close(sock); return (-1, 0) }
        return (sock, UInt16(bigEndian: bound.sin_port))
        #endif
    }

    private func acceptLoop(_ sock: SocketHandle) {
        while true {
            let client = accept(sock, nil, nil)
            if client == Self.invalidSocket { break }
            var allow = false
            queue.sync {
                if self.result == nil && self.activeClients.count < 8 {
                    self.activeClients.insert(client)
                    allow = true
                }
            }
            if !allow {
                closeSocket(client)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(client)
            }
        }
    }

    private func handleClient(_ client: SocketHandle) {
        defer {
            let stillTracked = queue.sync { self.activeClients.remove(client) != nil }
            if stillTracked { closeSocket(client) }
        }
        let deadline = Date().addingTimeInterval(5)
        var bytes = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let marker = Data("\r\n\r\n".utf8)
        var boundary: Range<Data.Index>?
        while bytes.count <= 16_384 {
            let remainingMs = Int(deadline.timeIntervalSinceNow * 1000)
            if remainingMs <= 0 { break }
            setSocketTimeout(client, milliseconds: max(1, remainingMs))
            let n = recvBytes(client, buffer: &buf)
            if n <= 0 { break }
            bytes.append(contentsOf: buf[0..<n])
            if let range = bytes.range(of: marker) {
                boundary = range
                break
            }
        }
        var acceptedURL: URL?
        if let boundary, bytes.count <= 16_384 {
            acceptedURL = queue.sync { self.parseRequest(bytes, boundary: boundary) }
        }
        let accepted = acceptedURL != nil
        let body = accepted ? "Sign-in callback received. You may close this window.\n" : "This sign-in callback was not accepted.\n"
        let response = "HTTP/1.1 \(accepted ? "200 OK" : "400 Bad Request")\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\nConnection: close\r\n\r\n" + body
        sendAll(client, data: Data(response.utf8))
        if let url = acceptedURL {
            queue.async { self.finish(.success(url), preserving: client) }
        }
    }

    private func parseRequest(_ bytes: Data, boundary: Range<Data.Index>) -> URL? {
        guard result == nil, let redirectURI, let state, boundary.upperBound == bytes.endIndex,
              let header = String(data: bytes[..<boundary.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, first[0] == "GET", first[2] == "HTTP/1.1", first[1].hasPrefix("/"), !first[1].hasPrefix("//") else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { return nil }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, headers[name] == nil else { return nil }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["host"] == "127.0.0.1:\(redirectURI.port!)", headers["transfer-encoding"] == nil,
              headers["content-length"] == nil || headers["content-length"] == "0",
              let url = URL(string: "http://127.0.0.1:\(redirectURI.port!)" + first[1]),
              let values = try? oauthCallbackParameters(url, redirectURI: redirectURI, expectedState: state),
              (values["code"] != nil) != (values["error"] != nil),
              values["code"].map({ !$0.isEmpty && $0.utf8.count <= 8192 }) ?? true else { return nil }
        return url
    }

    private func setSocketTimeout(_ sock: SocketHandle, milliseconds: Int) {
        #if os(Windows)
        var timeout = DWORD(milliseconds)
        _ = withUnsafePointer(to: &timeout) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<DWORD>.size) {
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, $0, Int32(MemoryLayout<DWORD>.size))
            }
        }
        #else
        var tv = timeval(tv_sec: milliseconds / 1000, tv_usec: (milliseconds % 1000) * 1000)
        _ = withUnsafePointer(to: &tv) {
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        #endif
    }

    private func recvBytes(_ sock: SocketHandle, buffer: inout [UInt8]) -> Int {
        #if os(Windows)
        return buffer.withUnsafeMutableBytes { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            return Int(recv(sock, ptr, Int32(raw.count), 0))
        }
        #else
        return buffer.withUnsafeMutableBytes { raw in
            recv(sock, raw.baseAddress, raw.count, 0)
        }
        #endif
    }

    private func sendAll(_ sock: SocketHandle, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                #if os(Windows)
                let n = Int(send(sock, base.advanced(by: sent).assumingMemoryBound(to: CChar.self), Int32(raw.count - sent), 0))
                #else
                let n = send(sock, base.advanced(by: sent), raw.count - sent, Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func closeSocket(_ sock: SocketHandle) {
        guard sock != Self.invalidSocket else { return }
        shutdownSocket(sock)
        #if os(Windows)
        _ = closesocket(sock)
        #else
        _ = close(sock)
        #endif
    }

    /// Ends both directions but keeps the handle: a blocked `recv` returns and a `send` fails, on this socket only.
    private func shutdownSocket(_ sock: SocketHandle) {
        guard sock != Self.invalidSocket else { return }
        #if os(Windows)
        _ = shutdown(sock, SD_BOTH)
        #else
        _ = shutdown(sock, Int32(SHUT_RDWR))
        #endif
    }
}
#endif
