import Foundation
import Network

public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var endpoint: NWEndpoint

    public init(id: String, name: String, endpoint: NWEndpoint) {
        self.id = id; self.name = name; self.endpoint = endpoint
    }
}

/// Bonjour browser for Hosts (`bonjourServiceType`). onChange fires on the main queue.
public final class HostBrowser {
    public init() {}
    public var onChange: (([DiscoveredHost]) -> Void)?
    public func start() { fatalError("unimplemented") }
    public func stop() { fatalError("unimplemented") }
}

public enum SpeakerClientState: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case failed(String)
}

/// One TCP connection to a Host. All callbacks are delivered on `queue`.
///
/// Behaviour: TCP_NODELAY + keepalive; on ready sends `hello`; de-frames with WireFramer; any
/// protocol error → disconnect with .failed. `remoteHost` is the resolved peer address from
/// `connection.currentPath?.remoteEndpoint` (needed for UDP clock sync). Sends a ping every 2 s;
/// no bytes for 6 s → .failed("timeout").
public final class SpeakerClient {
    public init(queue: DispatchQueue, hello: HelloMsg) {
        self.queue = queue
        self.hello = hello
    }

    public let queue: DispatchQueue
    public let hello: HelloMsg

    public var onState: ((SpeakerClientState) -> Void)?
    public var onMessage: ((WireMessage) -> Void)?

    /// Resolved peer address once connected.
    public var remoteHost: NWEndpoint.Host? { fatalError("unimplemented") }

    public func connect(to endpoint: NWEndpoint) { fatalError("unimplemented") }
    public func disconnect() { fatalError("unimplemented") }
    public func send(_ message: WireMessage) { fatalError("unimplemented") }

    /// "192.168.1.5", "192.168.1.5:52740", "[fe80::1%en0]:52740", "macbook.local" → endpoint
    /// (default port AppConstants.tcpPort). nil if unparsable.
    public static func endpoint(fromManualAddress text: String) -> NWEndpoint? { fatalError("unimplemented") }
}
