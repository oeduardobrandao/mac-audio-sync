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
///    HostServer(ring:serviceName:sessionID:timePort:identity:pairingBudget:). Publishes an empty
///    timeline.
///  - stop() / setSource(): the outgoing source's audio ends at now + commandDelayNs at the latest,
///    with the renderer's edge fade on every device. stop() lets that end play out (blocking for at
///    most `maxStopWaitNs`, and only while something is still scheduled and someone listens) before
///    it stops the servers and detaches the ring.
///  - Every segment change → prune (drop segments whose end is > 2 s in the past by the Host
///    clock; keep at most 8, never the one heard now), then server.updateTimeline +
///    output.publish(segments, clock: nil), then onTimelineChanged on the main queue.
///  - A new segment never overlaps the previous one in time: if the previous one would still be
///    heard after the new one starts, it is ended (faded) where the new one starts.
///  - Frames are always appended at `producedEnd` (= ring.writtenEnd ?? 0) so the stream stays
///    contiguous across segments and sources.
///  - "Also play on this Mac" off sets `output.playbackSuppressed` (never the user's `muted`).
public final class HostEngine {
    /// `identity`: the Host's key for every Speaker handshake (the app passes its stored key; the
    /// default lasts for this engine only). `pairingBudget`: handed to every server this engine
    /// starts, so a restart doesn't refill it (the app passes one it keeps across engines).
    public init(serviceName: String = DeviceIdentity.name, output: OutputEngine?, tcpPort: UInt16 = AppConstants.tcpPort,
                identity: IdentityKey = IdentityKey.generate(), pairingBudget: PairingBudget = PairingBudget()) {
        self.serviceName = serviceName
        self.output = output
        self.tcpPort = tcpPort
        self.identity = identity
        self.pairingBudget = pairingBudget
        identityFingerprint = identity.fingerprint
        queue.setSpecific(key: queueKey, value: ())
    }

    public let serviceName: String
    public let output: OutputEngine?
    public let tcpPort: UInt16
    /// KeyFingerprint of the Host's key (see HostServer.identityFingerprint). Thread-safe.
    public let identityFingerprint: String
    /// See HostServer: what pairing exchanges spend, across this engine's servers.
    let pairingBudget: PairingBudget
    public let queue = DispatchQueue(label: "MacAudioSync.HostEngine", qos: .userInitiated)
    public let ring = RingBuffer()
    public let sessionID = UUID().uuidString

    public var onSpeakersChanged: (([ConnectedSpeaker]) -> Void)?

    // MARK: Approval passthrough (forwarded to the HostServer; values set before start() are
    // applied when the server is created and survive stop()/start()).

    /// See HostServer.requiresApproval. Thread-safe.
    public var requiresApproval: Bool {
        get {
            let (server, stored) = locked { (snapshot.server, snapshot.requiresApproval) }
            return server?.requiresApproval ?? stored
        }
        set {
            let server = locked { () -> HostServer? in
                snapshot.requiresApproval = newValue
                return snapshot.server
            }
            server?.requiresApproval = newValue
        }
    }
    /// See HostServer.approvedKeys. Thread-safe.
    public var approvedKeys: Set<String> {
        get {
            let (server, stored) = locked { (snapshot.server, snapshot.approvedKeys) }
            return server?.approvedKeys ?? stored
        }
        set {
            let server = locked { () -> HostServer? in
                snapshot.approvedKeys = newValue
                return snapshot.server
            }
            server?.approvedKeys = newValue
        }
    }
    /// Main queue, whenever the server's pending list changes (and `[]` on stop()).
    public var onPendingChanged: (([PendingSpeaker]) -> Void)?
    /// Thread-safe snapshot (empty while not running).
    public var pendingSpeakers: [PendingSpeaker] { currentServer?.pendingSpeakers ?? [] }
    /// Admits the held Speakers with this key and remembers it (remembered only, while not
    /// running). Thread-safe.
    public func approve(fingerprint: String) {
        let server = locked { () -> HostServer? in
            if snapshot.server == nil { snapshot.approvedKeys.insert(fingerprint) }
            return snapshot.server
        }
        server?.approve(fingerprint: fingerprint)
    }
    /// Rejects the held Speakers with this key. Thread-safe.
    public func deny(fingerprint: String) {
        currentServer?.deny(fingerprint: fingerprint)
    }
    /// See HostServer.advertisedName (nil while not running). Thread-safe.
    public var advertisedName: String? { currentServer?.advertisedName }

