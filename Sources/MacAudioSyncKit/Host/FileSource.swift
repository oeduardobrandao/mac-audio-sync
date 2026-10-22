import Foundation
import AVFoundation

public struct PlaylistItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var url: URL
    public var title: String
    public var artist: String?
    public var durationSec: Double?

    public init(id: UUID = UUID(), url: URL, title: String, artist: String? = nil, durationSec: Double? = nil) {
        self.id = id; self.url = url; self.title = title; self.artist = artist; self.durationSec = durationSec
    }
}

public struct FilePlayerState: Equatable, Sendable {
    public var items: [PlaylistItem]
    public var currentIndex: Int?
    public var isPlaying: Bool
    public var positionSec: Double
    public var durationSec: Double?
    public var error: String?

    public init(items: [PlaylistItem] = [], currentIndex: Int? = nil, isPlaying: Bool = false,
                positionSec: Double = 0, durationSec: Double? = nil, error: String? = nil) {
        self.items = items; self.currentIndex = currentIndex; self.isPlaying = isPlaying
        self.positionSec = positionSec; self.durationSec = durationSec; self.error = error
    }
}

/// Playlist player: decodes local files (anything AVAudioFile reads: mp3, m4a/aac, alac, wav,
/// aiff, flac, caf) to AppConstants.fileStreamRate stereo Float32 and feeds the HostEngine.
///
/// Behaviour:
///  - Converter: AVAudioFile.processingFormat → 44.1 kHz stereo Float32 via AVAudioConverter
///    (mono duplicated to both channels, > 2 channels down-mixed). DRM/unreadable files are
///    skipped with `error` set; damaged data inside a file is skipped (or the track ends early)
///    with `error` set too.
///  - While playing, a 20 ms timer on engine.queue decodes until the open segment's heard time
///    of producedEnd >= now + AppConstants.fileLeadNs (a few blocks per tick). Tracks follow each
///    other gaplessly in the same segment; each track start appends a TrackSpan and republishes
///    NowPlaying.
///  - play(): begin a segment at producedEnd heard at now + commandDelayNs from the current
///    position. pause(): end the segment at now + commandDelayNs and rewind the decoder to the
///    track position of that end frame. seek/next/previous/playItem while playing: end the
///    segment and begin a new one at the same instant (now + commandDelayNs); while paused: just
///    move the position — except playItem, which starts playback whenever the source is active.
///    previous(): restart the track if > 3 s in, else go to the previous one.
///  - Commands while playing apply to the track the user hears (and sees) now; a command issued
///    while an earlier one has not taken effect yet (its segment starts > pendingGuardNs from now)
///    replaces it: that segment is withdrawn, what plays now continues until the new command's
///    instant, and the command applies to the withdrawn segment's track and position.
///  - remove/move while playing: when the track heard once the change takes effect goes away, or
///    the tracks already produced after it no longer follow the playlist, production restarts
///    from that point at now + commandDelayNs. Tracks added (moved, or repeat turned on) after the
///    producer reached the end of the playlist still play: production resumes, gaplessly when the
///    end is still >= commandDelayNs away.
///  - End of playlist: segment ends after the last frame; stop with position at the start of the
///    first track (or loop when repeatAll).
///  - State: positionSec comes from the timeline (frame heard now) mapped through the TrackSpans;
///    onStateChange fires on the main queue on every change and at ~5 Hz while playing.
///  - All public methods are thread-safe. While the source is active, playlist and transport
///    calls return at once and run on engine.queue in call order (they may decode audio), so
///    `state` reflects them shortly after. If the source is not active, transport calls only
///    update the stored position/selection, synchronously.
public final class FileSource: HostSource {
    public init() {
        buffer = .allocate(capacity: Self.blockFrames * 2)
    }

    deinit {
        tickTimer?.cancel()
        buffer.deallocate()
    }

    public var kind: SourceKind { .files }

    public var onStateChange: ((FilePlayerState) -> Void)?
    public var repeatAll: Bool {
        get { locked { repeatAllEnabled } }
        set {
            locked {
                repeatAllEnabled = newValue
                playlistGeneration &+= 1
            }
        }
    }

    /// Thread-safe snapshot.
    public var state: FilePlayerState { locked { stateLocked() } }

    /// Adds files and (recursively) folders of audio files. Metadata (title/artist/duration via
    /// AVURLAsset) loads asynchronously and updates the items.
    public func add(urls: [URL]) {
        let newItems = Self.audioFiles(in: urls).map {
            PlaylistItem(url: $0, title: $0.deletingPathExtension().lastPathComponent)
        }
        guard !newItems.isEmpty else { return }
        locked {
            items.append(contentsOf: newItems)
            playlistGeneration &+= 1
            notifyState()
        }
        for item in newItems { loadMetadata(for: item) }
    }

