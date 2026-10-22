import XCTest
import SyncCore
@testable import MacAudioSyncKit

// MARK: - Pure Swift (no SyncCore C code)

final class OutputEngineConversionTests: XCTestCase {
    func testSegmentConversionWithClockEstimate() {
        let clock = ClockEstimate(offsetNs: 1e9, skew: 50e-6, refLocalNs: 5_000_000_000,
                                  minRttNs: 0, jitterNs: 0, sampleCount: 20)
        let segment = SegmentInfo(id: 7, startFrame: 1_000, endFrame: nil, anchorHostNs: 20_000_000_000,
                                  anchorFrame: 1_000.5, framesPerSecond: 48_000)

        let converted = OutputEngine.localSegments(from: [segment], clock: clock)
        XCTAssertEqual(converted.count, 1)
        let s = converted[0]
        XCTAssertEqual(s.id, 7)
        XCTAssertEqual(s.startFrame, 1_000)
        XCTAssertEqual(s.endFrame, Int64.max)
        XCTAssertEqual(s.anchorFrame, 1_000.5)
        // host = local + 1e9 + 50e-6 * (local - 5e9)  →  local = 5e9 + (host - 6e9) / (1 + 50e-6)
        XCTAssertEqual(Double(s.anchorLocalNs), 5e9 + (20e9 - 6e9) / (1 + 50e-6), accuracy: 1)
        XCTAssertEqual(s.anchorLocalNs, clock.localNs(fromHost: segment.anchorHostNs))
        XCTAssertEqual(s.framesPerNs, 48_000 * (1 + 50e-6) / 1e9, accuracy: 1e-15)

        // The local-clock line must predict the same frame as the Host-clock segment, anywhere.
        let offsetsSec: [Double] = [-3, 0.5, 10, 3_600]
        for offsetSec in offsetsSec {
            let deltaNs = Int64(offsetSec * 1e9)
            let local: Int64 = s.anchorLocalNs + deltaNs
            let localFrame: Double = s.anchorFrame + Double(deltaNs) * s.framesPerNs
            let hostFrame = segment.frame(atHostNs: clock.hostNs(fromLocal: local))
            XCTAssertEqual(localFrame, hostFrame, accuracy: 0.01, "at \(offsetSec) s")
        }
    }

    func testNilClockIsIdentityAndKeepsNewestEightAscending() {
        var rng = XorShift64(seed: 0x5EED_0001)
        var all: [SegmentInfo] = []
        for i in 0..<11 {
            let n = Int64(i)
            let end: Int64? = i == 10 ? nil : (n + 1) * 10_000
            all.append(SegmentInfo(id: UInt64(100 + n), startFrame: n * 10_000, endFrame: end,
                                   anchorHostNs: 1_000_000_000 + n * 300_000_000,
                                   anchorFrame: Double(n * 10_000), framesPerSecond: 44_100))
        }
        var shuffled = all
        for i in stride(from: shuffled.count - 1, to: 0, by: -1) {
            shuffled.swapAt(i, Int(rng.next() % UInt64(i + 1)))
        }
        let invalid = SegmentInfo(id: 999, startFrame: 500_000, endFrame: nil, anchorHostNs: 0,
                                  anchorFrame: 0, framesPerSecond: 0)

        let converted = OutputEngine.localSegments(from: shuffled + [invalid], clock: nil)
        let ids: [UInt64] = converted.map { $0.id }
        let starts: [Int64] = converted.map { $0.startFrame }
        XCTAssertEqual(ids, Array(103...110))
        XCTAssertEqual(starts, starts.sorted())
        for (s, original) in zip(converted, all.suffix(8)) {
            XCTAssertEqual(s.anchorLocalNs, original.anchorHostNs)
            XCTAssertEqual(s.anchorFrame, original.anchorFrame)
            XCTAssertEqual(s.endFrame, original.endFrame ?? Int64.max)
            XCTAssertEqual(s.framesPerNs, 44_100 / 1e9, accuracy: 1e-18)
        }
        XCTAssertEqual(OutputEngine.newestFramesPerSecond(shuffled), 44_100)
        XCTAssertNil(OutputEngine.newestFramesPerSecond([invalid]))
    }

