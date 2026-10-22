import XCTest
import CoreAudio
import SyncCore
@testable import MacAudioSyncKit

/// SystemAudioSource without Core Audio taps (no TCC): the IOProc body driven with hand-built buffer
/// lists, the pure helpers, and the timer side driven through a fake capture session.
final class SystemAudioSourceTests: XCTestCase {
    private static let ms: Int64 = 1_000_000
    private static let second: Int64 = 1_000_000_000

    // MARK: - IOProc: buffer selection

    func testTapListedAfterDeviceInputIsTheOnlyThingStreamed() throws {
        let layout = try XCTUnwrap(TapBufferLayout.locate(bufferChannels: [1, 2], deviceInputBuffers: 1, tapChannels: 2,
                                                          tapNonInterleaved: false, allowMissingDeviceInputs: false))
        XCTAssertEqual(layout, TapBufferLayout(bufferCount: 2, tapIndex: 1, tapBuffers: 1, channelsPerTapBuffer: 2))
        let harness = IOHarness(layout: layout)
        // Device input enabled (data present) or disabled by the stream usage (NULL): only the tap is read.
        harness.cycle([(1, 0.5), (2, 0.25)], frames: 512, sampleTime: 0)
        harness.cycle([(1, nil), (2, 0.25)], frames: 512, sampleTime: 512)
        XCTAssertEqual(harness.ring.writtenEnd, 1024)
        XCTAssertEqual(harness.read(0, 1024), [Float](repeating: 0.25, count: 2048))
    }

    func testTapOnlyLayoutIsStreamed() throws {
        let layout = try XCTUnwrap(TapBufferLayout.locate(bufferChannels: [2], deviceInputBuffers: 0, tapChannels: 2,
                                                          tapNonInterleaved: false, allowMissingDeviceInputs: false))
        let harness = IOHarness(layout: layout)
        harness.cycle([(2, 0.25)], frames: 256, sampleTime: 0)
        XCTAssertEqual(harness.read(0, 256), [Float](repeating: 0.25, count: 512))
    }

    /// The reviewer's stale-layout cases (N device inputs at build, M now): the old code streamed a
    /// device input buffer for 0→1, 1→2 and 2→1. Now every such cycle is dropped and flagged.
    func testChangedLayoutDropsTheCycleInsteadOfStreamingDeviceInput() throws {
        let cases: [(built: [UInt32], delivered: [(UInt32, Float?)])] = [
            ([2], [(1, 0.5), (2, 0.25)]),                 // N=0 → M=1
            ([1, 2], [(1, 0.5), (1, 0.75), (2, 0.25)]),   // N=1 → M=2
            ([1, 1, 2], [(1, 0.5), (2, 0.25)]),           // N=2 → M=1
            ([1, 2], [(1, 0.5)]),                         // tap stream missing
        ]
        for (built, delivered) in cases {
            let layout = try XCTUnwrap(TapBufferLayout.locate(bufferChannels: built, deviceInputBuffers: built.count - 1,
                                                              tapChannels: 2, tapNonInterleaved: false,
                                                              allowMissingDeviceInputs: false))
            let harness = IOHarness(layout: layout)
            harness.cycle(delivered, frames: 512, sampleTime: 0)
            XCTAssertNil(harness.ring.writtenEnd, "built \(built)")
            XCTAssertEqual(harness.io.pointee.nextFrame, 0)
            XCTAssertEqual(harness.shared.pointee.layoutMismatches, 1)
            XCTAssertEqual(harness.shared.pointee.count, 0)
        }
    }

    func testTapBufferWithWrongShapeOrNoDataIsDropped() throws {
        let layout = try XCTUnwrap(TapBufferLayout.locate(bufferChannels: [1, 2], deviceInputBuffers: 1, tapChannels: 2,
                                                          tapNonInterleaved: false, allowMissingDeviceInputs: false))
        let harness = IOHarness(layout: layout)
        harness.cycle([(1, 0.5), (1, 0.25)], frames: 512, sampleTime: 0)  // tap with the wrong channel count
        harness.cycle([(1, 0.5), (2, nil)], frames: 512, sampleTime: 512)  // tap disabled / missing data
        XCTAssertNil(harness.ring.writtenEnd)
        XCTAssertEqual(harness.shared.pointee.layoutMismatches, 2)
    }