    public func remove(ids: Set<UUID>) {
        perform { [self] engine in
            guard items.contains(where: { ids.contains($0.id) }) else { return }
            let oldItems = items
            playlistGeneration &+= 1
            if let engine, isPlaying {
                let anchor = HostClock.nowNs() + AppConstants.commandDelayNs
                let scheduled = scheduledItem(engine, atHostNs: anchor)
                items.removeAll { ids.contains($0.id) }
                // Production must restart if the track heard once the change takes effect goes
                // away, or if a removed track is already produced after it (short tracks).
                if scheduled.map(ids.contains) == true || producedOrderIsStale(engine, atHostNs: anchor) {
                    restartProduction(engine, oldItems: oldItems)
                } else {
                    notifyState()
                }
                return
            }
            if let selected = selectedID, ids.contains(selected) {
                let oldIndex = oldItems.firstIndex { $0.id == selected } ?? 0
                let survivorsBefore = oldItems[..<oldIndex].filter { !ids.contains($0.id) }.count
                items.removeAll { ids.contains($0.id) }
                selectedID = items.isEmpty ? nil : items[min(survivorsBefore, items.count - 1)].id
                positionSec = 0
            } else {
                items.removeAll { ids.contains($0.id) }
            }
            if let id = decoderItemID, ids.contains(id) { dropDecoder() }
            notifyState()
        }
    }

    public func move(fromOffsets: IndexSet, toOffset: Int) {
        // The offsets index the list as the caller saw it; the move itself may run later.
        let (moving, before) = locked { () -> ([UUID], UUID?) in
            let offsets = Set(fromOffsets.filter { $0 >= 0 && $0 < items.count })
            let moving = items.indices.filter(offsets.contains).map { items[$0].id }
            let before = items.indices.first { $0 >= toOffset && !offsets.contains($0) }.map { items[$0].id }
            return (moving, before)
        }
        guard !moving.isEmpty else { return }
        perform { [self] engine in
            let movingIDs = Set(moving)
            let moved = items.filter { movingIDs.contains($0.id) }
            guard !moved.isEmpty else { return }
            let oldItems = items
            var reordered = items.filter { !movingIDs.contains($0.id) }
            let insertAt = before.flatMap { id in reordered.firstIndex { $0.id == id } } ?? reordered.count
            reordered.insert(contentsOf: moved, at: insertAt)
            items = reordered
            playlistGeneration &+= 1
            // Tracks already produced after the one playing may no longer follow it: restart
            // production at that point (heard at the same instant).
            if let engine, isPlaying,
               producedOrderIsStale(engine, atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs) {
                restartProduction(engine, oldItems: oldItems)
                return
            }
            notifyState()
        }
    }

    public func clear() {
        perform { [self] engine in
            if let engine, isPlaying {
                let command = beginCommand(engine)
                if !command.withdrew { _ = cut(engine, atHostNs: command.anchor) }
            }
            isPlaying = false
            stopTick()
            producerFinished = false
            playbackEndNs = nil
            items = []
            playlistGeneration &+= 1
            selectedID = nil
            positionSec = 0
            dropDecoder()
            if let engine { publishNowPlaying(engine) }
            notifyState()
        }
    }

    public func play() {
        perform { [self] in playLocked($0) }
    }

    public func pause() {
        perform { [self] in pauseLocked($0) }
    }

    public func togglePlayPause() {
        perform { [self] engine in
            if isPlaying { pauseLocked(engine) } else { playLocked(engine) }
        }
    }

    public func next() {
        perform { [self] engine in
            guard !items.isEmpty else { return }
            if let engine, isPlaying {
                let command = beginCommand(engine)
                let current = command.reference.flatMap { index(of: $0.itemID) } ?? currentIndex ?? -1
                guard let target = successor(of: current) else {
                    // Nothing follows: stop and return to the first track, like the playlist's end.
                    if !command.withdrew { _ = cut(engine, atHostNs: command.anchor) }
                    stopPlayback(engine, at: nil, resetToStart: true)
                    return
                }
                if !command.withdrew,
                   startsGaplessly(engine, itemID: items[target].id, after: command.reference, byHostNs: command.anchor) {
                    // The next track starts on its own before the command could take effect.
                    notifyState()
                    return
                }
                if !command.withdrew { _ = cut(engine, atHostNs: command.anchor) }
                errorMessage = nil
                startProducing(engine, index: target, positionSec: 0, anchorHostNs: command.anchor)
            } else {
                selectedID = items[successor(of: currentIndex ?? -1) ?? 0].id
                positionSec = 0
                notifyState()
            }
        }
    }

    public func previous() {
        perform { [self] engine in
            guard !items.isEmpty else { return }
            if let engine, isPlaying {
                let command = beginCommand(engine)
                let current = command.reference.flatMap { index(of: $0.itemID) } ?? currentIndex ?? 0
                let position = command.reference?.positionSec ?? positionSec
                let target = position > Self.restartThresholdSec ? current : (predecessor(of: current) ?? current)
                if !command.withdrew { _ = cut(engine, atHostNs: command.anchor) }
                errorMessage = nil
                startProducing(engine, index: target, positionSec: 0, anchorHostNs: command.anchor)
            } else {
                let current = currentIndex ?? 0
                if positionSec <= Self.restartThresholdSec, let target = predecessor(of: current) {
                    selectedID = items[target].id
                } else {
                    selectedID = items[current].id
                }
                positionSec = 0
                notifyState()
            }
        }
    }