    func testMakeTimelineFillsSlots() {
        var segments: [sc_segment] = []
        for i in 0..<3 {
            let n = Int64(i)
            segments.append(sc_segment(id: UInt64(n + 1), startFrame: n * 100, endFrame: (n + 1) * 100,
                                       anchorLocalNs: n * 1_000, anchorFrame: Double(n * 100), framesPerNs: 48e-6))
        }
        var timeline = OutputEngine.makeTimeline(segments)
        XCTAssertEqual(timeline.count, 3)
        let slots = withUnsafeMutablePointer(to: &timeline.segments) {
            $0.withMemoryRebound(to: sc_segment.self, capacity: OutputEngine.maxSegments) {
                Array(UnsafeBufferPointer(start: $0, count: OutputEngine.maxSegments))
            }
        }
        let ids: [UInt64] = slots.prefix(3).map { $0.id }
        XCTAssertEqual(ids, [1, 2, 3])
        XCTAssertEqual(slots[2].endFrame, 300)
        XCTAssertEqual(slots[3].id, 0)
        XCTAssertEqual(OutputEngine.makeTimeline([]).count, 0)
    }

    func testFreshEngineDefaults() {
        let engine = OutputEngine(backend: .virtual(wavURL: nil))
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(engine.stats(), RenderStats())
        XCTAssertEqual(engine.deviceName, "Virtual")
        XCTAssertNil(engine.deviceInfo)
        XCTAssertEqual(engine.outputLatencyMs, 0)
        engine.volume = 3
        XCTAssertEqual(engine.volume, 1)
        engine.volume = -1
        XCTAssertEqual(engine.volume, 0)
        engine.trimMs = 2.5
        XCTAssertEqual(engine.trimMs, 2.5)
        engine.channelMode = .right
        XCTAssertEqual(engine.channelMode, .right)
        engine.muted = true
        XCTAssertTrue(engine.muted)
        engine.stop() // idempotent when never started
    }

    func testWavWriterProducesValidFile() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("w.wav")
        var rng = XorShift64(seed: 0xC0FFEE)
        var left: [Float] = []
        var right: [Float] = []
        for _ in 0..<40_000 {
            left.append(rng.nextSignedUnit() * 1.2)   // includes values beyond full scale → clipped
            right.append(rng.nextSignedUnit() * 0.5)
        }

        let writer = try WavWriter(url: url, sampleRate: 48_000)
        var offset = 0
        for chunk in [480, 4_096, 1, 20_000, 15_423] {
            try left.withUnsafeBufferPointer { l in
                try right.withUnsafeBufferPointer { r in
                    try writer.append(left: l.baseAddress! + offset, right: r.baseAddress! + offset, frames: chunk)
                }
            }
            offset += chunk
        }
        XCTAssertEqual(offset, 40_000)
        try writer.finish()
        try writer.finish()