    func testDroppedCycleStartsANewTimeLine() throws {
        let layout = try XCTUnwrap(TapBufferLayout.locate(bufferChannels: [1, 2], deviceInputBuffers: 1, tapChannels: 2,
                                                          tapNonInterleaved: false, allowMissingDeviceInputs: false))
        let harness = IOHarness(layout: layout)
        harness.cycle([(1, nil), (2, 0.25)], frames: 512, sampleTime: 0, hostTicks: 100)
        XCTAssertTrue(harness.takeStart() == 0)
        harness.cycle([(1, nil)], frames: 512, sampleTime: 512, hostTicks: 200)  // dropped
        harness.cycle([(1, nil), (2, 0.25)], frames: 512, sampleTime: 1024, hostTicks: 300)
        XCTAssertEqual(harness.takeStart(), 512, "frames stay contiguous, the time line restarts")
        XCTAssertEqual(harness.shared.pointee.startAnchorTicks, 300)
        XCTAssertEqual(harness.ring.writtenEnd, 1024)
    }

    // MARK: - IOProc: discontinuities

    func testOneSkippedCycleIsADiscontinuity() throws {
        let harness = try IOHarness(stereoTapOnly: ())
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 0)
        XCTAssertEqual(harness.takeStart(), 0)
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 512)
        XCTAssertNil(harness.takeStart())
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 1536)  // the 1024 cycle never came
        XCTAssertEqual(harness.takeStart(), 1024)
        XCTAssertEqual(harness.shared.pointee.startAnchorFrame, 1024)
        XCTAssertEqual(harness.io.pointee.nextFrame, 1536, "stream frames stay contiguous")
    }

    func testSampleTimeJitterIsNotADiscontinuity() throws {
        let harness = try IOHarness(stereoTapOnly: ())
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 0)
        _ = harness.takeStart()
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 513)
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 1024)
        XCTAssertNil(harness.takeStart())
    }

    func testDiscontinuityToleranceIsAboutOneMillisecond() {
        XCTAssertEqual(SystemAudioSource.discontinuityToleranceFrames(rate: 48_000), 48)
        XCTAssertEqual(SystemAudioSource.discontinuityToleranceFrames(rate: 44_100), 44.1, accuracy: 1e-9)
        XCTAssertEqual(SystemAudioSource.discontinuityToleranceFrames(rate: 0), 2)
        XCTAssertEqual(SystemAudioSource.discontinuityToleranceFrames(rate: .nan), 2)
    }

    // MARK: - IOProc: signal + detach

    func testSignalFlagNeedsANonZeroSample() throws {
        let harness = try IOHarness(stereoTapOnly: ())
        harness.cycle([(2, 0)], frames: 512, sampleTime: 0)
        harness.cycle([(2, -0.0)], frames: 512, sampleTime: 512)
        XCTAssertFalse(harness.shared.pointee.sawSignal)
        harness.cycle([(2, 1e-7)], frames: 512, sampleTime: 1024)
        XCTAssertTrue(harness.shared.pointee.sawSignal)
        harness.cycle([(2, 0)], frames: 512, sampleTime: 1536)
        XCTAssertTrue(harness.shared.pointee.sawSignal, "sticky")
    }

    func testDetachedSessionWritesAndPublishesNothing() throws {
        let harness = try IOHarness(stereoTapOnly: ())
        harness.cycle([(2, 0.25)], frames: 512, sampleTime: 0)
        harness.io.pointee.detached = true
        harness.cycle([(2, 0.5)], frames: 512, sampleTime: 512)
        XCTAssertEqual(harness.ring.writtenEnd, 512)
        XCTAssertEqual(harness.io.pointee.nextFrame, 512)
        XCTAssertEqual(harness.shared.pointee.count, 1)
    }

    // MARK: - Pure helpers

    func testLocateTap() {
        // Interface with two input streams + stereo tap.
        XCTAssertEqual(TapBufferLayout.locate(bufferChannels: [2, 1, 2], deviceInputBuffers: 2, tapChannels: 2,
                                              tapNonInterleaved: false, allowMissingDeviceInputs: false),
                       TapBufferLayout(bufferCount: 3, tapIndex: 2, tapBuffers: 1, channelsPerTapBuffer: 2))
        // Sub-device streams not (yet) in the aggregate: only accepted when allowed.
        XCTAssertNil(TapBufferLayout.locate(bufferChannels: [2], deviceInputBuffers: 1, tapChannels: 2,
                                            tapNonInterleaved: false, allowMissingDeviceInputs: false))
        XCTAssertEqual(TapBufferLayout.locate(bufferChannels: [2], deviceInputBuffers: 1, tapChannels: 2,
                                              tapNonInterleaved: false, allowMissingDeviceInputs: true),
                       TapBufferLayout(bufferCount: 1, tapIndex: 0, tapBuffers: 1, channelsPerTapBuffer: 2))
        // Last buffer isn't shaped like the tap (e.g. a stereo mic listed last): refuse, don't guess.
        XCTAssertNil(TapBufferLayout.locate(bufferChannels: [2, 1], deviceInputBuffers: 1, tapChannels: 2,
                                            tapNonInterleaved: false, allowMissingDeviceInputs: true))
        // Wrong number of leading buffers.
        XCTAssertNil(TapBufferLayout.locate(bufferChannels: [1, 1, 2], deviceInputBuffers: 1, tapChannels: 2,
                                            tapNonInterleaved: false, allowMissingDeviceInputs: true))
        XCTAssertNil(TapBufferLayout.locate(bufferChannels: [], deviceInputBuffers: 0, tapChannels: 2,
                                            tapNonInterleaved: false, allowMissingDeviceInputs: true))
        // Planar tap: one buffer per channel.
        XCTAssertEqual(TapBufferLayout.locate(bufferChannels: [1, 1, 1], deviceInputBuffers: 1, tapChannels: 2,
                                              tapNonInterleaved: true, allowMissingDeviceInputs: false),
                       TapBufferLayout(bufferCount: 3, tapIndex: 1, tapBuffers: 2, channelsPerTapBuffer: 1))
    }

    func testStreamUsageEnablesOnlyTheTap() {
        XCTAssertEqual(TapBufferLayout(bufferCount: 3, tapIndex: 2, tapBuffers: 1, channelsPerTapBuffer: 2).inputStreamUsage,
                       [0, 0, 1])
        XCTAssertEqual(TapBufferLayout(bufferCount: 1, tapIndex: 0, tapBuffers: 1, channelsPerTapBuffer: 2).inputStreamUsage,
                       [1])
    }

    func testStreamIndexOfPreferredChannel() {
        XCTAssertEqual(SystemAudioSource.streamIndex(ofChannel: 1, channelsPerStream: [2, 2]), 0)
        XCTAssertEqual(SystemAudioSource.streamIndex(ofChannel: 2, channelsPerStream: [2, 2]), 0)
        XCTAssertEqual(SystemAudioSource.streamIndex(ofChannel: 3, channelsPerStream: [2, 2]), 1)
        XCTAssertEqual(SystemAudioSource.streamIndex(ofChannel: 7, channelsPerStream: [8]), 0)
        XCTAssertNil(SystemAudioSource.streamIndex(ofChannel: 5, channelsPerStream: [2, 2]))
        XCTAssertNil(SystemAudioSource.streamIndex(ofChannel: 0, channelsPerStream: [2]))
    }

    func testOffsetBleedsAt500ppm() {
        XCTAssertEqual(SystemAudioSource.bleed(10 * Self.ms, elapsedNs: 2 * Self.second), 9 * Self.ms)
        XCTAssertEqual(SystemAudioSource.bleed(Self.ms / 2, elapsedNs: 2 * Self.second), 0)
        XCTAssertEqual(SystemAudioSource.bleed(10 * Self.ms, elapsedNs: 0), 10 * Self.ms)
        XCTAssertEqual(SystemAudioSource.bleed(-5, elapsedNs: Self.second), 0)
    }

    func testPromptCutLeadCoversOutputLatency() {
        XCTAssertEqual(SystemAudioSource.promptCutLeadNs(outputLatencyNs: 0), 50 * Self.ms)
        XCTAssertEqual(SystemAudioSource.promptCutLeadNs(outputLatencyNs: 20 * Self.ms), 60 * Self.ms)
        XCTAssertEqual(SystemAudioSource.promptCutLeadNs(outputLatencyNs: 200 * Self.ms), 240 * Self.ms)
        XCTAssertEqual(SystemAudioSource.promptCutLeadNs(outputLatencyNs: -1), 50 * Self.ms)
    }

    // MARK: - SilenceWatch

    func testSilenceWatchWarnsOnceAfterSustainedSilenceWhileOthersPlay() {
        var watch = SilenceWatch(thresholdNs: 10 * Self.second)
        var warnings = 0
        for t in stride(from: Int64(0), through: 20 * Self.second, by: Int(Self.second / 4)) {
            if watch.update(nowNs: t, sawSignal: false, stalled: false, othersPlaying: true) {
                warnings += 1
                XCTAssertEqual(t, 10 * Self.second)
            }
        }
        XCTAssertEqual(warnings, 1)
        XCTAssertFalse(watch.isUndecided)
    }

    func testSilenceWatchNeverWarnsWhenNothingElsePlays() {
        var watch = SilenceWatch(thresholdNs: Self.second)
        for t in stride(from: Int64(0), through: 60 * Self.second, by: Int(Self.second / 4)) {
            XCTAssertFalse(watch.update(nowNs: t, sawSignal: false, stalled: false, othersPlaying: false))
        }
        XCTAssertTrue(watch.isUndecided)
    }

    func testSilenceWatchSignalSettlesItForGood() {
        var watch = SilenceWatch(thresholdNs: Self.second)
        XCTAssertFalse(watch.update(nowNs: 0, sawSignal: false, stalled: false, othersPlaying: true))
        XCTAssertFalse(watch.update(nowNs: Self.second / 2, sawSignal: true, stalled: false, othersPlaying: true))
        XCTAssertTrue(watch.confirmed)
        XCTAssertFalse(watch.update(nowNs: 10 * Self.second, sawSignal: false, stalled: false, othersPlaying: true))
    }

    func testSilenceWatchNeedsTheConditionContinuously() {
        var watch = SilenceWatch(thresholdNs: 2 * Self.second)
        XCTAssertFalse(watch.update(nowNs: 0, sawSignal: false, stalled: false, othersPlaying: true))
        XCTAssertFalse(watch.update(nowNs: Self.second, sawSignal: false, stalled: false, othersPlaying: false))
        XCTAssertFalse(watch.update(nowNs: Self.second + 1, sawSignal: false, stalled: false, othersPlaying: true))
        XCTAssertFalse(watch.update(nowNs: 2 * Self.second, sawSignal: false, stalled: true, othersPlaying: true))
        XCTAssertFalse(watch.update(nowNs: 3 * Self.second, sawSignal: false, stalled: false, othersPlaying: true))
        XCTAssertFalse(watch.update(nowNs: 4 * Self.second, sawSignal: false, stalled: false, othersPlaying: true))
        XCTAssertTrue(watch.update(nowNs: 5 * Self.second, sawSignal: false, stalled: false, othersPlaying: true))
    }

    // MARK: - Timer side: overlap shift kept across re-anchors

    /// The tap reports 44.1 kHz but frames arrive at 48 kHz. The correction after ~2 s must start the
    /// new segment after the old one is heard to end, and every later re-anchor must keep that shift
    /// (it used to drop it: a 196 ms jump back and overlapping segments).
    func testRateCorrectionShiftSurvivesReanchors() throws {
        let sim = try Simulation(reportedRate: 44_100, actualRate: 48_000, base: HostClock.nowNs())
        for k in 0...40 { try sim.step(k) }
        let segments = sim.engine.segments
        XCTAssertGreaterThanOrEqual(segments.count, 2)
        let open = try XCTUnwrap(segments.last)
        XCTAssertNil(open.endFrame)
        XCTAssertEqual(open.framesPerSecond, 48_000, accuracy: 1)
        XCTAssertGreaterThan(sim.offsetOfOpenSegment(), 150 * Self.ms, "shift not undone by the re-anchors")
        XCTAssertGreaterThanOrEqual(sim.reanchorsChecked, 3)
        sim.finish()
    }

    /// A discontinuity whose new line is 20 ms earlier: same, with a 20 ms shift.
    func testEarlierLineAfterDiscontinuityKeepsItsShift() throws {
        let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs())
        for k in 0...12 { try sim.step(k) }
        sim.clockShiftNs = -20 * Self.ms
        try sim.step(13, discontinuity: true)
        for k in 14...40 { try sim.step(k) }
        XCTAssertEqual(Double(sim.offsetOfOpenSegment()), Double(20 * Self.ms), accuracy: Double(Self.ms))
        XCTAssertGreaterThanOrEqual(sim.reanchorsChecked, 3)
        sim.finish()
    }

    /// Once the earlier segment is gone from the timeline the shift bleeds off at 500 ppm, in steps
    /// far below the renderer's 8 ms jump threshold.
    func testShiftBleedsOffOnceThePreviousSegmentIsPruned() throws {
        let sim = try Simulation(reportedRate: 44_100, actualRate: 48_000, base: HostClock.nowNs() - 60 * Self.second)
        var offsets: [Int64] = []
        for k in 0...60 {
            try sim.step(k)
            if k > 8, k % 8 == 0 { offsets.append(sim.offsetOfOpenSegment()) }
        }
        XCTAssertEqual(sim.engine.segments.count, 1, "the closed segment was pruned")
        XCTAssertGreaterThan(offsets.first ?? 0, 150 * Self.ms)
        for (previous, next) in zip(offsets, offsets.dropFirst()) {
            XCTAssertEqual(Double(previous - next), Double(Self.ms), accuracy: 0.05 * Double(Self.ms))
        }
        sim.finish()
    }

    // MARK: - Timer side: stopping without doubled audio

    func testDeactivateEndsReplayBeforeReleasingTheTap() throws {
        let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs() - 3 * Self.second)
        for k in 0...12 { try sim.step(k) }
        XCTAssertTrue(sim.source.isCapturing)
        let stopped = expectation(description: "tap released")
        var stoppedAt: Int64 = 0
        sim.fake.onStop = {
            stoppedAt = HostClock.nowNs()
            stopped.fulfill()
        }
        var deactivatedAt: Int64 = 0
        sim.engine.queue.sync {
            deactivatedAt = HostClock.nowNs()
            sim.source.deactivate()
            XCTAssertEqual(sim.fake.detachCount, 1, "ring writes stop at once")
            XCTAssertEqual(sim.fake.stopCount, 0, "the tap keeps the originals muted until the replay ends")
        }
        XCTAssertFalse(sim.source.isCapturing)
        let last = try XCTUnwrap(sim.engine.segments.last)
        let end = try XCTUnwrap(last.endFrame)
        let endHeardAfter = last.hostNs(atFrame: Double(end)) - deactivatedAt
        XCTAssertLessThanOrEqual(endHeardAfter, AppConstants.commandDelayNs + Self.ms)
        XCTAssertGreaterThan(endHeardAfter, AppConstants.commandDelayNs - 5 * Self.ms)
        wait(for: [stopped], timeout: 2)
        XCTAssertGreaterThanOrEqual(stoppedAt - deactivatedAt, 150 * Self.ms)
        XCTAssertEqual(sim.fake.stopCount, 1)
    }

    // MARK: - Timer side: capture death and permission

    func testDeadCaptureThatCannotBeRebuiltReportsAndStopsCapturing() throws {
        let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs(),
                                 configure: { $0.rebuildRetryDelay = .milliseconds(5) })
        sim.failNextBuilds = true
        let reported = expectation(description: "onError")
        var capturingInHandler = true
        var message = ""
        sim.source.onError = { text in
            message = text
            capturingInHandler = sim.source.isCapturing
            reported.fulfill()
        }
        try sim.step(0)
        sim.engine.queue.sync { sim.fake.healthy = false }
        for _ in 0..<12 { sim.engine.queue.sync { sim.source.tick() } }  // stalled for 3 s
        wait(for: [reported], timeout: 2)
        XCTAssertFalse(capturingInHandler)
        XCTAssertFalse(sim.source.isCapturing)
        XCTAssertEqual(message, "Could not create the capture device (-1).")
        XCTAssertEqual(sim.fake.stopCount, 1)
        XCTAssertNotNil(sim.engine.segments.last?.endFrame, "segment ended")
        sim.finish()
    }

    func testLayoutThatKeepsChangingGivesUpAfterThreeRebuilds() throws {
        let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs())
        sim.mismatchingBuilds = true
        sim.engine.queue.sync { sim.fake.state.layoutMismatches = 1 }
        let reported = expectation(description: "onError")
        var message = ""
        sim.source.onError = { text in
            message = text
            reported.fulfill()
        }
        for _ in 0..<4 { sim.engine.queue.sync { sim.source.tick() } }
        wait(for: [reported], timeout: 2)
        XCTAssertEqual(message, SystemAudioError.captureStopped.description)
        XCTAssertEqual(sim.builds, 4, "initial build + 3 recoveries")
        XCTAssertFalse(sim.source.isCapturing)
        sim.finish()
    }

    func testOnlySilenceWhileOthersPlayWarnsWithoutStoppingCapture() throws {
        let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs(),
                                 configure: { $0.silenceWarningNs = 0 })
        sim.engine.queue.sync { sim.fake.playing = true }
        let reported = expectation(description: "onError")
        var message = ""
        sim.source.onError = { text in
            message = text
            reported.fulfill()
        }
        try sim.step(0)
        try sim.step(1)
        wait(for: [reported], timeout: 2)
        XCTAssertEqual(message, SystemAudioError.onlySilence.description)
        XCTAssertTrue(sim.source.isCapturing)
        sim.finish()
    }

    func testNoSilenceWarningWithSignalOrWhenNothingElsePlays() throws {
        for (signal, playing) in [(true, true), (false, false)] {
            let sim = try Simulation(reportedRate: 48_000, actualRate: 48_000, base: HostClock.nowNs(),
                                     configure: { $0.silenceWarningNs = 0 })
            sim.engine.queue.sync {
                sim.fake.playing = playing
                sim.fake.state.sawSignal = signal
            }
            let reported = expectation(description: "no onError")
            reported.isInverted = true
            sim.source.onError = { _ in reported.fulfill() }
            for k in 0...8 { try sim.step(k) }
            wait(for: [reported], timeout: 0.3)
            sim.finish()
        }
    }
}

