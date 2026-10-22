import XCTest
import Network
@testable import MacAudioSyncKit

final class SpeakerSessionTests: XCTestCase {

    // MARK: - Without a network (only SpeakerSession's own code)

    func testInitialStatusIsIdle() {
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)),
                                     deviceName: "Test Speaker", deviceID: "test-speaker")
        XCTAssertEqual(session.status(), SpeakerStatus())
    }

    func testDisconnectBeforeConnectLeavesOutputAlone() {
        // OutputEngine is never touched unless a ring was attached, so this is safe on any backend.
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)),
                                     deviceName: "Test Speaker", deviceID: "test-speaker")
        session.disconnect()
        session.disconnect()
        XCTAssertEqual(session.status().connection, .idle)
        XCTAssertFalse(session.status().clockSynced)
    }

    func testBufferedMsUsesNewestSegmentRate() {
        let segments = [
            SegmentInfo(id: 1, startFrame: 0, endFrame: 1000, anchorHostNs: 0, anchorFrame: 0, framesPerSecond: 44_100),
            SegmentInfo(id: 2, startFrame: 1000, endFrame: nil, anchorHostNs: 0, anchorFrame: 1000, framesPerSecond: 48_000),
        ]
        // Unsorted input must still pick the segment with the highest startFrame.
        let ms = SpeakerSession.bufferedMs(writtenEnd: 100_000, positionFrame: 52_000, segments: segments.reversed())
        XCTAssertEqual(ms, 1000, accuracy: 1e-9)
    }

    func testBufferedMsIsZeroWhenUnknown() {
        let segment = SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 0, anchorFrame: 0, framesPerSecond: 48_000)
        XCTAssertEqual(SpeakerSession.bufferedMs(writtenEnd: nil, positionFrame: 10, segments: [segment]), 0)
        XCTAssertEqual(SpeakerSession.bufferedMs(writtenEnd: 100, positionFrame: nil, segments: [segment]), 0)
        XCTAssertEqual(SpeakerSession.bufferedMs(writtenEnd: 100, positionFrame: .nan, segments: [segment]), 0)
        XCTAssertEqual(SpeakerSession.bufferedMs(writtenEnd: 100, positionFrame: 10, segments: []), 0)
        // Underrun (playing past what was received) is reported as empty, not negative.
        XCTAssertEqual(SpeakerSession.bufferedMs(writtenEnd: 100, positionFrame: 200, segments: [segment]), 0)
    }

    func testStatusClockFieldsMatchEstimate() {
        var rng = XorShift64(seed: 0x5EED_5EA4)
        for _ in 0..<500 {
            let estimate = ClockEstimate(offsetNs: rng.double(in: -5e9...5e9), skew: rng.double(in: -200e-6...200e-6),
                                         refLocalNs: Int64(rng.double(in: 1e9...1e13)),
                                         minRttNs: rng.double(in: 1e5...5e7), jitterNs: rng.double(in: 0...1e6),
                                         sampleCount: 20)
            let now = estimate.refLocalNs + Int64(rng.double(in: -30e9...30e9))
            let status = SpeakerSession.makeStatus(connection: .connected, hostName: "H", converged: true,
                                                   estimate: estimate, render: RenderStats(), writtenEnd: nil,
                                                   segments: [], nowPlaying: nil, nowLocalNs: now)
            let expectedOffsetNs = Double(estimate.hostNs(fromLocal: now) - now)
            XCTAssertEqual(status.clockOffsetMs!, expectedOffsetNs / 1e6, accuracy: 1e-5)
            XCTAssertEqual(status.clockRttMs!, estimate.minRttNs / 1e6, accuracy: 1e-12)
            XCTAssertEqual(status.clockJitterMs!, estimate.jitterNs / 1e6, accuracy: 1e-12)
            XCTAssertEqual(status.clockSkewPpm!, estimate.skew * 1e6, accuracy: 1e-9)
            XCTAssertTrue(status.clockSynced)
            XCTAssertEqual(status.hostName, "H")
        }
    }

    func testStatusWithoutEstimateHasNoClockFieldsAndNoPosition() {
        let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: "One", artist: "A", durationSec: 100),
            TrackSpan(streamStartFrame: 441_000, trackOffsetSec: 0, title: "Two", artist: "B", durationSec: 200),
        ])
        let segment = SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 0, anchorFrame: 0, framesPerSecond: 44_100)
        let status = SpeakerSession.makeStatus(connection: .connecting, hostName: nil, converged: false, estimate: nil,
                                               render: RenderStats(), writtenEnd: 1000, segments: [segment],
                                               nowPlaying: nowPlaying, nowLocalNs: 5_000_000_000)
        XCTAssertNil(status.clockOffsetMs)
        XCTAssertNil(status.clockRttMs)
        XCTAssertNil(status.clockJitterMs)
        XCTAssertNil(status.clockSkewPpm)
        XCTAssertEqual(status.nowPlaying?.title, "Two")
        XCTAssertNil(status.nowPlaying?.positionSec)
    }

    func testStatusNowPlayingPositionUsesHostTime() {
        let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: "One", artist: nil, durationSec: 100),
            TrackSpan(streamStartFrame: 441_000, trackOffsetSec: 0, title: "Two", artist: nil, durationSec: 200),
        ])
        // Frame 0 is heard at host 1 s; the speaker's clock is 3 s behind the host's.
        let segment = SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 1_000_000_000, anchorFrame: 0,
                                  framesPerSecond: 44_100)
        let estimate = ClockEstimate(offsetNs: 3e9, skew: 0, refLocalNs: 0, minRttNs: 1e6, jitterNs: 1e4, sampleCount: 20)
        // local 10 s = host 13 s → 12 s into the stream → 2 s into track "Two".
        let status = SpeakerSession.makeStatus(connection: .connected, hostName: "H", converged: true, estimate: estimate,
                                               render: RenderStats(), writtenEnd: nil, segments: [segment],
                                               nowPlaying: nowPlaying, nowLocalNs: 10_000_000_000)
        XCTAssertEqual(status.nowPlaying?.title, "Two")
        XCTAssertEqual(status.nowPlaying?.positionSec ?? -1, 2, accuracy: 1e-6)
    }

    func testStatusMessageReplacesNonFiniteValues() throws {
        var status = SpeakerStatus(connection: .connected, clockSynced: true, clockRttMs: .infinity, clockJitterMs: nil,
                                   render: RenderStats(errorMs: .nan, positionFrame: .nan, underruns: 3, playing: true),
                                   bufferedMs: 1500)
        status.render.correctionPpm = .nan
        let message = SpeakerSession.statusMessage(status: status, channelMode: .left, volume: 0.5, trimMs: .nan,
                                                   outputDevice: "Virtual", outputLatencyMs: 12)
        XCTAssertEqual(message, StatusMsg(clockSynced: true, clockRttMs: 0, clockJitterMs: 0, syncErrorMs: 0, playing: true,
                                          bufferedMs: 1500, underruns: 3, channelMode: .left, volume: 0.5, trimMs: 0,
                                          outputDevice: "Virtual", outputLatencyMs: 12))
        // Must survive the wire round trip (NaN would have produced an undecodable empty payload).
        var framer = WireFramer()
        XCTAssertEqual(try framer.push(WireCodec.encode(.status(message))), [.status(message)])
    }

    func testStatusCarriesAwaitingApproval() {
        let held = SpeakerSession.makeStatus(connection: .connected, hostName: nil, converged: false, estimate: nil,
                                             render: RenderStats(), writtenEnd: nil, segments: [], nowPlaying: nil,
                                             nowLocalNs: 0, awaitingApproval: true)
        XCTAssertTrue(held.awaitingApproval)
        let normal = SpeakerSession.makeStatus(connection: .connected, hostName: "H", converged: true, estimate: nil,
                                               render: RenderStats(), writtenEnd: nil, segments: [], nowPlaying: nil,
                                               nowLocalNs: 0)
        XCTAssertFalse(normal.awaitingApproval)
    }

    func testClockJumpNeedsMoreThan20msOrTwentyTimesTheJitter() {
        let base = ClockEstimate(offsetNs: 5e9, skew: 10e-6, refLocalNs: 1_000_000_000_000, minRttNs: 1e6,
                                 jitterNs: 1e5, sampleCount: 30)
        let now: Int64 = 1_000_020_000_000
        func shifted(_ deltaNs: Double, jitterNs: Double = 1e5) -> ClockEstimate {
            var e = base
            e.offsetNs += deltaNs
            e.jitterNs = jitterNs
            return e
        }
        XCTAssertFalse(SpeakerSession.clockJumped(from: base, to: base, atLocalNs: now))
        XCTAssertFalse(SpeakerSession.clockJumped(from: base, to: shifted(15e6), atLocalNs: now))
        XCTAssertTrue(SpeakerSession.clockJumped(from: base, to: shifted(25e6), atLocalNs: now))
        XCTAssertTrue(SpeakerSession.clockJumped(from: base, to: shifted(-25e6), atLocalNs: now))
        // A 30 s sleep shows up as a 30 s step.
        XCTAssertTrue(SpeakerSession.clockJumped(from: base, to: shifted(30e9), atLocalNs: now))
        // A noisy link (2 ms jitter → 40 ms threshold) doesn't restart on a 25 ms wobble.
        XCTAssertFalse(SpeakerSession.clockJumped(from: base, to: shifted(25e6, jitterNs: 2e6), atLocalNs: now))
        // The comparison is at "now", skew included: a different reference time alone is no jump.
        var rebased = base
        rebased.refLocalNs = now
        rebased.offsetNs = base.offsetNs + base.skew * Double(now - base.refLocalNs)
        XCTAssertFalse(SpeakerSession.clockJumped(from: base, to: rebased, atLocalNs: now))
    }

    func testHostLabel() {
        XCTAssertEqual(SpeakerSession.hostLabel(for: .service(name: "Studio (2)", type: bonjourServiceType,
                                                              domain: "local.", interface: nil)), "Studio (2)")
        XCTAssertEqual(SpeakerSession.hostLabel(for: .hostPort(host: "192.168.1.5", port: 52740)), "192.168.1.5")
        XCTAssertEqual(SpeakerSession.hostLabel(for: nil), "The Host")
    }

    func testSystemSleepCounterIsSane() {
        let first = SpeakerSession.systemSleepTotalNs()
        let second = SpeakerSession.systemSleepTotalNs()
        XCTAssertGreaterThanOrEqual(first, 0)
        // Nothing slept between the two reads.
        XCTAssertLessThan(abs(second - first), SpeakerSession.sleepDetectThresholdNs)
    }

    // MARK: - End to end on loopback (needs Host, Net, Sync, Output and SyncCore implemented)

    func testAwaitingApprovalSurvivesHandshakeWatchdogAndApprovalStartsSession() throws {
        let (server, port) = try makeApprovalHost()
        defer { server.stop() }
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Held Speaker", deviceID: "test-held")
        session.handshakeTimeoutNs = 300_000_000
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }

        let held = waitForStatus(session, timeout: 5) { $0.awaitingApproval }
        XCTAssertTrue(held.awaitingApproval, "\(held)")
        XCTAssertEqual(held.connection, .connected)
        XCTAssertEqual(server.pendingSpeakers.map(\.id), ["test-held"])

        // Several handshake timeouts later the held connection is still the same one.
        waitUntil(timeout: 1.5) { false }
        let still = session.status()
        XCTAssertTrue(still.awaitingApproval, "\(still)")
        XCTAssertEqual(still.connection, .connected)
        XCTAssertEqual(server.pendingSpeakers.map(\.id), ["test-held"])
        XCTAssertFalse(still.clockSynced)

        server.approve(deviceID: "test-held")
        let joined = waitForStatus(session, timeout: 5) { s in s.clockSynced && s.hostName != nil }
        XCTAssertFalse(joined.awaitingApproval, "\(joined)")
        XCTAssertEqual(joined.hostName, "Approval Host")
        XCTAssertTrue(joined.clockSynced, "\(joined)")
        XCTAssertEqual(server.speakers.map(\.id), ["test-held"])
    }

    func testDeclinedSpeakerStopsRetrying() throws {
        let (server, port) = try makeApprovalHost()
        defer { server.stop() }
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Unwanted Speaker", deviceID: "test-unwanted")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval })

        server.deny(deviceID: "test-unwanted")
        let declined = waitForStatus(session, timeout: 5) { $0.connection != .connected }
        XCTAssertEqual(declined.connection, .failed("127.0.0.1 declined this Mac"))
        XCTAssertFalse(declined.awaitingApproval)

        // No retry knocks again (retries run every 2 s).
        waitUntil(timeout: 2.5) { false }
        XCTAssertEqual(session.status().connection, .failed("127.0.0.1 declined this Mac"))
        XCTAssertTrue(server.pendingSpeakers.isEmpty)

        // The user can still try again explicitly.
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval })
    }

    func testWakeFromSleepRestartsClockSync() throws {
        let port = try Self.freeTCPPort()
        let host = HostEngine(serviceName: "SpeakerSessionTests wake \(port)", output: nil, tcpPort: port)
        try host.start()
        defer { host.stop() }
        host.setSource(ToneSource())

        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Test Speaker", deviceID: "test-speaker-wake")
        let slept = SleepCounter()
        session.sleepTotalNs = { slept.value }
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }

        let playing = waitForStatus(session, timeout: 5) { s in s.clockSynced && s.render.playing }
        XCTAssertTrue(playing.clockSynced && playing.render.playing, "\(playing)")
        XCTAssertEqual(session.clockRestartCount, 0, "no restart without a sleep or a jump")

        // A 30 s sleep, reported by the wake notification.
        slept.value += 30_000_000_000
        session.systemDidWake()
        XCTAssertTrue(waitUntil(timeout: 2) { session.clockRestartCount == 1 })
        XCTAssertFalse(session.status().clockSynced, "silent until the fresh estimator converges")
        let resynced = waitForStatus(session, timeout: 5) { s in s.clockSynced && s.render.playing }
        XCTAssertTrue(resynced.clockSynced && resynced.render.playing, "\(resynced)")
        XCTAssertEqual(resynced.connection, .connected, "the connection itself is kept")
        XCTAssertLessThan(abs(resynced.clockOffsetMs ?? .infinity), 1, "\(resynced)")

        // A later wake notification for the same sleep doesn't restart again.
        session.systemDidWake()
        waitUntil(timeout: 0.6) { false }
        XCTAssertEqual(session.clockRestartCount, 1)

        // Without a notification (e.g. CLI mode), the status tick notices the sleep counter moving.
        slept.value += 5_000_000_000
        XCTAssertTrue(waitUntil(timeout: 2) { session.clockRestartCount == 2 })
        let again = waitForStatus(session, timeout: 5) { s in s.clockSynced && s.render.playing }
        XCTAssertTrue(again.clockSynced && again.render.playing, "\(again)")

        // disconnect() lets the renderer fade out before detaching, so it takes the fade time.
        let started = Date()
        session.disconnect()
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.04)
        XCTAssertEqual(session.status().connection, .idle)
        XCTAssertTrue(waitUntil(timeout: 2) { !output.stats().playing }, "output still playing after disconnect")
    }

    func testEndToEndLoopbackPlaysInSync() throws {
        let port = try Self.freeTCPPort()
        let host = HostEngine(serviceName: "SpeakerSessionTests \(port)", output: nil, tcpPort: port)
        try host.start()
        defer { host.stop() }
        host.setSource(ToneSource())
        host.setNowPlaying(NowPlayingMsg(source: .clicks, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: "Tone", artist: nil, durationSec: nil),
        ]))

        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Test Speaker", deviceID: "test-speaker-e2e")
        var mainCallbacks = 0
        var offMainCallbacks = 0
        session.onStatus = { _ in
            if Thread.isMainThread { mainCallbacks += 1 } else { offMainCallbacks += 1 }
        }
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }

        let status = waitForStatus(session, timeout: 5) { s in
            s.connection == .connected && s.clockSynced && s.render.playing
                && abs(s.render.errorMs) < 1 && s.bufferedMs > 1000
        }
        XCTAssertEqual(status.connection, .connected, "\(status)")
        XCTAssertTrue(status.clockSynced, "\(status)")
        XCTAssertTrue(status.render.playing, "\(status)")
        XCTAssertLessThan(abs(status.render.errorMs), 1, "\(status)")
        XCTAssertGreaterThan(status.bufferedMs, 1000, "\(status)")
        XCTAssertNotNil(status.hostName)
        // Same machine, same clock: the estimated offset must be tiny.
        XCTAssertLessThan(abs(status.clockOffsetMs ?? .infinity), 1, "\(status)")
        XCTAssertEqual(status.nowPlaying?.source, .clicks)
        XCTAssertEqual(status.nowPlaying?.title, "Tone")
        XCTAssertNotNil(status.nowPlaying?.positionSec)

        // The Host receives our StatusMsg (sent every 1 s).
        XCTAssertTrue(waitUntil(timeout: 3) {
            host.speakers.contains { ($0.id == "test-speaker-e2e" || $0.name == "Test Speaker") && $0.status?.clockSynced == true }
        }, "Host never received a status: \(host.speakers)")

        XCTAssertGreaterThan(mainCallbacks, 0)
        XCTAssertEqual(offMainCallbacks, 0)

        // disconnect() is synchronous: idle and silent right after it returns.
        session.disconnect()
        XCTAssertEqual(session.status().connection, .idle)
        XCTAssertFalse(session.status().clockSynced)
        XCTAssertTrue(waitUntil(timeout: 2) { !output.stats().playing }, "output still playing after disconnect")
        XCTAssertTrue(waitUntil(timeout: 3) { host.speakers.isEmpty }, "Host still lists the speaker")
        XCTAssertTrue(output.isRunning, "SpeakerSession must not stop the caller's output")
    }

    func testRetriesUntilHostAppearsAndRecoversFromHostStop() throws {
        let port = try Self.freeTCPPort()
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Test Speaker", deviceID: "test-speaker-retry")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }

        // Nothing listens yet: never connected, output untouched.
        waitUntil(timeout: 2.5) { false }
        XCTAssertNotEqual(session.status().connection, .connected)
        XCTAssertFalse(output.stats().playing)

        let host = HostEngine(serviceName: "SpeakerSessionTests retry \(port)", output: nil, tcpPort: port)
        try host.start()
        host.setSource(ToneSource())

        // Retry every 2 s (or the 10 s handshake watchdog if the refused connection never reports .failed).
        let synced = waitForStatus(session, timeout: 16) { s in
            s.connection == .connected && s.clockSynced && s.render.playing
        }
        XCTAssertEqual(synced.connection, .connected, "\(synced)")
        XCTAssertTrue(synced.render.playing, "\(synced)")

        // Host goes away: the speaker drops to failed/connecting and goes silent, but keeps retrying.
        host.stop()
        let lost = waitForStatus(session, timeout: 8) { s in s.connection != .connected }
        XCTAssertNotEqual(lost.connection, .connected, "\(lost)")
        XCTAssertFalse(lost.clockSynced)
        XCTAssertTrue(waitUntil(timeout: 2) { !output.stats().playing }, "output still playing after host stop")

        session.disconnect()
        XCTAssertEqual(session.status().connection, .idle)
        // No retry may revive the session after disconnect().
        waitUntil(timeout: 2.5) { false }
        XCTAssertEqual(session.status().connection, .idle)
    }

    // MARK: - Helpers

    /// A bare HostServer (no HostEngine) that holds every Speaker for approval, with a real clock
    /// server so an admitted Speaker can sync. Returns the server and its TCP port.
    private func makeApprovalHost() throws -> (HostServer, UInt16) {
        let timeServer = TimeSyncServer()
        let timePort = try timeServer.start()
        addTeardownBlock { timeServer.stop() }
        let server = HostServer(ring: RingBuffer(), serviceName: "Approval Host", sessionID: "approval",
                                timePort: timePort)
        server.advertisesService = false
        server.requiresApproval = true
        try server.start(port: 0)
        XCTAssertTrue(waitUntil(timeout: 5) { server.listeningPort != nil }, "listener never became ready")
        return (server, try XCTUnwrap(server.listeningPort))
    }

    /// Polls `session.status()` (spinning the main run loop so onStatus callbacks run) until
    /// `condition` holds or the timeout expires; returns the last status seen.
    private func waitForStatus(_ session: SpeakerSession, timeout: TimeInterval,
                               until condition: (SpeakerStatus) -> Bool) -> SpeakerStatus {
        var last = session.status()
        waitUntil(timeout: timeout) {
            last = session.status()
            return condition(last)
        }
        return last
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    /// A TCP port that is currently free, near 40000 + pid % 1000 (the Host silently falls back to
    /// an ephemeral port when its port is busy, which the test could not discover).
    private static func freeTCPPort() throws -> UInt16 {
        let base = 40_000 + Int(getpid() % 1000)
        for candidate in 0..<200 {
            let port = UInt16(base + (candidate * 7) % 2000)
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bound == 0 { return port }
        }
        throw XCTSkip("no free TCP port found")
    }
}

