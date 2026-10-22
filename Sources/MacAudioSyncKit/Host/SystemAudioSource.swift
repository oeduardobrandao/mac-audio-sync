import Foundation
import CoreAudio
import SyncCore

public enum SystemAudioError: Error, CustomStringConvertible {
    case unsupportedOS
    case ownProcessNotFound
    case tapCreationFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case noOutputDevice
    /// macOS refused the tap or its IO (System Audio Recording permission).
    case permissionDenied(OSStatus)
    /// Capture died and could not be recovered automatically.
    case captureStopped
    /// Not fatal (capture keeps running): only exact digital silence arrives while other apps play
    /// to the tapped device — what a missing System Audio Recording permission looks like.
    case onlySilence

    public var description: String {
        switch self {
        case .unsupportedOS: return "System audio capture needs macOS 14.2 or later."
        case .ownProcessNotFound: return "Could not identify this app's audio process (start local output first)."
        case .tapCreationFailed(let s): return "Could not tap system audio (\(s))."
        case .aggregateDeviceFailed(let s): return "Could not create the capture device (\(s))."
        case .ioProcFailed(let s): return "Could not start capture (\(s))."
        case .noOutputDevice: return "No default output device."
        case .permissionDenied(let s):
            return "macOS denied access to system audio (\(s)). Allow this app under \"System Audio Recording\" "
                + "in System Settings › Privacy & Security, then start System audio again."
        case .captureStopped:
            return "System audio capture stopped: the output device stopped delivering audio. Start System audio again."
        case .onlySilence:
            return "System audio is capturing only silence while other apps are playing. If their sound is missing, "
                + "allow this app under \"System Audio Recording\" in System Settings › Privacy & Security, "
                + "then start System audio again."
        }
    }
}

/// Captures what other apps play on this Mac's default output device (Core Audio process tap,
/// macOS 14.2+), mutes those originals, and streams it so every device — including this one —
/// plays it at capture time + latencyMs.
///
/// Behaviour:
///  - Resolve own process AudioObjectID (kAudioHardwarePropertyTranslatePIDToProcessObject);
///    if unknown → throw ownProcessNotFound (a tap including ourselves would feed back).
///  - CATapDescription(excludingProcesses: [own], deviceUID: default output, stream: the output
///    stream carrying its preferred stereo pair), stereo mixdown, muteBehavior .mutedWhenTapped,
///    isPrivate: only audio headed to that device is captured and muted; apps playing to other
///    devices are left alone. Private aggregate device whose main sub-device (clock) is that
///    device and whose tap list contains the tap (drift compensation on, tap auto-start). The
///    stream rate is the aggregate's nominal rate. IOProc via AudioDeviceCreateIOProcIDWithBlock.
///  - The aggregate also lists the output device's own input streams (headset or interface
///    microphones), before the tap's. The tap's buffer is located from the aggregate's own input
///    stream layout (last stream, channel count checked) and the IOProc's stream usage enables
///    only that stream, so the HAL never runs those inputs for us. The IOProc reads exactly that
///    buffer and drops any cycle whose layout differs; the timer then rebuilds the capture.
///  - IOProc (RT): sc_ring_write_abl into engine.ring at a frame counter starting at the
///    engine's producedEnd at activation; record the latest (frame, inInputTime host ns) stamp
///    (try-lock, skip if busy). A sample-time jump of more than ~1 ms, or a dropped cycle, starts
///    a new frame/time pairing. Notes whether any non-zero sample has arrived.
///  - A 250 ms timer on engine.queue: on each new pairing beginSegment(startFrame, anchorFrame,
///    anchorHostNs: captureNs + latency, fps); every ~2 s re-anchor with fps = least-squares slope
///    of (frame, captureNs) over the last 60 s (clamped to nominal ± 0.1 %) at the latest stamp.
///    A segment that would start before the previous one is heard to end is shifted later; the
///    shift is kept on every re-anchor and bleeds off at 500 ppm once nothing earlier is left in
///    the timeline.
///  - deactivate(): end the open segment at now + commandDelay, stop writing into the ring at once,
///    and release IOProc, aggregate and tap (order matters) only when that end is heard, so the
///    originals come back as the replay fades out instead of on top of its last `latency` ms.
///    Default-output changes rebuild the capture; rebuilds and capture loss end the segment
///    promptly instead (output latency + margin), as the originals are no longer muted.
///  - Capture loss (device or aggregate gone, IO stopped, rebuild failed, layout keeps changing):
///    isCapturing becomes false and onError is called on the main queue.
///  - Missing permission (the tap still runs but delivers zeros): see SilenceWatch → one
///    non-fatal onError per activation.
public final class SystemAudioSource: HostSource {
    public init(latencyMs: Double = AppConstants.defaultLiveLatencyMs) {
        self.latencyMs = latencyMs
    }

    public static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    public var kind: SourceKind { .systemAudio }
    /// Applies on the next activation.
    public var latencyMs: Double
    /// Main queue: asynchronous failures after activation (and the non-fatal silence warning).
    public var onError: ((String) -> Void)?
    /// Thread-safe: true while the tap is set up and delivering (or waiting for) audio; false
    /// after deactivate() or when capture died (onError is called in that case).
    public var isCapturing: Bool {
        capturingLock.lock()
        defer { capturingLock.unlock() }
        return capturing
    }

    // MARK: Test seams (module-internal)

    /// Builds the capture session at (ring, startFrame). Tests substitute a fake.
    var makeCapture: (RingBuffer, Int64) throws -> TapCaptureSession = SystemAudioSource.makeTapCapture
    /// false: no automatic timer; the owner calls tick() on engine.queue.
    var runsTimer = true
    var rebuildRetryDelay: DispatchTimeInterval = .seconds(1)
    /// How long the silence-while-others-play condition must hold before warning.
    var silenceWarningNs: Int64 = SilenceWatch.defaultThresholdNs

    static func makeTapCapture(ring: RingBuffer, startFrame: Int64) throws -> TapCaptureSession {
        guard #available(macOS 14.2, *) else { throw SystemAudioError.unsupportedOS }
        return try TapCapture.start(ring: ring, startFrame: startFrame)
    }

    // MARK: State (engine.queue only)

