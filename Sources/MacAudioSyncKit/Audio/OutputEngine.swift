import Foundation
import CoreAudio
import AudioToolbox
import SyncCore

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

public enum OutputEngineError: Error, CustomStringConvertible, LocalizedError {
    case noOutputDevice
    case deviceUnavailable(AudioDeviceID)
    case audioUnit(operation: String, status: OSStatus)
    case rendererCreationFailed
    case wavFile(String)

    public var description: String {
        switch self {
        case .noOutputDevice:
            return "No default audio output device"
        case .deviceUnavailable(let device):
            return "Audio output device \(device) is unavailable"
        case .audioUnit(let operation, let status):
            return "\(operation) failed: OSStatus \(status)\(Self.fourCharCode(status))"
        case .rendererCreationFailed:
            return "Could not create the audio renderer"
        case .wavFile(let message):
            return "WAV output: \(message)"
        }
    }

    public var errorDescription: String? { description }

    private static func fourCharCode(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return "" }
        return " ('\(String(decoding: bytes, as: UTF8.self))')"
    }
}

/// Plays the shared stream on this Mac: an AUHAL default-output unit driving `sc_renderer`
/// (or a virtual, real-clock-paced output for tests). Thread-safe: every public method may be
/// called from any thread (internally serialized).
///
/// Behaviour:
///  - `.device`: AUHAL (kAudioUnitSubType_HALOutput bound to the default output device), input-scope
///    stream format = non-interleaved stereo Float32 at the device's nominal rate (no AU-internal SRC),
///    MaximumFramesPerSlice 4096, render callback = sc_renderer_au_callback. Output latency =
///    OutputDeviceInfo.latencyNs + the unit's kAudioUnitProperty_Latency.
///    Restarts itself (debounced 300 ms) when the default output device changes or the device's
///    rate/latency/stream configuration changes or it dies (new renderer if the rate changed);
///    re-attaches the ring, re-publishes the last timeline and re-applies settings, then calls
///    onDeviceChange on the main queue. If there is no usable default device — at start() or on a
///    restart — it stays silent (isRunning true, deviceInfo nil, deviceName "None", start() does not
///    throw), keeps observing, and retries on the next change notification.
///  - `.virtual(wavURL:)`: no hardware. A high-priority thread renders 480-frame blocks at exactly
///    48 kHz on the *real* clock: block k is output at realStart + k*10 ms, passed to the renderer as
///    sc_real_ns_to_local_ns(...) with output latency 0. Paces itself to real time (renders each block
///    ~20 ms before its time). If wavURL is set, writes 16-bit stereo WAV and on stop() a sidecar
///    `<wav>.json` = {"startRealNs": Int64, "sampleRate": 48000}.
///  - publish(): converts each SegmentInfo to sc_segment (anchorLocalNs = clock.localNs(fromHost:),
///    framesPerNs = fps * (1 + skew) / 1e9, endFrame nil → SC_OPEN_END), keeps the 8 with the highest
///    startFrame, sorted ascending; nil clock = identity. Also calls sc_renderer_set_stream_rate when
///    the newest segment's fps differs from the current stream rate by > 1 %.
///  - The renderer outlives stop() (stats stay readable); it is replaced only when the output rate
///    changes and destroyed in deinit. A reused renderer is reset (sc_renderer_reset_state) on every
///    start/restart, so playback resumes with a fade-in at the right position.
public final class OutputEngine {
    public enum Backend: Equatable {
        case device
        case virtual(wavURL: URL?)
    }

    public init(backend: Backend = .device) {
        self.backend = backend
        controlQueue.setSpecific(key: controlQueueKey, value: 1)
    }

    deinit {
        stop()
        locked {
            if let r = renderer {
                _ = sc_renderer_swap_ring(r, nil)
                sc_renderer_destroy(r)
            }
            renderer = nil
            attachedRing = nil
        }
    }

    public let backend: Backend

