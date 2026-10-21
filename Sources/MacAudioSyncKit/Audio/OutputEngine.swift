import Foundation
import CoreAudio
import AudioToolbox
import SyncCore

public struct OutputDeviceInfo: Equatable, Sendable {
    public var id: AudioDeviceID
    public var uid: String
    public var name: String
    public var sampleRate: Double
    /// kAudioDevicePropertyLatency (output scope) + kAudioStreamPropertyLatency of the first output stream.
    public var latencyFrames: UInt32
    public var safetyOffsetFrames: UInt32
    public var bufferFrames: UInt32
    public var transportType: UInt32

    public init(id: AudioDeviceID, uid: String, name: String, sampleRate: Double, latencyFrames: UInt32,
                safetyOffsetFrames: UInt32, bufferFrames: UInt32, transportType: UInt32) {
        self.id = id; self.uid = uid; self.name = name; self.sampleRate = sampleRate
        self.latencyFrames = latencyFrames; self.safetyOffsetFrames = safetyOffsetFrames
        self.bufferFrames = bufferFrames; self.transportType = transportType
    }

    /// Time from the AUHAL output timestamp to sound leaving the device.
    public var latencyNs: Int64 {
        sampleRate > 0 ? Int64(Double(latencyFrames) / sampleRate * 1e9) : 0
    }
}

/// Core Audio HAL helpers (implemented by the Output module).
public enum AudioDevices {
    public static func defaultOutputDevice() -> AudioDeviceID? { fatalError("unimplemented") }
    public static func info(for device: AudioDeviceID) -> OutputDeviceInfo? { fatalError("unimplemented") }
    public static func deviceUID(_ device: AudioDeviceID) -> String? { fatalError("unimplemented") }

    /// Calls `block` on `queue` whenever the default output device changes. Keep the token alive;
    /// releasing it removes the listener.
    public static func observeDefaultOutputDevice(queue: DispatchQueue, _ block: @escaping () -> Void) -> AnyObject {
        fatalError("unimplemented")
    }

    /// Calls `block` on `queue` when the device's nominal sample rate, latency, or stream
    /// configuration changes, or the device dies. Releasing the token removes the listener.
    public static func observeDevice(_ device: AudioDeviceID, queue: DispatchQueue, _ block: @escaping () -> Void) -> AnyObject {
        fatalError("unimplemented")
    }
}

public struct RenderStats: Equatable, Sendable {
    public var errorMs: Double
    public var correctionPpm: Double
    public var positionFrame: Double?
    public var peakLeft: Double
    public var peakRight: Double
    public var segmentId: UInt64
    public var underruns: UInt64
    public var jumps: UInt64
    public var callbacks: UInt64
    public var playing: Bool

    public init(errorMs: Double = 0, correctionPpm: Double = 0, positionFrame: Double? = nil, peakLeft: Double = 0,
                peakRight: Double = 0, segmentId: UInt64 = 0, underruns: UInt64 = 0, jumps: UInt64 = 0,
                callbacks: UInt64 = 0, playing: Bool = false) {
        self.errorMs = errorMs; self.correctionPpm = correctionPpm; self.positionFrame = positionFrame
        self.peakLeft = peakLeft; self.peakRight = peakRight; self.segmentId = segmentId
        self.underruns = underruns; self.jumps = jumps; self.callbacks = callbacks; self.playing = playing
    }
}

/// Plays the shared stream on this Mac: an AUHAL default-output unit driving `sc_renderer`
/// (or a virtual, real-clock-paced output for tests). Thread-safe: every public method may be
/// called from any thread (internally serialized).
///
/// Behaviour:
///  - `.device`: AUHAL (kAudioUnitSubType_DefaultOutput), input-scope stream format = non-interleaved
///    stereo Float32 at the device's nominal rate (no AU-internal SRC), MaximumFramesPerSlice 4096,
///    render callback = sc_renderer_au_callback. Output latency = OutputDeviceInfo.latencyNs.
///    Restarts itself when the default output device changes or the device's rate/latency changes
///    (new renderer if the rate changed); re-attaches the ring, re-publishes the last timeline and
///    re-applies settings, then calls onDeviceChange on the main queue.
///  - `.virtual(wavURL:)`: no hardware. A high-priority thread renders 480-frame blocks at exactly
///    48 kHz on the *real* clock: block k is output at realStart + k*10 ms, passed to the renderer as
///    sc_real_ns_to_local_ns(...) with output latency 0. Paces itself to real time (renders each block
///    ~20 ms before its time). If wavURL is set, writes 16-bit stereo WAV and on stop() a sidecar
///    `<wav>.json` = {"startRealNs": Int64, "sampleRate": 48000}.
///  - publish(): converts each SegmentInfo to sc_segment (anchorLocalNs = clock.localNs(fromHost:),
///    framesPerNs = fps * (1 + skew) / 1e9, endFrame nil → SC_OPEN_END), keeps the 8 with the highest
///    startFrame, sorted ascending; nil clock = identity. Also calls sc_renderer_set_stream_rate when
///    the newest segment's fps differs from the current stream rate by > 1 %.
public final class OutputEngine {
    public enum Backend: Equatable {
        case device
        case virtual(wavURL: URL?)
    }

    public init(backend: Backend = .device) {
        self.backend = backend
    }

    public let backend: Backend

    public func start() throws { fatalError("unimplemented") }
    public func stop() { fatalError("unimplemented") }
    public var isRunning: Bool { fatalError("unimplemented") }

    /// Swap the ring the renderer reads (nil detaches). Holds a strong reference while attached.
    public func attach(ring: RingBuffer?) { fatalError("unimplemented") }

    /// Publish Host-clock segments; `clock` maps Host ns → local ns (nil = we are the Host).
    public func publish(segments: [SegmentInfo], clock: ClockEstimate?) { fatalError("unimplemented") }

    public var channelMode: ChannelMode {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }
    /// Linear gain 0...1.
    public var volume: Float {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }
    /// Calibration trim in ms; positive = this Mac plays later.
    public var trimMs: Double {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }
    public var muted: Bool {
        get { fatalError("unimplemented") }
        set { fatalError("unimplemented") }
    }

    public func stats() -> RenderStats { fatalError("unimplemented") }

    /// nil for the virtual backend or before start.
    public var deviceInfo: OutputDeviceInfo? { fatalError("unimplemented") }
    /// "Virtual" for the virtual backend.
    public var deviceName: String { fatalError("unimplemented") }
    public var outputLatencyMs: Double { fatalError("unimplemented") }

    /// Main queue, after an automatic restart caused by a device change.
    public var onDeviceChange: (() -> Void)?
}