    private static let tickInterval = DispatchTimeInterval.milliseconds(250)
    private static let fitIntervalNs: Int64 = 2_000_000_000
    private static let fitWindowNs: Int64 = 60_000_000_000
    private static let minFitSpanNs: Int64 = 1_000_000_000
    private static let maxRateDeviation = 0.001
    /// 3 s without a capture callback: the device stopped delivering audio.
    private static let stallTicks = 12
    /// Automatic rebuilds (layout change, dead capture) allowed without a delivered cycle in between.
    private static let maxRecoveries = 3
    private static let playingProbeIntervalNs: Int64 = 1_000_000_000
    /// 500 ppm: inside the renderer servo's ±1000 ppm range, ~1 ms per 2 s re-anchor (no jump).
    static let offsetBleedPerSecond = 0.0005
    /// Prompt ends land this far past the output latency, i.e. after what is already rendered.
    static let promptCutMarginNs: Int64 = 40_000_000
    static let minPromptCutNs: Int64 = 50_000_000

    private weak var engine: HostEngine?
    private var isActive = false
    /// Bumped on every activate/deactivate so delayed work from an earlier activation is dropped.
    private var generation: UInt64 = 0
    private var latencyNs: Int64 = 0
    private var capture: TapCaptureSession?
    private var timer: DispatchSourceTimer?
    private var defaultOutputObserver: AnyObject?
    private var outputDeviceObserver: AnyObject?
    private let capturingLock = NSLock()
    private var capturing = false

    // Clock tracking for the current capture session (timer side).
    private var nominalRate: Double = 48_000
    private var framesPerSecond: Double = 48_000
    private var segmentID: UInt64?
    /// How much later than capture + latency the open segment plays, because it must not start
    /// before the previous segment is heard to end. Applied on every re-anchor.
    private var segmentOffsetNs: Int64 = 0
    /// Where the next segment starts after a stall closed the previous one.
    private var resumeFrame: Int64?
    private var lastStampCount: UInt64 = 0
    private var ticksWithoutStamp = 0
    private var lastFitNs: Int64 = 0
    private var fitSamples: [TapStamp] = []
    private var recoveries = 0

    // Permission watch (per activation).
    private var silenceWatch = SilenceWatch()
    private var othersPlaying = false
    private var lastPlayingProbeNs: Int64?