    public var onTimelineChanged: (() -> Void)?
    public var onNowPlayingChanged: ((NowPlayingMsg) -> Void)?
    public var onError: ((String) -> Void)?

    /// Closed segments whose end was heard longer ago than this are dropped.
    static let pruneHorizonNs: Int64 = 2_000_000_000
    /// Matches SC_MAX_SEGMENTS (what the renderer can hold).
    static let maxSegments = 8
    /// stop() waits this long past the last scheduled end before tearing down: covers the
    /// renderers' output buffers and a Speaker's clock error, so every fade completes first.
    static let stopPlayoutMarginNs: Int64 = 30_000_000
    /// Upper bound on how long stop() blocks for the play-out.
    static let maxStopWaitNs: Int64 = 350_000_000

    /// false skips the Bonjour advertisement (tests: avoids mDNS / local-network prompts).
    /// Set before start().
    var advertisesService = true

    /// State read by the thread-safe getters. Guarded by `lock`.
    private struct Snapshot {
        var segments: [SegmentInfo] = []
        var nowPlaying = NowPlayingMsg(source: .none, isPlaying: false, tracks: [])
        var speakers: [ConnectedSpeaker] = []
        var source: HostSource?
        var playLocally = true
        var running = false
        var server: HostServer?
        var requiresApproval = false
        var approvedKeys: Set<String> = []
    }

    /// The Host's static key, handed to each HostServer (immutable).
    private let identity: IdentityKey
    private let queueKey = DispatchSpecificKey<Void>()
    private let lock = NSLock()
    private var snapshot = Snapshot()

    // Queue-confined.
    private var timeline: [SegmentInfo] = []
    private var nextSegmentID: UInt64 = 1
    /// Per segment: the first frame after its own material (where the segment that followed it
    /// began). Bounds `withdrawPendingSegment`'s extension, also after several withdrawals.
    private var contentEnds: [UInt64: Int64] = [:]
    private var source: HostSource?
    private var server: HostServer?
    private var timeServer: TimeSyncServer?
    private var isRunning = false
    /// True while this engine holds `output.playbackSuppressed`.
    private var suppressedByUs = false

    /// Thread-safe. The TCP port Speakers connect to, once listening (may differ from `tcpPort`
    /// when that port was busy).
    public var listeningPort: UInt16? { currentServer?.listeningPort }

    /// Thread-safe. Throws if the servers fail to start.
    public func start() throws {
        try onQueue {
            guard !isRunning else { return }
            if let output {
                if !output.isRunning { try output.start() }
                output.attach(ring: ring)
            }
            let timeServer = TimeSyncServer()
            let server: HostServer
            let applied = locked { (snapshot.requiresApproval, snapshot.approvedKeys) }
            do {
                let timePort = try timeServer.start()
                server = HostServer(ring: ring, serviceName: serviceName, sessionID: sessionID, timePort: timePort,
                                    identity: identity, pairingBudget: pairingBudget)
                server.advertisesService = advertisesService
                server.requiresApproval = applied.0
                server.approvedKeys = applied.1
                server.onSpeakersChanged = { [weak self, weak server] speakers in
                    guard let self, let server else { return }
                    self.speakersChanged(speakers, from: server)
                }
                server.onPendingChanged = { [weak self, weak server] pending in
                    guard let self, let server else { return }
                    self.pendingChanged(pending, from: server)
                }
                try server.start(port: tcpPort)
            } catch {
                timeServer.stop()
                output?.attach(ring: nil)
                throw error
            }
            self.timeServer = timeServer
            self.server = server
            isRunning = true
            let (nowPlaying, latest) = locked { () -> (NowPlayingMsg, (Bool, Set<String>)) in
                snapshot.running = true
                snapshot.server = server
                return (snapshot.nowPlaying, (snapshot.requiresApproval, snapshot.approvedKeys))
            }
            // A setter that ran while the server was being created only updated the stored value.
            if latest.0 != applied.0 { server.requiresApproval = latest.0 }
            if latest.1 != applied.1 { server.approvedKeys = latest.1 }
            applyPlaybackSuppression()
            server.updateNowPlaying(nowPlaying)
            timelineChanged()
        }
    }

