import Foundation
import Network

public struct ConnectedSpeaker: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var status: StatusMsg?
    public var lastStatusAt: Date?

    public init(id: String, name: String, address: String, status: StatusMsg? = nil, lastStatusAt: Date? = nil) {
        self.id = id; self.name = name; self.address = address; self.status = status; self.lastStatusAt = lastStatusAt
    }
}

/// TCP server for Speakers. Advertises `bonjourServiceType` with `serviceName`.
///
/// Behaviour:
///  - NWListener on `port` (falls back to an ephemeral port if taken), TCP_NODELAY, keepalive.
///  - Per connection: wait for `hello` (close after 5 s without one, or on proto mismatch with a
///    `bye`). On hello — on the server's serial queue — send welcome, the latest timeline, the latest
///    nowPlaying, then a backlog of audio from the ring:
///    frames [max(ring.firstFrame, broadcastEnd - joinBacklogFrames), broadcastEnd), then add the
///    connection to the broadcast set so it receives every later chunk contiguously.
///  - Audio pump: a 10 ms timer on the serial queue sends ring frames [broadcastEnd, ring.writtenEnd)
///    in chunks of <= AppConstants.maxFramesPerChunk, encoded once and sent to all joined
///    connections. If ring.firstFrame > broadcastEnd (gap), jump broadcastEnd forward.
///  - Back-pressure: track unacknowledged bytes per connection; > 8 MB → send bye and close it.
///  - `status` messages update ConnectedSpeaker.status. `ping` is echoed back.
///  - onSpeakersChanged fires on the main queue on join/leave/status.
///  - Validates every message; protocol errors close only that connection.
public final class HostServer {
    public init(ring: RingBuffer, serviceName: String, sessionID: String, timePort: UInt16) {
        self.ring = ring
        self.serviceName = serviceName
        self.sessionID = sessionID
        self.timePort = timePort
    }

    public let ring: RingBuffer
    public let serviceName: String
    public let sessionID: String
    public let timePort: UInt16

    public var onSpeakersChanged: (([ConnectedSpeaker]) -> Void)?

    /// Start listening + advertising. Returns once the listener is set up (not necessarily ready).
    public func start(port: UInt16 = AppConstants.tcpPort) throws { fatalError("unimplemented") }
    public func stop() { fatalError("unimplemented") }

    /// Actual listening port once ready (nil before).
    public var listeningPort: UInt16? { fatalError("unimplemented") }

    /// Stores the message for future joiners and broadcasts it now. Thread-safe.
    public func updateTimeline(_ message: TimelineMsg) { fatalError("unimplemented") }
    /// Stores the message for future joiners and broadcasts it now. Thread-safe.
    public func updateNowPlaying(_ message: NowPlayingMsg) { fatalError("unimplemented") }

    /// Thread-safe snapshot.
    public var speakers: [ConnectedSpeaker] { fatalError("unimplemented") }
}