    public func activate(engine: HostEngine) throws {
        guard #available(macOS 14.2, *) else { throw SystemAudioError.unsupportedOS }
        if isActive { deactivate() }
        self.engine = engine
        generation &+= 1
        latencyNs = Int64((max(latencyMs, 0) * 1_000_000).rounded())
        silenceWatch = SilenceWatch(thresholdNs: silenceWarningNs)
        othersPlaying = false
        lastPlayingProbeNs = nil
        recoveries = 0
        let startFrame = engine.producedEnd
        do {
            try startCapture(engine: engine)
        } catch {
            self.engine = nil
            throw error
        }
        isActive = true
        if runsTimer { startTimer(queue: engine.queue) }
        defaultOutputObserver = AudioDevices.observeDefaultOutputDevice(queue: engine.queue) { [weak self] in
            self?.outputConfigurationChanged()
        }
        engine.setNowPlaying(NowPlayingMsg(source: .systemAudio, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: startFrame, trackOffsetSec: 0, title: "System audio",
                      artist: "All apps on \(engine.serviceName)", durationSec: nil),
        ]))
    }

    public func deactivate() {
        timer?.cancel()
        timer = nil
        defaultOutputObserver = nil
        outputDeviceObserver = nil
        let session = capture
        capture = nil
        setCapturing(false)
        // Nothing may write into the ring for us any more: the next source appends at producedEnd now.
        session?.detach()
        if isActive, let engine {
            // The tap keeps the originals muted while it runs. End the replay with the usual command
            // delay (it fades out everywhere) and release the tap only when that end is heard, so the
            // originals come back as the replay ends instead of doubling its last `latency` ms.
            let nowNs = HostClock.nowNs()
            var releaseAfterNs: Int64 = 0
            if let open = engine.openSegment, let end = engine.endOpenSegment(atHostNs: nowNs + AppConstants.commandDelayNs) {
                releaseAfterNs = open.hostNs(atFrame: Double(end)) - nowNs - outputLatencyNs(engine)
            }
            engine.setNowPlaying(NowPlayingMsg(source: .none, isPlaying: false, tracks: []))
            if let session { Self.release(session, afterNs: releaseAfterNs, queue: engine.queue) }
        } else {
            session?.stop()
        }
        isActive = false
        generation &+= 1
        segmentID = nil
        segmentOffsetNs = 0
        engine = nil
    }

    /// Stops a detached session after `afterNs` (clamped to [0, commandDelay]). Not tied to
    /// `generation`: it must always run.
    private static func release(_ session: TapCaptureSession, afterNs: Int64, queue: DispatchQueue) {
        let delayNs = min(max(afterNs, 0), AppConstants.commandDelayNs)
        guard delayNs > 0 else {
            session.stop()
            return
        }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs))) { session.stop() }
    }

    // MARK: Capture lifecycle

    private func startCapture(engine: HostEngine) throws {
        let session = try makeCapture(engine.ring, engine.producedEnd)
        capture = session
        nominalRate = session.nominalRate > 0 ? session.nominalRate : 48_000
        framesPerSecond = nominalRate
        segmentID = nil
        segmentOffsetNs = 0
        resumeFrame = nil
        lastStampCount = 0
        ticksWithoutStamp = 0
        fitSamples = []
        outputDeviceObserver = AudioDevices.observeDevice(session.outputDevice, queue: engine.queue) { [weak self] in
            self?.outputConfigurationChanged()
        }
        setCapturing(true)
    }

    private func stopCapture() {
        outputDeviceObserver = nil
        capture?.stop()
        capture = nil
        setCapturing(false)
    }

    private func setCapturing(_ value: Bool) {
        capturingLock.lock()
        capturing = value
        capturingLock.unlock()
    }

    /// Default output device changed, or the current one changed its rate / died.
    private func outputConfigurationChanged() {
        guard isActive else { return }
        if let capture, let device = AudioDevices.defaultOutputDevice(), device == capture.outputDevice,
           SystemAudioHAL.isAlive(device) {
            // Unknown rates count as unchanged so a failing read can't trigger rebuild loops.
            let rate = SystemAudioHAL.nominalSampleRate(device) ?? capture.outputRate
            if capture.outputRate <= 0 || abs(rate - capture.outputRate) < 1 { return }
        }
        recoveries = 0
        rebuildCapture(retryOnFailure: true)
    }

    /// Tears the tap/aggregate down and builds it again on the current default output device. The
    /// stream stays contiguous: the new capture writes from producedEnd and its first stamp begins
    /// the next segment.
    private func rebuildCapture(retryOnFailure: Bool) {
        guard isActive, let engine else { return }
        // The old tap's originals play live again as soon as it is gone (or already do, when its
        // device went away): end the replay promptly rather than at producedEnd, `latency` later.
        endSegmentPromptly(engine)
        stopCapture()
        do {
            try startCapture(engine: engine)
        } catch {
            guard retryOnFailure else {
                captureLost(error)
                return
            }
            // Device switches arrive in bursts and the new device may not be ready yet.
            let generation = self.generation
            engine.queue.asyncAfter(deadline: .now() + rebuildRetryDelay) { [weak self] in
                guard let self, self.isActive, self.generation == generation, self.capture == nil else { return }
                self.rebuildCapture(retryOnFailure: false)
            }
        }
    }

    /// Automatic recovery from a dead capture or a changed buffer layout, with a cap so a device that
    /// keeps failing isn't rebuilt forever.
    private func recover() {
        recoveries += 1
        guard recoveries <= Self.maxRecoveries else {
            captureLost(SystemAudioError.captureStopped)
            return
        }
        rebuildCapture(retryOnFailure: true)
    }

    /// Capture is gone until the default output changes or the source is activated again.
    private func captureLost(_ error: Error) {
        if let engine { endSegmentPromptly(engine) }
        stopCapture()
        report(error)
    }

    /// Ends our open segment just after what the renderer has already rendered (a fade, no cut).
    private func endSegmentPromptly(_ engine: HostEngine) {
        if isSegmentOpen(engine) {
            let leadNs = Self.promptCutLeadNs(outputLatencyNs: outputLatencyNs(engine))
            engine.endOpenSegment(atHostNs: HostClock.nowNs() + leadNs)
        }
        segmentID = nil
        segmentOffsetNs = 0
    }

    static func promptCutLeadNs(outputLatencyNs: Int64) -> Int64 {
        max(max(outputLatencyNs, 0) + promptCutMarginNs, minPromptCutNs)
    }

    private func outputLatencyNs(_ engine: HostEngine) -> Int64 {
        guard let ms = engine.output?.outputLatencyMs, ms.isFinite, ms > 0 else { return 0 }
        return Int64((ms * 1_000_000).rounded())
    }

    private func report(_ error: Error) {
        let message = (error as? SystemAudioError)?.description ?? error.localizedDescription
        DispatchQueue.main.async { [weak self] in
            self?.onError?(message)
        }
    }

    // MARK: Segment timing

    private func startTimer(queue: DispatchQueue) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: Self.tickInterval, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        self.timer = timer
    }

    private func isSegmentOpen(_ engine: HostEngine) -> Bool {
        guard let segmentID else { return false }
        return engine.openSegment?.id == segmentID
    }

    /// On engine.queue, every 250 ms while active.
    func tick() {
        guard let engine, let capture else { return }
        let snapshot = capture.snapshot()

        if snapshot.layoutMismatches > 0 {
            // The aggregate's buffer layout changed under the IOProc (device inputs came or went), so
            // it drops every cycle. Locate the tap again in a fresh aggregate.
            recover()
            return
        }
        if let start = snapshot.start {
            beginSegment(engine: engine, startFrame: start.frame, anchor: start.anchor)
        }
        let delivered = snapshot.count != lastStampCount
        if delivered {
            lastStampCount = snapshot.count
            ticksWithoutStamp = 0
            recoveries = 0
        } else {
            ticksWithoutStamp += 1
        }
        watchForMissingPermission(capture: capture, snapshot: snapshot)

        guard delivered, let latest = snapshot.latest else {
            if !delivered, ticksWithoutStamp % Self.stallTicks == 0 {
                handleStall(engine: engine, capture: capture, hasDelivered: snapshot.count > 0)
            }
            return
        }
        guard isSegmentOpen(engine) else {
            // Capture resumed after a stall without a sample-time jump: same clock line, new segment.
            if let resumeFrame {
                beginSegment(engine: engine, startFrame: resumeFrame, anchor: latest)
            }
            return
        }
        trackCaptureClock(engine: engine, latest: latest)
    }

    private func handleStall(engine: HostEngine, capture: TapCaptureSession, hasDelivered: Bool) {
        if isSegmentOpen(engine) {
            // Close the segment so playback doesn't wait on frames that may never come.
            resumeFrame = engine.endOpenSegment(atFrame: engine.producedEnd)
            segmentID = nil
            segmentOffsetNs = 0
        }
        // A running tap delivers cycles even when everything is silent, so a stall after delivery
        // means the IO stopped or the aggregate is gone (device removed, coreaudiod restarted).
        // Waiting for the first audio (tap auto-start) only counts when the aggregate is gone.
        if !capture.isHealthy(hasDelivered: hasDelivered) {
            recover()
        }
    }

    private func watchForMissingPermission(capture: TapCaptureSession, snapshot: TapSnapshot) {
        guard silenceWatch.isUndecided else { return }
        let nowNs = HostClock.nowNs()
        if !snapshot.sawSignal, lastPlayingProbeNs.map({ nowNs - $0 >= Self.playingProbeIntervalNs }) ?? true {
            othersPlaying = capture.otherProcessesPlaying()
            lastPlayingProbeNs = nowNs
        }
        let stalled = snapshot.count > 0 && ticksWithoutStamp >= Self.stallTicks
        if silenceWatch.update(nowNs: nowNs, sawSignal: snapshot.sawSignal, stalled: stalled,
                               othersPlaying: othersPlaying) {
            report(SystemAudioError.onlySilence)
        }
    }

    private func beginSegment(engine: HostEngine, startFrame: Int64, anchor: TapStamp) {
        let lineNs = anchor.ns + latencyNs
        var offsetNs: Int64 = 0
        if let open = engine.openSegment {
            // Segments must not overlap in time: never start before the previous one is heard to end.
            let previousEndNs = open.hostNs(atFrame: Double(startFrame))
            let startNs = lineNs + Int64((Double(startFrame - anchor.frame) * 1e9 / framesPerSecond).rounded())
            offsetNs = max(previousEndNs - startNs, 0)
        }
        // Kept for the re-anchors, which would otherwise move the segment back by the shift.
        segmentOffsetNs = offsetNs
        let segment = engine.beginSegment(startFrame: startFrame, anchorFrame: Double(anchor.frame),
                                          anchorHostNs: lineNs + offsetNs, framesPerSecond: framesPerSecond)
        segmentID = segment.id
        resumeFrame = nil
        fitSamples = [anchor]
        lastFitNs = anchor.ns
    }

    /// Follows the capture device's clock: the tap's frames advance at the output device's real
    /// rate, which drifts against the host clock by a few ppm.
    private func trackCaptureClock(engine: HostEngine, latest: TapStamp) {
        if let last = fitSamples.last, latest.ns <= last.ns { return }
        fitSamples.append(latest)
        let windowStart = latest.ns - Self.fitWindowNs
        if let firstKept = fitSamples.firstIndex(where: { $0.ns >= windowStart }), firstKept > 0 {
            fitSamples.removeFirst(firstKept)
        }
        guard latest.ns - lastFitNs >= Self.fitIntervalNs,
              let measured = Self.leastSquaresRate(fitSamples, minSpanNs: Self.minFitSpanNs) else { return }
        let elapsedNs = latest.ns - lastFitNs
        lastFitNs = latest.ns

        if let corrected = Self.correctedNominalRate(nominal: nominalRate, measured: measured) {
            // The reported rate was wrong; restart the timeline on the measured one.
            nominalRate = corrected
            framesPerSecond = corrected
            beginSegment(engine: engine, startFrame: engine.producedEnd, anchor: latest)
            return
        }
        framesPerSecond = min(max(measured, nominalRate * (1 - Self.maxRateDeviation)),
                              nominalRate * (1 + Self.maxRateDeviation))
        segmentOffsetNs = bledOffset(engine: engine, latest: latest, elapsedNs: elapsedNs)
        engine.reanchorOpenSegment(anchorFrame: Double(latest.frame), anchorHostNs: latest.ns + latencyNs + segmentOffsetNs,
                                   framesPerSecond: framesPerSecond)
    }

    /// The stored offset after `elapsedNs` of bleeding, but never so small that the open segment
    /// would start before a previous segment still in the timeline is heard to end.
    private func bledOffset(engine: HostEngine, latest: TapStamp, elapsedNs: Int64) -> Int64 {
        guard segmentOffsetNs > 0 else { return 0 }
        var offsetNs = Self.bleed(segmentOffsetNs, elapsedNs: elapsedNs)
        let segments = engine.segments
        if segments.count >= 2, let open = segments.last, open.endFrame == nil,
           let previousEnd = segments[segments.count - 2].endFrame {
            let previousEndNs = segments[segments.count - 2].hostNs(atFrame: Double(previousEnd))
            let startNs = latest.ns + latencyNs
                + Int64((Double(open.startFrame - latest.frame) * 1e9 / framesPerSecond).rounded())
            offsetNs = max(offsetNs, previousEndNs - startNs)
        }
        return min(max(offsetNs, 0), segmentOffsetNs)
    }

    /// `offsetNs` reduced at offsetBleedPerSecond over `elapsedNs` (never below 0).
    static func bleed(_ offsetNs: Int64, elapsedNs: Int64) -> Int64 {
        guard offsetNs > 0 else { return 0 }
        guard elapsedNs > 0 else { return offsetNs }
        let stepNs = Int64((Double(elapsedNs) * offsetBleedPerSecond).rounded(.down))
        return max(offsetNs - stepNs, 0)
    }

    /// Slope (frames per second) of frame vs. time, or nil if the samples span less than `minSpanNs`.
    static func leastSquaresRate(_ samples: [TapStamp], minSpanNs: Int64) -> Double? {
        guard samples.count >= 4, let first = samples.first, let last = samples.last,
              last.ns - first.ns >= minSpanNs else { return nil }
        // Offsets from the first sample keep the sums well inside Double precision.
        let n = Double(samples.count)
        var meanX = 0.0, meanY = 0.0
        for s in samples {
            meanX += Double(s.ns - first.ns) * 1e-9
            meanY += Double(s.frame - first.frame)
        }
        meanX /= n
        meanY /= n
        var sxy = 0.0, sxx = 0.0
        for s in samples {
            let dx = Double(s.ns - first.ns) * 1e-9 - meanX
            let dy = Double(s.frame - first.frame) - meanY
            sxy += dx * dy
            sxx += dx * dx
        }
        return sxx > 0 ? sxy / sxx : nil
    }

    /// A measured rate more than 1 % off the nominal one means the reported format was wrong (not
    /// drift); returns the standard rate it matches, if any.
    static func correctedNominalRate(nominal: Double, measured: Double) -> Double? {
        guard nominal > 0, abs(measured / nominal - 1) > 0.01 else { return nil }
        let standardRates: [Double] = [8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000,
                                       88_200, 96_000, 176_400, 192_000]
        guard let nearest = standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }),
              abs(nearest / measured - 1) < 0.005 else { return nil }
        return nearest
    }

    /// Sample-time deviation that counts as a dropout or clock reset: ~1 ms (at least 2 frames).
    /// One skipped IO cycle of any usual size is more; rounding jitter never is. A smaller slip
    /// stays far below the renderer's 8 ms jump threshold and is absorbed by the next re-anchor.
    static func discontinuityToleranceFrames(rate: Double) -> Double {
        max(2, rate.isFinite ? rate * 0.001 : 0)
    }

    /// Index of the stream carrying 1-based device channel `channel`, given each stream's channels.
    static func streamIndex(ofChannel channel: UInt32, channelsPerStream: [UInt32]) -> Int? {
        guard channel > 0 else { return nil }
        var first: UInt32 = 1
        for (index, channels) in channelsPerStream.enumerated() {
            if channel < first &+ channels { return index }
            first &+= channels
        }
        return nil
    }
}

