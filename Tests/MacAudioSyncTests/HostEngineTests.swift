import XCTest
@testable import MacAudioSyncKit

final class HostEngineTests: XCTestCase {
    private let fps = AppConstants.fileStreamRate
    private let second: Int64 = 1_000_000_000

    // MARK: Helpers

    private func makeEngine() -> HostEngine {
        HostEngine(serviceName: "HostEngineTests", output: nil, tcpPort: 0)
    }

    private func onQueue<T>(_ engine: HostEngine, _ body: () throws -> T) rethrows -> T {
        try engine.queue.sync(execute: body)
    }

    /// Appends `frames` frames of a deterministic signal (on queue). Returns the start frame.
    @discardableResult
    private func appendFrames(_ engine: HostEngine, _ frames: Int) -> Int64 {
        var samples = [Float](repeating: 0, count: frames * 2)
        var rng = XorShift(seed: UInt64(frames) &+ 0x9E37_79B9)
        for i in samples.indices { samples[i] = rng.nextFloat() }
        return samples.withUnsafeBufferPointer { engine.append(interleaved: $0.baseAddress!, frames: frames) }
    }

    // MARK: Segment ids + begin

    func testSegmentIDsStartAtOneAndIncrease() {
        let engine = makeEngine()
        let now = HostClock.nowNs()
        let ids: [UInt64] = onQueue(engine) {
            (0..<4).map { i in
                appendFrames(engine, 1000)
                return engine.beginSegment(anchorHostNs: now + 10 * second + Int64(i) * second, framesPerSecond: fps).id
            }
        }
        XCTAssertEqual(ids, [1, 2, 3, 4])
        XCTAssertEqual(engine.segments.map(\.id), [1, 2, 3, 4])
    }

    func testBeginDefaultsAndEndsPreviousAtStartFrame() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            XCTAssertNil(engine.openSegment)
            XCTAssertEqual(engine.producedEnd, 0)
            let first = engine.beginSegment(anchorHostNs: anchor, framesPerSecond: fps)
            XCTAssertEqual(first.startFrame, 0)
            XCTAssertEqual(first.anchorFrame, 0)
            XCTAssertNil(first.endFrame)
            XCTAssertEqual(first.anchorHostNs, anchor)
            XCTAssertEqual(first.framesPerSecond, fps)
            XCTAssertEqual(engine.openSegment, first)

            appendFrames(engine, 5000)
            let second = engine.beginSegment(anchorFrame: 4000.25, anchorHostNs: anchor + self.second, framesPerSecond: fps)
            XCTAssertEqual(second.startFrame, 5000)
            XCTAssertEqual(second.anchorFrame, 4000.25)
            XCTAssertEqual(engine.openSegment, second)

