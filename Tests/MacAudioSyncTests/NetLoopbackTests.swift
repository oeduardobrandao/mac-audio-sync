import XCTest
import Network
@testable import MacAudioSyncKit

/// Real TCP sockets on 127.0.0.1 (ephemeral ports) between a HostServer and SpeakerClients.
final class NetLoopbackTests: XCTestCase {
    private static let sampleRate = 48_000
    private static let firstFrame: Int64 = 12_345

    private var servers: [HostServer] = []
    private var clients: [SpeakerClient] = []

    override func tearDown() {
        clients.forEach { $0.disconnect() }
        servers.forEach { $0.stop() }
        clients = []
        servers = []
        super.tearDown()
    }

    // MARK: Streaming

    func testJoinGetsStateBacklogAndContiguousLiveAudio() throws {
        let ring = RingBuffer()
        let timeline = TimelineMsg(segments: [
            SegmentInfo(id: 7, startFrame: Self.firstFrame, endFrame: nil, anchorHostNs: 1_000_000_000,
                        anchorFrame: Double(Self.firstFrame), framesPerSecond: Double(Self.sampleRate)),
        ])
        let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: Self.firstFrame, trackOffsetSec: 0, title: "Track", artist: "Artist",
                      durationSec: 180),
        ])

        // 1 s of audio exists before anybody joins.
        let writer = FrameWriter(ring: ring, start: Self.firstFrame, seed: 0x5EED_1001)
        writer.append(frames: Self.sampleRate)

        let server = try makeServer(ring: ring)
        server.updateTimeline(timeline)
        server.updateNowPlaying(nowPlaying)
        var speakerUpdates: [[ConnectedSpeaker]] = []
        server.onSpeakersChanged = { speakerUpdates.append($0) }   // main queue
        let port = try waitForPort(server)

        let (client, recorder) = makeClient(deviceID: "speaker-A")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { recorder.read { $0.audioFrames > 0 } }, "no audio received")

        // Keep producing for 1 s while the Speaker is attached.
        writer.appendLive(seconds: 1, sampleRate: Self.sampleRate)
        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        XCTAssertTrue(waitUntil { recorder.read { $0.nextFrame == finalEnd } },
                      "speaker stopped at \(String(describing: recorder.read { $0.nextFrame })) of \(finalEnd)")

        recorder.read { r in
            XCTAssertEqual(r.states, [.connecting, .connected])
            XCTAssertEqual(Array(r.kinds.prefix(4)), [2, 3, 5, 4], "welcome, timeline, nowPlaying, then audio")
            XCTAssertEqual(r.welcome, WelcomeMsg(hostName: "Loopback Host", sessionID: "session-1", timePort: 4242))
            XCTAssertEqual(r.timelines.first, timeline)
            XCTAssertEqual(r.nowPlaying.first, nowPlaying)
            XCTAssertEqual(r.firstAudioFrame, Self.firstFrame, "backlog must start at the ring's first frame")
            XCTAssertEqual(r.gaps, [], "audio must be contiguous: no gap or duplicate")
            XCTAssertEqual(r.sampleMismatches, 0)
            XCTAssertEqual(Int64(r.audioFrames), finalEnd - Self.firstFrame)
        }
        XCTAssertEqual(client.remoteHost, .ipv4(.loopback))

        // Speaker list on the Host.
        let speaker = try XCTUnwrap(server.speakers.first)
        XCTAssertEqual(server.speakers.count, 1)
        XCTAssertEqual(speaker.id, "speaker-A")
        XCTAssertEqual(speaker.name, "Speaker speaker-A")
        XCTAssertEqual(speaker.address, "127.0.0.1")
        XCTAssertNil(speaker.status)

        // status → shows up on the Host.
        let status = StatusMsg(clockSynced: true, clockRttMs: 0.8, clockJitterMs: 0.05, syncErrorMs: 0.12,
                               playing: true, bufferedMs: 2900, underruns: 0, channelMode: .right, volume: 0.5,
                               trimMs: 1.5, outputDevice: "Test Output", outputLatencyMs: 12)
        client.send(.status(status))
        XCTAssertTrue(waitUntil { server.speakers.first?.status == status })
        XCTAssertNotNil(server.speakers.first?.lastStatusAt)

        // ping is echoed verbatim.
        client.send(.ping(424_242))
        XCTAssertTrue(waitUntil { recorder.read { $0.pings.contains(424_242) } })

        // Later updates reach joined Speakers.
        let timeline2 = TimelineMsg(segments: [])
        server.updateTimeline(timeline2)
        XCTAssertTrue(waitUntil { recorder.read { $0.timelines.last == timeline2 } })

        // Disconnect is reported to the Host.
        client.disconnect()
        XCTAssertTrue(waitUntil { server.speakers.isEmpty }, "Host still lists the Speaker")
        XCTAssertTrue(waitUntil { speakerUpdates.last == [] })
        XCTAssertTrue(speakerUpdates.contains { $0.count == 1 && $0[0].status == status })
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected, .idle])
    }

    func testJoinBeforeAnyAudioStreamsFromTheFirstFrame() throws {
        let ring = RingBuffer()
        let server = try makeServer(ring: ring)
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "speaker-B")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })

        let writer = FrameWriter(ring: ring, start: 900, seed: 0xB0B)
        writer.appendLive(seconds: 0.5, sampleRate: Self.sampleRate)
        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        XCTAssertTrue(waitUntil { recorder.read { $0.nextFrame == finalEnd } })
        recorder.read { r in
            XCTAssertEqual(r.kinds.first, 2)
            XCTAssertTrue(r.timelines.isEmpty && r.nowPlaying.isEmpty, "nothing published yet, nothing sent")
            XCTAssertEqual(r.firstAudioFrame, 900)
            XCTAssertEqual(r.gaps, [])
            XCTAssertEqual(r.sampleMismatches, 0)
        }
    }

    func testTwoSpeakersGetTheSameStream() throws {
        let ring = RingBuffer()
        let writer = FrameWriter(ring: ring, start: 0, seed: 0x2222)
        writer.append(frames: Self.sampleRate / 2)
        let server = try makeServer(ring: ring)
        let port = try waitForPort(server)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)

        let (first, firstRecorder) = makeClient(deviceID: "one")
        first.connect(to: endpoint)
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })
        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)

        let (second, secondRecorder) = makeClient(deviceID: "two")
        second.connect(to: endpoint)
        XCTAssertTrue(waitUntil { server.speakers.count == 2 })
        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)

        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        for recorder in [firstRecorder, secondRecorder] {
            XCTAssertTrue(waitUntil { recorder.read { $0.nextFrame == finalEnd } })
            recorder.read { r in
                XCTAssertEqual(r.firstAudioFrame, 0)
                XCTAssertEqual(r.gaps, [])
                XCTAssertEqual(r.sampleMismatches, 0)
            }
        }
        XCTAssertEqual(server.speakers.map(\.id), ["one", "two"])
    }

    // MARK: Rejections and failures

    func testProtocolMismatchIsRejectedWithBye() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "old", proto: wireProtocolVersion + 41)
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertTrue(r.byes.first?.hasPrefix("protocol mismatch") ?? false, "\(r.byes)")
            XCTAssertNil(r.welcome)
        }
        XCTAssertTrue(server.speakers.isEmpty)
    }

    func testMissingHelloTimesOut() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.helloTimeout = 0.3 }
        let port = try waitForPort(server)
        let raw = RawPeer(port: port)
        defer { raw.cancel() }
        XCTAssertTrue(waitUntil { raw.isClosed }, "server must close a silent connection")
        var framer = WireFramer()
        XCTAssertEqual(try framer.push(raw.received), [.bye("no hello received")])
    }

    func testGarbageClosesOnlyThatConnection() throws {
        let ring = RingBuffer()
        let writer = FrameWriter(ring: ring, start: 0, seed: 0x6A6)
        writer.append(frames: 4800)
        let server = try makeServer(ring: ring)
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "good")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })

        let raw = RawPeer(port: port)
        defer { raw.cancel() }
        raw.send(Data([0x7F, 0xFF, 0xFF, 0xFF, 1]))   // absurd length prefix
        XCTAssertTrue(waitUntil { raw.isClosed })
        var framer = WireFramer()
        let reply = try framer.push(raw.received)
        guard case .bye(let reason)? = reply.first else { return XCTFail("expected bye, got \(reply)") }
        XCTAssertTrue(reason.hasPrefix("protocol error"), reason)

        // The well-behaved Speaker is unaffected.
        writer.appendLive(seconds: 0.2, sampleRate: Self.sampleRate)
        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        XCTAssertTrue(waitUntil { recorder.read { $0.nextFrame == finalEnd } })
        XCTAssertEqual(recorder.read { $0.gaps }, [])
        XCTAssertEqual(server.speakers.map(\.id), ["good"])
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected])
    }

    func testServerStopSendsByeToSpeakers() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "stop")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })

        server.stop()
        XCTAssertNil(server.listeningPort)
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.byes, ["host stopped"])
            XCTAssertEqual(r.states.last, .failed("closed by host: host stopped"))
        }
    }

    func testDisconnectFromByeCallbackEndsWithIdle() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "bye-callback")
        client.onMessage = { [weak client] message in
            recorder.record(message: message)
            if case .bye = message { client?.disconnect() }   // inline, on the client's queue
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })
        server.stop()
        XCTAssertTrue(waitUntil { recorder.read { $0.states.last == .idle } })
        client.disconnect()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected, .idle],
                       "no .failed after the callback disconnected, and .idle only once")
    }

    func testConnectionRefusedFails() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        server.stop()

        let (client, recorder) = makeClient(deviceID: "refused")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.states.first, .connecting)
            XCTAssertEqual(r.failure, String(cString: strerror(ECONNREFUSED)))
        }
        // A later disconnect reports .idle exactly once.
        client.disconnect()
        client.disconnect()
        XCTAssertTrue(waitUntil { recorder.read { $0.states.last == .idle } })
        XCTAssertEqual(recorder.read { $0.states.filter { $0 == .idle }.count }, 1)
    }

    func testClientPingsPeriodicallyAndHostEchoes() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "pinger")
        client.pingInterval = 0.05
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { recorder.read { $0.pings.count >= 3 } })
        let pings = recorder.read { $0.pings }
        XCTAssertEqual(pings, pings.sorted(), "ping payloads are monotonic HostClock timestamps")
        XCTAssertEqual(Set(pings).count, pings.count)
    }

    func testSilentHostTimesOut() throws {
        let silent = try SilentListener()
        defer { silent.cancel() }
        XCTAssertTrue(waitUntil { silent.port != nil })
        let (client, recorder) = makeClient(deviceID: "watchdog")
        client.inactivityTimeout = 0.3
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(silent.port))!))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected, .failed("timeout")])
        XCTAssertTrue(waitUntil { silent.receivedBytes > 0 }, "hello must have been sent")
    }

    func testBusyPortFallsBackToAnEphemeralPort() throws {
        let first = try makeServer(ring: RingBuffer())
        let busyPort = try waitForPort(first)

        let second = HostServer(ring: RingBuffer(), serviceName: "Second", sessionID: "s2", timePort: 1)
        second.advertisesService = false
        servers.append(second)
        try second.start(port: busyPort)
        let fallbackPort = try waitForPort(second)
        XCTAssertNotEqual(fallbackPort, busyPort)

        // And it actually serves on the fallback port.
        let (client, _) = makeClient(deviceID: "fallback")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fallbackPort)!))
        XCTAssertTrue(waitUntil { second.speakers.count == 1 })
        XCTAssertTrue(first.speakers.isEmpty)
    }

    func testBrieflyBusyFixedPortIsRetriedNotAbandoned() throws {
        let first = try makeServer(ring: RingBuffer())
        let port = try waitForPort(first)

        let second = HostServer(ring: RingBuffer(), serviceName: "Second", sessionID: "s2", timePort: 1)
        second.advertisesService = false
        servers.append(second)
        try second.start(port: port)
        // The port frees up while `second` is still retrying it (5 × 200 ms).
        _ = waitUntil(timeout: 0.25) { false }
        first.stop()
        XCTAssertEqual(try waitForPort(second), port, "must keep the fixed port, not fall back to an ephemeral one")
    }

    func testRestartKeepsTheFixedPort() throws {
        var previous = try makeServer(ring: RingBuffer())
        let port = try waitForPort(previous)
        // Stop + immediate re-bind races the old socket's asynchronous close.
        for round in 0..<3 {
            let next = HostServer(ring: RingBuffer(), serviceName: "Next", sessionID: "s\(round)", timePort: 1)
            next.advertisesService = false
            servers.append(next)
            previous.stop()
            try next.start(port: port)
            XCTAssertEqual(try waitForPort(next), port, "round \(round)")
            previous = next
        }
        // start() on a running server restarts it in place.
        try previous.start(port: port)
        XCTAssertTrue(waitUntil { previous.listeningPort == port })
    }

    // MARK: Limits

    func testConnectionsBeyondTheCapAreRejected() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.maxPeers = 2 }
        let port = try waitForPort(server)
        for id in ["one", "two"] {
            let (client, _) = makeClient(deviceID: id)
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.speakers.contains { $0.id == id } })
        }
        let (third, recorder) = makeClient(deviceID: "three")
        third.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.byes, ["too many speakers"])
            XCTAssertNil(r.welcome)
        }
        XCTAssertEqual(server.speakers.map(\.id), ["one", "two"])
    }

    func testOversizedHelloFieldsAreRejected() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)

        let atLimit = RawPeer(port: port)
        defer { atLimit.cancel() }
        let name = String(repeating: "n", count: WireLimits.maxStringBytes)
        atLimit.send(WireCodec.encode(.hello(HelloMsg(deviceName: name, deviceID: "fits", appVersion: "1"))))
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == ["fits"] }, "a hello at the limit must be accepted")
        XCTAssertEqual(server.speakers.first?.name, name)

        let tooLong = RawPeer(port: port)
        defer { tooLong.cancel() }
        tooLong.send(WireCodec.encode(.hello(HelloMsg(deviceName: name + "n", deviceID: "huge", appVersion: "1"))))
        XCTAssertTrue(waitUntil { tooLong.isClosed })
        var framer = WireFramer()
        // Rejected by the codec itself (WireCodec.decode bounds hello strings).
        XCTAssertEqual(try framer.push(tooLong.received), [.bye("protocol error: \(WireError.malformed("hello too long"))")])
        XCTAssertEqual(server.speakers.map(\.id), ["fits"])
    }

    // MARK: Approval

    func testApprovalHoldsSpeakerUntilApproved() throws {
        let ring = RingBuffer()
        let writer = FrameWriter(ring: ring, start: 0, seed: 0xA110)
        writer.append(frames: Self.sampleRate / 2)
        let timeline = TimelineMsg(segments: [
            SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 1_000_000_000, anchorFrame: 0,
                        framesPerSecond: Double(Self.sampleRate)),
        ])
        let nowPlaying = NowPlayingMsg(source: .files, isPlaying: true, tracks: [])
        let server = try makeServer(ring: ring) { $0.requiresApproval = true }
        server.updateTimeline(timeline)
        server.updateNowPlaying(nowPlaying)
        var pendingUpdates: [[PendingSpeaker]] = []
        server.onPendingChanged = { pendingUpdates.append($0) }   // main queue
        var speakerUpdates: [[ConnectedSpeaker]] = []
        server.onSpeakersChanged = { speakerUpdates.append($0) }
        let port = try waitForPort(server)

        let (client, recorder) = makeClient(deviceID: "held")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertEqual(server.pendingSpeakers, [PendingSpeaker(id: "held", name: "Speaker held", address: "127.0.0.1")])
        XCTAssertTrue(waitUntil { pendingUpdates.last?.map(\.id) == ["held"] })
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })

        // Held: nothing but `pending`, even while audio and timeline updates keep flowing.
        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)
        server.updateTimeline(timeline)
        _ = waitUntil(timeout: 0.2) { false }
        recorder.read { r in
            XCTAssertEqual(r.pendings, ["Waiting for Loopback Host to accept this Mac"])
            XCTAssertEqual(r.kinds.filter { $0 != 8 }, [9])
            XCTAssertNil(r.welcome)
            XCTAssertEqual(r.audioFrames, 0)
            XCTAssertEqual(r.states, [.connecting, .connected])
        }
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertTrue(speakerUpdates.isEmpty, "a held Speaker is not listed")
        XCTAssertFalse(server.approvedDeviceIDs.contains("held"))

        // Approve → the normal join: welcome, timeline, nowPlaying, backlog, then live audio.
        server.approve(deviceID: "held")
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == ["held"] })
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        XCTAssertTrue(waitUntil { pendingUpdates.last == [] })
        XCTAssertTrue(server.approvedDeviceIDs.contains("held"))
        writer.appendLive(seconds: 0.2, sampleRate: Self.sampleRate)
        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        XCTAssertTrue(waitUntil { recorder.read { $0.nextFrame == finalEnd } })
        recorder.read { r in
            XCTAssertEqual(Array(r.kinds.filter { $0 != 8 }.prefix(5)), [9, 2, 3, 5, 4])
            XCTAssertEqual(r.welcome?.hostName, "Loopback Host")
            XCTAssertEqual(r.firstAudioFrame, 0, "backlog from the ring's first frame")
            XCTAssertEqual(r.gaps, [])
            XCTAssertEqual(r.sampleMismatches, 0)
            XCTAssertEqual(r.states, [.connecting, .connected])
        }

        // Remembered: the same Mac reconnects without asking again.
        client.disconnect()
        XCTAssertTrue(waitUntil { server.speakers.isEmpty })
        let (again, againRecorder) = makeClient(deviceID: "held")
        again.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { againRecorder.read { $0.welcome != nil } })
        XCTAssertEqual(againRecorder.read { $0.pendings }, [])
    }

    func testPreApprovedDeviceJoinsDirectly() throws {
        let server = try makeServer(ring: RingBuffer()) {
            $0.requiresApproval = true
            $0.approvedDeviceIDs = ["known"]
        }
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "known")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(recorder.read { $0.pendings }, [])
        XCTAssertEqual(server.speakers.map(\.id), ["known"])
        XCTAssertEqual(server.approvedDeviceIDs, ["known"])

        // Approving by editing the set admits a held Speaker too.
        let (other, otherRecorder) = makeClient(deviceID: "new")
        other.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == ["new"] })
        server.approvedDeviceIDs.insert("new")
        XCTAssertTrue(waitUntil { otherRecorder.read { $0.welcome != nil } })
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
    }

    func testDenyClosesWithNotAccepted() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "unwanted")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })

        server.deny(deviceID: "somebody-else")   // no such pending Speaker: no effect
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), ["unwanted"])
        XCTAssertNil(recorder.read { $0.failure })

        server.deny(deviceID: "unwanted")
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.byes, [HostServer.notAcceptedReason])
            XCTAssertEqual(r.states.last, .failed("closed by host: not accepted"))
            XCTAssertNil(r.welcome)
        }
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertFalse(server.approvedDeviceIDs.contains("unwanted"))
    }

    func testTurningApprovalOffAdmitsEveryonePending() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        var recorders: [ClientRecorder] = []
        for id in ["a", "b"] {
            let (client, recorder) = makeClient(deviceID: id)
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.pendingSpeakers.contains { $0.id == id } })
            recorders.append(recorder)
        }
        XCTAssertTrue(server.speakers.isEmpty)

        server.requiresApproval = false
        XCTAssertFalse(server.requiresApproval)
        for recorder in recorders {
            XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        }
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == ["a", "b"] })
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        XCTAssertTrue(server.approvedDeviceIDs.isEmpty, "turning approval off approves nobody for later")

        // Back on: new Speakers are held again; the admitted ones stay.
        server.requiresApproval = true
        let (late, lateRecorder) = makeClient(deviceID: "c")
        late.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == ["c"] })
        XCTAssertNil(lateRecorder.read { $0.welcome })
        XCTAssertEqual(server.speakers.map(\.id), ["a", "b"])
    }

    func testAtMostEightSpeakersArePending() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        for index in 0..<8 {
            let (client, _) = makeClient(deviceID: "waiting-\(index)")
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.pendingSpeakers.count == index + 1 })
        }
        let (extra, recorder) = makeClient(deviceID: "waiting-8")
        extra.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.byes, ["too many pending"])
            XCTAssertEqual(r.pendings, [])
        }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), (0..<8).map { "waiting-\($0)" })
    }

    func testPendingSpeakerPingsAreEchoedSoItStaysConnected() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(deviceID: "patient")
        client.pingInterval = 0.05
        client.inactivityTimeout = 0.4
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })

        // Without the echoes the 0.4 s inactivity watchdog would have fired several times over.
        _ = waitUntil(timeout: 1.5) { false }
        recorder.read { r in
            XCTAssertNil(r.failure)
            XCTAssertEqual(r.states, [.connecting, .connected])
            XCTAssertGreaterThanOrEqual(r.pings.count, 10)
        }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), ["patient"])
    }

    func testPendingEntryDisappearsWhenTheConnectionDrops() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        var pendingUpdates: [[PendingSpeaker]] = []
        server.onPendingChanged = { pendingUpdates.append($0) }
        let port = try waitForPort(server)
        let (client, _) = makeClient(deviceID: "fickle")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { pendingUpdates.last?.map(\.id) == ["fickle"] })

        client.disconnect()
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
        XCTAssertTrue(waitUntil { pendingUpdates.last == [] })
        // Approving it afterwards admits nothing (but remembers the ID).
        server.approve(deviceID: "fickle")
        XCTAssertTrue(waitUntil { server.approvedDeviceIDs.contains("fickle") })
        XCTAssertTrue(server.speakers.isEmpty)
    }

    func testReconnectingPendingSpeakerReplacesItsOldConnection() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let (first, firstRecorder) = makeClient(deviceID: "same-mac")
        first.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        let (second, secondRecorder) = makeClient(deviceID: "same-mac")
        second.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { firstRecorder.read { $0.byes == ["replaced by a newer connection"] } })
        XCTAssertTrue(waitUntil { secondRecorder.read { !$0.pendings.isEmpty } })
        XCTAssertEqual(server.pendingSpeakers.map(\.id), ["same-mac"])

        server.approve(deviceID: "same-mac")
        XCTAssertTrue(waitUntil { secondRecorder.read { $0.welcome != nil } })
        XCTAssertEqual(server.speakers.map(\.id), ["same-mac"])
    }

    func testWelcomeAndPendingUseTheRegisteredBonjourName() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        XCTAssertNil(server.advertisedName)
        // mDNSResponder renamed us after a name conflict.
        let renamed = NWEndpoint.service(name: "Loopback Host (2)", type: bonjourServiceType, domain: "local.",
                                         interface: nil)
        server.applyServiceRegistration(.add(renamed))
        XCTAssertEqual(server.advertisedName, "Loopback Host (2)")

        let (client, recorder) = makeClient(deviceID: "renamed")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })
        XCTAssertEqual(recorder.read { $0.pendings }, ["Waiting for Loopback Host (2) to accept this Mac"])
        server.approve(deviceID: "renamed")
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(recorder.read { $0.welcome?.hostName }, "Loopback Host (2)")

        server.applyServiceRegistration(.remove(renamed))
        XCTAssertNil(server.advertisedName)
        server.applyServiceRegistration(.add(renamed))
        server.stop()
        XCTAssertNil(server.advertisedName, "not advertising once stopped")
    }

    // MARK: Manual addresses

    func testManualAddressParsing() {
        let defaultPort = AppConstants.tcpPort
        let cases: [(String, String, UInt16)] = [
            ("192.168.1.5", "192.168.1.5", defaultPort),
            ("  192.168.1.5:5000 \n", "192.168.1.5", 5000),
            ("[fe80::1%lo0]:52741", "fe80::1%lo0", 52741),
            ("[::1]", "::1", defaultPort),
            ("fe80::1%lo0", "fe80::1%lo0", defaultPort),
            ("2001:db8::7", "2001:db8::7", defaultPort),
            ("macbook.local", "macbook.local", defaultPort),
            ("macbook.local:6000", "macbook.local", 6000),
            ("Eduardos-MacBook-Pro.local.", "Eduardos-MacBook-Pro.local.", defaultPort),
            ("studio", "studio", defaultPort),
            ("10.0.0.1:65535", "10.0.0.1", 65535),
        ]
        for (input, host, port) in cases {
            guard case .hostPort(let parsedHost, let parsedPort)? = SpeakerClient.endpoint(fromManualAddress: input) else {
                XCTFail("\(input.debugDescription) should parse")
                continue
            }
            XCTAssertEqual(SpeakerClient.describe(parsedHost), host, input)
            XCTAssertEqual(parsedPort.rawValue, port, input)
        }
        if case .hostPort(let host, _)? = SpeakerClient.endpoint(fromManualAddress: "192.168.1.5") {
            guard case .ipv4 = host else { return XCTFail("IPv4 literal must become .ipv4, got \(host)") }
        }
        if case .hostPort(let host, _)? = SpeakerClient.endpoint(fromManualAddress: "[::1]:1") {
            guard case .ipv6 = host else { return XCTFail("IPv6 literal must become .ipv6, got \(host)") }
        }

        let invalid = [
            "", "   ", ":", "host:", "host:0", "host:65536", "host:-1", "host:12a", "1.2.3.4:5:6",
            "[::1", "[::1]x", "[::1]:", "[nothost]:80", "999.1.1.1", "1.2.3", "1.2.3.4.5", "fe80:::zz",
            "two words", "http://example.com", "bad_label-.local", "-lead.local", "a..b",
        ]
        for input in invalid {
            XCTAssertNil(SpeakerClient.endpoint(fromManualAddress: input), "\(input.debugDescription) should be rejected")
        }
    }

    // MARK: Helpers

    private func makeServer(ring: RingBuffer, configure: (HostServer) -> Void = { _ in }) throws -> HostServer {
        let server = HostServer(ring: ring, serviceName: "Loopback Host", sessionID: "session-1", timePort: 4242)
        server.advertisesService = false   // no Bonjour in tests
        configure(server)
        servers.append(server)
        try server.start(port: 0)
        return server
    }

    private static func endpoint(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    }

    private func waitForPort(_ server: HostServer, file: StaticString = #filePath, line: UInt = #line) throws -> UInt16 {
        XCTAssertTrue(waitUntil { server.listeningPort != nil }, "listener never became ready", file: file, line: line)
        return try XCTUnwrap(server.listeningPort, file: file, line: line)
    }

    private func makeClient(deviceID: String, proto: Int = wireProtocolVersion) -> (SpeakerClient, ClientRecorder) {
        let queue = DispatchQueue(label: "test.speaker.\(deviceID)")
        let hello = HelloMsg(proto: proto, deviceName: "Speaker \(deviceID)", deviceID: deviceID, appVersion: "test")
        let client = SpeakerClient(queue: queue, hello: hello)
        let recorder = ClientRecorder(queue: queue)
        client.onState = { recorder.record(state: $0) }
        client.onMessage = { recorder.record(message: $0) }
        clients.append(client)
        return (client, recorder)
    }

    /// Spins the main run loop (main-queue callbacks keep flowing) until `condition` or timeout.
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }
}

