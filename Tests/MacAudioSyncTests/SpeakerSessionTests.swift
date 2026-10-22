import XCTest
import Network
@testable import MacAudioSyncKit

final class SpeakerSessionTests: XCTestCase {

    // MARK: - Without a network (only SpeakerSession's own code)

    func testInitialStatusIsIdle() {
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)),
                                     deviceName: "Test Speaker")
        XCTAssertEqual(session.status(), SpeakerStatus())
    }

    func testDisconnectBeforeConnectLeavesOutputAlone() {
        // OutputEngine is never touched unless a ring was attached, so this is safe on any backend.
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)),
                                     deviceName: "Test Speaker")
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

    func testPairingCodeIsShownOnlyWhileHeldAndHostKeyPassesThrough() {
        let key = IdentityKey.generate().fingerprint
        func status(awaiting: Bool) -> SpeakerStatus {
            SpeakerSession.makeStatus(connection: .connected, hostName: nil, converged: false, estimate: nil,
                                      render: RenderStats(), writtenEnd: nil, segments: [], nowPlaying: nil,
                                      nowLocalNs: 0, awaitingApproval: awaiting, pairingCode: "123 456",
                                      hostFingerprint: key)
        }
        XCTAssertEqual(status(awaiting: true).pairingCode, "123 456")
        XCTAssertNil(status(awaiting: false).pairingCode, "a code without a held connection means nothing")
        XCTAssertEqual(status(awaiting: true).hostFingerprint, key)
        XCTAssertEqual(status(awaiting: false).hostFingerprint, key)
        XCTAssertNil(SpeakerStatus().pairingCode)
        XCTAssertNil(SpeakerStatus().hostFingerprint)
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
        // Anyone on the LAN can advertise a service name: it reaches the give-up reasons cleaned.
        let spoofed = NWEndpoint.service(name: "Studio\u{2028}code 123 456\u{202E}", type: bonjourServiceType,
                                         domain: "local.", interface: nil)
        XCTAssertEqual(SpeakerSession.hostLabel(for: spoofed), "Studio code 123 456")
        XCTAssertEqual(SpeakerSession.declinedReason(host: SpeakerSession.hostLabel(for: spoofed)),
                       "Studio code 123 456 declined this Mac")
    }

    func testGiveUpReasonsAreNotDeclines() {
        let interrupted = SpeakerSession.pairingInterruptedReason(host: "Studio")
        XCTAssertEqual(interrupted, "Pairing with Studio was interrupted too often. Click Connect to try again.")
        let late = SpeakerSession.notAcceptedInTimeReason(host: "Studio", timeout: 600)
        XCTAssertEqual(late, "Studio didn't accept this Mac within 10 minutes. Click Connect to try again.")
        XCTAssertEqual(SpeakerSession.notAcceptedInTimeReason(host: "H", timeout: 60),
                       "H didn't accept this Mac within 1 minute. Click Connect to try again.")
        XCTAssertEqual(SpeakerSession.notAcceptedInTimeReason(host: "H", timeout: 90),
                       "H didn't accept this Mac within 90 seconds. Click Connect to try again.")
        XCTAssertEqual(SpeakerSession.notAcceptedInTimeReason(host: "H", timeout: 1),
                       "H didn't accept this Mac within 1 second. Click Connect to try again.")
        // Stopping, but not the Host's user saying no.
        XCTAssertFalse(AppModel.isDeclined(interrupted))
        XCTAssertFalse(AppModel.isDeclined(late))

        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Defaults")
        XCTAssertEqual(session.pairingAttemptsPerConnect, 3)
        XCTAssertEqual(session.approvalTimeout, 600)
        XCTAssertFalse(session.status().stoppedRetrying)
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

        let session = SpeakerSession(output: output, deviceName: "Held Speaker")
        let key = session.identity.fingerprint
        session.handshakeTimeoutNs = 300_000_000
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }

        let held = waitForStatus(session, timeout: 5) { $0.awaitingApproval && $0.hostFingerprint != nil }
        XCTAssertTrue(held.awaitingApproval, "\(held)")
        XCTAssertEqual(held.connection, .connected)
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key])
        // The code the Host's user compares, and the Host key the handshake proved.
        XCTAssertNotNil(held.pairingCode)
        XCTAssertEqual(held.pairingCode, server.pendingSpeakers.first?.code)
        XCTAssertEqual(held.hostFingerprint, server.identityFingerprint)

        // Several handshake timeouts later the held connection is still the same one.
        waitUntil(timeout: 1.5) { false }
        let still = session.status()
        XCTAssertTrue(still.awaitingApproval, "\(still)")
        XCTAssertEqual(still.connection, .connected)
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key])
        XCTAssertFalse(still.clockSynced)
        XCTAssertEqual(still.pairingCode, held.pairingCode, "one code per connection")

        server.approve(fingerprint: key)
        let joined = waitForStatus(session, timeout: 5) { s in s.clockSynced && s.hostName != nil }
        XCTAssertFalse(joined.awaitingApproval, "\(joined)")
        XCTAssertNil(joined.pairingCode, "\(joined)")
        XCTAssertEqual(joined.hostFingerprint, server.identityFingerprint)
        XCTAssertEqual(joined.hostName, "Approval Host")
        XCTAssertTrue(joined.clockSynced, "\(joined)")
        XCTAssertEqual(server.speakers.map(\.id), [key])
    }

    func testDeclinedSpeakerStopsRetrying() throws {
        let (server, port) = try makeApprovalHost()
        defer { server.stop() }
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Unwanted Speaker")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        defer { session.disconnect() }
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval })

        // deny() sends a sealed bye("not accepted"): authenticated, so it counts as a decline.
        server.deny(fingerprint: session.identity.fingerprint)
        let declined = waitForStatus(session, timeout: 5) { $0.connection != .connected }
        XCTAssertEqual(declined.connection, .failed("127.0.0.1 declined this Mac"))
        XCTAssertTrue(AppModel.isDeclined("127.0.0.1 declined this Mac"))
        XCTAssertTrue(declined.stoppedRetrying)
        XCTAssertFalse(declined.awaitingApproval)
        XCTAssertNil(declined.pairingCode)

        // No retry knocks again (retries run every 2 s).
        waitUntil(timeout: 2.5) { false }
        XCTAssertEqual(session.status().connection, .failed("127.0.0.1 declined this Mac"))
        XCTAssertTrue(server.pendingSpeakers.isEmpty)

        // The user can still try again explicitly.
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval })
        XCTAssertFalse(session.status().stoppedRetrying)
    }

    func testPairingIsAnsweredAtMostThreeTimesPerConnect() throws {
        // Something in the middle that never lets an exchange finish, hoping for a lucky code.
        let host = try PairingHost { _, link in link.close() }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!)

        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Interrupted")
        session.retryDelay = 0.1
        session.connect(to: endpoint)
        defer { session.disconnect() }

        let reason = SpeakerSession.pairingInterruptedReason(host: "127.0.0.1")
        let stopped = waitForStatus(session, timeout: 10) { $0.stoppedRetrying }
        XCTAssertEqual(stopped.connection, .failed(reason), "\(stopped)")
        XCTAssertNil(stopped.pairingCode)
        // Retries don't reset the count: three nonces, then a fourth commitment that got none.
        XCTAssertEqual(host.nonces, 3)
        XCTAssertEqual(host.hellos, 4)

        // Stopped for good, without anything more on the wire.
        waitUntil(timeout: 1) { false }
        XCTAssertEqual(host.hellos, 4)
        XCTAssertEqual(host.nonces, 3)
        XCTAssertEqual(session.status().connection, .failed(reason))

        // The user clicking Connect again: three more.
        session.connect(to: endpoint)
        XCTAssertTrue(waitUntil(timeout: 10) { host.hellos == 8 && session.status().stoppedRetrying })
        XCTAssertEqual(host.nonces, 6)
    }

    func testApprovalWaitIsBoundedAcrossReconnects() throws {
        // Holds every connection for 0.4 s and then drops it, so each reconnect brings a new
        // `pending` (and a new code) — none of which may restart the wait.
        let host = try PairingHost { _, link in
            link.revealAndHold()
            link.close(after: 0.4)
        }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!)

        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Held")
        session.retryDelay = 0.1
        session.pairingAttemptsPerConnect = 100
        session.approvalTimeout = 1
        session.connect(to: endpoint)
        defer { session.disconnect() }
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().pairingCode != nil })

        // A wait that restarted on every `pending` would never reach 1 s.
        let stopped = waitForStatus(session, timeout: 6) { $0.stoppedRetrying }
        XCTAssertEqual(stopped.connection,
                       .failed("127.0.0.1 didn't accept this Mac within 1 second. Click Connect to try again."),
                       "\(stopped)")
        XCTAssertGreaterThanOrEqual(host.nonces, 2, "it did reconnect while waiting")
        XCTAssertFalse(stopped.awaitingApproval)
        XCTAssertNil(stopped.pairingCode)
        let seen = host.hellos
        waitUntil(timeout: 0.5) { false }
        XCTAssertEqual(host.hellos, seen, "no retry after giving up")
    }

    func testWelcomeRestartsTheApprovalClock() throws {
        // First connection: held 1.6 s, then admitted, then lost. Second: held until it gives up.
        let host = try PairingHost { index, link in
            link.revealAndHold()
            guard index == 0 else { return }
            link.send(.welcome(WelcomeMsg(hostName: "Fake Host", sessionID: "s", timePort: 1)), after: 1.6)
            link.close(after: 1.8)
        }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!)
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Admitted Once")
        session.retryDelay = 0.1
        session.approvalTimeout = 2
        session.connect(to: endpoint)
        defer { session.disconnect() }

        XCTAssertTrue(waitUntil(timeout: 8) { host.nonces == 2 && session.status().awaitingApproval },
                      "\(session.status())")
        // Without the restart, the first wait's 2 s would have run out a moment after this second
        // `pending` (about 2 s after the first).
        waitUntil(timeout: 0.6) { false }
        XCTAssertTrue(session.status().awaitingApproval, "\(session.status())")
        XCTAssertFalse(session.status().stoppedRetrying)
        // Its own 2 s run out in the end.
        let stopped = waitForStatus(session, timeout: 5) { $0.stoppedRetrying }
        XCTAssertEqual(stopped.connection, .failed(SpeakerSession.notAcceptedInTimeReason(host: "127.0.0.1", timeout: 2)))
    }

    func testWelcomesDoNotResetThePairingCount() throws {
        // A relay that answers every exchange with a fake welcome and then drops the connection:
        // were the count reset with the approval clock, each reconnect would bring a fresh code.
        let host = try PairingHost { _, link in
            link.revealAndHold()
            link.send(.welcome(WelcomeMsg(hostName: "Fake Host", sessionID: "s", timePort: 1)), after: 0.2)
            link.close(after: 0.3)
        }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Welcomed Often")
        session.retryDelay = 0.1
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!))
        defer { session.disconnect() }

        let stopped = waitForStatus(session, timeout: 10) { $0.stoppedRetrying }
        XCTAssertEqual(stopped.connection, .failed(SpeakerSession.pairingInterruptedReason(host: "127.0.0.1")),
                       "\(stopped)")
        XCTAssertEqual(host.nonces, 3)
        XCTAssertEqual(host.hellos, 4)
    }

    func testFailureReasonsFromTheNetworkAreCleanedAndCut() throws {
        // A Host (anyone can advertise one) whose message the codec rejects: the decoder's own text
        // would quote the value, bidi override and all, at any length.
        let source = "Studio\u{202E}" + String(repeating: "x", count: 100_000)
        let body = Data([5]) + Data(#"{"source":"\#(source)","isPlaying":false,"tracks":[]}"#.utf8)
        let host = try PairingHost { _, link in link.send(body: body) }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Fooled")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!))
        defer { session.disconnect() }
        let lost = waitForStatus(session, timeout: 5) { status in
            if case .failed = status.connection { return true }
            return false
        }
        XCTAssertEqual(lost.connection, .failed(#"protocol error: malformed("json: invalid value at source")"#), "\(lost)")

        // A sealed bye as long as the codec allows: the whole reason is cut, not just the Host's part.
        let long = try PairingHost { _, link in link.send(.bye(String(repeating: "\u{202E}y ", count: 400))) }
        defer { long.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { long.port != nil })
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(long.port))!))
        let told = waitForStatus(session, timeout: 5) { status in
            if case .failed(let reason) = status.connection { return reason.hasPrefix("Host ended") }
            return false
        }
        guard case .failed(let reason) = told.connection else { return XCTFail("\(told)") }
        XCTAssertLessThanOrEqual(reason.count, SpeakerSession.maxReasonCharacters)
        XCTAssertTrue(reason.hasPrefix("Host ended the session: y y "), reason)
        XCTAssertFalse(reason.unicodeScalars.contains { $0.properties.generalCategory == .format }, reason)
    }

    func testHostByeTextIsCleanedBeforeItIsShown() throws {
        let host = try PairingHost { _, link in link.send(.bye("going\u{202E} away\n\u{200B}now")) }
        defer { host.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { host.port != nil })
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Told Off")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(host.port))!))
        defer { session.disconnect() }
        let lost = waitForStatus(session, timeout: 5) { status in
            if case .failed = status.connection { return true }
            return false
        }
        XCTAssertEqual(lost.connection, .failed("Host ended the session: going away now"), "\(lost)")
        XCTAssertFalse(lost.stoppedRetrying, "a Host that ends the session may be restarting")
    }

    func testSpeakerStopsWaitingAndTheHostDropsItsRow() throws {
        let (server, port) = try makeApprovalHost()
        defer { server.stop() }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let session = SpeakerSession(output: OutputEngine(backend: .virtual(wavURL: nil)), deviceName: "Ignored")
        session.approvalTimeout = 1
        session.connect(to: endpoint)
        defer { session.disconnect() }
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval && server.pendingSpeakers.count == 1 })

        let stopped = waitForStatus(session, timeout: 5) { $0.stoppedRetrying }
        let reason = "127.0.0.1 didn't accept this Mac within 1 second. Click Connect to try again."
        XCTAssertEqual(stopped.connection, .failed(reason), "\(stopped)")
        XCTAssertFalse(AppModel.isDeclined(reason))
        // It said bye, so the row goes at once; no retry brings it back (retries run every 2 s).
        XCTAssertTrue(waitUntil(timeout: 3) { server.pendingSpeakers.isEmpty })
        waitUntil(timeout: 2.5) { false }
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        XCTAssertEqual(session.status().connection, .failed(reason))

        // Connect again: a fresh wait.
        session.connect(to: endpoint)
        XCTAssertTrue(waitUntil(timeout: 5) { session.status().awaitingApproval && server.pendingSpeakers.count == 1 })
        XCTAssertFalse(session.status().stoppedRetrying)
    }

    func testPlaintextRefusalIsRetriedNotTakenForADecline() throws {
        // Anyone on the LAN can answer before the handshake with a plaintext "not accepted".
        let forger = try RefusingListener(bye: SecureChannel.plaintextBye(HostServer.notAcceptedReason))
        defer { forger.cancel() }
        XCTAssertTrue(waitUntil(timeout: 5) { forger.port != nil })
        let output = OutputEngine(backend: .virtual(wavURL: nil))
        try output.start()
        defer { output.stop() }

        let session = SpeakerSession(output: output, deviceName: "Refused Speaker")
        session.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(forger.port))!))
        defer { session.disconnect() }

        let refused = waitForStatus(session, timeout: 5) { $0.connection == .failed("refused by host") }
        XCTAssertEqual(refused.connection, .failed("refused by host"), "\(refused)")
        XCTAssertFalse(refused.stoppedRetrying)
        XCTAssertFalse(refused.awaitingApproval)
        XCTAssertNil(refused.pairingCode)
        XCTAssertNil(refused.hostFingerprint, "no handshake, no Host key")
        XCTAssertFalse(AppModel.isDeclined("refused by host"))

        // Retried like any lost connection (every 2 s), not given up on.
        XCTAssertTrue(waitUntil(timeout: 6) { forger.connections >= 3 }, "\(forger.connections) connection(s)")
        XCTAssertNotEqual(session.status().connection, .failed("127.0.0.1 declined this Mac"))

        // disconnect() still stops the retries.
        session.disconnect()
        let seen = forger.connections
        waitUntil(timeout: 2.5) { false }
        XCTAssertEqual(forger.connections, seen)
        XCTAssertEqual(session.status().connection, .idle)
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

        let session = SpeakerSession(output: output, deviceName: "Test Speaker")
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

        let session = SpeakerSession(output: output, deviceName: "Test Speaker")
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
            host.speakers.contains {
                $0.fingerprint == session.identity.fingerprint && $0.name == "Test Speaker" && $0.status?.clockSynced == true
            }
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

        let session = SpeakerSession(output: output, deviceName: "Test Speaker")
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
                                timePort: timePort, identity: .generate())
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