            // An explicit start frame inside the produced range ends the previous segment there.
            appendFrames(engine, 1000)
            let third = engine.beginSegment(startFrame: 5600, anchorHostNs: anchor + 2 * self.second, framesPerSecond: fps)
            XCTAssertEqual(third.startFrame, 5600)
            XCTAssertEqual(third.anchorFrame, 5600)
        }
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.endFrame), [5000, 5600, nil])
        XCTAssertEqual(segments.map(\.startFrame), [0, 5000, 5600])
    }

    // MARK: End math + clamping

    func testEndOpenSegmentAtHostNsUsesFloorOfHeardFrame() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            appendFrames(engine, 88_200)
            engine.beginSegment(startFrame: 0, anchorHostNs: anchor, framesPerSecond: fps)
            XCTAssertEqual(engine.endOpenSegment(atHostNs: anchor + 500_000_000), 22_050)
            XCTAssertNil(engine.openSegment)
            XCTAssertNil(engine.endOpenSegment(atHostNs: anchor), "nothing open")

            // Fractional anchor: frame(t) = 30000.75 + (t - anchor2) * fps / 1e9.
            let anchor2 = anchor + 5 * second
            engine.beginSegment(startFrame: 30_000, anchorFrame: 30_000.75, anchorHostNs: anchor2, framesPerSecond: fps)
            // 100 ms → 4410 frames → 34410.75 → floor 34410.
            XCTAssertEqual(engine.endOpenSegment(atHostNs: anchor2 + 100_000_000), 34_410)
        }
        let segments = engine.segments
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].endFrame, 22_050)
        XCTAssertEqual(segments[1].endFrame, 34_410)
    }

    func testEndClampsToStartFrameAndProducedEnd() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            appendFrames(engine, 10_000)
            engine.beginSegment(startFrame: 2000, anchorHostNs: anchor, framesPerSecond: fps)
            // Before the anchor → startFrame.
            XCTAssertEqual(engine.endOpenSegment(atHostNs: anchor - second), 2000)

            engine.beginSegment(startFrame: 10_000, anchorHostNs: anchor + second, framesPerSecond: fps)
            appendFrames(engine, 4410)
            // Far in the future → producedEnd.
            XCTAssertEqual(engine.endOpenSegment(atHostNs: anchor + 1000 * second), 14_410)

            engine.beginSegment(anchorHostNs: anchor + 2 * second, framesPerSecond: fps)
            appendFrames(engine, 100)
            XCTAssertEqual(engine.endOpenSegment(atFrame: 1_000_000), 14_510, "clamped to producedEnd")

            engine.beginSegment(anchorHostNs: anchor + 3 * second, framesPerSecond: fps)
            appendFrames(engine, 100)
            XCTAssertEqual(engine.endOpenSegment(atFrame: 0), 14_510, "clamped to startFrame")

            engine.beginSegment(anchorHostNs: anchor + 4 * second, framesPerSecond: fps)
            appendFrames(engine, 100)
            XCTAssertEqual(engine.endOpenSegment(atFrame: 14_650), 14_650)
        }
    }

    func testEndOpenSegmentHandlesExtremeTimes() {
        let engine = makeEngine()
        onQueue(engine) {
            appendFrames(engine, 100)
            engine.beginSegment(startFrame: 0, anchorHostNs: 0, framesPerSecond: fps)
            XCTAssertEqual(engine.endOpenSegment(atHostNs: Int64.max), 100)
            engine.beginSegment(anchorHostNs: Int64.max / 2, framesPerSecond: fps)
            appendFrames(engine, 100)
            XCTAssertEqual(engine.endOpenSegment(atHostNs: Int64.min / 2), 100)
        }
    }

    func testReanchorReplacesAnchorFieldsOnly() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            // Nothing open: no-op.
            engine.reanchorOpenSegment(anchorFrame: 1, anchorHostNs: 1, framesPerSecond: 1)
            XCTAssertTrue(engine.segments.isEmpty)

            appendFrames(engine, 1000)
            let original = engine.beginSegment(anchorHostNs: anchor, framesPerSecond: 48_000)
            engine.reanchorOpenSegment(anchorFrame: 1234.5, anchorHostNs: anchor + 777, framesPerSecond: 48_001.5)
            let reanchored = engine.openSegment
            XCTAssertEqual(reanchored?.id, original.id)
            XCTAssertEqual(reanchored?.startFrame, original.startFrame)
            XCTAssertNil(reanchored?.endFrame)
            XCTAssertEqual(reanchored?.anchorFrame, 1234.5)
            XCTAssertEqual(reanchored?.anchorHostNs, anchor + 777)
            XCTAssertEqual(reanchored?.framesPerSecond, 48_001.5)
        }
        XCTAssertEqual(engine.segments.first?.anchorFrame, 1234.5)
    }

    // MARK: Pruning

    func testPruneDropsSegmentsThatEndedMoreThanTwoSecondsAgo() {
        let engine = makeEngine()
        let now = HostClock.nowNs()
        onQueue(engine) {
            // Ends at now - 19 s → pruned as soon as it is closed.
            engine.beginSegment(anchorHostNs: now - 20 * second, framesPerSecond: fps)
            appendFrames(engine, 44_100)
            engine.endOpenSegment(atFrame: engine.producedEnd)
            XCTAssertTrue(engine.segments.isEmpty)

            // An open segment is never dropped, however old its anchor.
            let open = engine.beginSegment(anchorHostNs: now - 100 * second, framesPerSecond: fps)
            appendFrames(engine, 1000)
            XCTAssertEqual(engine.segments.map(\.id), [open.id])

            // Ends 0.5 s ago → kept.
            let recent = engine.beginSegment(anchorHostNs: now - second, framesPerSecond: fps)
            XCTAssertEqual(engine.segments.map(\.id), [recent.id], "previous (ancient) segment closed and pruned")
            appendFrames(engine, 22_050)
            engine.endOpenSegment(atFrame: engine.producedEnd)
            XCTAssertEqual(engine.segments.map(\.id), [recent.id])
        }
    }

    func testKeepsAtMostEightSegmentsAndNeverTheOpenOne() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 60 * second
        onQueue(engine) {
            for i in 0..<12 {
                appendFrames(engine, 500)
                engine.beginSegment(anchorHostNs: anchor + Int64(i) * second, framesPerSecond: fps)
            }
        }
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), Array(5...12))
        XCTAssertNil(segments.last?.endFrame)
        XCTAssertTrue(segments.dropLast().allSatisfy { $0.endFrame != nil })
    }

    func testZeroLengthSegmentsAreDropped() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            appendFrames(engine, 100)
            engine.beginSegment(anchorHostNs: anchor, framesPerSecond: fps)
            engine.beginSegment(anchorHostNs: anchor + second, framesPerSecond: fps)
        }
        XCTAssertEqual(engine.segments.map(\.id), [2])
    }

    // MARK: Stream contiguity

    func testProducedEndIsContiguousAcrossSegments() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        var rng = XorShift(seed: 42)
        onQueue(engine) {
            var expected: Int64 = 0
            for i in 0..<6 {
                let segment = engine.beginSegment(anchorHostNs: anchor + Int64(i) * second, framesPerSecond: fps)
                XCTAssertEqual(segment.startFrame, expected)
                for _ in 0..<3 {
                    let frames = 1 + Int(rng.next() % 5000)
                    XCTAssertEqual(appendFrames(engine, frames), expected)
                    expected += Int64(frames)
                    XCTAssertEqual(engine.producedEnd, expected)
                }
                engine.endOpenSegment(atHostNs: anchor + 100 * second)
                XCTAssertEqual(engine.segments.last?.endFrame, expected)
            }
            XCTAssertEqual(engine.ring.writtenEnd, expected)
            XCTAssertEqual(engine.ring.firstFrame, 0)
        }
    }

    func testEndLastSegmentShortensClosedSegmentButNeverLengthens() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            appendFrames(engine, 44_100)
            engine.beginSegment(startFrame: 0, anchorHostNs: anchor, framesPerSecond: fps)
            engine.endOpenSegment(atFrame: 44_100)
            XCTAssertEqual(engine.endLastSegment(atHostNs: anchor + 250_000_000), 11_025)
            XCTAssertEqual(engine.lastSegment?.endFrame, 11_025)
            XCTAssertEqual(engine.endLastSegment(atHostNs: anchor + 900_000_000), 11_025, "never lengthened")
            XCTAssertEqual(engine.segments.last?.endFrame, 11_025)
        }
    }

    // MARK: Thread-safe API

    func testDefaultsAndNowPlaying() {
        let engine = makeEngine()
        XCTAssertTrue(engine.playLocally)
        XCTAssertNil(engine.currentSource)
        XCTAssertTrue(engine.speakers.isEmpty)
        XCTAssertTrue(engine.segments.isEmpty)
        XCTAssertEqual(engine.nowPlaying.source, SourceKind.none)

        let message = NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 7, trackOffsetSec: 1.5, title: "Song", artist: "Band", durationSec: 200),
        ])
        let delivered = expectation(description: "onNowPlayingChanged on main")
        engine.onNowPlayingChanged = { received in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(received, message)
            delivered.fulfill()
        }
        engine.setNowPlaying(message)
        XCTAssertEqual(engine.nowPlaying, message)
        wait(for: [delivered], timeout: 2)

        engine.playLocally = false
        XCTAssertFalse(engine.playLocally)
    }

    func testOnTimelineChangedFiresOnMain() {
        let engine = makeEngine()
        let changed = expectation(description: "onTimelineChanged")
        changed.assertForOverFulfill = false
        engine.onTimelineChanged = {
            XCTAssertTrue(Thread.isMainThread)
            changed.fulfill()
        }
        onQueue(engine) { _ = engine.beginSegment(anchorHostNs: HostClock.nowNs() + second, framesPerSecond: fps) }
        wait(for: [changed], timeout: 2)
    }

    func testSetSourceDeactivatesPreviousAndActivatesNew() {
        let engine = makeEngine()
        let first = StubSource(kind: .clicks)
        let second = StubSource(kind: .files)
        engine.setSource(first)
        XCTAssertTrue(engine.currentSource === first)
        XCTAssertEqual(first.events, ["activate"])
        XCTAssertNotNil(engine.segments.last.flatMap { $0.endFrame == nil ? $0 : nil })

        engine.setSource(second)
        XCTAssertTrue(engine.currentSource === second)
        XCTAssertEqual(first.events, ["activate", "deactivate"])
        XCTAssertEqual(second.events, ["activate"])

        engine.setSource(nil)
        XCTAssertNil(engine.currentSource)
        XCTAssertEqual(second.events, ["activate", "deactivate"])
        XCTAssertEqual(engine.nowPlaying.source, SourceKind.none)
    }

    func testSetSourceFromEngineQueueDoesNotDeadlock() {
        let engine = makeEngine()
        let source = StubSource(kind: .clicks)
        engine.queue.sync { engine.setSource(source) }
        XCTAssertTrue(engine.currentSource === source)
        engine.queue.sync { engine.setSource(nil) }
        XCTAssertNil(engine.currentSource)
    }

    func testActivationFailureReportsErrorAndLeavesNoSource() {
        let engine = makeEngine()
        let good = StubSource(kind: .clicks)
        engine.setSource(good)
        let failing = StubSource(kind: .systemAudio, failure: SystemAudioError.noOutputDevice)
        let reported = expectation(description: "onError")
        engine.onError = { message in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(message, SystemAudioError.noOutputDevice.description)
            reported.fulfill()
        }
        engine.setSource(failing)
        XCTAssertNil(engine.currentSource)
        XCTAssertEqual(good.events, ["activate", "deactivate"])
        XCTAssertEqual(engine.nowPlaying.source, SourceKind.none)
        // The failing source began a segment before throwing: it must not stay open.
        XCTAssertNil(onQueue(engine) { engine.openSegment })
        wait(for: [reported], timeout: 2)
    }

    func testDescribeUsesSwiftDescriptionsAndCocoaMessages() {
        XCTAssertEqual(HostEngine.describe(SystemAudioError.unsupportedOS), SystemAudioError.unsupportedOS.description)
        let cocoa = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Readable message"])
        XCTAssertEqual(HostEngine.describe(cocoa), "Readable message")
    }

    func testStopWithoutStartDeactivatesAndClearsSource() {
        let engine = makeEngine()
        let source = StubSource(kind: .clicks)
        engine.setSource(source)
        engine.stop()
        XCTAssertNil(engine.currentSource)
        XCTAssertEqual(source.events, ["activate", "deactivate"])
        XCTAssertNil(onQueue(engine) { engine.openSegment })
    }

    // MARK: Time overlap, withdraw, reopen

    func testNewSegmentNeverOverlapsThePreviousInTime() {
        let engine = makeEngine()
        let anchor = HostClock.nowNs() + 10 * second
        onQueue(engine) {
            appendFrames(engine, 44_100)
            engine.beginSegment(startFrame: 0, anchorHostNs: anchor, framesPerSecond: fps)
            engine.endOpenSegment(atFrame: 44_100)  // heard until anchor + 1 s
            // A new segment heard from anchor + 0.5 s: the previous one ends (fades) there.
            engine.beginSegment(anchorHostNs: anchor + second / 2, framesPerSecond: fps)
        }
        let segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [1, 2])
        XCTAssertEqual(segments[0].endFrame, 22_050)
        XCTAssertEqual(segments[1].startFrame, 44_100)
    }

    func testWithdrawPendingSegmentLetsThePreviousOnePlayOn() {
        let engine = makeEngine()
        let now = HostClock.nowNs()
        let cutAt = now + 2 * second
        let (first, pending) = onQueue(engine) { () -> (SegmentInfo, SegmentInfo) in
            appendFrames(engine, 5 * 44_100)
            let first = engine.beginSegment(startFrame: 0, anchorHostNs: now - second, framesPerSecond: fps)
            // A command cut the first segment at `cutAt` and began the pending one there.
            XCTAssertEqual(engine.endOpenSegment(atHostNs: cutAt), 3 * 44_100)
            let pending = engine.beginSegment(anchorHostNs: cutAt, framesPerSecond: fps)
            appendFrames(engine, 44_100)
            return (first, pending)
        }
        XCTAssertEqual(pending.startFrame, 5 * 44_100)
        onQueue(engine) {
            // Starts within the guard window: kept.
            XCTAssertNil(engine.withdrawPendingSegment(id: pending.id, pendingAfterNs: cutAt,
                                                       extendPreviousToHostNs: cutAt + second))
            XCTAssertNil(engine.withdrawPendingSegment(id: first.id, pendingAfterNs: now,
                                                       extendPreviousToHostNs: cutAt + second), "not the newest")
            let withdrawn = engine.withdrawPendingSegment(id: pending.id, pendingAfterNs: now + 100_000_000,
                                                          extendPreviousToHostNs: cutAt + second / 2)
            XCTAssertEqual(withdrawn?.id, pending.id)
        }
        var segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [first.id])
        XCTAssertEqual(segments[0].endFrame, 3 * 44_100 + 22_050, "plays on until the new instant")

        // The extension never reaches past the withdrawn segment's first frame.
        onQueue(engine) {
            let cut = engine.endLastSegment(atHostNs: cutAt)
            XCTAssertEqual(cut, 3 * 44_100)
            let again = engine.beginSegment(anchorHostNs: cutAt, framesPerSecond: fps)
            appendFrames(engine, 1000)
            XCTAssertNotNil(engine.withdrawPendingSegment(id: again.id, pendingAfterNs: now,
                                                          extendPreviousToHostNs: cutAt + 100 * second))
        }
        segments = engine.segments
        XCTAssertEqual(segments.map(\.id), [first.id])
        XCTAssertEqual(segments[0].endFrame, 5 * 44_100)

        // Not contiguous (a pause left a gap): the previous segment keeps its end.
        onQueue(engine) {
            engine.endLastSegment(atHostNs: cutAt)
            let later = engine.beginSegment(anchorHostNs: cutAt + second, framesPerSecond: fps)
            appendFrames(engine, 1000)
            XCTAssertNotNil(engine.withdrawPendingSegment(id: later.id, pendingAfterNs: now,
                                                          extendPreviousToHostNs: cutAt + 3 * second))
        }
        XCTAssertEqual(engine.segments.map(\.endFrame), [3 * 44_100])
    }

    func testReopenLastSegmentOnlyWhenItEndsAtProducedEndInTime() {
        let engine = makeEngine()
        let now = HostClock.nowNs()
        onQueue(engine) {
            appendFrames(engine, 44_100)
            let segment = engine.beginSegment(startFrame: 0, anchorHostNs: now + second, framesPerSecond: fps)
            engine.endOpenSegment(atFrame: 44_100)  // heard until now + 2 s
            XCTAssertFalse(engine.reopenLastSegment(id: segment.id + 1, endHeardAfter: now))
            XCTAssertFalse(engine.reopenLastSegment(id: segment.id, endHeardAfter: now + 3 * second), "too late")
            XCTAssertTrue(engine.reopenLastSegment(id: segment.id, endHeardAfter: now + second))
            XCTAssertNil(engine.openSegment?.endFrame)
            XCTAssertEqual(engine.openSegment?.id, segment.id)

            // Cut before producedEnd: never reopened (the frames after the cut must not play).
            engine.endOpenSegment(atFrame: 22_050)
            XCTAssertFalse(engine.reopenLastSegment(id: segment.id, endHeardAfter: now))
        }
    }

    // MARK: Pruning keeps what is heard

    func testPruneNeverDropsTheSegmentHeardNow() {
        let engine = makeEngine()
        let now = HostClock.nowNs()
        onQueue(engine) {
            // Heard right now (anchored 0.5 s ago, 2 s of audio).
            appendFrames(engine, 2 * 44_100)
            let audible = engine.beginSegment(startFrame: 0, anchorHostNs: now - second / 2, framesPerSecond: fps)
            // Eight commands within one command delay: each begins a segment a bit later.
            for i in 0..<8 {
                engine.beginSegment(anchorHostNs: now + 100_000_000 + Int64(i) * 10_000_000, framesPerSecond: fps)
                appendFrames(engine, 100)
            }
            let ids = engine.segments.map(\.id)
            XCTAssertEqual(ids.count, 8)
            XCTAssertEqual(ids.first, audible.id, "the audible segment survives")
            XCTAssertEqual(ids, [audible.id] + Array((audible.id + 2)...(audible.id + 8)),
                           "the oldest not-yet-heard one is dropped instead")
            XCTAssertNotNil(NowPlayingResolver.currentFrame(segments: engine.segments, hostNs: HostClock.nowNs()))
        }
    }

    // MARK: Source switches

    func testSetSourceCapsATailScheduledFurtherOut() throws {
        let engine = makeEngine()
        let live = StubSource(kind: .systemAudio, endsAtProducedEnd: true)
        engine.setSource(live)
        // Like system audio with a long latency: deactivation ends the segment ~1 s out.
        _ = onQueue(engine) { appendFrames(engine, 44_100) }
        let before = HostClock.nowNs()
        engine.setSource(StubSource(kind: .clicks))
        let after = HostClock.nowNs()
        let segments = engine.segments
        XCTAssertEqual(segments.count, 2)
        let tail = segments[0]
        let tailEndNs = tail.hostNs(atFrame: Double(try XCTUnwrap(tail.endFrame)))
        XCTAssertLessThanOrEqual(tailEndNs, after + AppConstants.commandDelayNs, "faded out by the switch instant")
        XCTAssertGreaterThanOrEqual(tailEndNs, before + AppConstants.commandDelayNs - Int64(1e9 / fps) - 1)
        XCTAssertGreaterThanOrEqual(segments[1].anchorHostNs, tailEndNs)
    }

    // MARK: Running engine

    private func makeRunningEngine(output: OutputEngine?) throws -> HostEngine {
        let engine = HostEngine(serviceName: "HostEngineTests", output: output, tcpPort: 0)
        engine.advertisesService = false
        try engine.start()
        return engine
    }

    func testStopWhilePlayingFadesOutBeforeTearingDown() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HostEngineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appendingPathComponent("host.wav")
        let output = OutputEngine(backend: .virtual(wavURL: wav))
        let engine = try makeRunningEngine(output: output)
        engine.setSource(SineSource())
        XCTAssertTrue(waitUntil(timeout: 3) { output.stats().playing }, "never started playing")
        Thread.sleep(forTimeInterval: 0.2)

        let before = HostClock.nowNs()
        engine.stop()
        let blockedNs = HostClock.nowNs() - before
        XCTAssertGreaterThanOrEqual(blockedNs, AppConstants.commandDelayNs, "returned before the end was heard")
        XCTAssertLessThanOrEqual(blockedNs, HostEngine.maxStopWaitNs + 50_000_000)
        XCTAssertFalse(output.stats().playing, "the end had been heard before the teardown")
        XCTAssertNil(engine.listeningPort)
        output.stop()

        // The last audible samples fade out (a hard cut would end at the sine's full 0.5 FS).
        let left = try readLeftChannel(wav)
        let last = try XCTUnwrap(left.lastIndex { abs(Int($0)) > 30 }, "nothing was recorded")
        let tailPeak = left[max(0, last - 96)...last].map { abs(Int($0)) }.max() ?? 0
        let bodyPeak = left[max(0, last - 2400)...max(0, last - 960)].map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(bodyPeak, 14_000, "the sine played at 0.5 FS before the stop")
        XCTAssertLessThan(tailPeak, 5_000, "the last 2 ms must be the fade-out tail")
    }

    func testStopDoesNotWaitWhenNobodyListens() throws {
        let engine = try makeRunningEngine(output: nil)
        engine.setSource(SineSource())
        Thread.sleep(forTimeInterval: 0.3)
        let before = HostClock.nowNs()
        engine.stop()
        XCTAssertLessThan(HostClock.nowNs() - before, 100_000_000)
        XCTAssertNil(engine.currentSource)
    }

    func testPlayLocallyDrivesPlaybackSuppressedNotMuted() throws {
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        defer { output.stop() }
        let engine = try makeRunningEngine(output: output)
        engine.playLocally = false
        engine.queue.sync {}
        XCTAssertFalse(output.muted, "the user's mute is never touched")
        XCTAssertTrue(output.playbackSuppressed)
        engine.playLocally = true
        engine.queue.sync {}
        XCTAssertFalse(output.playbackSuppressed)
        XCTAssertFalse(output.muted)

        output.muted = true  // the user's own mute survives the Host's changes
        engine.playLocally = false
        engine.stop()
        XCTAssertFalse(output.playbackSuppressed, "released on stop")
        XCTAssertTrue(output.muted)
    }

    // MARK: Approval passthrough

    func testApprovalSettingsReachTheServerAndSurviveStop() throws {
        let keyA = IdentityKey.generate().fingerprint
        let keyB = IdentityKey.generate().fingerprint
        let keyC = IdentityKey.generate().fingerprint
        let engine = HostEngine(serviceName: "HostEngineTests", output: nil, tcpPort: 0)
        engine.advertisesService = false
        engine.requiresApproval = true
        engine.approvedKeys = [keyA]
        XCTAssertTrue(engine.requiresApproval)
        XCTAssertEqual(engine.approvedKeys, [keyA])
        XCTAssertTrue(engine.pendingSpeakers.isEmpty)
        XCTAssertNil(engine.advertisedName)

        try engine.start()
        let server = try XCTUnwrap(engine.currentServer)
        XCTAssertTrue(server.requiresApproval, "applied when the server is created")
        XCTAssertEqual(server.approvedKeys, [keyA])
        engine.approvedKeys = [keyA, keyB]
        XCTAssertEqual(server.approvedKeys, [keyA, keyB])
        engine.requiresApproval = false
        XCTAssertFalse(server.requiresApproval)
        engine.requiresApproval = true

        engine.stop()
        XCTAssertTrue(engine.requiresApproval)
        XCTAssertEqual(engine.approvedKeys, [keyA, keyB])
        engine.approve(fingerprint: keyC)  // not running: remembered
        XCTAssertTrue(engine.approvedKeys.contains(keyC))

        // Remembered keys reach the next server too.
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(try XCTUnwrap(engine.currentServer).approvedKeys, [keyA, keyB, keyC])
    }

    func testEveryServerSpendsTheSamePairingBudget() throws {
        let budget = PairingBudget()
        let engine = HostEngine(serviceName: "HostEngineTests", output: nil, tcpPort: 0, pairingBudget: budget)
        engine.advertisesService = false
        try engine.start()
        XCTAssertTrue(try XCTUnwrap(engine.currentServer).pairingBudget === budget)
        engine.stop()
        try engine.start()
        defer { engine.stop() }
        XCTAssertTrue(try XCTUnwrap(engine.currentServer).pairingBudget === budget, "a restart doesn't refill it")
        XCTAssertFalse(makeEngine().pairingBudget === budget, "without one, an engine has its own")
    }

    func testApprovalMadeWhileRunningSurvivesStop() throws {
        let engine = try makeRunningEngine(output: nil)
        let key = IdentityKey.generate().fingerprint
        engine.approve(fingerprint: key)
        XCTAssertEqual(try XCTUnwrap(engine.currentServer).approvedKeys, [key])
        engine.stop()
        XCTAssertEqual(engine.approvedKeys, [key], "approve() went to the server; stop() keeps it")
        engine.deny(fingerprint: key)  // not running: nothing to deny, nothing forgotten
        XCTAssertEqual(engine.approvedKeys, [key])
    }

    func testIdentityIsTheServersKey() throws {
        let key = IdentityKey.generate()
        let engine = HostEngine(serviceName: "HostEngineTests", output: nil, tcpPort: 0, identity: key)
        engine.advertisesService = false
        XCTAssertEqual(engine.identityFingerprint, key.fingerprint)
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(try XCTUnwrap(engine.currentServer).identityFingerprint, key.fingerprint)

        // Without one, every engine gets its own fresh key.
        let a = makeEngine()
        let b = makeEngine()
        XCTAssertTrue(KeyFingerprint.isValid(a.identityFingerprint))
        XCTAssertNotEqual(a.identityFingerprint, b.identityFingerprint)
    }

    func testPendingChangesAreForwardedOnMain() throws {
        let engine = try makeRunningEngine(output: nil)
        defer { engine.stop() }
        let server = try XCTUnwrap(engine.currentServer)
        let pending = [PendingSpeaker(fingerprint: IdentityKey.generate().fingerprint, name: "Kitchen",
                                      address: "10.0.0.9", code: "123 456")]
        let forwarded = expectation(description: "onPendingChanged on main")
        engine.onPendingChanged = { list in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(list, pending)
            forwarded.fulfill()
        }
        DispatchQueue.global().async { server.onPendingChanged?(pending) }
        wait(for: [forwarded], timeout: 2)
    }

    // MARK: Helpers (running engine)

    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    /// Left channel of a 16-bit stereo WAV written by the virtual output.
    private func readLeftChannel(_ url: URL) throws -> [Int16] {
        let bytes = [UInt8](try Data(contentsOf: url))
        let header = WavWriter.headerBytes
        let frames = max(0, (bytes.count - header) / 4)
        return (0..<frames).map { i in
            let at = header + 4 * i
            return Int16(bitPattern: UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8)
        }
    }
}