// MARK: - Missing-permission heuristic

/// Without the System Audio Recording permission macOS still creates and runs the tap; it just
/// delivers exact zeros (and, being a muting tap, may still mute the originals). There is no API
/// to ask, so this watches for: no non-zero sample since capture started, while at least one other
/// process is running output IO on the tapped device, continuously for `thresholdNs` (and the IO
/// isn't stalled). Real program audio is practically never bit-exact zero for seconds, and a quiet
/// system has no other process playing to the device, so neither alone raises it. What remains is
/// an app holding an output stream open while producing pure silence (a paused player that keeps
/// its stream for a while, a muted app); the threshold and the conditional wording of the message
/// absorb that. Warns at most once; any non-zero sample settles it for good.
struct SilenceWatch: Equatable {
    static let defaultThresholdNs: Int64 = 10_000_000_000

    var thresholdNs: Int64
    /// Non-zero audio arrived: the permission works.
    private(set) var confirmed = false
    private(set) var warned = false
    private(set) var suspectSinceNs: Int64?

    init(thresholdNs: Int64 = SilenceWatch.defaultThresholdNs) {
        self.thresholdNs = thresholdNs
    }

    var isUndecided: Bool { !confirmed && !warned }

    /// sawSignal: a non-zero sample arrived since capture start. stalled: cycles had arrived but
    /// stopped. othersPlaying: another process runs output on the tapped device. Returns true
    /// exactly once, when the warning is due.
    mutating func update(nowNs: Int64, sawSignal: Bool, stalled: Bool, othersPlaying: Bool) -> Bool {
        guard isUndecided else { return false }
        if sawSignal {
            confirmed = true
            suspectSinceNs = nil
            return false
        }
        guard othersPlaying, !stalled else {
            suspectSinceNs = nil
            return false
        }
        let since = suspectSinceNs ?? nowNs
        suspectSinceNs = since
        guard nowNs - since >= thresholdNs else { return false }
        warned = true
        return true
    }
}

