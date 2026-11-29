import Foundation
#if canImport(Network)
import Network
#endif

/// Thin network-path reachability observer. On macOS this wraps `NWPathMonitor`;
/// on Windows and Linux `ParaAirCloudHTTP`'s built-in offline backoff probe retries
/// automatically, so reachability hints are optional.
final class PlatformPathMonitor: @unchecked Sendable {
    #if canImport(Network)
    private let monitor = NWPathMonitor()
    #endif

    init(queue: DispatchQueue, onChange: @escaping @Sendable (Bool) -> Void) {
        #if canImport(Network)
        monitor.pathUpdateHandler = { path in onChange(path.status == .satisfied) }
        monitor.start(queue: queue)
        #else
        _ = queue
        _ = onChange
        #endif
    }

    func cancel() {
        #if canImport(Network)
        monitor.cancel()
        #endif
    }
}