/// Answers every TCP connection with `bye` (raw bytes) and counts the connections.
private final class RefusingListener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.refusing-listener")
    private var accepted: [NWConnection] = []

    init(bye: Data) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.accepted.append(connection)
            connection.start(queue: self.queue)
            connection.send(content: bye, completion: .contentProcessed { _ in })
        }
        listener.start(queue: queue)
    }

    var port: UInt16? { queue.sync { listener.port.map(\.rawValue).flatMap { $0 == 0 ? nil : $0 } } }
    var connections: Int { queue.sync { accepted.count } }

    func cancel() {
        queue.sync {
            accepted.forEach { $0.cancel() }
            listener.cancel()
        }
    }
}

/// A Host (or a relay posing as one) that starts the pairing exchange on every connection and
/// lets `afterNonce` script what follows the Speaker's nonce: (index of that nonce, 0-based; the
/// connection). It echoes pings and counts hellos and nonces.
private final class PairingHost {
    final class Link {
        fileprivate let channel: SecureChannel
        fileprivate let connection: NWConnection
        fileprivate let queue: DispatchQueue
        /// What this connection's `pairCommit` committed to.
        fileprivate let hostNonce = PairingCode.makeNonce()

        fileprivate init(channel: SecureChannel, connection: NWConnection, queue: DispatchQueue) {
            self.channel = channel
            self.connection = connection
            self.queue = queue
        }