// MARK: - Test doubles

/// Begins a segment on activation, ends it on deactivation (at now + commandDelayNs, or at
/// producedEnd like a live source); can be told to fail after beginning.
private final class StubSource: HostSource {
    let kind: SourceKind
    let failure: Error?
    let endsAtProducedEnd: Bool
    private(set) var events: [String] = []
    private weak var engine: HostEngine?

    init(kind: SourceKind, failure: Error? = nil, endsAtProducedEnd: Bool = false) {
        self.kind = kind
        self.failure = failure
        self.endsAtProducedEnd = endsAtProducedEnd
    }

    func activate(engine: HostEngine) throws {
        XCTAssertTrue(engine.isOnQueue)
        events.append("activate")
        self.engine = engine
        engine.beginSegment(anchorHostNs: HostClock.nowNs() + AppConstants.commandDelayNs,
                            framesPerSecond: AppConstants.fileStreamRate)
        var silence = [Float](repeating: 0, count: 2 * 512)
        silence.withUnsafeMutableBufferPointer { _ = engine.append(interleaved: $0.baseAddress!, frames: 512) }
        if let failure { throw failure }
    }

    func deactivate() {
        events.append("deactivate")
        if endsAtProducedEnd, let engine {
            engine.endOpenSegment(atFrame: engine.producedEnd)
        } else {
            engine?.endOpenSegment(atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
        }
        engine = nil
    }
}

/// 1 kHz sine at 0.5 FS, produced fileLeadNs ahead in one segment from now + commandDelayNs.
private final class SineSource: HostSource {
    var kind: SourceKind { .clicks }
    private weak var engine: HostEngine?
    private var timer: DispatchSourceTimer?
    private var n: Int64 = 0
    private var buffer = [Float](repeating: 0, count: 2 * 1024)
    private let rate = AppConstants.fileStreamRate