        let wav = try WavFile(url: url)
        XCTAssertEqual(wav.channels, 2)
        XCTAssertEqual(wav.sampleRate, 48_000)
        XCTAssertEqual(wav.bitsPerSample, 16)
        XCTAssertEqual(wav.frameCount, 40_000)
        XCTAssertEqual(wav.riffSize, wav.fileSize - 8)
        XCTAssertEqual(wav.fileSize, 44 + 40_000 * 4)
        for i in stride(from: 0, to: 40_000, by: 997) {
            XCTAssertEqual(wav.left[i], Int16((max(-1, min(1, left[i])) * 32_767).rounded()))
            XCTAssertEqual(wav.right[i], Int16((right[i] * 32_767).rounded()))
        }
    }

    /// RIFF sizes are 32-bit: the writer stops at the last frame whose sizes still fit, keeps the
    /// header consistent and frame-aligned, and reports the truncation.
    func testWavWriterStopsAtSizeLimitWithValidHeader() throws {
        XCTAssertLessThanOrEqual(WavWriter.maxFrames * 4 + 36, Int64(UInt32.max))
        XCTAssertGreaterThan((WavWriter.maxFrames + 1) * 4 + 36, Int64(UInt32.max))

        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("capped.wav")
        let writer = try WavWriter(url: url, sampleRate: 48_000, maxFrames: 1_000)
        let samples = [Float](repeating: 0.25, count: 600)
        func append(_ frames: Int) throws {
            try samples.withUnsafeBufferPointer {
                try writer.append(left: $0.baseAddress!, right: $0.baseAddress!, frames: frames)
            }
        }
        try append(600)
        XCTAssertThrowsError(try append(600)) { error in
            guard case OutputEngineError.wavFile = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(writer.framesWritten, 1_000)
        XCTAssertThrowsError(try append(1))
        XCTAssertNoThrow(try append(0))
        XCTAssertEqual(writer.framesWritten, 1_000)
        try writer.finish()

        let wav = try WavFile(url: url)
        XCTAssertEqual(wav.frameCount, 1_000)
        XCTAssertEqual(wav.fileSize, 44 + 1_000 * 4)
        XCTAssertEqual(wav.riffSize, wav.fileSize - 8)
        XCTAssertEqual(wav.left[999], Int16((0.25 * 32_767 as Float).rounded()))
        XCTAssertEqual(wav.right[999], wav.left[999])
    }

    func testAudioDevicesQueries() throws {
        guard let device = AudioDevices.defaultOutputDevice() else {
            throw XCTSkip("no default output device")
        }
        let info = try XCTUnwrap(AudioDevices.info(for: device))
        print("Default output device: \(info), latency \(Double(info.latencyNs) / 1e6) ms")
        XCTAssertEqual(info.id, device)
        XCTAssertFalse(info.name.isEmpty)
        XCTAssertEqual(info.uid, AudioDevices.deviceUID(device))
        XCTAssertGreaterThan(info.sampleRate, 0)
        XCTAssertGreaterThan(info.bufferFrames, 0)
        XCTAssertLessThan(info.latencyNs, 1_000_000_000)

        // Tokens add and remove listeners; nothing should fire or crash.
        let queue = DispatchQueue(label: "test.listeners")
        var token1: AnyObject? = AudioDevices.observeDefaultOutputDevice(queue: queue) {}
        var token2: AnyObject? = AudioDevices.observeDevice(device, queue: queue) {}
        XCTAssertNotNil(token1)
        XCTAssertNotNil(token2)
        token1 = nil
        token2 = nil
        queue.sync {}
    }
}

// MARK: - Virtual backend end to end (needs SyncCore ring, renderer and clock)

final class OutputEngineTests: XCTestCase {
    private static let rate = 48_000.0

    func testVirtualBackendPlaysScheduledSineOnTime() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("virtual.wav")

        let ring = RingBuffer()
        writeSine(to: ring, frames: Int(3 * Self.rate), left: 0.5, right: 0.5)