// MARK: - Capture session

/// A (stream frame, local ns) pairing from the capture clock.
struct TapStamp: Equatable {
    var frame: Int64
    var ns: Int64
}

struct TapSnapshot {
    /// Increments on every published stamp.
    var count: UInt64
    var latest: TapStamp?
    /// A new frame↔time line starts at `frame` (capture start or discontinuity), anchored at `anchor`.
    var start: (frame: Int64, anchor: TapStamp)?
    /// A non-zero sample has arrived since the session started.
    var sawSignal = false
    /// Cycles dropped because their buffer layout didn't match the session's.
    var layoutMismatches: UInt64 = 0
}

protocol TapCaptureSession: AnyObject {
    var outputDevice: AudioDeviceID { get }
    /// Nominal rate of the output device when the session was built (0 if unknown).
    var outputRate: Double { get }
    /// Nominal stream rate of the captured audio.
    var nominalRate: Double { get }
    /// Latest stamps; consumes the pending segment start.
    func snapshot() -> TapSnapshot
    /// Stops writing into the ring before returning; the tap keeps being read (originals stay
    /// muted) until stop().
    func detach()
    /// Idempotent.
    func stop()
    /// false when the aggregate is gone, or (after delivering) its IO no longer runs.
    func isHealthy(hasDelivered: Bool) -> Bool
    /// Whether another process currently runs output IO on the tapped device.
    func otherProcessesPlaying() -> Bool
}

/// Where the tap's buffers sit in the IOProc's input buffer list.
struct TapBufferLayout: Equatable {
    /// Buffers every cycle carries: the output device's own inputs first, then the tap.
    var bufferCount: Int
    var tapIndex: Int
    var tapBuffers: Int
    var channelsPerTapBuffer: UInt32

    /// Locates the tap in the aggregate's input layout (channels per buffer). Sub-device streams
    /// come first, taps last; the leading part must be exactly the output device's input buffers —
    /// or nothing, when `allowMissingDeviceInputs` (an output that is itself an aggregate can't be
    /// a sub-device, so the capture aggregate holds only the tap). Every tap buffer must have the
    /// tap's channel layout. nil: the layout isn't one the tap can be read from safely.
    static func locate(bufferChannels: [UInt32], deviceInputBuffers: Int, tapChannels: UInt32,
                       tapNonInterleaved: Bool, allowMissingDeviceInputs: Bool) -> TapBufferLayout? {
        guard tapChannels > 0 else { return nil }
        let tapBuffers = tapNonInterleaved ? Int(tapChannels) : 1
        let perBuffer: UInt32 = tapNonInterleaved ? 1 : tapChannels
        let leading = bufferChannels.count - tapBuffers
        guard leading >= 0, leading == deviceInputBuffers || (allowMissingDeviceInputs && leading == 0),
              bufferChannels[leading...].allSatisfy({ $0 == perBuffer }) else { return nil }
        return TapBufferLayout(bufferCount: bufferChannels.count, tapIndex: leading, tapBuffers: tapBuffers,
                               channelsPerTapBuffer: perBuffer)
    }

    /// kAudioDevicePropertyIOProcStreamUsage flags (one buffer per stream): only the tap's on.
    var inputStreamUsage: [UInt32] {
        (0..<bufferCount).map { $0 >= tapIndex ? 1 : 0 }
    }
}

/// IOProc-private state; only the IOProc touches it while the session runs (`detached` is written
/// on the IOProc's own serial queue).
struct TapIOState {
    var nextFrame: Int64
    /// Set at capture start, at every discontinuity and after a dropped cycle until published.
    var pendingStartFrame: Int64?
    var lastSampleTime: Double?
    var lastFrames: Double = 0
    /// A non-zero sample has arrived (only scanned for until it has).
    var sawSignal = false
    var layoutMismatches: UInt64 = 0
    /// Retired session: cycles keep the tap read but write and publish nothing.
    var detached = false

    init(nextFrame: Int64) {
        self.nextFrame = nextFrame
        pendingStartFrame = nextFrame
    }
}