    /// Thread-safe. Deactivates the source and ends its audio at now + commandDelayNs; when the
    /// engine is running, waits (≤ maxStopWaitNs) until that end — with its fade — has been heard
    /// here and on the Speakers, then stops the servers and detaches the ring. The source is
    /// cleared (`currentSource == nil` afterwards); the output keeps running.
    public func stop() {
        onQueue {
            let old = source
            source = nil
            locked { snapshot.source = nil }
            old?.deactivate()
            let now = HostClock.nowNs()
            if openSegment != nil {
                endOpenSegment(atHostNs: now + AppConstants.commandDelayNs)
            }
            guard isRunning else {
                setNowPlaying(Self.idleNowPlaying)
                return
            }
            // A source may have scheduled its end further out (system audio: capture + latency).
            endLastSegment(atHostNs: now + AppConstants.commandDelayNs)
            waitForPlayout(startedAt: now)

            let stoppedServer = server
            if let stoppedServer {
                // Keep the Speakers approved during this session (approve() went to the server).
                let approved = stoppedServer.approvedKeys
                locked { snapshot.approvedKeys.formUnion(approved) }
            }
            server?.stop()
            timeServer?.stop()
            server = nil
            timeServer = nil
            isRunning = false
            locked {
                snapshot.running = false
                snapshot.server = nil
                snapshot.speakers = []
            }
            if let output {
                output.publish(segments: [], clock: nil)
                output.attach(ring: nil)
                if suppressedByUs {
                    output.playbackSuppressed = false
                    suppressedByUs = false
                }
            }
            setNowPlaying(Self.idleNowPlaying)
            DispatchQueue.main.async { [weak self] in
                self?.onSpeakersChanged?([])
                if stoppedServer != nil { self?.onPendingChanged?([]) }
            }
        }
    }

    /// Thread-safe. false silences local playback via `output.playbackSuppressed` (the renderer
    /// keeps running so re-enabling is instant; the user's `output.muted` is never touched).
    public var playLocally: Bool {
        get { locked { snapshot.playLocally } }
        set {
            locked { snapshot.playLocally = newValue }
            queue.async { [weak self] in self?.applyPlaybackSuppression() }
        }
    }