    public func playItem(id: UUID) {
        perform { [self] engine in
            guard let target = index(of: id) else { return }
            if let engine {
                // Active: always plays the item (also from pause, like a double-click in a list).
                var anchor = HostClock.nowNs() + AppConstants.commandDelayNs
                if isPlaying {
                    let command = beginCommand(engine)
                    anchor = command.anchor
                    if !command.withdrew { _ = cut(engine, atHostNs: anchor) }
                }
                errorMessage = nil
                startProducing(engine, index: target, positionSec: 0, anchorHostNs: anchor)
            } else {
                selectedID = id
                positionSec = 0
                notifyState()
            }
        }
    }

    public func seek(toSec seconds: Double) {
        perform { [self] engine in
            let wanted = seconds.isFinite ? max(0, seconds) : 0
            if let engine, isPlaying {
                let command = beginCommand(engine)
                let target = command.reference.flatMap { index(of: $0.itemID) } ?? currentIndex ?? 0
                if !command.withdrew { _ = cut(engine, atHostNs: command.anchor) }
                startProducing(engine, index: target, positionSec: wanted, anchorHostNs: command.anchor)
            } else {
                let duration = currentIndex.flatMap { items[$0].durationSec }
                positionSec = duration.map { min(wanted, $0) } ?? wanted
                notifyState()
            }
        }
    }

    public func activate(engine: HostEngine) throws {
        locked {
            if self.engine != nil, self.engine !== engine { stopTick() }
            self.engine = engine
            isPlaying = false
            producerFinished = false
            playbackEndNs = nil
            segmentID = nil
            spans = []
            resumeAttemptedGeneration = nil
            publishNowPlaying(engine)
            notifyState()
        }
    }

    public func deactivate() {
        locked {
            guard let engine else { return }
            // Like pause: the audio ends (faded) at now + commandDelayNs, the position is kept.
            pauseLocked(engine)
            stopTick()
            self.engine = nil
            notifyState()
        }
    }

    // MARK: Internal (tests)

    /// Track position of the paused/next decoded frame, nil without a decoder.
    var decoderPositionSec: Double? { locked { decoder?.positionSec } }
    /// Spans published in NowPlaying, oldest first.
    var trackSpans: [TrackSpan] { locked { spans.map(\.span) } }

    // MARK: Private state (guarded by `lock`; engine work additionally runs on engine.queue)