/// Shared between the IOProc (try-lock) and the timer (lock).
struct TapSharedStamps {
    var count: UInt64 = 0
    var latestFrame: Int64 = 0
    var latestTicks: UInt64 = 0
    var hasStart = false
    var startFrame: Int64 = 0
    var startAnchorFrame: Int64 = 0
    var startAnchorTicks: UInt64 = 0
    var sawSignal = false
    var layoutMismatches: UInt64 = 0
}

/// Everything the IOProc needs, as plain values and raw pointers (no ARC on the audio thread).
struct TapIOContext {
    let ring: OpaquePointer
    let io: UnsafeMutablePointer<TapIOState>
    let shared: UnsafeMutablePointer<TapSharedStamps>
    let lock: UnsafeMutablePointer<os_unfair_lock>
    /// Holds the tap's buffers when the list also carries (disabled) device input buffers.
    let scratch: UnsafeMutablePointer<AudioBufferList>
    let scratchCapacity: Int
    let layout: TapBufferLayout
    let discontinuityFrames: Double
    let sampleTimeValid: UInt32
    let hostTimeValid: UInt32
}

/// The variable-length `mBuffers` array, by plain pointer arithmetic (same trick as the CoreAudio
/// overlay, whose UnsafeMutableAudioBufferListPointer isn't inlinable and would call out of the
/// audio thread).
@inline(__always)
private func audioBuffers(of list: UnsafePointer<AudioBufferList>) -> UnsafePointer<AudioBuffer> {
    UnsafeRawPointer(list + 1).assumingMemoryBound(to: AudioBuffer.self) - 1
}

/// Real-time: called once per aggregate-device cycle on the capture queue. No allocation, no
/// blocking locks, no Objective-C, no ARC.
func tapCaptureCycle(_ context: TapIOContext, _ input: UnsafePointer<AudioBufferList>,
                     _ time: UnsafePointer<AudioTimeStamp>) {
    let io = context.io
    if io.pointee.detached { return }
    let layout = context.layout
    let count = Int(input.pointee.mNumberBuffers)
    let buffers = audioBuffers(of: input)
    // Only ever the tap's own buffers, located when the session was built. A list of another shape
    // (device inputs appeared or vanished) is dropped, never read at another index: whatever else
    // is in it is the output device's microphone.
    guard count == layout.bufferCount, layout.tapIndex + layout.tapBuffers <= count,
          layout.tapBuffers <= context.scratchCapacity else {
        dropCycle(context, mismatch: true)
        return
    }
    let first = buffers[layout.tapIndex]
    var b = layout.tapIndex
    while b < layout.tapIndex + layout.tapBuffers {
        let buffer = buffers[b]
        guard buffer.mData != nil, buffer.mNumberChannels == layout.channelsPerTapBuffer,
              buffer.mDataByteSize == first.mDataByteSize else {
            dropCycle(context, mismatch: true)
            return
        }
        b += 1
    }
    let frames = first.mDataByteSize / (layout.channelsPerTapBuffer * UInt32(MemoryLayout<Float32>.size))
    guard frames > 0 else {
        dropCycle(context, mismatch: false)
        return
    }

    var tapList = input
    if layout.tapIndex > 0 {
        context.scratch.pointee.mNumberBuffers = UInt32(layout.tapBuffers)
        let scratch = UnsafeMutablePointer(mutating: audioBuffers(of: context.scratch))
        var i = 0
        while i < layout.tapBuffers {
            scratch[i] = buffers[layout.tapIndex + i]
            i += 1
        }
        tapList = UnsafePointer(context.scratch)
    }

    let frame = io.pointee.nextFrame
    let stamp = time.pointee
    if stamp.mFlags.rawValue & context.sampleTimeValid != 0 {
        if let last = io.pointee.lastSampleTime,
           (stamp.mSampleTime - (last + io.pointee.lastFrames)).magnitude > context.discontinuityFrames {
            // Dropout or clock reset: the frame↔time line from before no longer holds.
            io.pointee.pendingStartFrame = frame
        }
        io.pointee.lastSampleTime = stamp.mSampleTime
        io.pointee.lastFrames = Double(frames)
    }
    if !io.pointee.sawSignal, containsSignal(buffers, from: layout.tapIndex, count: layout.tapBuffers) {
        io.pointee.sawSignal = true
    }

    _ = sc_ring_write_abl(context.ring, frame, tapList, frames)
    // Advance by everything delivered (not just what was appended) so nextFrame stays == writtenEnd.
    io.pointee.nextFrame = frame + Int64(frames)

    guard stamp.mFlags.rawValue & context.hostTimeValid != 0, os_unfair_lock_trylock(context.lock) else { return }
    let shared = context.shared
    shared.pointee.count &+= 1
    shared.pointee.latestFrame = frame
    shared.pointee.latestTicks = stamp.mHostTime
    shared.pointee.sawSignal = io.pointee.sawSignal
    shared.pointee.layoutMismatches = io.pointee.layoutMismatches
    if let start = io.pointee.pendingStartFrame {
        shared.pointee.hasStart = true
        shared.pointee.startFrame = start
        shared.pointee.startAnchorFrame = frame
        shared.pointee.startAnchorTicks = stamp.mHostTime
        io.pointee.pendingStartFrame = nil
    }
    os_unfair_lock_unlock(context.lock)
}

/// A cycle that wrote nothing. The frames stay contiguous, but time went on, so the next written
/// cycle starts a new frame↔time line.
@inline(__always)
private func dropCycle(_ context: TapIOContext, mismatch: Bool) {
    let io = context.io
    if io.pointee.pendingStartFrame == nil {
        io.pointee.pendingStartFrame = io.pointee.nextFrame
    }
    guard mismatch else { return }
    io.pointee.layoutMismatches &+= 1
    guard os_unfair_lock_trylock(context.lock) else { return }
    context.shared.pointee.layoutMismatches = io.pointee.layoutMismatches
    os_unfair_lock_unlock(context.lock)
}