// MARK: - Fakes and harnesses

/// Scripted capture session; touched only on engine.queue.
private final class FakeTapSession: TapCaptureSession {
    let outputDevice = AudioDeviceID(kAudioObjectUnknown)
    let outputRate: Double = 48_000
    let nominalRate: Double
    var state = TapSnapshot(count: 0, latest: nil, start: nil)
    var healthy = true
    var playing = false
    private(set) var detachCount = 0
    private(set) var stopCount = 0
    var onStop: (() -> Void)?

    init(nominalRate: Double) {
        self.nominalRate = nominalRate
    }

    func snapshot() -> TapSnapshot {
        let snapshot = state
        state.start = nil
        return snapshot
    }

    func detach() { detachCount += 1 }

    func stop() {
        stopCount += 1
        onStop?()
    }

    func isHealthy(hasDelivered: Bool) -> Bool { healthy }
    func otherProcessesPlaying() -> Bool { playing }
}

/// A SystemAudioSource on an engine without output or servers, fed 250 ms ticks of fake capture.
/// Checks, after every tick, that consecutive segments don't overlap in time and that a re-anchor
/// moves the open segment's timing by less than 2 ms.
private final class Simulation {
    let engine = HostEngine(serviceName: "SystemAudioSourceTests", output: nil, tcpPort: 0)
    let source: SystemAudioSource
    let fake: FakeTapSession
    let actualRate: Double
    let base: Int64
    let latencyNs: Int64 = 300_000_000
    var clockShiftNs: Int64 = 0
    var failNextBuilds = false
    var mismatchingBuilds = false
    private(set) var builds = 0
    private(set) var reanchorsChecked = 0
    private var silence: [Float]

