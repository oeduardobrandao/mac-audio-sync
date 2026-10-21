import Foundation

/// A producer of stream audio on the Host. Exactly one is active at a time.
public protocol HostSource: AnyObject {
    var kind: SourceKind { get }
    /// Called on `engine.queue`. Start producing (begin a segment, write frames via the engine).
    func activate(engine: HostEngine) throws
    /// Called on `engine.queue`. Stop producing and end any open segment
    /// (normally `engine.endOpenSegment(atHostNs: now + AppConstants.commandDelayNs)`).
    func deactivate()
}

/// Owns the Host side of a session: the stream ring (source of truth), the segment timeline,
/// the clock server, the Speaker server and (optionally) local playback.
///
/// Threading: all mutation happens on `queue`. Methods marked "thread-safe" hop onto it.
/// Methods marked "on queue" must be called from `queue` (sources run there).
///
/// Behaviour:
///  - start(): starts output (if any) and attaches `ring` to it, starts TimeSyncServer, then
///    HostServer(ring:serviceName:sessionID:timePort:). Publishes an empty timeline.
///  - Every segment change → prune (drop segments whose end is > 2 s in the past by the Host
///    clock; keep at most 8), then server.updateTimeline + output.publish(segments, clock: nil),
///    then onTimelineChanged on the main queue.
///  - Frames are always appended at `producedEnd` (= ring.writtenEnd ?? 0) so the stream stays
///    contiguous across segments and sources.
public final class HostEngine {
    public init(serviceName: String = DeviceIdentity.name, output: OutputEngine?, tcpPort: UInt16 = AppConstants.tcpPort) {
        self.serviceName = serviceName
        self.output = output
        self.tcpPort = tcpPort
    }

    public let serviceName: String
    public let output: OutputEngine?
    public let tcpPort: UInt16
    public let queue = DispatchQueue(label: "MacAudioSync.HostEngine", qos: .userInitiated)
    public let ring = RingBuffer()
    public let sessionID = UUID().uuidString

    public var onSpeakersChanged: (([ConnectedSpeaker]) -> Void)?
    public var onTimelineChanged: (() -> Void)?
    public var onNowPlayingChanged: ((NowPlayingMsg) -> Void)?
    public var onError: ((String) -> Void)?

    /// Thread-safe. Throws if the servers fail to start.
    public func start() throws { fatalError("unimplemented") }
    /// Thread-safe. Deactivates the source, ends the open segment, stops servers, detaches the ring.
    public func stop() { fatalError("unimplemented") }

    /// Thread-safe. false mutes local output (renderer keeps running so re-enabling is instant).
    public var playLocally: Bool {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }

    /// Thread-safe. Deactivates the current source then activates the new one (errors → onError,
    /// and the source stays nil).
    public func setSource(_ source: HostSource?) { fatalError("unimplemented") }
    /// Thread-safe snapshot.
    public var currentSource: HostSource? { fatalError("unimplemented") }

    /// Thread-safe snapshot of connected Speakers.
    public var speakers: [ConnectedSpeaker] { fatalError("unimplemented") }
    /// Thread-safe snapshot of the timeline.
    public var segments: [SegmentInfo] { fatalError("unimplemented") }
    /// Thread-safe snapshot.
    public var nowPlaying: NowPlayingMsg { fatalError("unimplemented") }

    // MARK: For sources

    /// Next frame index to be written (thread-safe).
    public var producedEnd: Int64 { ring.writtenEnd ?? 0 }

    /// On queue. The open segment, if any.
    public var openSegment: SegmentInfo? { fatalError("unimplemented") }

    /// On queue. Begins a new open segment. If one is open it is first ended at `startFrame`.
    /// startFrame defaults to producedEnd; anchorFrame defaults to Double(startFrame).
    @discardableResult
    public func beginSegment(startFrame: Int64? = nil, anchorFrame: Double? = nil, anchorHostNs: Int64,
                             framesPerSecond: Double) -> SegmentInfo { fatalError("unimplemented") }

    /// On queue. Ends the open segment at the frame heard at `hostNs`, clamped to
    /// [startFrame, producedEnd]. Returns the end frame (nil if nothing was open).
    @discardableResult
    public func endOpenSegment(atHostNs hostNs: Int64) -> Int64? { fatalError("unimplemented") }

    /// On queue. Ends the open segment exactly at `frame` (clamped as above).
    @discardableResult
    public func endOpenSegment(atFrame frame: Int64) -> Int64? { fatalError("unimplemented") }

    /// On queue. Re-anchor the open segment (live sources tracking a capture clock).
    public func reanchorOpenSegment(anchorFrame: Double, anchorHostNs: Int64, framesPerSecond: Double) {
        fatalError("unimplemented")
    }

    /// On queue. Appends interleaved stereo Float32 at producedEnd. Returns the start frame used.
    @discardableResult
    public func append(interleaved: UnsafePointer<Float>, frames: Int) -> Int64 { fatalError("unimplemented") }

    /// Thread-safe. Stores and broadcasts now-playing info (also onNowPlayingChanged on main).
    public func setNowPlaying(_ message: NowPlayingMsg) { fatalError("unimplemented") }
}