    /// Idempotent. `.device` never throws: without a usable output device the engine still starts
    /// (silent) and recovers on the next device change. `.virtual` throws if the WAV file can't be
    /// created or the renderer can't be allocated.
    public func start() throws {
        try onControlQueue {
            guard !locked({ running }) else { return }
            switch backend {
            case .device:
                // Observe before starting so a change during setup isn't missed. Like a restart, a
                // failure here (no device yet, device busy, ...) keeps the observers and leaves the
                // engine running but silent; the next change notification retries.
                defaultDeviceObserver = AudioDevices.observeDefaultOutputDevice(queue: listenerQueue,
                                                                                makeDeviceChangeListener())
                startDeviceOutputOrWaitForChange()
            case .virtual(let wavURL):
                try startVirtualOutput(wavURL: wavURL)
            }
            locked { running = true }
        }
    }

    public func stop() {
        onControlQueue {
            guard locked({ running }) else { return }
            locked {
                running = false
                currentDeviceInfo = nil
                totalLatencyNs = 0
            }
            deviceChangeGeneration += 1     // cancels a pending debounced restart
            defaultDeviceObserver = nil
            deviceObserver = nil
            disposeAudioUnit()
            stopVirtualOutput()
        }
    }

    public var isRunning: Bool { locked { running } }

    /// Swap the ring the renderer reads (nil detaches). Holds a strong reference while attached.
    public func attach(ring: RingBuffer?) {
        let previous: RingBuffer? = locked {
            let previous = attachedRing
            attachedRing = ring
            if let r = renderer { _ = sc_renderer_swap_ring(r, ring?.raw) }
            return previous
        }
        // The renderer no longer touches the previous ring once swap returned; release it only now.
        withExtendedLifetime(previous) {}
    }

    /// Publish Host-clock segments; `clock` maps Host ns → local ns (nil = we are the Host).
    public func publish(segments: [SegmentInfo], clock: ClockEstimate?) {
        locked {
            self.segments = segments
            self.clock = clock
            if let fps = Self.newestFramesPerSecond(segments), abs(fps - streamRate) > 0.01 * streamRate {
                streamRate = fps
                if let r = renderer { sc_renderer_set_stream_rate(r, fps) }
            }
            applyTimelineLocked()
        }
    }

    public var channelMode: ChannelMode {
        get { locked { settings.channelMode } }
        set {
            locked {
                settings.channelMode = newValue
                if let r = renderer { sc_renderer_set_channel_mode(r, sc_channel_mode(rawValue: .init(newValue.rawValue))) }
            }
        }
    }
    /// Linear gain 0...1.
    public var volume: Float {
        get { locked { settings.volume } }
        set {
            let clamped = newValue.isNaN ? 0 : min(max(newValue, 0), 1)
            locked {
                settings.volume = clamped
                if let r = renderer { sc_renderer_set_volume(r, clamped) }
            }
        }
    }
    /// Calibration trim in ms; positive = this Mac plays later.
    public var trimMs: Double {
        get { locked { settings.trimMs } }
        set {
            let value = newValue.isFinite ? newValue : 0
            locked {
                settings.trimMs = value
                if let r = renderer { sc_renderer_set_trim_ns(r, settings.trimNs) }
            }
        }
    }
    /// Silences local playback on behalf of the Host role ("Also play on this Mac" off),
    /// independently of the user's `muted`. Effective mute = muted || playbackSuppressed.
    /// Survives stop()/start() and device restarts.
    public var playbackSuppressed: Bool {
        get { locked { settings.playbackSuppressed } }
        set {
            locked {
                settings.playbackSuppressed = newValue
                if let r = renderer { sc_renderer_set_muted(r, settings.effectiveMuted) }
            }
        }
    }

    /// The user's mute. Effective mute = muted || playbackSuppressed.
    public var muted: Bool {
        get { locked { settings.muted } }
        set {
            locked {
                settings.muted = newValue
                if let r = renderer { sc_renderer_set_muted(r, settings.effectiveMuted) }
            }
        }
    }