// MARK: - Test doubles

/// Deterministic sample for each stream frame, so the receiver can check content without state.
private func expectedSamples(frame: Int64) -> (Int16, Int16) {
    var x = UInt64(bitPattern: frame) &* 0x9E37_79B9_7F4A_7C15
    x ^= x >> 29
    x = x &* 0xBF58_476D_1CE4_E5B9
    x ^= x >> 32
    // Stay clear of full scale so Int16 → Float → Int16 conversion in the ring can't clip.
    let left = Int16(Int64(x % 60_001) - 30_000)
    let right = Int16(Int64((x >> 24) % 60_001) - 30_000)
    return (left, right)
}

/// Deterministic xorshift64.
private struct NetTestRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// The ring's single writer. All writes happen on the calling thread, one call at a time.
private final class FrameWriter {
    private let ring: RingBuffer
    private var next: Int64
    private var rng: NetTestRNG

    init(ring: RingBuffer, start: Int64, seed: UInt64) {
        self.ring = ring
        self.next = start
        self.rng = NetTestRNG(seed: seed)
    }

    func append(frames: Int) {
        var samples: [Int16] = []
        samples.reserveCapacity(frames * 2)
        for frame in next..<(next + Int64(frames)) {
            let (left, right) = expectedSamples(frame: frame)
            samples.append(left.littleEndian)
            samples.append(right.littleEndian)
        }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let written = ring.write(startFrame: next, int16Interleaved: data)
        precondition(written == frames, "ring accepted \(written) of \(frames) frames")
        next += Int64(frames)
    }