    init(reportedRate: Double, actualRate: Double, base: Int64,
         configure: (SystemAudioSource) -> Void = { _ in }) throws {
        self.actualRate = actualRate
        self.base = base
        fake = FakeTapSession(nominalRate: reportedRate)
        silence = [Float](repeating: 0, count: Int(actualRate / 4) * 2)
        source = SystemAudioSource(latencyMs: 300)
        source.runsTimer = false
        configure(source)
        source.makeCapture = { [unowned self] _, _ in
            self.builds += 1
            if self.builds == 1 { return self.fake }
            if self.failNextBuilds { throw SystemAudioError.aggregateDeviceFailed(-1) }
            let next = FakeTapSession(nominalRate: reportedRate)
            if self.mismatchingBuilds { next.state.layoutMismatches = 1 }
            return next
        }
        try engine.queue.sync { try source.activate(engine: engine) }
    }

    var framesPerTick: Int64 { Int64(actualRate / 4) }

    /// Tick k: the capture delivered frames [k, k+1) * framesPerTick; the latest stamp is the tick's
    /// first frame at base + k * 250 ms (+ clockShiftNs).
    func step(_ k: Int, discontinuity: Bool = false) throws {
        try engine.queue.sync {
            let before = engine.openSegment
            let probe = engine.producedEnd
            silence.withUnsafeBufferPointer { _ = engine.append(interleaved: $0.baseAddress!, frames: Int(framesPerTick)) }
            let frame = Int64(k) * framesPerTick
            let stamp = TapStamp(frame: frame, ns: base + Int64(k) * 250_000_000 + clockShiftNs)
            fake.state.count += 1
            fake.state.latest = stamp
            if k == 0 || discontinuity { fake.state.start = (frame, stamp) }
            source.tick()
            try checkTimeline(before: before, probeFrame: probe)
        }
    }