    public func stats() -> RenderStats {
        locked {
            guard let r = renderer else { return RenderStats() }
            var s = sc_render_stats()
            sc_renderer_get_stats(r, &s)
            return RenderStats(errorMs: s.errorNs / 1e6, correctionPpm: s.correctionPpm,
                               positionFrame: s.positionFrame.isNaN ? nil : s.positionFrame,
                               peakLeft: s.peakLeft, peakRight: s.peakRight, segmentId: s.segmentId,
                               underruns: s.underruns, jumps: s.jumps, callbacks: s.callbacks, playing: s.playing)
        }
    }

    /// nil for the virtual backend or before start.
    public var deviceInfo: OutputDeviceInfo? { locked { currentDeviceInfo } }
    /// "Virtual" for the virtual backend.
    public var deviceName: String {
        if case .virtual = backend { return "Virtual" }
        return locked { currentDeviceInfo?.name } ?? "None"
    }
    public var outputLatencyMs: Double { locked { Double(totalLatencyNs) / 1e6 } }

    /// Main queue, after an automatic restart caused by a device change.
    public var onDeviceChange: (() -> Void)? {
        get { locked { deviceChangeHandler } }
        set { locked { deviceChangeHandler = newValue } }
    }

    // MARK: - Segment conversion

    static let maxSegments = Int(SC_MAX_SEGMENTS)

    /// Host-clock segments → local-clock sc_segments: the `maxSegments` with the highest startFrame,
    /// sorted by startFrame ascending. Segments with a non-positive or non-finite rate are dropped.
    static func localSegments(from segments: [SegmentInfo], clock: ClockEstimate?) -> [sc_segment] {
        // d(host)/d(local) = 1 + skew, so one local ns covers (1 + skew) host ns of stream.
        let rateScale = 1 + (clock?.skew ?? 0)
        let newestFirst = segments
            .filter { $0.framesPerSecond.isFinite && $0.framesPerSecond > 0 }
            .sorted { $0.startFrame > $1.startFrame }
            .prefix(maxSegments)
        return newestFirst.reversed().map { segment in
            sc_segment(id: segment.id,
                       startFrame: segment.startFrame,
                       endFrame: segment.endFrame ?? Int64.max,     // SC_OPEN_END
                       anchorLocalNs: clock?.localNs(fromHost: segment.anchorHostNs) ?? segment.anchorHostNs,
                       anchorFrame: segment.anchorFrame,
                       framesPerNs: segment.framesPerSecond * rateScale / 1e9)
        }
    }

    static func makeTimeline(_ segments: [sc_segment]) -> sc_timeline {
        var timeline = sc_timeline()
        let count = min(segments.count, maxSegments)
        timeline.count = UInt32(count)
        withUnsafeMutablePointer(to: &timeline.segments) { tuple in
            tuple.withMemoryRebound(to: sc_segment.self, capacity: maxSegments) { slots in
                for i in 0..<count { slots[i] = segments[i] }
            }
        }
        return timeline
    }

    static func newestFramesPerSecond(_ segments: [SegmentInfo]) -> Double? {
        segments
            .filter { $0.framesPerSecond.isFinite && $0.framesPerSecond > 0 }
            .max { $0.startFrame < $1.startFrame }?
            .framesPerSecond
    }

    // MARK: - State

    private struct Settings {
        var channelMode = ChannelMode.stereo
        var volume: Float = 1
        var trimMs = 0.0
        var muted = false
        var playbackSuppressed = false

        var trimNs: Int64 { Int64((trimMs * 1e6).rounded()) }
        var effectiveMuted: Bool { muted || playbackSuppressed }
    }

    private static let maxFramesPerSlice: UInt32 = 4096
    private static let virtualSampleRate = 48_000.0
    private static let deviceChangeDebounce = DispatchTimeInterval.milliseconds(300)

    private let lock = NSLock()
    // Guarded by `lock`. sc_renderer_* configuration calls are made while holding it, which also
    // serializes sc_renderer_set_timeline as SyncCore requires.
    private var renderer: OpaquePointer?
    private var rendererOutputRate = 0.0
    private var streamRate = AppConstants.fileStreamRate
    private var attachedRing: RingBuffer?
    private var segments: [SegmentInfo] = []
    private var clock: ClockEstimate?
    private var settings = Settings()
    private var currentDeviceInfo: OutputDeviceInfo?
    private var totalLatencyNs: Int64 = 0
    private var running = false
    private var deviceChangeHandler: (() -> Void)?
    private var deviceLookup: () -> AudioDeviceID? = AudioDevices.defaultOutputDevice