    /// Thread-safe. Deactivates the current source then activates the new one (errors → onError,
    /// and the source stays nil). The outgoing audio ends at now + commandDelayNs at the latest
    /// (faded), where the new source's first segment normally starts.
    public func setSource(_ source: HostSource?) {
        onQueue {
            let old = self.source
            self.source = nil
            locked { snapshot.source = nil }
            old?.deactivate()
            let now = HostClock.nowNs()
            if openSegment != nil {
                endOpenSegment(atHostNs: now + AppConstants.commandDelayNs)
            }
            if old != nil {
                // A tail scheduled further out (system audio: capture + latency) would otherwise be
                // cut without a fade by the next source's first segment.
                endLastSegment(atHostNs: now + AppConstants.commandDelayNs)
            }
            guard let source else {
                setNowPlaying(Self.idleNowPlaying)
                return
            }
            do {
                try source.activate(engine: self)
                self.source = source
                locked { snapshot.source = source }
            } catch {
                if openSegment != nil {
                    endOpenSegment(atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
                }
                setNowPlaying(Self.idleNowPlaying)
                let message = Self.describe(error)
                DispatchQueue.main.async { [weak self] in self?.onError?(message) }
            }
        }
    }

    /// Thread-safe snapshot.
    public var currentSource: HostSource? { locked { snapshot.source } }

    /// Thread-safe snapshot of connected Speakers.
    public var speakers: [ConnectedSpeaker] { locked { snapshot.speakers } }
    /// Thread-safe snapshot of the timeline.
    public var segments: [SegmentInfo] { locked { snapshot.segments } }
    /// Thread-safe snapshot.
    public var nowPlaying: NowPlayingMsg { locked { snapshot.nowPlaying } }

    // MARK: For sources

    /// Next frame index to be written (thread-safe).
    public var producedEnd: Int64 { ring.writtenEnd ?? 0 }

    /// On queue. The open segment, if any.
    public var openSegment: SegmentInfo? {
        guard let last = timeline.last, last.endFrame == nil else { return nil }
        return last
    }

    /// On queue. Begins a new open segment. If one is open it is first ended at `startFrame`.
    /// startFrame defaults to producedEnd; anchorFrame defaults to Double(startFrame). If the
    /// previous segment would still be heard after the new one starts, it is ended there instead.
    @discardableResult
    public func beginSegment(startFrame: Int64? = nil, anchorFrame: Double? = nil, anchorHostNs: Int64,
                             framesPerSecond: Double) -> SegmentInfo {
        let start = startFrame ?? producedEnd
        if let open = openSegment {
            timeline[timeline.count - 1].endFrame = clampedEnd(of: open, frame: Double(start))
        }
        let segment = SegmentInfo(id: nextSegmentID, startFrame: start, endFrame: nil, anchorHostNs: anchorHostNs,
                                  anchorFrame: anchorFrame ?? Double(start), framesPerSecond: framesPerSecond)
        if let previous = timeline.last {
            contentEnds[previous.id] = min(contentEnds[previous.id] ?? start, start)
        }
        if let previous = timeline.last, let end = previous.endFrame, previous.framesPerSecond > 0,
           framesPerSecond > 0, framesPerSecond.isFinite {
            // Segments must not overlap in time: the renderer would switch to the new one without
            // fading the old one out.
            let startNs = segment.hostNs(atFrame: Double(start))
            if previous.hostNs(atFrame: Double(end)) > startNs {
                timeline[timeline.count - 1].endFrame = clampedEnd(of: previous,
                                                                   frame: frameFloor(of: previous, atHostNs: startNs))
            }
        }
        nextSegmentID += 1
        timeline.append(segment)
        timelineChanged()
        return segment
    }

    /// On queue. Ends the open segment at the frame heard at `hostNs`, clamped to
    /// [startFrame, producedEnd]. Returns the end frame (nil if nothing was open).
    @discardableResult
    public func endOpenSegment(atHostNs hostNs: Int64) -> Int64? {
        guard let open = openSegment else { return nil }
        let end = clampedEnd(of: open, frame: frameFloor(of: open, atHostNs: hostNs))
        timeline[timeline.count - 1].endFrame = end
        timelineChanged()
        return end
    }

    /// On queue. Ends the open segment exactly at `frame` (clamped as above).
    @discardableResult
    public func endOpenSegment(atFrame frame: Int64) -> Int64? {
        guard let open = openSegment else { return nil }
        let end = clampedEnd(of: open, frame: Double(frame))
        timeline[timeline.count - 1].endFrame = end
        timelineChanged()
        return end
    }

    /// On queue. Re-anchor the open segment (live sources tracking a capture clock).
    public func reanchorOpenSegment(anchorFrame: Double, anchorHostNs: Int64, framesPerSecond: Double) {
        guard openSegment != nil else { return }
        let i = timeline.count - 1
        timeline[i].anchorFrame = anchorFrame
        timeline[i].anchorHostNs = anchorHostNs
        timeline[i].framesPerSecond = framesPerSecond
        timelineChanged()
    }

    /// On queue. Appends interleaved stereo Float32 at producedEnd. Returns the start frame used.
    @discardableResult
    public func append(interleaved: UnsafePointer<Float>, frames: Int) -> Int64 {
        let start = producedEnd
        ring.write(startFrame: start, floatInterleaved: interleaved, frames: frames)
        return start
    }

    /// Thread-safe. Stores and broadcasts now-playing info (also onNowPlayingChanged on main).
    public func setNowPlaying(_ message: NowPlayingMsg) {
        let server = locked { () -> HostServer? in
            snapshot.nowPlaying = message
            return snapshot.server
        }
        server?.updateNowPlaying(message)
        DispatchQueue.main.async { [weak self] in self?.onNowPlayingChanged?(message) }
    }

    // MARK: Internal (module) helpers

    /// True when called on `queue`.
    var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) != nil }

    /// On queue. The newest segment, open or closed.
    var lastSegment: SegmentInfo? { timeline.last }

    /// On queue. Ends — or shortens, if it is already closed — the newest segment so that nothing
    /// after the frame heard at `hostNs` plays. The end is clamped to
    /// [startFrame, min(current end, producedEnd)]; a closed segment is never lengthened.
    /// Returns the resulting end frame (nil when there is no segment).
    @discardableResult
    func endLastSegment(atHostNs hostNs: Int64) -> Int64? {
        guard let last = timeline.last else { return nil }
        let end = clampedEnd(of: last, frame: frameFloor(of: last, atHostNs: hostNs))
        if end != last.endFrame {
            timeline[timeline.count - 1].endFrame = end
            timelineChanged()
        }
        return end
    }

    /// On queue. Lets a newer command replace one that has not taken effect yet: when the newest
    /// segment is `id` and its first frame is heard after `pendingAfterNs` (nothing of it has
    /// played), it is withdrawn — dropped, never heard. If the segment before it had been cut
    /// exactly where the withdrawn one starts (the withdrawn one replaced it), that segment plays
    /// on instead, until the frame heard at `extendPreviousToHostNs`, but never past the last
    /// frame of its own material (what was produced before the cut). This is the only way a
    /// closed segment gets longer, and only while its old end is still ahead (after
    /// `pendingAfterNs`), so nothing has faded out yet. One timeline publish.
    /// Returns the withdrawn segment, or nil (nothing changed).
    func withdrawPendingSegment(id: UInt64, pendingAfterNs: Int64, extendPreviousToHostNs: Int64) -> SegmentInfo? {
        guard let pending = timeline.last, pending.id == id, pending.framesPerSecond > 0,
              pending.hostNs(atFrame: Double(pending.startFrame)) > pendingAfterNs else { return nil }
        timeline.removeLast()
        if let previous = timeline.last, let end = previous.endFrame, previous.framesPerSecond > 0,
           end < pending.startFrame {
            let gapNs = pending.hostNs(atFrame: Double(pending.startFrame)) - previous.hostNs(atFrame: Double(end))
            // Cut "where the pending one starts" means at the floor of that frame: under two frames.
            let contiguous = gapNs >= 0 && Double(gapNs) <= 2e9 / previous.framesPerSecond + 1
            if contiguous {
                let limit = min(pending.startFrame, contentEnds[previous.id] ?? pending.startFrame, producedEnd)
                let wanted = frameFloor(of: previous, atHostNs: extendPreviousToHostNs)
                if wanted.isFinite {
                    timeline[timeline.count - 1].endFrame = Int64(min(max(wanted, Double(end)), Double(max(limit, end))))
                }
            }
        }
        timelineChanged()
        return pending
    }

    /// On queue. Re-opens the newest segment `id` when it ends exactly at producedEnd (it was
    /// closed after its last frame, not cut) and that end is heard after `notBeforeNs`, so a
    /// producer that had run out of material can continue it gaplessly. True when reopened.
    func reopenLastSegment(id: UInt64, endHeardAfter notBeforeNs: Int64) -> Bool {
        guard let last = timeline.last, last.id == id, let end = last.endFrame, end == producedEnd,
              last.framesPerSecond > 0, last.hostNs(atFrame: Double(end)) > notBeforeNs else { return false }
        timeline[timeline.count - 1].endFrame = nil
        contentEnds[id] = nil  // its material continues
        timelineChanged()
        return true
    }

    /// The running server (tests).
    var currentServer: HostServer? { locked { snapshot.server } }

    // MARK: Private

    private static let idleNowPlaying = NowPlayingMsg(source: .none, isPlaying: false, tracks: [])

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Runs `body` on `queue`, inline when already there.
    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if isOnQueue { return try body() }
        return try queue.sync(execute: body)
    }

    /// floor(frame heard at hostNs) in the Double domain (clamping happens in `clampedEnd`).
    private func frameFloor(of segment: SegmentInfo, atHostNs hostNs: Int64) -> Double {
        guard segment.framesPerSecond > 0 else { return Double(segment.startFrame) }
        return floor(segment.frame(atHostNs: hostNs))
    }

    /// Clamps a candidate end frame to [startFrame, upper] where upper = min(endFrame, producedEnd)
    /// for closed segments and producedEnd for open ones (never below startFrame).
    private func clampedEnd(of segment: SegmentInfo, frame: Double) -> Int64 {
        var upper = max(segment.startFrame, producedEnd)
        if let end = segment.endFrame { upper = min(upper, end) }
        upper = max(upper, segment.startFrame)
        guard !frame.isNaN, frame > Double(segment.startFrame) else { return segment.startFrame }
        guard frame < Double(upper) else { return upper }
        return Int64(frame)
    }

    /// Host time (Double, so absurd anchors can't trap) at which `frame` of `segment` is heard.
    private static func heardNs(_ segment: SegmentInfo, frame: Int64) -> Double {
        Double(segment.anchorHostNs) + (Double(frame) - segment.anchorFrame) * 1e9 / segment.framesPerSecond
    }

    /// On queue, running. Blocks until the last scheduled segment end has been heard (plus
    /// `stopPlayoutMarginNs`), at most until `start + maxStopWaitNs`. Returns at once when nothing
    /// ends in the future or nobody can hear it.
    private func waitForPlayout(startedAt start: Int64) {
        let audience = locked { (output != nil && snapshot.playLocally) || !snapshot.speakers.isEmpty }
        guard audience else { return }
        var lastEndNs: Double?
        for segment in timeline where segment.framesPerSecond > 0 {
            guard let end = segment.endFrame else {
                lastEndNs = Double(start + AppConstants.commandDelayNs)  // cannot happen: ended above
                continue
            }
            guard end > segment.startFrame else { continue }
            let endNs = Self.heardNs(segment, frame: end)
            if endNs.isFinite { lastEndNs = max(lastEndNs ?? endNs, endNs) }
        }
        guard let lastEndNs, lastEndNs > Double(HostClock.nowNs()) else { return }
        let deadline = min(lastEndNs + Double(Self.stopPlayoutMarginNs), Double(start + Self.maxStopWaitNs))
        while true {
            let remaining = deadline - Double(HostClock.nowNs())
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(remaining, 10_000_000) / 1e9)
        }
    }

    /// Drops finished segments: zero-length ones and those whose end was heard more than
    /// `pruneHorizonNs` ago. Beyond `maxSegments` it drops, oldest first, closed segments that
    /// have already ended, then closed ones not heard yet (they would only be cut short by a
    /// newer one) — never the open segment and never the one heard right now.
    private func prune() {
        let now = Double(HostClock.nowNs())
        let horizon = now - Double(Self.pruneHorizonNs)
        timeline.removeAll { segment in
            guard let end = segment.endFrame else { return false }
            if end <= segment.startFrame { return true }
            guard segment.framesPerSecond > 0 else { return true }
            return Self.heardNs(segment, frame: end) < horizon
        }
        guard timeline.count > Self.maxSegments else { return }
        func ended(_ segment: SegmentInfo) -> Bool {
            guard let end = segment.endFrame else { return false }
            return Self.heardNs(segment, frame: end) <= now
        }
        func heardNow(_ segment: SegmentInfo) -> Bool {
            Self.heardNs(segment, frame: segment.startFrame) <= now && !ended(segment)
        }
        while timeline.count > Self.maxSegments {
            if let i = timeline.firstIndex(where: ended) {
                timeline.remove(at: i)
            } else if let i = timeline.firstIndex(where: { $0.endFrame != nil && !heardNow($0) }) {
                timeline.remove(at: i)
            } else {
                break  // only the audible and the open segment are left: cannot exceed the limit
            }
        }
    }

    private func timelineChanged() {
        prune()
        if contentEnds.count > timeline.count {
            let live = Set(timeline.map(\.id))
            contentEnds = contentEnds.filter { live.contains($0.key) }
        }
        let segments = timeline
        locked { snapshot.segments = segments }
        if isRunning {
            server?.updateTimeline(TimelineMsg(segments: segments))
            output?.publish(segments: segments, clock: nil)
        }
        DispatchQueue.main.async { [weak self] in self?.onTimelineChanged?() }
    }

    /// On queue. Mirrors playLocally into `output.playbackSuppressed` while running, and releases
    /// only a suppression it set itself.
    private func applyPlaybackSuppression() {
        guard isRunning, let output else { return }
        let playLocally = locked { snapshot.playLocally }
        if !playLocally, !suppressedByUs {
            output.playbackSuppressed = true
            suppressedByUs = true
        } else if playLocally, suppressedByUs {
            output.playbackSuppressed = false
            suppressedByUs = false
        }
    }

    private func speakersChanged(_ speakers: [ConnectedSpeaker], from server: HostServer) {
        let current = locked { () -> Bool in
            guard snapshot.server === server else { return false }
            snapshot.speakers = speakers
            return true
        }
        guard current else { return }
        if Thread.isMainThread {
            onSpeakersChanged?(speakers)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onSpeakersChanged?(speakers) }
        }
    }

    private func pendingChanged(_ pending: [PendingSpeaker], from server: HostServer) {
        guard locked({ snapshot.server === server }) else { return }
        if Thread.isMainThread {
            onPendingChanged?(pending)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onPendingChanged?(pending) }
        }
    }

    /// User-facing text: Swift errors' own description (e.g. SystemAudioError), else Cocoa's.
    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
        if type(of: error) is NSObject.Type { return error.localizedDescription }
        return String(describing: error)
    }
}