    static let blockFrames = 4096
    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "aac", "mp4", "alac", "wav", "wave", "aif", "aiff", "aifc", "caf", "flac",
    ]
    /// A command's segment that starts later than this from now has not been rendered anywhere
    /// yet (renderers work ahead by their output latency), so a newer command may withdraw it.
    static let pendingGuardNs: Int64 = 100_000_000
    /// startProducing decodes this far past the new segment's anchor before returning (enough for
    /// the Speakers to have the first frames in time); the tick decodes the rest of the lead.
    static let startLeadNs: Int64 = 250_000_000
    /// Blocks decoded per pump call: bounds how long one job holds engine.queue and the lock
    /// (4 blocks ≈ 370 ms of audio per 20 ms tick, far faster than real time).
    static let maxBlocksPerPump = 4
    private static let maxSpans = 32
    private static let restartThresholdSec = 3.0
    private static let tickMs = 20
    /// State notifications every this many ticks while playing (~5 Hz).
    private static let notifyEveryTicks = 10

    private struct SpanRecord {
        var span: TrackSpan
        var itemID: UUID
    }

    /// A track position in the stream: `frame` maps to `positionSec` of `itemID`.
    private struct PlayPoint {
        var itemID: UUID
        var positionSec: Double
        var frame: Int64
        /// (cuts only) the stream had already ended at `frame`.
        var reachedEnd = false
    }

    /// A transport command issued while playing.
    private struct Command {
        /// When it takes effect: now + commandDelayNs.
        var anchor: Int64
        /// The track (and position) it applies to.
        var reference: PlayPoint?
        /// An earlier command's not-yet-audible segment was withdrawn: the stream already ends at
        /// `anchor` (no cut needed) and `reference` is where that segment would have started.
        var withdrew: Bool
    }

    private let lock = NSLock()
    private let buffer: UnsafeMutablePointer<Float>

    private var items: [PlaylistItem] = []
    private var selectedID: UUID?
    /// Stored position of the selected item (authoritative while paused or not yet audible).
    private var positionSec: Double = 0
    private var isPlaying = false
    private var repeatAllEnabled = false
    private var errorMessage: String?
    private weak var engine: HostEngine?
    /// Bumped by every change that can give the finished producer a successor (add, remove, move,
    /// repeat, clear).
    private var playlistGeneration = 0
    /// The playlistGeneration of the last resume attempt after the producer finished (one per change).
    private var resumeAttemptedGeneration: Int?

    private var decoder: TrackDecoder?
    private var decoderItemID: UUID?
    /// Last known playlist index of `decoderItemID` (fallback when that item is removed).
    private var decoderIndexHint = 0
    private var decodedFramesInTrack: Int64 = 0
    private var emptyTrackRun = 0
    private var segmentID: UInt64?
    private var spans: [SpanRecord] = []
    private var producerFinished = false
    private var playbackEndNs: Int64?
    private var tickTimer: DispatchSourceTimer?
    private var tickCount = 0

    private var currentIndex: Int? { selectedID.flatMap(index(of:)) }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Runs `body` under the lock: when the source is active, asynchronously on `engine.queue`
    /// (inline when already there) — transport work decodes audio, and the caller (the main
    /// thread) must not wait for it; when inactive, synchronously. Re-checks once on the queue in
    /// case activation changed meanwhile (activate/deactivate run on engine.queue under the lock,
    /// so the engine is stable while `body` runs) and then follows the new state.
    private func perform(_ body: @escaping (HostEngine?) -> Void) {
        let expected = locked { engine }
        if let expected, !expected.isOnQueue {
            expected.queue.async { [self] in
                if !runLocked(expecting: expected, body) { perform(body) }
            }
            return
        }
        if !runLocked(expecting: expected, body) { perform(body) }
    }

    private func runLocked(expecting expected: HostEngine?, _ body: (HostEngine?) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard engine === expected else { return false }
        body(expected)
        return true
    }

    private func index(of id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func playLocked(_ engine: HostEngine?) {
        guard !items.isEmpty else { return }
        guard let engine else {
            if selectedID == nil { selectedID = items[0].id }
            notifyState()
            return
        }
        guard !isPlaying else { return }
        errorMessage = nil
        startProducing(engine, index: currentIndex ?? 0, positionSec: positionSec,
                       anchorHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
    }

    private func pauseLocked(_ engine: HostEngine?) {
        guard let engine, isPlaying else { return }
        let command = beginCommand(engine)
        if command.withdrew {
            // The pending command never plays: stop where its segment would have started.
            stopPlayback(engine, at: command.reference, resetToStart: false)
        } else {
            let point = cut(engine, atHostNs: command.anchor)
            stopPlayback(engine, at: point, resetToStart: point?.reachedEnd ?? false)
        }
    }

    private func successor(of index: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        if index + 1 < items.count { return max(0, index + 1) }
        return repeatAllEnabled ? 0 : nil
    }

    private func predecessor(of index: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        if index > 0 { return min(index - 1, items.count - 1) }
        return repeatAllEnabled ? items.count - 1 : nil
    }

    // MARK: Commands (on engine.queue, locked)

    /// Starts a transport command while playing. If our newest segment starts more than
    /// `pendingGuardNs` from now (an earlier command has not taken effect yet), it is withdrawn
    /// and this command replaces it — what plays now continues until `anchor` instead of a
    /// snippet of the withdrawn target — and the reference is the withdrawn segment's start.
    /// Otherwise the timeline is untouched and the reference is what is heard now (or our
    /// segment's first frame, when that starts within the guard): the track the user hears and
    /// sees, not the one the stream reaches by `anchor`.
    private func beginCommand(_ engine: HostEngine) -> Command {
        let now = HostClock.nowNs()
        let anchor = now + AppConstants.commandDelayNs
        guard let id = segmentID, let last = engine.lastSegment, last.id == id, last.framesPerSecond > 0 else {
            return Command(anchor: anchor, reference: nil, withdrew: false)
        }
        if let withdrawn = engine.withdrawPendingSegment(id: id, pendingAfterNs: now + Self.pendingGuardNs,
                                                         extendPreviousToHostNs: anchor) {
            let reference = point(atFrame: withdrawn.startFrame)
            // Its frames are never heard.
            spans.removeAll { $0.span.streamStartFrame >= withdrawn.startFrame }
            segmentID = nil
            return Command(anchor: anchor, reference: reference, withdrew: true)
        }
        let startNs = last.hostNs(atFrame: Double(last.startFrame))
        return Command(anchor: anchor, reference: heardPoint(engine, in: last, atHostNs: max(now, startNs)),
                       withdrew: false)
    }

    /// Restarts production from what plays once a playlist change takes effect (at
    /// now + commandDelayNs). If that track is gone, continues with whatever followed it in
    /// `oldItems`.
    private func restartProduction(_ engine: HostEngine, oldItems: [PlaylistItem]) {
        let command = beginCommand(engine)
        let point = command.withdrew ? command.reference : cut(engine, atHostNs: command.anchor)
        if let point, let survivor = index(of: point.itemID) {
            startProducing(engine, index: survivor, positionSec: point.positionSec, anchorHostNs: command.anchor)
            return
        }
        // The track playing then went away: continue with whatever followed it.
        let oldIndex = point.flatMap { p in oldItems.firstIndex { $0.id == p.itemID } } ?? 0
        let survivorsBefore = oldItems[..<min(oldIndex, oldItems.count)].filter { index(of: $0.id) != nil }.count
        if survivorsBefore < items.count {
            startProducing(engine, index: survivorsBefore, positionSec: 0, anchorHostNs: command.anchor)
        } else if repeatAllEnabled, !items.isEmpty {
            startProducing(engine, index: 0, positionSec: 0, anchorHostNs: command.anchor)
        } else {
            stopPlayback(engine, at: nil, resetToStart: true)
        }
    }

    /// True when `itemID` already starts from its beginning right after `reference`'s track in
    /// our newest segment, heard no later than `hostNs`.
    private func startsGaplessly(_ engine: HostEngine, itemID: UUID, after reference: PlayPoint?,
                                 byHostNs hostNs: Int64) -> Bool {
        guard let reference, let segmentID, let segment = engine.lastSegment, segment.id == segmentID,
              let next = spans.first(where: { $0.span.streamStartFrame > reference.frame }),
              next.itemID == itemID, next.span.trackOffsetSec == 0,
              segment.endFrame.map({ next.span.streamStartFrame < $0 }) ?? true else { return false }
        return segment.hostNs(atFrame: Double(next.span.streamStartFrame)) <= hostNs
    }

    /// True when what is already produced after the track playing at `hostNs` no longer follows
    /// the playlist: a later span's track was removed, or is not the one that now follows its
    /// predecessor. (Tracks shorter than the lead are produced whole; the decoder itself always
    /// continues with the current successor.)
    private func producedOrderIsStale(_ engine: HostEngine, atHostNs hostNs: Int64) -> Bool {
        guard let segmentID, let segment = engine.lastSegment, segment.id == segmentID,
              let current = heardPoint(engine, in: segment, atHostNs: hostNs) else { return false }
        let upper = segment.endFrame ?? Int64.max
        var previousID = current.itemID
        for record in spans where record.span.streamStartFrame > current.frame && record.span.streamStartFrame < upper {
            guard let previous = index(of: previousID), let next = successor(of: previous),
                  items[next].id == record.itemID else { return true }
            previousID = record.itemID
        }
        return false
    }

    // MARK: Production (on engine.queue, locked)

    /// Opens the first playable item at or after `index` (wrapping when repeatAll), seeked to
    /// `positionSec` for the first candidate and 0 for later ones. Unreadable items set `error`.
    private func openPlayable(from index: Int, positionSec: Double) -> (index: Int, decoder: TrackDecoder)? {
        guard !items.isEmpty else { return nil }
        let first = min(max(0, index), items.count - 1)
        let attempts = repeatAllEnabled ? items.count : items.count - first
        for k in 0..<attempts {
            let i = (first + k) % items.count
            let item = items[i]
            do {
                let candidate: TrackDecoder
                if let decoder, decoderItemID == item.id {
                    candidate = decoder
                } else {
                    candidate = try TrackDecoder(url: item.url)
                }
                candidate.seek(toSec: k == 0 ? positionSec : 0)
                items[i].durationSec = candidate.durationSec
                return (i, candidate)
            } catch {
                errorMessage = "Can't play \u{201C}\(item.title)\u{201D}: \(HostEngine.describe(error))"
                if decoderItemID == item.id { dropDecoder() }
            }
        }
        return nil
    }

    private func useDecoder(_ decoder: TrackDecoder, at index: Int) {
        self.decoder = decoder
        decoderItemID = items[index].id
        decoderIndexHint = index
        decodedFramesInTrack = 0
    }

    private func dropDecoder() {
        decoder = nil
        decoderItemID = nil
    }

    /// Starts a fresh segment heard from `anchorHostNs` playing `index` from `positionSec`.
    private func startProducing(_ engine: HostEngine, index: Int, positionSec start: Double, anchorHostNs: Int64) {
        guard let (playable, decoder) = openPlayable(from: index, positionSec: start) else {
            stopPlayback(engine, at: nil, resetToStart: false)
            return
        }
        useDecoder(decoder, at: playable)
        emptyTrackRun = 0
        selectedID = items[playable].id
        positionSec = decoder.positionSec
        producerFinished = false
        playbackEndNs = nil

        let startFrame = engine.producedEnd
        let segment = engine.beginSegment(startFrame: startFrame, anchorHostNs: anchorHostNs,
                                          framesPerSecond: AppConstants.fileStreamRate)
        segmentID = segment.id
        addSpan(at: segment.startFrame, offsetSec: decoder.positionSec, index: playable)
        isPlaying = true
        startTick(engine)
        publishNowPlaying(engine)
        pump(engine, untilHostNs: anchorHostNs + Self.startLeadNs)
        notifyState()
    }

    /// Decodes until the open segment's heard time of producedEnd reaches `horizonNs`, at most
    /// `maxBlocksPerPump` blocks per call (the 20 ms tick catches up).
    private func pump(_ engine: HostEngine, untilHostNs horizonNs: Int64) {
        guard isPlaying, !producerFinished, let segmentID else { return }
        var blocks = 0
        while blocks < Self.maxBlocksPerPump, let segment = engine.openSegment, segment.id == segmentID,
              segment.hostNs(atFrame: Double(engine.producedEnd)) < horizonNs {
            blocks += 1
            guard let decoder else {
                finishProduction(engine)
                return
            }
            let frames = decoder.read(into: buffer, maxFrames: Self.blockFrames)
            if frames > 0 {
                engine.append(interleaved: buffer, frames: frames)
                decodedFramesInTrack += Int64(frames)
            }
            reportReadIssue(of: decoder)
            if decoder.isAtEnd {
                emptyTrackRun = decodedFramesInTrack == 0 ? emptyTrackRun + 1 : 0
                if emptyTrackRun > items.count || !advanceTrack(engine) {
                    finishProduction(engine)
                    return
                }
            }
        }
    }

    /// Damaged audio inside a track is skipped by the decoder (or ends the track early): say so.
    private func reportReadIssue(of decoder: TrackDecoder) {
        guard let issue = decoder.takeReadIssue() else { return }
        let title = decoderItemID.flatMap { id in items.first { $0.id == id }?.title }
            ?? decoder.url.deletingPathExtension().lastPathComponent
        switch issue {
        case .skippedDamagedAudio:
            errorMessage = "Skipped damaged audio in \u{201C}\(title)\u{201D}."
        case .unreadable:
            errorMessage = "Can't read the rest of \u{201C}\(title)\u{201D}: the file may be damaged."
        }
        notifyState()
    }

    /// Gapless move to the track after the one being decoded. False at the end of the playlist.
    private func advanceTrack(_ engine: HostEngine) -> Bool {
        let next: Int
        if let id = decoderItemID, let current = index(of: id) {
            next = current + 1
        } else {
            next = decoderIndexHint  // the removed item's successor now sits at its old index
        }
        let target: Int
        if next < items.count {
            target = next
        } else if repeatAllEnabled, !items.isEmpty {
            target = 0
        } else {
            return false
        }
        guard let (playable, decoder) = openPlayable(from: target, positionSec: 0) else { return false }
        useDecoder(decoder, at: playable)
        addSpan(at: engine.producedEnd, offsetSec: 0, index: playable)
        publishNowPlaying(engine)
        notifyState()
        return true
    }

    /// Playlist exhausted: the segment ends after the last produced frame.
    private func finishProduction(_ engine: HostEngine) {
        producerFinished = true
        dropDecoder()
        let end = engine.producedEnd
        if let segment = engine.openSegment, segment.id == segmentID {
            engine.endOpenSegment(atFrame: end)
            playbackEndNs = segment.hostNs(atFrame: Double(end))
        } else {
            playbackEndNs = HostClock.nowNs()
        }
        notifyState()
    }

    /// Production had finished (the last track's tail is still playing) but the playlist now
    /// continues — a track was added or moved after it, or repeat was turned on: produce on.
    /// Gapless (the same segment reopens) while its end is still >= commandDelayNs away, else a
    /// new segment right after it (no earlier than now + commandDelayNs). One attempt per change.
    private func resumeIfPlaylistContinues(_ engine: HostEngine) {
        guard producerFinished, let endNs = playbackEndNs, let segmentID,
              resumeAttemptedGeneration != playlistGeneration else { return }
        let now = HostClock.nowNs()
        guard endNs > now, let lastID = spans.last?.itemID, let lastIndex = index(of: lastID),
              let next = successor(of: lastIndex) else { return }
        resumeAttemptedGeneration = playlistGeneration
        guard let (playable, decoder) = openPlayable(from: next, positionSec: 0) else {
            notifyState()  // `error` names the unreadable tracks; the tail plays out
            return
        }
        useDecoder(decoder, at: playable)
        emptyTrackRun = 0
        producerFinished = false
        playbackEndNs = nil
        if !engine.reopenLastSegment(id: segmentID, endHeardAfter: now + AppConstants.commandDelayNs) {
            let segment = engine.beginSegment(startFrame: engine.producedEnd,
                                              anchorHostNs: max(endNs, now + AppConstants.commandDelayNs),
                                              framesPerSecond: AppConstants.fileStreamRate)
            self.segmentID = segment.id
        }
        addSpan(at: engine.producedEnd, offsetSec: 0, index: playable)
        publishNowPlaying(engine)
        notifyState()
    }

    /// Ends (or shortens) our segment at the frame heard at `hostNs` and maps that frame back to
    /// a track position. nil when our segment isn't the newest one or nothing maps.
    private func cut(_ engine: HostEngine, atHostNs hostNs: Int64) -> PlayPoint? {
        guard let segmentID, let last = engine.lastSegment, last.id == segmentID,
              let end = engine.endLastSegment(atHostNs: hostNs),
              var point = point(atFrame: end) else { return nil }
        point.reachedEnd = producerFinished && end >= (last.endFrame ?? engine.producedEnd)
        return point
    }

    /// The track position of stream frame `frame` (through the spans).
    private func point(atFrame frame: Int64) -> PlayPoint? {
        guard let record = spans.last(where: { $0.span.streamStartFrame <= frame }) else { return nil }
        let position = record.span.trackOffsetSec
            + Double(frame - record.span.streamStartFrame) / AppConstants.fileStreamRate
        return PlayPoint(itemID: record.itemID, positionSec: position, frame: frame)
    }

    /// The track position `segment` plays at `hostNs` (clamped to its produced frames), without
    /// touching the timeline.
    private func heardPoint(_ engine: HostEngine, in segment: SegmentInfo, atHostNs hostNs: Int64) -> PlayPoint? {
        let upper = max(segment.startFrame, (segment.endFrame ?? engine.producedEnd) - 1)
        let heard = floor(segment.frame(atHostNs: hostNs))
        guard heard.isFinite else { return point(atFrame: segment.startFrame) }
        return point(atFrame: Int64(min(max(heard, Double(segment.startFrame)), Double(upper))))
    }

    /// The item our newest segment plays at `hostNs`, without touching the timeline.
    private func scheduledItem(_ engine: HostEngine, atHostNs hostNs: Int64) -> UUID? {
        guard let segmentID, let segment = engine.lastSegment, segment.id == segmentID else { return nil }
        return heardPoint(engine, in: segment, atHostNs: hostNs)?.itemID
    }

    /// Leaves the playing state after a cut. `point` is where playback stopped; `resetToStart`
    /// selects the first track at 0 s (end of playlist).
    private func stopPlayback(_ engine: HostEngine, at point: PlayPoint?, resetToStart: Bool) {
        isPlaying = false
        stopTick()
        producerFinished = false
        playbackEndNs = nil
        if resetToStart {
            selectedID = items.first?.id
            positionSec = 0
            dropDecoder()
        } else if let point, index(of: point.itemID) != nil {
            selectedID = point.itemID
            positionSec = point.positionSec
            rewindDecoder(itemID: point.itemID, positionSec: point.positionSec)
        }
        publishNowPlaying(engine)
        notifyState()
    }

    private func rewindDecoder(itemID: UUID, positionSec: Double) {
        if let decoder, decoderItemID == itemID {
            decoder.seek(toSec: positionSec)
            decodedFramesInTrack = 0
            return
        }
        guard let index = index(of: itemID), let decoder = try? TrackDecoder(url: items[index].url) else {
            dropDecoder()
            return
        }
        decoder.seek(toSec: positionSec)
        useDecoder(decoder, at: index)
    }

    private func addSpan(at frame: Int64, offsetSec: Double, index: Int) {
        let item = items[index]
        let span = TrackSpan(streamStartFrame: frame, trackOffsetSec: offsetSec, title: item.title,
                             artist: item.artist, durationSec: item.durationSec)
        // A span at the same frame covers zero frames (empty track): replace it.
        if let last = spans.last, last.span.streamStartFrame >= frame { spans.removeLast() }
        spans.append(SpanRecord(span: span, itemID: item.id))
        if spans.count > Self.maxSpans { spans.removeFirst(spans.count - Self.maxSpans) }
    }

    private func publishNowPlaying(_ engine: HostEngine) {
        engine.setNowPlaying(NowPlayingMsg(source: .files, isPlaying: isPlaying, tracks: spans.map(\.span)))
    }

    // MARK: Tick (pump + resume + end detection + periodic state)

    private func startTick(_ engine: HostEngine) {
        tickCount = 0
        guard tickTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: engine.queue)
        timer.schedule(deadline: .now() + .milliseconds(Self.tickMs), repeating: .milliseconds(Self.tickMs),
                       leeway: .milliseconds(4))
        timer.setEventHandler { [weak self, weak engine] in
            guard let self, let engine else { return }
            self.tickFired(engine)
        }
        timer.resume()
        tickTimer = timer
    }

    private func stopTick() {
        tickTimer?.cancel()
        tickTimer = nil
    }

    private func tickFired(_ engine: HostEngine) {
        lock.lock()
        defer { lock.unlock() }
        guard self.engine === engine, isPlaying else { return }
        if producerFinished { resumeIfPlaylistContinues(engine) }
        if !producerFinished { pump(engine, untilHostNs: HostClock.nowNs() + AppConstants.fileLeadNs) }
        if producerFinished, let end = playbackEndNs, HostClock.nowNs() >= end {
            stopPlayback(engine, at: nil, resetToStart: true)
            return
        }
        tickCount += 1
        if tickCount % Self.notifyEveryTicks == 0 { notifyState() }
    }

    // MARK: State

    private func stateLocked() -> FilePlayerState {
        var index = currentIndex
        var position = positionSec
        var duration = index.flatMap { items[$0].durationSec }
        if isPlaying, let engine {
            let segments = engine.segments
            let now = HostClock.nowNs()
            let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: spans.map(\.span))
            if let (frame, _) = NowPlayingResolver.currentFrame(segments: segments, hostNs: now),
               let record = spans.last(where: { Double($0.span.streamStartFrame) <= frame }),
               let display = NowPlayingResolver.display(nowPlaying: nowPlaying, segments: segments, hostNs: now),
               let displayed = display.positionSec {
                if let i = self.index(of: record.itemID) { index = i }
                position = displayed
                duration = display.durationSec ?? duration
            }
        }
        return FilePlayerState(items: items, currentIndex: index, isPlaying: isPlaying, positionSec: position,
                               durationSec: duration, error: errorMessage)
    }

    private func notifyState() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let callback = self.onStateChange else { return }
            callback(self.state)
        }
    }

    // MARK: Files + metadata

    /// Files (kept in the given order) and the supported files inside folders (recursive, sorted by path).
    static func audioFiles(in urls: [URL]) -> [URL] {
        let fileManager = FileManager.default
        var result: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                              options: [.skipsHiddenFiles]) else { continue }
                var found: [URL] = []
                for case let file as URL in enumerator where isSupported(file) {
                    if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        found.append(file)
                    }
                }
                result.append(contentsOf: found.sorted { $0.path < $1.path })
            } else if isSupported(url) {
                result.append(url)
            }
        }
        return result
    }

    private static func isSupported(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    private func loadMetadata(for item: PlaylistItem) {
        let id = item.id
        let url = item.url
        Task.detached(priority: .utility) { [weak self] in
            let info = await Self.metadata(for: url)
            self?.applyMetadata(id: id, title: info.title, artist: info.artist, durationSec: info.durationSec)
        }
    }

    private static func metadata(for url: URL) async -> (title: String?, artist: String?, durationSec: Double?) {
        let asset = AVURLAsset(url: url)
        guard let (metadata, duration) = try? await asset.load(.commonMetadata, .duration) else {
            return (nil, nil, nil)
        }
        var title: String?
        var artist: String?
        if let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first {
            title = try? await item.load(.stringValue)
        }
        if let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtist).first {
            artist = try? await item.load(.stringValue)
        }
        let seconds = duration.seconds
        return (title, artist, seconds.isFinite && seconds > 0 ? seconds : nil)
    }

    private func applyMetadata(id: UUID, title: String?, artist: String?, durationSec: Double?) {
        locked {
            guard let i = index(of: id) else { return }
            let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let cleanTitle, !cleanTitle.isEmpty { items[i].title = cleanTitle }
            if let artist, !artist.isEmpty { items[i].artist = artist }
            if items[i].durationSec == nil { items[i].durationSec = durationSec }
            var spansChanged = false
            for k in spans.indices where spans[k].itemID == id {
                spans[k].span.title = items[i].title
                spans[k].span.artist = items[i].artist
                spansChanged = true
            }
            if spansChanged, let engine { publishNowPlaying(engine) }
            notifyState()
        }
    }
}