    // Confined to `controlQueue`.
    private let controlQueue = DispatchQueue(label: "MacAudioSync.OutputEngine.control", qos: .userInitiated)
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    /// HAL listener blocks run here and only hop to controlQueue, so removing a listener from
    /// controlQueue can never wait on a block that is itself waiting for controlQueue.
    private let listenerQueue = DispatchQueue(label: "MacAudioSync.OutputEngine.listener")
    private var audioUnit: AudioUnit?
    private var defaultDeviceObserver: AnyObject?
    private var deviceObserver: AnyObject?
    private var deviceChangeGeneration = 0
    private var virtualOutput: VirtualOutput?

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Runs inline when already on controlQueue (e.g. deinit triggered by a control-queue block).
    private func onControlQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil { return try body() }
        return try controlQueue.sync(execute: body)
    }

    private func applySettingsLocked(_ r: OpaquePointer) {
        sc_renderer_set_channel_mode(r, sc_channel_mode(rawValue: .init(settings.channelMode.rawValue)))
        sc_renderer_set_volume(r, settings.volume)
        sc_renderer_set_trim_ns(r, settings.trimNs)
        sc_renderer_set_muted(r, settings.effectiveMuted)
    }

    private func applyTimelineLocked() {
        guard let r = renderer else { return }
        var timeline = Self.makeTimeline(Self.localSegments(from: segments, clock: clock))
        sc_renderer_set_timeline(r, &timeline)
    }

    /// On controlQueue, with no audio unit or virtual thread using the renderer. Reuses the renderer
    /// if its output rate matches, otherwise replaces it; then re-attaches the ring and re-applies
    /// settings and the timeline. Output latency is set by the caller.
    private func prepareRenderer(outputRate: Double) throws -> OpaquePointer {
        try locked {
            if let r = renderer, rendererOutputRate == outputRate {
                _ = sc_renderer_swap_ring(r, attachedRing?.raw)
                // The previous unit/thread stopped mid-stream: without this the first callback of the
                // new one would treat the gap as a same-segment jump (unfaded crossfade from stale
                // audio) and keep the old device's servo state. Cumulative stats are kept.
                sc_renderer_reset_state(r)
                applySettingsLocked(r)
                applyTimelineLocked()
                return r
            }
            guard let fresh = sc_renderer_create(outputRate, streamRate, Self.maxFramesPerSlice) else {
                throw OutputEngineError.rendererCreationFailed
            }
            if let old = renderer {
                _ = sc_renderer_swap_ring(old, nil)
                sc_renderer_destroy(old)
            }
            renderer = fresh
            rendererOutputRate = outputRate
            _ = sc_renderer_swap_ring(fresh, attachedRing?.raw)
            applySettingsLocked(fresh)
            applyTimelineLocked()
            return fresh
        }
    }

    // MARK: - Device backend (controlQueue)

    /// Default-output lookup; tests replace it to simulate a Mac without an output device.
    var defaultOutputDeviceLookup: () -> AudioDeviceID? {
        get { locked { deviceLookup } }
        set { locked { deviceLookup = newValue } }
    }

    /// Whether the default-output-device listener is registered (tests).
    var isObservingDefaultOutputDevice: Bool { onControlQueue { defaultDeviceObserver != nil } }

    /// Initial start and restarts share this, so both leave the observers in place on failure and
    /// recover on the next HAL notification.
    private func startDeviceOutputOrWaitForChange() {
        do {
            try startDeviceOutput()
        } catch {
            print("OutputEngine: output paused until the next device change (\(error))")
        }
    }

    private func startDeviceOutput() throws {
        guard let device = defaultOutputDeviceLookup() else { throw OutputEngineError.noOutputDevice }
        // Any change on this device (it may come back, change rate, ...) triggers a retry.
        deviceObserver = AudioDevices.observeDevice(device, queue: listenerQueue, makeDeviceChangeListener())
        guard let info = AudioDevices.info(for: device) else { throw OutputEngineError.deviceUnavailable(device) }

        let r = try prepareRenderer(outputRate: info.sampleRate)
        let unit = try makeAudioUnit(device: device, sampleRate: info.sampleRate, renderer: r)

        var unitLatencySeconds: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        if AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                &unitLatencySeconds, &size) != noErr || !unitLatencySeconds.isFinite {
            unitLatencySeconds = 0
        }
        let latencyNs = info.latencyNs + Int64((unitLatencySeconds * 1e9).rounded())
        locked { sc_renderer_set_output_latency_ns(r, latencyNs) }

        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            Self.dispose(unit)
            throw OutputEngineError.audioUnit(operation: "AudioOutputUnitStart", status: status)
        }
        audioUnit = unit
        locked {
            currentDeviceInfo = info
            totalLatencyNs = latencyNs
        }
        print(String(format: "OutputEngine: %@ @ %.0f Hz, output latency %.2f ms (device+stream %u frames, unit %.2f ms, safety offset %u frames)",
                     info.name, info.sampleRate, Double(latencyNs) / 1e6, info.latencyFrames,
                     unitLatencySeconds * 1e3, info.safetyOffsetFrames))
    }

    private func makeAudioUnit(device: AudioDeviceID, sampleRate: Double, renderer r: OpaquePointer) throws -> AudioUnit {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw OutputEngineError.audioUnit(operation: "AudioComponentFindNext(HALOutput)", status: OSStatus(kAudio_ParamError))
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), "AudioComponentInstanceNew")
        guard let unit = instance else {
            throw OutputEngineError.audioUnit(operation: "AudioComponentInstanceNew", status: OSStatus(kAudio_ParamError))
        }
        do {
            var deviceID = device
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                           "Setting the output device")

            var format = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                           "Setting the stream format")

            var maxFrames = Self.maxFramesPerSlice
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                                &maxFrames, UInt32(MemoryLayout<UInt32>.size)),
                           "Setting MaximumFramesPerSlice")

            // The C prototype imports with optional pointers, so it can't be passed as AURenderCallback
            // directly; this capture-free trampoline only forwards (no ARC, no allocation).
            var callback = AURenderCallbackStruct(
                inputProc: { refCon, flags, timeStamp, bus, frames, data in
                    sc_renderer_au_callback(refCon, flags, timeStamp, bus, frames, data)
                },
                inputProcRefCon: UnsafeMutableRawPointer(r))
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                                &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                           "Setting the render callback")

            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize")
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        return unit
    }

    private func disposeAudioUnit() {
        guard let unit = audioUnit else { return }
        audioUnit = nil
        Self.dispose(unit)
    }

    /// After this returns the unit no longer calls the render callback.
    private static func dispose(_ unit: AudioUnit) {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw OutputEngineError.audioUnit(operation: operation, status: status) }
    }

    /// The listener only hops to controlQueue; it never holds the engine strongly on the listener
    /// queue, so a last release (→ deinit → stop) can't happen there while listeners are removed.
    private func makeDeviceChangeListener() -> () -> Void {
        let queue = controlQueue
        return { [weak self] in
            queue.async { self?.scheduleRestart() }
        }
    }

    /// Same path as a HAL notification (any thread); lets tests exercise the restart logic.
    func noteDeviceChange() {
        controlQueue.async { [weak self] in self?.scheduleRestart() }
    }

    /// Debounces bursts of HAL notifications into one restart.
    private func scheduleRestart() {
        deviceChangeGeneration += 1
        let generation = deviceChangeGeneration
        controlQueue.asyncAfter(deadline: .now() + Self.deviceChangeDebounce) { [weak self] in
            guard let self, self.deviceChangeGeneration == generation else { return }
            self.restartAfterDeviceChange()
        }
    }

    private func restartAfterDeviceChange() {
        guard locked({ running }) else { return }
        disposeAudioUnit()
        deviceObserver = nil
        locked {
            currentDeviceInfo = nil
            totalLatencyNs = 0
        }
        startDeviceOutputOrWaitForChange()
        DispatchQueue.main.async { [weak self] in
            self?.onDeviceChange?()
        }
    }

    // MARK: - Virtual backend (controlQueue)

    private func startVirtualOutput(wavURL: URL?) throws {
        let writer = try wavURL.map { try WavWriter(url: $0, sampleRate: Int(Self.virtualSampleRate)) }
        let r = try prepareRenderer(outputRate: Self.virtualSampleRate)
        locked {
            sc_renderer_set_output_latency_ns(r, 0)
            totalLatencyNs = 0
        }
        let output = VirtualOutput(renderer: r, writer: writer)
        output.start()
        virtualOutput = output
        print("OutputEngine: Virtual @ 48000 Hz, output latency 0.00 ms\(wavURL.map { ", recording to \($0.path)" } ?? "")")
    }

    private func stopVirtualOutput() {
        guard let output = virtualOutput else { return }
        virtualOutput = nil
        output.stopAndWait()
        do {
            try output.finishRecording()
        } catch {
            print("OutputEngine: virtual output recording failed: \(error)")
        }
    }
}