        /// Sealed on the host's queue; without a delay, in the order of the calls.
        func send(_ message: WireMessage, after delay: TimeInterval = 0) {
            send(body: WireCodec.encodeBody(message), after: delay)
        }

        /// A hand-built body (type byte + payload), sealed like any message: lets a test send what
        /// WireMessage can't express.
        func send(body: Data, after delay: TimeInterval = 0) {
            let work = { [self] in
                guard let record = try? channel.seal(body: body) else { return }
                connection.send(content: record, completion: .contentProcessed { _ in })
            }
            if delay > 0 {
                queue.asyncAfter(deadline: .now() + delay, execute: work)
            } else {
                queue.async(execute: work)
            }
        }

        /// Opens the commitment and holds the Speaker for approval, as a real Host would: the
        /// Speaker then shows a code and waits.
        func revealAndHold() {
            send(.pairReveal(hostNonce))
            send(.pending("Waiting"))
        }

        func close(after delay: TimeInterval = 0) {
            queue.asyncAfter(deadline: .now() + delay) { [connection] in connection.cancel() }
        }
    }

    private let identity = IdentityKey.generate()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.pairing-host")
    private let afterNonce: (Int, Link) -> Void
    private var links: [Link] = []
    private var helloCount = 0
    private var nonceCount = 0

