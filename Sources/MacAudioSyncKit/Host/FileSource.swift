import Foundation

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
///    skipped with `error` set.
///  - While playing, a 20 ms timer on engine.queue decodes until the open segment's heard time
///    of producedEnd >= now + AppConstants.fileLeadNs. Tracks follow each other gaplessly in the
///    same segment; each track start appends a TrackSpan and republishes NowPlaying.
///  - play(): begin a segment at producedEnd heard at now + commandDelayNs from the current
///    position. pause(): end the segment at now + commandDelayNs and rewind the decoder to the
///    track position of that end frame. seek/next/previous/playItem while playing: end the
///    segment and begin a new one at the same instant (now + commandDelayNs); while paused: just
///    move the position. previous(): restart the track if > 3 s in, else go to the previous one.
///  - End of playlist: segment ends after the last frame; stop with position at the start of the
///    first track (or loop when repeatAll).
///  - State: positionSec comes from the timeline (frame heard now) mapped through the TrackSpans;
///    onStateChange fires on the main queue on every change and at ~5 Hz while playing.
///  - All public methods are thread-safe. If the source is not active, transport calls only
///    update the stored position/selection.
public final class FileSource: HostSource {
    public init() {}

    public var kind: SourceKind { .files }

    public var onStateChange: ((FilePlayerState) -> Void)?
    public var repeatAll: Bool {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }

    /// Thread-safe snapshot.
    public var state: FilePlayerState { fatalError("unimplemented") }

    /// Adds files and (recursively) folders of audio files. Metadata (title/artist/duration via
    /// AVURLAsset) loads asynchronously and updates the items.
    public func add(urls: [URL]) { fatalError("unimplemented") }
    public func remove(ids: Set<UUID>) { fatalError("unimplemented") }
    public func move(fromOffsets: IndexSet, toOffset: Int) { fatalError("unimplemented") }
    public func clear() { fatalError("unimplemented") }

    public func play() { fatalError("unimplemented") }
    public func pause() { fatalError("unimplemented") }
    public func togglePlayPause() { fatalError("unimplemented") }
    public func next() { fatalError("unimplemented") }
    public func previous() { fatalError("unimplemented") }
    public func playItem(id: UUID) { fatalError("unimplemented") }
    public func seek(toSec seconds: Double) { fatalError("unimplemented") }

    public func activate(engine: HostEngine) throws { fatalError("unimplemented") }
    public func deactivate() { fatalError("unimplemented") }
}

/// Calibration click track: a short 2 kHz click every 0.5 s (every 4th one accented at 3 kHz),
/// produced like FileSource (44.1 kHz, fileLeadNs ahead) in one segment starting at
/// now + commandDelayNs. NowPlaying title "Sync test clicks". Clicks fall on stream frames that
/// are multiples of 0.5 s from the segment start, so every device should click simultaneously.
public final class ClickSource: HostSource {
    public init() {}
    public var kind: SourceKind { .clicks }
    public func activate(engine: HostEngine) throws { fatalError("unimplemented") }
    public func deactivate() { fatalError("unimplemented") }
}