/// Any sample that isn't ±0 in buffers [from, from + count).
@inline(__always)
private func containsSignal(_ buffers: UnsafePointer<AudioBuffer>, from: Int, count: Int) -> Bool {
    var b = from
    while b < from + count {
        let buffer = buffers[b]
        if let data = buffer.mData {
            let samples = data.assumingMemoryBound(to: Float32.self)
            let n = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size
            var i = 0
            while i < n {
                if samples[i] != 0 { return true }
                i += 1
            }
        }
        b += 1
    }
    return false
}

/// One process tap + private aggregate device + IOProc writing into the Host ring.
@available(macOS 14.2, *)
private final class TapCapture: TapCaptureSession {
    private(set) var outputDevice = AudioDeviceID(kAudioObjectUnknown)
    private(set) var outputRate: Double = 0
    private(set) var nominalRate: Double = 0

    /// Sub-device streams can show up in a new aggregate a moment after it is created.
    private static let layoutAttempts = 20
    private static let layoutRetryMicroseconds: UInt32 = 25_000

    private let ring: RingBuffer
    private let io: UnsafeMutablePointer<TapIOState>
    private let shared: UnsafeMutablePointer<TapSharedStamps>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var scratch: UnsafeMutableAudioBufferListPointer?
    private let ioQueue = DispatchQueue(label: "MacAudioSync.SystemAudioCapture", qos: .userInteractive)
    private var ownProcess = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    /// Builds and starts the capture; anything created before a failure is destroyed again.
    static func start(ring: RingBuffer, startFrame: Int64) throws -> TapCapture {
        let capture = TapCapture(ring: ring, startFrame: startFrame)
        do {
            try capture.build()
        } catch {
            capture.stop()
            throw error
        }
        return capture
    }

    private init(ring: RingBuffer, startFrame: Int64) {
        self.ring = ring
        io = .allocate(capacity: 1)
        io.initialize(to: TapIOState(nextFrame: startFrame))
        shared = .allocate(capacity: 1)
        shared.initialize(to: TapSharedStamps())
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        stop()
        io.deinitialize(count: 1)
        io.deallocate()
        shared.deinitialize(count: 1)
        shared.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
        if let scratch {
            free(scratch.unsafeMutablePointer)
        }
    }

    private func build() throws {
        ownProcess = try SystemAudioHAL.ownProcessObject()
        guard let device = AudioDevices.defaultOutputDevice(), let outputUID = AudioDevices.deviceUID(device) else {
            throw SystemAudioError.noOutputDevice
        }
        outputDevice = device
        outputRate = SystemAudioHAL.nominalSampleRate(device) ?? 0

        // Only audio headed to this device: apps playing elsewhere (a call on a headset, a DAW on an
        // interface) are neither captured nor muted. Excluding our own process keeps our renderer's
        // output out of the tap (no feedback loop). Mixed down to stereo.
        let description = CATapDescription(excludingProcesses: [ownProcess], deviceUID: outputUID,
                                           stream: UInt(SystemAudioHAL.stereoOutputStreamIndex(device)))
        description.isMixdown = true
        description.isMono = false
        description.uuid = UUID()
        description.name = "Mac Audio Sync"
        description.isPrivate = true
        // Left alone, those apps would sound here immediately while every Speaker plays the same
        // audio `latency` later. Muting the originals and playing the captured stream through our
        // own renderer puts this Mac on the shared timeline (capture time + latency) like the others.
        description.muteBehavior = .mutedWhenTapped
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw Self.error(status, otherwise: .tapCreationFailed(status))
        }