    init(afterNonce: @escaping (Int, Link) -> Void) throws {
        self.afterNonce = afterNonce
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let link = Link(channel: SecureChannel(role: .responder, identity: self.identity), connection: connection,
                            queue: self.queue)
            self.links.append(link)
            connection.start(queue: self.queue)
            self.receive(on: link)
        }
        listener.start(queue: queue)
    }

    var port: UInt16? { queue.sync { listener.port.map(\.rawValue).flatMap { $0 == 0 ? nil : $0 } } }
    var hellos: Int { queue.sync { helloCount } }
    var nonces: Int { queue.sync { nonceCount } }

    func cancel() {
        queue.sync {
            links.forEach { $0.connection.cancel() }
            listener.cancel()
        }
    }

    private func receive(on link: Link) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard let events = try? link.channel.receive(data) else {
                    link.connection.cancel()
                    return
                }
                for event in events {
                    switch event {
                    case .send(let bytes):
                        link.connection.send(content: bytes, completion: .contentProcessed { _ in })
                    case .message(.hello):
                        self.helloCount += 1
                        guard let handshakeHash = link.channel.handshakeHash else { return }
                        link.send(.pairCommit(PairingCode.commitment(handshakeHash: handshakeHash,
                                                                     hostNonce: link.hostNonce)))
                    case .message(.pairNonce):
                        self.nonceCount += 1
                        self.afterNonce(self.nonceCount - 1, link)
                    case .message(.ping(let ns)):
                        link.send(.ping(ns))
                    case .message, .established, .plaintextBye, .legacyHello:
                        break
                    }
                }
            }
            if !isComplete && error == nil {
                self.receive(on: link)
            }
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