    /// Appends randomly sized blocks every ~10 ms, roughly at `sampleRate`, for `seconds`.
    func appendLive(seconds: Double, sampleRate: Int) {
        let ticks = Int(seconds * 100)
        let perTick = sampleRate / 100
        for _ in 0..<ticks {
            append(frames: 1 + Int(rng.next() % UInt64(2 * perTick)))
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
}

/// Collects what one SpeakerClient delivers. Mutated on the client's queue; read via `read`.
private final class ClientRecorder {
    struct Snapshot {
        var states: [SpeakerClientState] = []
        var failure: String?
        /// Type bytes in arrival order, with consecutive audio chunks collapsed into one entry.
        var kinds: [UInt8] = []
        var welcome: WelcomeMsg?
        var timelines: [TimelineMsg] = []
        var nowPlaying: [NowPlayingMsg] = []
        var byes: [String] = []
        var pendings: [String] = []
        var pings: [Int64] = []
        var firstAudioFrame: Int64?
        var nextFrame: Int64?
        var audioFrames = 0
        /// (expected, received) start frames whenever a chunk doesn't continue the previous one.
        var gaps: [Gap] = []
        var sampleMismatches = 0
    }

    struct Gap: Equatable {
        var expected: Int64
        var received: Int64
    }

    private let queue: DispatchQueue
    private var snapshot = Snapshot()

    init(queue: DispatchQueue) { self.queue = queue }

    func read<T>(_ body: (Snapshot) -> T) -> T {
        queue.sync { body(snapshot) }
    }

    func record(state: SpeakerClientState) {
        snapshot.states.append(state)
        if case .failed(let reason) = state {
            snapshot.failure = reason
        }
    }

    func record(message: WireMessage) {
        if message.typeByte != 4 || snapshot.kinds.last != 4 {
            snapshot.kinds.append(message.typeByte)
        }
        switch message {
        case .welcome(let welcome): snapshot.welcome = welcome
        case .timeline(let timeline): snapshot.timelines.append(timeline)
        case .nowPlaying(let nowPlaying): snapshot.nowPlaying.append(nowPlaying)
        case .bye(let reason): snapshot.byes.append(reason)
        case .pending(let text): snapshot.pendings.append(text)
        case .ping(let value): snapshot.pings.append(value)
        case .audio(let chunk): record(chunk)
        case .hello, .status: break
        }
    }

    private func record(_ chunk: AudioChunk) {
        if snapshot.firstAudioFrame == nil {
            snapshot.firstAudioFrame = chunk.startFrame
        }
        if let expected = snapshot.nextFrame, expected != chunk.startFrame {
            snapshot.gaps.append(Gap(expected: expected, received: chunk.startFrame))
        }
        chunk.samples.withUnsafeBytes { raw in
            for i in 0..<chunk.frameCount {
                let left = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))
                let right = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))
                let expected = expectedSamples(frame: chunk.startFrame + Int64(i))
                // The ring stores Float32; allow 1 LSB of rounding on the way back to Int16.
                if abs(Int(left) - Int(expected.0)) > 1 || abs(Int(right) - Int(expected.1)) > 1 {
                    snapshot.sampleMismatches += 1
                }
            }
        }
        snapshot.audioFrames += chunk.frameCount
        snapshot.nextFrame = chunk.startFrame + Int64(chunk.frameCount)
    }
}

/// A bare TCP peer that sends raw bytes and records everything it receives until EOF.
private final class RawPeer {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "test.raw-peer")
    private var buffer = Data()
    private var closed = false

    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: queue)
        receive()
    }

    var received: Data { queue.sync { buffer } }
    var isClosed: Bool { queue.sync { closed } }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func cancel() {
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            if isComplete || error != nil {
                self.closed = true
            } else {
                self.receive()
            }
        }
    }
}

/// Accepts TCP connections, swallows whatever arrives and never answers.
private final class SilentListener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.silent-listener")
    private var connections: [NWConnection] = []
    private var bytes = 0

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.drain(connection)
        }
        listener.start(queue: queue)
    }

    var port: UInt16? { queue.sync { listener.port.map(\.rawValue).flatMap { $0 == 0 ? nil : $0 } } }
    var receivedBytes: Int { queue.sync { bytes } }

    func cancel() {
        queue.sync {
            connections.forEach { $0.cancel() }
            listener.cancel()
        }
    }

    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.bytes += data?.count ?? 0
            if !isComplete && error == nil {
                self.drain(connection)
            }
        }
    }
}