/// Minimal Host source for the loopback tests (independent of FileSource/ClickSource): a quiet
/// 440 Hz tone in one segment starting at now + commandDelayNs, produced fileLeadNs ahead.
private final class ToneSource: HostSource {
    var kind: SourceKind { .clicks }

    private weak var engine: HostEngine?
    private var timer: DispatchSourceTimer?
    private var phase = 0.0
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
    }

    func deactivate() {
        timer?.cancel()
        timer = nil
        engine?.endOpenSegment(atHostNs: HostClock.nowNs() + AppConstants.commandDelayNs)
    }

    private func produce() {
        guard let engine, let segment = engine.openSegment else { return }
        let horizon = HostClock.nowNs() + AppConstants.fileLeadNs
        let frames = buffer.count / 2
        while segment.hostNs(atFrame: Double(engine.producedEnd)) < horizon {
            for i in 0..<frames {
                let v = Float(sin(phase)) * 0.1
                buffer[2 * i] = v
                buffer[2 * i + 1] = v
                phase = (phase + 2 * Double.pi * 440 / rate).truncatingRemainder(dividingBy: 2 * Double.pi)
            }
            _ = buffer.withUnsafeBufferPointer { engine.append(interleaved: $0.baseAddress!, frames: frames) }
        }
    }
}

/// Injected "time slept since boot" (read on the session's queue, bumped by the test).
private final class SleepCounter {
    private let lock = NSLock()
    private var ns: Int64 = 0

    var value: Int64 {
        get { lock.lock(); defer { lock.unlock() }; return ns }
        set { lock.lock(); ns = newValue; lock.unlock() }
    }
}

/// Deterministic xorshift64* generator for reproducible randomized tests.
private struct XorShift64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    /// Uniform in the closed range.
    mutating func double(in range: ClosedRange<Double>) -> Double {
        let unit = Double(next() >> 11) / Double(1 << 53)
        return range.lowerBound + (range.upperBound - range.lowerBound) * unit
    }
}