/// The virtual backend's render thread. Captures only what it needs (never the engine), so the
/// engine can be released while it runs; the engine joins it before touching the renderer again.
private final class VirtualOutput {
    private static let blockFrames: UInt32 = 480
    private static let blockNs: Int64 = 10_000_000
    private static let renderLeadNs: Int64 = 20_000_000
    private static let startDelayNs: Int64 = 50_000_000
    private static let maxSleepNs: Int64 = 2_000_000

    private let renderer: OpaquePointer
    private let writer: WavWriter?
    let startRealNs: Int64

    private let stopLock = NSLock()
    private var stopRequested = false
    private let exited = DispatchSemaphore(value: 0)
    /// Written by the render thread, read after `exited` was signalled.
    private var writeError: Error?

    init(renderer: OpaquePointer, writer: WavWriter?) {
        self.renderer = renderer
        self.writer = writer
        startRealNs = sc_real_now_ns() + Self.startDelayNs
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "MacAudioSync.VirtualOutput"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stopAndWait() {
        stopLock.lock()
        stopRequested = true
        stopLock.unlock()
        exited.wait()
    }

    /// Call after stopAndWait(): finalizes the WAV and writes the `<wav>.json` sidecar.
    func finishRecording() throws {
        guard let writer else { return }
        try writer.finish()
        let sidecar = "{\"startRealNs\": \(startRealNs), \"sampleRate\": \(writer.sampleRate)}"
        try Data(sidecar.utf8).write(to: URL(fileURLWithPath: writer.url.path + ".json"), options: .atomic)
        if let writeError { throw writeError }
    }

    private var shouldStop: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopRequested
    }

    private func run() {
        defer { exited.signal() }
        let frames = Int(Self.blockFrames)
        let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            left.deallocate()
            right.deallocate()
        }
        var block: Int64 = 0
        while true {
            let outputRealNs = startRealNs + block * Self.blockNs
            guard sleep(untilRealNs: outputRealNs - Self.renderLeadNs) else { return }
            sc_renderer_render(renderer, sc_real_ns_to_local_ns(outputRealNs), Self.blockFrames, left, right)
            if let writer, writeError == nil {
                do {
                    try writer.append(left: left, right: right, frames: frames)
                } catch {
                    writeError = error
                }
            }
            block += 1
        }
    }

    /// Sleeps in short steps so a stop request is noticed quickly. Returns false when stopping.
    private func sleep(untilRealNs deadline: Int64) -> Bool {
        while !shouldStop {
            let remaining = deadline - sc_real_now_ns()
            if remaining <= 0 { return true }
            var request = timespec(tv_sec: 0, tv_nsec: Int(min(remaining, Self.maxSleepNs)))
            nanosleep(&request, nil)
        }
        return false
    }
}