    func activate(engine: HostEngine) throws {
        self.engine = engine
        engine.beginSegment(anchorHostNs: HostClock.nowNs() + AppConstants.commandDelayNs, framesPerSecond: rate)
        let timer = DispatchSource.makeTimerSource(queue: engine.queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.produce() }
        timer.resume()
        self.timer = timer
        produce()
    }

    func deactivate() {
        timer?.cancel()
        timer = nil
        engine?.endOpenSegment(atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
        engine = nil
    }

    private func produce() {
        guard let engine, let segment = engine.openSegment else { return }
        let horizon = HostClock.nowNs() + AppConstants.fileLeadNs
        let frames = buffer.count / 2
        while segment.hostNs(atFrame: Double(engine.producedEnd)) < horizon {
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * Double.pi * 1000 * Double(n) / rate))
                buffer[2 * i] = v
                buffer[2 * i + 1] = v
                n += 1
            }
            _ = buffer.withUnsafeBufferPointer { engine.append(interleaved: $0.baseAddress!, frames: frames) }
        }
    }
}

/// Deterministic xorshift64* generator.
private struct XorShift {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    /// Uniform in [-1, 1).
    mutating func nextFloat() -> Float {
        Float(Double(next() >> 11) / Double(1 << 53) * 2 - 1)
    }
}
