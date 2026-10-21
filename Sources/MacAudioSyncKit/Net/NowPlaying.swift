import Foundation

public struct NowPlayingDisplay: Equatable, Sendable {
    public var source: SourceKind
    public var isPlaying: Bool
    public var title: String
    public var artist: String?
    public var positionSec: Double?
    public var durationSec: Double?

    public init(source: SourceKind, isPlaying: Bool, title: String, artist: String?, positionSec: Double?, durationSec: Double?) {
        self.source = source; self.isPlaying = isPlaying; self.title = title
        self.artist = artist; self.positionSec = positionSec; self.durationSec = durationSec
    }
}

public enum NowPlayingResolver {
    /// The segment covering host time `hostNs` and the (fractional) stream frame heard then.
    public static func currentFrame(segments: [SegmentInfo], hostNs: Int64) -> (frame: Double, segment: SegmentInfo)? {
        for segment in segments.reversed() {
            let f = segment.frame(atHostNs: hostNs)
            if segment.contains(frame: f) { return (f, segment) }
        }
        return nil
    }

    /// What is audible at `hostNs`: the TrackSpan with the largest streamStartFrame <= current frame
    /// (or, when nothing is audible, the most recent span without a position).
    public static func display(nowPlaying: NowPlayingMsg?, segments: [SegmentInfo], hostNs: Int64) -> NowPlayingDisplay? {
        guard let np = nowPlaying, np.source != .none else { return nil }
        let sorted = np.tracks.sorted { $0.streamStartFrame < $1.streamStartFrame }
        if let (frame, segment) = currentFrame(segments: segments, hostNs: hostNs),
           let span = sorted.last(where: { Double($0.streamStartFrame) <= frame }) {
            let pos = span.trackOffsetSec + (frame - Double(span.streamStartFrame)) / segment.framesPerSecond
            let clamped = span.durationSec.map { min(max(pos, 0), $0) } ?? max(pos, 0)
            return NowPlayingDisplay(source: np.source, isPlaying: np.isPlaying, title: span.title,
                                     artist: span.artist, positionSec: clamped, durationSec: span.durationSec)
        }
        guard let last = sorted.last else {
            return NowPlayingDisplay(source: np.source, isPlaying: np.isPlaying, title: sourceTitle(np.source),
                                     artist: nil, positionSec: nil, durationSec: nil)
        }
        return NowPlayingDisplay(source: np.source, isPlaying: np.isPlaying, title: last.title,
                                 artist: last.artist, positionSec: nil, durationSec: last.durationSec)
    }

    static func sourceTitle(_ kind: SourceKind) -> String {
        switch kind {
        case .none: return ""
        case .files: return "Music files"
        case .systemAudio: return "System audio"
        case .clicks: return "Sync test clicks"
        }
    }
}
