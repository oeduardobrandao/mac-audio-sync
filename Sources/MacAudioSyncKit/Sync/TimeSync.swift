import Foundation
import Network
import SyncCore

/// Host side: answers clock requests on a UDP port (kernel-timestamped), on its own thread.
public final class TimeSyncServer {
    public init() {}

    public private(set) var port: UInt16 = 0

    /// Opens the socket (port 0 = ephemeral) and starts the answering thread. Returns the bound port.
    @discardableResult
    public func start(port: UInt16 = 0) throws -> UInt16 {
        fatalError("unimplemented")
    }

    /// Stops the thread (returns within ~100 ms) and closes the socket. Idempotent.
    public func stop() {
        fatalError("unimplemented")
    }
}

public enum TimeSyncError: Error {
    case badAddress
    case socketFailed
}

/// Speaker side: polls the Host clock server on a dedicated thread and maintains a ClockEstimator.
/// Polls every 50 ms until converged (or for the first 2 s), then every 250 ms.
public final class TimeSyncClient {
    public init(host: NWEndpoint.Host, port: UInt16) {
        self.host = host
        self.port = port
    }

    public let host: NWEndpoint.Host
    public let port: UInt16

    /// Called on the client's internal thread after every accepted sample.
    public var onUpdate: ((ClockEstimate?, Bool) -> Void)?

    public func start() throws {
        fatalError("unimplemented")
    }

    /// Idempotent; returns after the polling thread has exited.
    public func stop() {
        fatalError("unimplemented")
    }

    /// Thread-safe snapshot.
    public var currentEstimate: ClockEstimate? {
        fatalError("unimplemented")
    }

    /// Thread-safe.
    public var isConverged: Bool {
        fatalError("unimplemented")
    }

    /// Convert an NWEndpoint host (IPv4, IPv6 incl. scope/interface, or a name resolved with
    /// getaddrinfo) to a socket address.
    public static func socketAddress(host: NWEndpoint.Host, port: UInt16) -> (sockaddr_storage, socklen_t)? {
        fatalError("unimplemented")
    }
}
