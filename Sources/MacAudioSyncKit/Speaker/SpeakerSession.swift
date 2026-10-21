import Foundation
import Network

public struct SpeakerStatus: Equatable, Sendable {
    public var connection: SpeakerClientState
    public var hostName: String?
    public var clockSynced: Bool
    public var clockOffsetMs: Double?
    public var clockRttMs: Double?
    public var clockJitterMs: Double?
    public var clockSkewPpm: Double?
    public var render: RenderStats
    public var bufferedMs: Double
    public var nowPlaying: NowPlayingDisplay?

    public init(connection: SpeakerClientState = .idle, hostName: String? = nil, clockSynced: Bool = false,
                clockOffsetMs: Double? = nil, clockRttMs: Double? = nil, clockJitterMs: Double? = nil,
                clockSkewPpm: Double? = nil, render: RenderStats = RenderStats(), bufferedMs: Double = 0,
                nowPlaying: NowPlayingDisplay? = nil) {
        self.connection = connection; self.hostName = hostName; self.clockSynced = clockSynced
        self.clockOffsetMs = clockOffsetMs; self.clockRttMs = clockRttMs; self.clockJitterMs = clockJitterMs
        self.clockSkewPpm = clockSkewPpm; self.render = render; self.bufferedMs = bufferedMs; self.nowPlaying = nowPlaying
    }
}

/// Speaker role: connects to a Host, syncs the clock, receives the stream and plays it.
///
/// Behaviour (serial queue):
///  - connect(): SpeakerClient(hello) → on `welcome`: fresh RingBuffer attached to output,
///    TimeSyncClient(host: client.remoteHost, port: welcome.timePort) started.
///  - timeline / clock updates → output.publish(segments, clock: estimate) once the clock is
///    converged; until then publish [] (silence).
///  - audio chunks → ring.write. Every 1 s send `status` to the Host.
///  - Connection loss: stop clock client, publish [], keep retrying every 2 s until disconnect().
///  - onStatus on the main queue at ~4 Hz while connected (and on every state change).
public final class SpeakerSession {
    public init(output: OutputEngine, deviceName: String = DeviceIdentity.name, deviceID: String = DeviceIdentity.id) {
        self.output = output
        self.deviceName = deviceName
        self.deviceID = deviceID
    }

    public let output: OutputEngine
    public let deviceName: String
    public let deviceID: String

    public var onStatus: ((SpeakerStatus) -> Void)?

    public func connect(to endpoint: NWEndpoint) { fatalError("unimplemented") }
    public func disconnect() { fatalError("unimplemented") }
    /// Thread-safe snapshot.
    public func status() -> SpeakerStatus { fatalError("unimplemented") }
}