/// Calibration click track: a short 2 kHz click every 0.5 s (every 4th one accented at 3 kHz),
/// produced like FileSource (44.1 kHz, fileLeadNs ahead) in one segment starting at
/// now + commandDelayNs. NowPlaying title "Sync test clicks". Clicks fall on stream frames that
/// are multiples of 0.5 s from the segment start, so every device should click simultaneously.
public final class ClickSource: HostSource {
    public init() {
        buffer = .allocate(capacity: Self.blockFrames * 2)
    }

    deinit {
        timer?.cancel()
        buffer.deallocate()
    }

    public var kind: SourceKind { .clicks }

    public func activate(engine: HostEngine) throws {
        deactivate()
        self.engine = engine
        let start = engine.producedEnd
        let segment = engine.beginSegment(startFrame: start,
                                          anchorHostNs: HostClock.nowNs() + AppConstants.commandDelayNs,
                                          framesPerSecond: AppConstants.fileStreamRate)
        segmentID = segment.id
        startFrame = segment.startFrame
        publishNowPlaying(engine, isPlaying: true)

        let timer = DispatchSource.makeTimerSource(queue: engine.queue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in self?.pump() }
        timer.resume()
        self.timer = timer
        pump()
    }

    public func deactivate() {
        timer?.cancel()
        timer = nil
        guard let engine else { return }
        if let open = engine.openSegment, open.id == segmentID {
            engine.endOpenSegment(atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
        }
        publishNowPlaying(engine, isPlaying: false)
        self.engine = nil
        segmentID = nil
    }

    // MARK: Internal (tests)

    static let blockFrames = 4096
    /// 0.5 s at the stream rate.
    static let clickPeriodFrames: Int64 = 22_050
    static let clickDurationSec = 0.008
    static let clickDecaySec = 0.0015
    static let clickAmplitude: Float = 0.8

    /// Renders the click track for stream frames [first, first + frames) relative to the segment
    /// start, as interleaved stereo.
    static func render(into out: UnsafeMutablePointer<Float>, relativeStart first: Int64, frames: Int) {
        let rate = AppConstants.fileStreamRate
        for i in 0..<frames {
            let relative = first + Int64(i)
            let click = relative / clickPeriodFrames
            let t = Double(relative - click * clickPeriodFrames) / rate
            var sample: Float = 0
            if relative >= 0, t < clickDurationSec {
                let frequency = click % 4 == 0 ? 3000.0 : 2000.0
                sample = clickAmplitude * Float(sin(2 * Double.pi * frequency * t) * exp(-t / clickDecaySec))
            }
            out[2 * i] = sample
            out[2 * i + 1] = sample
        }
    }

    // MARK: Private (engine.queue only)

    private weak var engine: HostEngine?
    private var segmentID: UInt64?
    private var startFrame: Int64 = 0
    private var timer: DispatchSourceTimer?
    private let buffer: UnsafeMutablePointer<Float>

    private func pump() {
        guard let engine, let segmentID else { return }
        let horizon = HostClock.nowNs() + AppConstants.fileLeadNs
        while let segment = engine.openSegment, segment.id == segmentID,
              segment.hostNs(atFrame: Double(engine.producedEnd)) < horizon {
            Self.render(into: buffer, relativeStart: engine.producedEnd - startFrame, frames: Self.blockFrames)
            engine.append(interleaved: buffer, frames: Self.blockFrames)
        }
    }

    private func publishNowPlaying(_ engine: HostEngine, isPlaying: Bool) {
        let span = TrackSpan(streamStartFrame: startFrame, trackOffsetSec: 0,
                             title: NowPlayingResolver.sourceTitle(.clicks), artist: nil, durationSec: nil)
        engine.setNowPlaying(NowPlayingMsg(source: .clicks, isPlaying: isPlaying, tracks: [span]))
    }
}