        let format = try SystemAudioHAL.tapFormat(tapID)
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0, format.mSampleRate > 0 else {
            throw SystemAudioError.tapCreationFailed(kAudioDeviceUnsupportedFormatError)
        }
        let deviceInputBuffers = SystemAudioHAL.bufferChannels(device, scope: kAudioObjectPropertyScopeInput).count
        let outputIsAggregate = SystemAudioHAL.transportType(device) == kAudioDeviceTransportTypeAggregate

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mac Audio Sync Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != kAudioObjectUnknown else {
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            throw SystemAudioError.aggregateDeviceFailed(status)
        }
        let layout = try locateTap(format: format, deviceInputBuffers: deviceInputBuffers,
                                   outputIsAggregate: outputIsAggregate)
        // Frames arrive at the rate the aggregate runs at (read once its sub-device is attached);
        // the tap's format can report another one.
        nominalRate = SystemAudioHAL.nominalSampleRate(aggregateID) ?? format.mSampleRate
        let scratchCapacity = max(layout.tapBuffers, 1)
        let scratch = AudioBufferList.allocate(maximumBuffers: scratchCapacity)
        self.scratch = scratch
        let context = TapIOContext(ring: ring.raw, io: io, shared: shared, lock: lock,
                                   scratch: scratch.unsafeMutablePointer, scratchCapacity: scratchCapacity,
                                   layout: layout,
                                   discontinuityFrames: SystemAudioSource.discontinuityToleranceFrames(rate: nominalRate),
                                   sampleTimeValid: AudioTimeStampFlags.sampleTimeValid.rawValue,
                                   hostTimeValid: AudioTimeStampFlags.hostTimeValid.rawValue)
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, ioQueue) { _, input, inputTime, _, _ in
            tapCaptureCycle(context, input, inputTime)
        }
        guard status == noErr, let ioProcID else {
            self.ioProcID = nil
            throw SystemAudioError.ioProcFailed(status == noErr ? kAudioHardwareUnspecifiedError : status)
        }
        if layout.tapIndex > 0 {
            // The output device's own inputs (headset or interface microphones) are in the aggregate:
            // enable only the tap's stream for this IOProc so the HAL never runs them for us.
            try SystemAudioHAL.setInputStreamUsage(aggregateID, ioProc: ioProcID, usage: layout.inputStreamUsage)
        }
        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else { throw Self.error(status, otherwise: .ioProcFailed(status)) }
        isRunning = true
    }

    /// The tap's position in the aggregate's input buffer list (polled: sub-device streams can
    /// appear late). Fails rather than guessing.
    private func locateTap(format: AudioStreamBasicDescription, deviceInputBuffers: Int,
                           outputIsAggregate: Bool) throws -> TapBufferLayout {
        // IOProc lists normally carry one (interleaved) buffer per stream; a planar tap layout is
        // only tried when the tap's format says so and the interleaved one doesn't fit.
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        for attempt in 0..<Self.layoutAttempts {
            if attempt > 0 { usleep(Self.layoutRetryMicroseconds) }
            let channels = SystemAudioHAL.bufferChannels(aggregateID, scope: kAudioObjectPropertyScopeInput)
            let allowMissing = outputIsAggregate || attempt == Self.layoutAttempts - 1
            for nonInterleaved in planar ? [false, true] : [false] {
                if let layout = TapBufferLayout.locate(bufferChannels: channels, deviceInputBuffers: deviceInputBuffers,
                                                       tapChannels: format.mChannelsPerFrame,
                                                       tapNonInterleaved: nonInterleaved,
                                                       allowMissingDeviceInputs: allowMissing) {
                    return layout
                }
            }
        }
        throw SystemAudioError.aggregateDeviceFailed(kAudioHardwareBadStreamError)
    }

    private static func error(_ status: OSStatus, otherwise: SystemAudioError) -> SystemAudioError {
        status == kAudioDevicePermissionsError ? .permissionDenied(status) : otherwise
    }

    func detach() {
        guard isRunning else { return }
        // The IOProc runs on ioQueue: once this block has run, no cycle writes any more.
        ioQueue.sync { io.pointee.detached = true }
    }

    /// Idempotent. Order matters: IOProc, then the aggregate that uses the tap, then the tap.
    func stop() {
        if let ioProcID {
            if isRunning {
                AudioDeviceStop(aggregateID, ioProcID)
                isRunning = false
            }
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
            // Wait out a cycle that may still be running on the capture queue.
            ioQueue.sync {}
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    func isHealthy(hasDelivered: Bool) -> Bool {
        guard ioProcID != nil, aggregateID != kAudioObjectUnknown, SystemAudioHAL.isAlive(aggregateID) else { return false }
        if hasDelivered, SystemAudioHAL.uint32(aggregateID, kAudioDevicePropertyDeviceIsRunning) == 0 { return false }
        return true
    }

    func otherProcessesPlaying() -> Bool {
        SystemAudioHAL.processesPlaying(to: outputDevice, excluding: ownProcess)
    }

    func snapshot() -> TapSnapshot {
        os_unfair_lock_lock(lock)
        let stamps = shared.pointee
        shared.pointee.hasStart = false
        os_unfair_lock_unlock(lock)

        var snapshot = TapSnapshot(count: stamps.count, latest: nil, start: nil, sawSignal: stamps.sawSignal,
                                   layoutMismatches: stamps.layoutMismatches)
        if stamps.count > 0 {
            snapshot.latest = TapStamp(frame: stamps.latestFrame, ns: HostClock.ticksToNs(stamps.latestTicks))
        }
        if stamps.hasStart {
            let anchor = TapStamp(frame: stamps.startAnchorFrame, ns: HostClock.ticksToNs(stamps.startAnchorTicks))
            snapshot.start = (stamps.startFrame, anchor)
        }
        return snapshot
    }
}

// MARK: - HAL helpers

private enum SystemAudioHAL {
    static func ownProcessObject() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        guard status == noErr, object != kAudioObjectUnknown else { throw SystemAudioError.ownProcessNotFound }
        return object
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// false only when the HAL says so (dead, or the object no longer exists); unknown counts as alive.
    static func isAlive(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        if status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError { return false }
        return status != noErr || value != 0
    }

    static func transportType(_ device: AudioObjectID) -> UInt32? {
        uint32(device, kAudioDevicePropertyTransportType)
    }

    /// Channels of each buffer in the device's IOProc buffer list for `scope` (one per stream).
    static func bufferChannels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return [] }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                       alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { $0.mNumberChannels }
    }

    /// The output stream that carries the device's preferred stereo pair (0 if unknown).
    static func stereoOutputStreamIndex(_ device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelsForStereo,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var pair: (UInt32, UInt32) = (0, 0)
        var size = UInt32(MemoryLayout<(UInt32, UInt32)>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &pair) == noErr else { return 0 }
        let streams = bufferChannels(device, scope: kAudioObjectPropertyScopeOutput)
        return SystemAudioSource.streamIndex(ofChannel: pair.0, channelsPerStream: streams) ?? 0
    }

    /// Sets the IOProc's input stream usage to `usage` (one flag per stream; the stream count must match).
    static func setInputStreamUsage(_ device: AudioObjectID, ioProc: AudioDeviceIOProcID, usage: [UInt32]) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        let countOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mNumberStreams) ?? 8
        let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let flagSize = MemoryLayout<UInt32>.size
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard status == noErr else { throw SystemAudioError.ioProcFailed(status) }
        let capacity = max(Int(size), flagsOffset + usage.count * flagSize, MemoryLayout<AudioHardwareIOProcStreamUsage>.size)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: capacity,
                                                       alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
        // The GET needs mIOProc filled in to know which IOProc's usage to return.
        storage.storeBytes(of: unsafeBitCast(ioProc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage)
        guard status == noErr else { throw SystemAudioError.ioProcFailed(status) }
        let streams = Int(storage.load(fromByteOffset: countOffset, as: UInt32.self))
        guard streams == usage.count, flagsOffset + streams * flagSize <= capacity else {
            throw SystemAudioError.ioProcFailed(kAudioHardwareBadStreamError)
        }
        for (i, flag) in usage.enumerated() {
            storage.storeBytes(of: flag, toByteOffset: flagsOffset + i * flagSize, as: UInt32.self)
        }
        status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(flagsOffset + streams * flagSize), storage)
        guard status == noErr else { throw SystemAudioError.ioProcFailed(status) }
    }

    static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return [] }
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown),
                                      count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// Whether any process but `own` is running output IO on `device`.
    static func processesPlaying(to device: AudioObjectID, excluding own: AudioObjectID) -> Bool {
        guard device != kAudioObjectUnknown else { return false }
        for process in objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        where process != own && uint32(process, kAudioProcessPropertyIsRunningOutput) == 1 {
            if objectList(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput).contains(device) {
                return true
            }
        }
        return false
    }

    static func tapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
        guard status == noErr else { throw SystemAudioError.tapCreationFailed(status) }
        return format
    }
}