    private func checkTimeline(before: SegmentInfo?, probeFrame: Int64) throws {
        let segments = engine.segments
        for (a, b) in zip(segments, segments.dropFirst()) {
            let aEnd = try XCTUnwrap(a.endFrame)
            XCTAssertGreaterThanOrEqual(b.hostNs(atFrame: Double(b.startFrame)), a.hostNs(atFrame: Double(aEnd)) - 1_000,
                                        "segment \(b.id) starts before segment \(a.id) is heard to end")
        }
        if let before, let after = engine.openSegment, after.id == before.id, after != before {
            let step = after.hostNs(atFrame: Double(probeFrame)) - before.hostNs(atFrame: Double(probeFrame))
            XCTAssertLessThan(abs(step), 2_000_000, "re-anchor moved segment \(after.id) by \(step) ns")
            reanchorsChecked += 1
        }
    }

    /// How much later than capture + latency the open segment plays.
    func offsetOfOpenSegment() -> Int64 {
        engine.queue.sync {
            guard let open = engine.openSegment else { return 0 }
            let ticks = (open.anchorFrame / Double(framesPerTick)).rounded()
            let lineNs = base + Int64(ticks) * 250_000_000 + clockShiftNs + latencyNs
            return open.anchorHostNs - lineNs
        }
    }