        let engine = OutputEngine(backend: .virtual(wavURL: wavURL))
        try engine.start()
        XCTAssertTrue(engine.isRunning)
        engine.attach(ring: ring)
        let anchorLocalNs = HostClock.nowNs() + 300_000_000
        // Another test may have faked this process' local clock; map local → real explicitly.
        let localMinusRealNs = sc_now_ns() - sc_real_now_ns()
        engine.publish(segments: [SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: anchorLocalNs,
                                              anchorFrame: 0, framesPerSecond: Self.rate)], clock: nil)
        Thread.sleep(forTimeInterval: 1.5)

        let stats = engine.stats()
        XCTAssertGreaterThan(stats.callbacks, 0)
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.segmentId, 1)
        XCTAssertLessThan(abs(stats.errorMs), 5)
        engine.stop()
        engine.stop()
        XCTAssertFalse(engine.isRunning)
        XCTAssertGreaterThanOrEqual(engine.stats().callbacks, stats.callbacks)

        let sidecar = try readSidecar(for: wavURL)
        XCTAssertEqual(sidecar.sampleRate, 48_000)
        let wav = try WavFile(url: wavURL)
        XCTAssertEqual(wav.sampleRate, 48_000)
        XCTAssertEqual(wav.channels, 2)
        XCTAssertEqual(wav.fileSize, 44 + wav.frameCount * 4)
        XCTAssertEqual(wav.riffSize, wav.fileSize - 8)
        XCTAssertEqual(wav.frameCount % 480, 0)
        XCTAssertGreaterThan(wav.frameCount, Int(1.2 * Self.rate))
        XCTAssertLessThan(wav.frameCount, Int(1.6 * Self.rate))

        let expectedOnset = Int((Double(anchorLocalNs - localMinusRealNs - sidecar.startRealNs) * Self.rate / 1e9).rounded())
        let tolerance = Int(0.015 * Self.rate)
        let onset = try XCTUnwrap(wav.left.firstIndex { abs($0) > 1_600 }, "no audio in the recording")
        XCTAssertLessThanOrEqual(abs(onset - expectedOnset), tolerance,
                                 "onset \(onset) vs expected \(expectedOnset) (frames)")
        let silentPrefix = max(0, min(onset, expectedOnset - tolerance))
        XCTAssertLessThan(wav.left.prefix(silentPrefix).map { abs(Int($0)) }.max() ?? 0, 33)

        // 500 ms of steady signal after the fade-in: ~1 kHz, amplitude ~0.5, both channels.
        let window = (onset + 2_400)..<(onset + 2_400 + 24_000)
        XCTAssertLessThanOrEqual(window.upperBound, wav.frameCount)
        let crossings = zeroCrossings(wav.left[window])
        XCTAssertEqual(Double(crossings), 1_000, accuracy: 20)
        let peak = Double(wav.left[window].map { abs(Int($0)) }.max() ?? 0) / 32_767
        XCTAssertEqual(peak, 0.5, accuracy: 0.05)
        XCTAssertEqual(zeroCrossings(wav.right[window]), crossings)
    }

    /// Ring, timeline and settings given before start() are applied when the renderer is created.
    func testVirtualBackendAppliesStateGivenBeforeStart() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("prestart.wav")

        let ring = RingBuffer()
        writeSine(to: ring, frames: Int(2 * Self.rate), left: 0.8, right: 0)

        let engine = OutputEngine(backend: .virtual(wavURL: wavURL))
        engine.attach(ring: ring)
        engine.volume = 0.5
        engine.channelMode = .left
        engine.publish(segments: [SegmentInfo(id: 9, startFrame: 0, endFrame: nil,
                                              anchorHostNs: HostClock.nowNs() + 200_000_000,
                                              anchorFrame: 0, framesPerSecond: Self.rate)], clock: nil)
        try engine.start()
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(engine.stats().segmentId, 9)
        engine.stop()

        let wav = try WavFile(url: wavURL)
        let onset = try XCTUnwrap(wav.left.firstIndex { abs($0) > 1_600 }, "no audio in the recording")
        let window = (onset + 2_400)..<min(wav.frameCount, onset + 2_400 + 9_600)
        XCTAssertGreaterThan(window.count, 4_800)
        // Left-only source in .left mode at volume 0.5 → 0.4 on both outputs.
        let peakLeft = Double(wav.left[window].map { abs(Int($0)) }.max() ?? 0) / 32_767
        let peakRight = Double(wav.right[window].map { abs(Int($0)) }.max() ?? 0) / 32_767
        XCTAssertEqual(peakLeft, 0.4, accuracy: 0.04)
        XCTAssertEqual(peakRight, 0.4, accuracy: 0.04)
    }

    /// Opt-in (MAS_DEVICE_TESTS=1): drives the real default output device with an empty timeline
    /// (renders silence) to check the AUHAL setup path.
    func testDeviceBackendStartsOnDefaultOutput() throws {
        guard ProcessInfo.processInfo.environment["MAS_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("set MAS_DEVICE_TESTS=1 to run against the default output device")
        }
        let engine = OutputEngine(backend: .device)
        try engine.start()
        defer { engine.stop() }
        let info = try XCTUnwrap(engine.deviceInfo)
        XCTAssertEqual(engine.deviceName, info.name)
        XCTAssertGreaterThanOrEqual(engine.outputLatencyMs, Double(info.latencyNs) / 1e6)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertGreaterThan(engine.stats().callbacks, 0)
        XCTAssertFalse(engine.stats().playing)

        // A burst of change notifications → one debounced restart, then onDeviceChange on main.
        let restarted = expectation(description: "onDeviceChange")
        restarted.assertForOverFulfill = true
        engine.onDeviceChange = {
            XCTAssertTrue(Thread.isMainThread)
            restarted.fulfill()
        }
        for _ in 0..<3 { engine.noteDeviceChange() }
        wait(for: [restarted], timeout: 3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))   // a second restart would over-fulfill
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(engine.deviceInfo, info)
        let before = engine.stats().callbacks
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertGreaterThan(engine.stats().callbacks, before)
    }

    /// A same-rate restart reuses the renderer; it must resume like a fresh join (5 ms fade-in at
    /// the right position), not crossfade at full level from where the previous run stopped.
    func testRestartResumesWithFadeInAndWithoutJump() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("restart.wav")

        let ring = RingBuffer()
        writeSine(to: ring, frames: Int(8 * Self.rate), left: 0.5, right: 0.5)
        let engine = OutputEngine(backend: .virtual(wavURL: wavURL))
        engine.attach(ring: ring)
        // Anchored in the past: every run joins the open segment mid-way on its first block.
        engine.publish(segments: [SegmentInfo(id: 1, startFrame: 0, endFrame: nil,
                                              anchorHostNs: HostClock.nowNs() - 1_000_000_000,
                                              anchorFrame: 0, framesPerSecond: Self.rate)], clock: nil)

        try engine.start()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(engine.stats().playing)
        engine.stop()
        let jumpsBefore = engine.stats().jumps
        let first = try WavFile(url: wavURL)
        // Control: the fresh renderer fades in over 240 frames (≤ 0.05 of full scale at frame 24).
        XCTAssertLessThan(peak(first.left.prefix(24)), 2_000, "first run should fade in")

        Thread.sleep(forTimeInterval: 0.05)
        try engine.start()      // rewrites the same WAV
        Thread.sleep(forTimeInterval: 0.4)
        let stats = engine.stats()
        engine.stop()
        XCTAssertTrue(stats.playing)
        XCTAssertEqual(stats.segmentId, 1)
        XCTAssertEqual(engine.stats().jumps, jumpsBefore, "a restart is not a re-sync jump")
        XCTAssertLessThan(abs(stats.errorMs), 5)

        let second = try WavFile(url: wavURL)
        XCTAssertGreaterThan(second.frameCount, 9_600)
        XCTAssertLessThan(peak(second.left.prefix(24)), 2_000, "restart must fade in, not start at full level")
        XCTAssertEqual(Double(peak(second.left[2_400..<9_600])) / 32_767, 0.5, accuracy: 0.05)
    }

    /// Host-side suppression silences output without touching the user's mute, survives a restart,
    /// and lifting it brings the audio back.
    func testPlaybackSuppressedSilencesIndependentlyOfMuted() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = dir.appendingPathComponent("suppressed.wav")

        let ring = RingBuffer()
        writeSine(to: ring, frames: Int(6 * Self.rate), left: 0.5, right: 0.5)
        let engine = OutputEngine(backend: .virtual(wavURL: wavURL))
        engine.playbackSuppressed = true
        XCTAssertTrue(engine.playbackSuppressed)
        XCTAssertFalse(engine.muted)
        engine.attach(ring: ring)
        // In the future, so the mute ramp has settled before the onset.
        engine.publish(segments: [SegmentInfo(id: 1, startFrame: 0, endFrame: nil,
                                              anchorHostNs: HostClock.nowNs() + 200_000_000,
                                              anchorFrame: 0, framesPerSecond: Self.rate)], clock: nil)

        try engine.start()
        Thread.sleep(forTimeInterval: 0.3)
        engine.muted = true
        engine.muted = false     // the user's un-mute must not lift the suppression
        XCTAssertTrue(engine.playbackSuppressed)
        Thread.sleep(forTimeInterval: 0.4)
        let stats = engine.stats()
        engine.stop()
        XCTAssertTrue(stats.playing, "suppressed output still tracks the timeline")
        XCTAssertEqual(stats.segmentId, 1)
        var wav = try WavFile(url: wavURL)
        XCTAssertGreaterThan(wav.frameCount, Int(0.5 * Self.rate))
        XCTAssertLessThan(max(peak(wav.left[...]), peak(wav.right[...])), 33)

        // Still suppressed after a restart; lifting it brings the audio back.
        try engine.start()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(engine.stats().playing)
        engine.playbackSuppressed = false
        XCTAssertFalse(engine.muted)
        Thread.sleep(forTimeInterval: 0.5)
        engine.stop()
        wav = try WavFile(url: wavURL)
        XCTAssertGreaterThan(wav.frameCount, Int(0.7 * Self.rate))
        XCTAssertLessThan(peak(wav.left.prefix(Int(0.2 * Self.rate))), 33)
        XCTAssertEqual(Double(peak(wav.left.suffix(Int(0.2 * Self.rate)))) / 32_767, 0.5, accuracy: 0.05)

        // The user's mute alone also silences.
        engine.muted = true
        XCTAssertTrue(engine.muted)
        XCTAssertFalse(engine.playbackSuppressed)
    }

    /// No output device at start: start() succeeds, the engine stays running but silent, and the
    /// HAL listeners stay registered so a later device change can bring the output up.
    func testDeviceBackendWithoutDeviceStartsSilentAndKeepsObserving() throws {
        let engine = OutputEngine(backend: .device)
        engine.defaultOutputDeviceLookup = { nil }
        XCTAssertNoThrow(try engine.start())
        XCTAssertTrue(engine.isRunning)
        XCTAssertNil(engine.deviceInfo)
        XCTAssertEqual(engine.deviceName, "None")
        XCTAssertTrue(engine.isObservingDefaultOutputDevice)
        XCTAssertEqual(engine.stats().callbacks, 0)

        // A notification retries; a device that can't be queried is skipped the same way.
        engine.defaultOutputDeviceLookup = { AudioDeviceID(0x7FFF_FFF0) }
        let retried = expectation(description: "onDeviceChange")
        engine.onDeviceChange = { retried.fulfill() }
        engine.noteDeviceChange()
        wait(for: [retried], timeout: 3)
        XCTAssertTrue(engine.isRunning)
        XCTAssertNil(engine.deviceInfo)
        XCTAssertTrue(engine.isObservingDefaultOutputDevice)

        engine.stop()
        XCTAssertFalse(engine.isRunning)
        XCTAssertFalse(engine.isObservingDefaultOutputDevice)
    }

    /// Opt-in (MAS_DEVICE_TESTS=1): an engine started without a device comes up on the default
    /// output after the next change notification, and a later device restart (silent ring) does
    /// not count as a re-sync jump.
    func testDeviceBackendRecoversWhenADeviceAppears() throws {
        guard ProcessInfo.processInfo.environment["MAS_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("set MAS_DEVICE_TESTS=1 to run against the default output device")
        }
        guard AudioDevices.defaultOutputDevice() != nil else { throw XCTSkip("no default output device") }
        let engine = OutputEngine(backend: .device)
        engine.defaultOutputDeviceLookup = { nil }
        try engine.start()
        defer { engine.stop() }
        XCTAssertNil(engine.deviceInfo)

        let silence = RingBuffer()
        let zeros = [Float](repeating: 0, count: Int(20 * Self.rate) * 2)
        _ = zeros.withUnsafeBufferPointer { silence.write(startFrame: 0, floatInterleaved: $0.baseAddress!, frames: Int(20 * Self.rate)) }
        engine.attach(ring: silence)
        engine.publish(segments: [SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: HostClock.nowNs(),
                                              anchorFrame: 0, framesPerSecond: Self.rate)], clock: nil)

        let recovered = expectation(description: "recovered")
        engine.onDeviceChange = { recovered.fulfill() }
        engine.defaultOutputDeviceLookup = AudioDevices.defaultOutputDevice
        engine.noteDeviceChange()
        wait(for: [recovered], timeout: 10)     // the first AUHAL instance in a process can be slow
        XCTAssertNotNil(engine.deviceInfo)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(engine.stats().playing)
        let jumps = engine.stats().jumps

        let restarted = expectation(description: "restarted")
        engine.onDeviceChange = { restarted.fulfill() }
        engine.noteDeviceChange()
        wait(for: [restarted], timeout: 3)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(engine.stats().playing)
        XCTAssertEqual(engine.stats().jumps, jumps)
    }

    private func peak<S: Sequence>(_ samples: S) -> Int where S.Element == Int16 {
        samples.reduce(0) { max($0, abs(Int($1))) }
    }

    private func writeSine(to ring: RingBuffer, frames: Int, left: Float, right: Float) {
        var samples = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let value = Float(sin(2 * Double.pi * 1_000 * Double(i) / Self.rate))
            samples[2 * i] = value * left
            samples[2 * i + 1] = value * right
        }
        let written = samples.withUnsafeBufferPointer {
            ring.write(startFrame: 0, floatInterleaved: $0.baseAddress!, frames: frames)
        }
        XCTAssertEqual(written, frames)
    }

    private func zeroCrossings(_ samples: ArraySlice<Int16>) -> Int {
        var count = 0
        var previous = samples.first ?? 0
        for sample in samples.dropFirst() {
            if (previous < 0 && sample >= 0) || (previous >= 0 && sample < 0) { count += 1 }
            previous = sample
        }
        return count
    }

    private func readSidecar(for wavURL: URL) throws -> (startRealNs: Int64, sampleRate: Int) {
        let data = try Data(contentsOf: URL(fileURLWithPath: wavURL.path + ".json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let start = try XCTUnwrap(object["startRealNs"] as? NSNumber)
        let rate = try XCTUnwrap(object["sampleRate"] as? NSNumber)
        return (start.int64Value, rate.intValue)
    }
}

// MARK: - Helpers

private func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("OutputEngineTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct XorShift64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// Uniform in [-1, 1).
    mutating func nextSignedUnit() -> Float {
        Float(next() >> 40) / Float(1 << 24) * 2 - 1
    }
}

/// Minimal reader for the canonical 44-byte-header 16-bit PCM files WavWriter produces.
private struct WavFile {
    let fileSize: Int
    let riffSize: Int
    let channels: Int
    let sampleRate: Int
    let bitsPerSample: Int
    let frameCount: Int
    let left: [Int16]
    let right: [Int16]

    init(url: URL) throws {
        let bytes = [UInt8](try Data(contentsOf: url))
        func u32(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24 }
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        guard bytes.count >= 44, String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: bytes[8..<16], as: UTF8.self) == "WAVEfmt ",
              String(decoding: bytes[36..<40], as: UTF8.self) == "data",
              u32(16) == 16, u16(20) == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        fileSize = bytes.count
        riffSize = u32(4)
        channels = u16(22)
        sampleRate = u32(24)
        bitsPerSample = u16(34)
        let dataBytes = u32(40)
        guard u32(28) == sampleRate * channels * 2, u16(32) == channels * 2, 44 + dataBytes <= bytes.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        frameCount = dataBytes / 4
        var left = [Int16](repeating: 0, count: frameCount)
        var right = [Int16](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            left[i] = Int16(bitPattern: UInt16(u16(44 + 4 * i)))
            right[i] = Int16(bitPattern: UInt16(u16(46 + 4 * i)))
        }
        self.left = left
        self.right = right
    }
}