    func finish() {
        engine.queue.sync { source.deactivate() }
    }
}

/// tapCaptureCycle on hand-built buffer lists.
private final class IOHarness {
    let ring = RingBuffer(capacityLog2: 16)
    let io = UnsafeMutablePointer<TapIOState>.allocate(capacity: 1)
    let shared = UnsafeMutablePointer<TapSharedStamps>.allocate(capacity: 1)
    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private let scratch: UnsafeMutableAudioBufferListPointer
    private let context: TapIOContext

    init(layout: TapBufferLayout, rate: Double = 48_000) {
        io.initialize(to: TapIOState(nextFrame: 0))
        shared.initialize(to: TapSharedStamps())
        lock.initialize(to: os_unfair_lock())
        let capacity = max(layout.tapBuffers, 1)
        scratch = AudioBufferList.allocate(maximumBuffers: capacity)
        context = TapIOContext(ring: ring.raw, io: io, shared: shared, lock: lock,
                               scratch: scratch.unsafeMutablePointer, scratchCapacity: capacity, layout: layout,
                               discontinuityFrames: SystemAudioSource.discontinuityToleranceFrames(rate: rate),
                               sampleTimeValid: AudioTimeStampFlags.sampleTimeValid.rawValue,
                               hostTimeValid: AudioTimeStampFlags.hostTimeValid.rawValue)
    }

    convenience init(stereoTapOnly: Void) throws {
        self.init(layout: try XCTUnwrap(TapBufferLayout.locate(bufferChannels: [2], deviceInputBuffers: 0, tapChannels: 2,
                                                               tapNonInterleaved: false, allowMissingDeviceInputs: false)))
    }

    deinit {
        io.deinitialize(count: 1)
        io.deallocate()
        shared.deinitialize(count: 1)
        shared.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
        free(scratch.unsafeMutablePointer)
    }

    /// One IO cycle: a buffer per entry (channels, constant sample value; nil = NULL mData).
    func cycle(_ spec: [(UInt32, Float?)], frames: Int, sampleTime: Double, hostTicks: UInt64 = 1_000) {
        let list = AudioBufferList.allocate(maximumBuffers: spec.count)
        var storage: [UnsafeMutablePointer<Float>] = []
        for (i, (channels, value)) in spec.enumerated() {
            let samples = frames * Int(channels)
            var data: UnsafeMutableRawPointer?
            if let value {
                let p = UnsafeMutablePointer<Float>.allocate(capacity: samples)
                p.initialize(repeating: value, count: samples)
                storage.append(p)
                data = UnsafeMutableRawPointer(p)
            }
            list[i] = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(samples * 4), mData: data)
        }
        var time = AudioTimeStamp()
        time.mSampleTime = sampleTime
        time.mHostTime = hostTicks
        time.mFlags = [.sampleTimeValid, .hostTimeValid]
        withUnsafePointer(to: &time) { tapCaptureCycle(context, UnsafePointer(list.unsafePointer), $0) }
        storage.forEach { $0.deallocate() }
        free(list.unsafeMutablePointer)
    }

    /// The published segment start, consumed like the timer does.
    func takeStart() -> Int64? {
        defer { shared.pointee.hasStart = false }
        return shared.pointee.hasStart ? shared.pointee.startFrame : nil
    }

    func read(_ start: Int64, _ frames: Int) -> [Float]? {
        var out = [Float](repeating: .nan, count: frames * 2)
        let got = sc_ring_read_f32(ring.raw, start, &out, UInt32(frames))
        return Int(got) == frames ? out : nil
    }
}
