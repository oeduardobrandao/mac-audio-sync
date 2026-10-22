import XCTest
import Network
@testable import MacAudioSyncKit

/// Real TCP sockets on 127.0.0.1 (ephemeral ports) between a HostServer and SpeakerClients, every
/// connection encrypted (SecureChannel). Keys are generated per test: nothing touches the keychain.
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

        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "speaker-A", identity: key)
        // The Host echoes at most one ping per 250 ms: keep the client's own periodic ping from
        // landing just before the one this test sends.
        client.pingInterval = 60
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
            XCTAssertEqual(r.codes, [], "no pairing without approval")
        }
        XCTAssertEqual(client.remoteHost, .ipv4(.loopback))
        XCTAssertEqual(client.hostFingerprint, server.identityFingerprint, "the handshake authenticated the Host's key")

        // Speaker list on the Host: identified by the key its handshake proved.
        let speaker = try XCTUnwrap(server.speakers.first)
        XCTAssertEqual(server.speakers.count, 1)
        XCTAssertEqual(speaker.id, key.fingerprint)
        XCTAssertEqual(speaker.fingerprint, key.fingerprint)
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
        let (client, recorder) = makeClient(name: "speaker-B")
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

        let (oneKey, twoKey) = (IdentityKey.generate(), IdentityKey.generate())
        let (first, firstRecorder) = makeClient(name: "one", identity: oneKey)
        first.connect(to: endpoint)
        XCTAssertTrue(waitUntil { server.speakers.count == 1 })
        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)

        let (second, secondRecorder) = makeClient(name: "two", identity: twoKey)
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
        XCTAssertEqual(server.speakers.map(\.id), [oneKey.fingerprint, twoKey.fingerprint])
    }

    // MARK: Encryption

    func testStreamIsEncryptedOnTheWire() throws {
        let ring = RingBuffer()
        // PCM that would be easy to spot in plaintext: the same 16 bytes (4 stereo frames) over and
        // over. Int16 → ring → Int16 is bit-exact, so the decrypted audio must be exactly this.
        let pattern = Data("PCM-PLAINTEXT-16".utf8)
        let frames = 8192
        let pcm = Data((0..<(frames / 4)).flatMap { _ in pattern })
        XCTAssertEqual(ring.write(startFrame: 0, int16Interleaved: pcm), frames)

        let server = try makeServer(ring: ring)
        server.updateNowPlaying(NowPlayingMsg(source: .files, isPlaying: true, tracks: [
            TrackSpan(streamStartFrame: 0, trackOffsetSec: 0, title: "Secret Song Title", artist: nil, durationSec: nil),
        ]))
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(name: "wire")
        client.pingInterval = 60   // only the ping below (one echo per 250 ms)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.audioFrames >= frames } })
        client.send(.ping(7))
        XCTAssertTrue(waitUntil { recorder.read { $0.pings.contains(7) } })

        recorder.read { r in
            XCTAssertEqual(r.audio, pcm, "the decrypted stream is the ring's PCM")
            XCTAssertEqual(r.nowPlaying.first?.tracks.first?.title, "Secret Song Title")
            XCTAssertGreaterThan(r.raw.count, pcm.count)
            XCTAssertNil(r.raw.range(of: pattern), "PCM must not appear on the wire")
            XCTAssertNil(r.raw.range(of: Data("Secret Song Title".utf8)), "control messages are encrypted too")
            XCTAssertNil(r.raw.range(of: Data("Loopback Host".utf8)))
        }
    }

    func testV1SpeakerIsAskedToUpdate() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let raw = RawPeer(port: port)
        defer { raw.cancel() }
        // A v1 Speaker's plaintext hello, self-reported deviceID and all.
        let body = Data([1]) + Data(#"{"proto":1,"deviceName":"Old Mac","deviceID":"6F1C-42","appVersion":"1.0"}"#.utf8)
        raw.send(withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body)
        XCTAssertTrue(waitUntil { raw.isClosed })
        // A v1 build understands the plaintext bye and shows its reason.
        var framer = WireFramer()
        let reply = try framer.push(raw.received)
        XCTAssertEqual(reply, [.bye(HostServer.legacySpeakerReason)])
        XCTAssertTrue(HostServer.legacySpeakerReason.contains("2.0 or newer"))
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
    }

    @MainActor
    func testInjectedPlaintextByeIsNeverTakenForADecline() throws {
        // Anyone on the LAN can answer a connection before the handshake: a forged "not accepted".
        let forger = try FakeHost(greeting: SecureChannel.plaintextBye("not accepted"))
        defer { forger.cancel() }
        let (client, recorder) = makeClient(name: "forged-bye")
        client.connect(to: Self.endpoint(try waitForPort(forger)))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        let failure = try XCTUnwrap(recorder.read { $0.failure })
        XCTAssertEqual(failure, "refused by host")
        XCTAssertFalse(failure.localizedCaseInsensitiveContains(HostServer.notAcceptedReason))
        XCTAssertFalse(failure.localizedCaseInsensitiveContains("declined"))
        XCTAssertFalse(AppModel.isDeclined(failure), "the Speaker must keep retrying")
        XCTAssertEqual(recorder.read { $0.byes }, [], "an unauthenticated bye is never delivered as .bye")
        XCTAssertNil(client.hostFingerprint)

        // Once the handshake is done, a plaintext bye is a forgery: protocol error, still no .bye.
        let late = try FakeHost { message, link in
            if case .hello = message { link.sendRaw(SecureChannel.plaintextBye("not accepted")) }
        }
        defer { late.cancel() }
        let (lateClient, lateRecorder) = makeClient(name: "late-bye")
        lateClient.connect(to: Self.endpoint(try waitForPort(late)))
        XCTAssertTrue(waitUntil { lateRecorder.read { $0.failure != nil } })
        let lateFailure = try XCTUnwrap(lateRecorder.read { $0.failure })
        XCTAssertTrue(lateFailure.hasPrefix("protocol error"), lateFailure)
        XCTAssertFalse(AppModel.isDeclined(lateFailure))
        XCTAssertEqual(lateRecorder.read { $0.byes }, [])
        XCTAssertEqual(lateClient.hostFingerprint, late.identity.fingerprint)

        // What survives of a plaintext reason.
        XCTAssertEqual(SpeakerClient.refusal("too many speakers"), "refused by host: too many speakers")
        XCTAssertEqual(SpeakerClient.refusal("Studio declined this Mac"), "refused by host")
        XCTAssertEqual(SpeakerClient.refusal("NOT ACCEPTED, sorry"), "refused by host")
        XCTAssertEqual(SpeakerClient.refusal(" bad\u{0}\nname ✨ "), "refused by host: badname")
        XCTAssertEqual(SpeakerClient.refusal(""), "refused by host")
        // What a v1 Host answers to the handshake frame (kind 0x40), verbatim.
        XCTAssertEqual(SpeakerClient.refusal("protocol error: unknownType(64)"), SpeakerClient.olderHostReason)
        XCTAssertFalse(AppModel.isDeclined(SpeakerClient.olderHostReason))
        XCTAssertEqual(SpeakerClient.refusal(String(repeating: "x", count: 5000)),
                       "refused by host: " + String(repeating: "x", count: 200))
    }

    // MARK: Rejections and failures

    func testProtocolMismatchIsRejectedWithBye() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(name: "old", proto: wireProtocolVersion + 41)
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
        // No handshake, so the bye is plaintext.
        var framer = WireFramer()
        XCTAssertEqual(try framer.push(raw.received), [.bye("no hello received")])
    }

    func testHandshakeWithoutHelloTimesOutWithASealedBye() throws {
        // The hello timeout covers the handshake and the hello together.
        let server = try makeServer(ring: RingBuffer()) { $0.helloTimeout = 0.3 }
        let port = try waitForPort(server)
        let peer = SecurePeer(port: port, hello: nil)
        defer { peer.cancel() }
        XCTAssertTrue(waitUntil { peer.isClosed }, "server must close a connection that never says hello")
        XCTAssertTrue(peer.isEstablished)
        XCTAssertEqual(peer.received, [.bye("no hello received")])
        XCTAssertEqual(peer.plaintextByes, [])
    }

    func testFirstRecordMustBeHello() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let peer = SecurePeer(port: port, hello: nil)
        defer { peer.cancel() }
        XCTAssertTrue(waitUntil { peer.isEstablished })
        peer.send(.ping(1))
        XCTAssertTrue(waitUntil { peer.isClosed })
        XCTAssertEqual(peer.received, [.bye("expected hello")])
        XCTAssertTrue(server.speakers.isEmpty)
    }

    func testGarbageClosesOnlyThatConnection() throws {
        let ring = RingBuffer()
        let writer = FrameWriter(ring: ring, start: 0, seed: 0x6A6)
        writer.append(frames: 4800)
        let server = try makeServer(ring: ring)
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "good", identity: key)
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
        XCTAssertEqual(server.speakers.map(\.id), [key.fingerprint])
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected])
    }

    func testServerStopSendsByeToSpeakers() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(name: "stop")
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
        let (client, recorder) = makeClient(name: "bye-callback")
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

        let (client, recorder) = makeClient(name: "refused")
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
        let (client, recorder) = makeClient(name: "pinger")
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
        let (client, recorder) = makeClient(name: "watchdog")
        client.inactivityTimeout = 0.3
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(silent.port))!))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        XCTAssertEqual(recorder.read { $0.states }, [.connecting, .connected, .failed("timeout")])
        XCTAssertTrue(waitUntil { silent.receivedBytes > 0 }, "the handshake must have been started")
        XCTAssertNil(client.hostFingerprint)
    }

    func testBusyPortFallsBackToAnEphemeralPort() throws {
        let first = try makeServer(ring: RingBuffer())
        let busyPort = try waitForPort(first)

        let second = HostServer(ring: RingBuffer(), serviceName: "Second", sessionID: "s2", timePort: 1,
                                identity: .generate())
        second.advertisesService = false
        servers.append(second)
        try second.start(port: busyPort)
        let fallbackPort = try waitForPort(second)
        XCTAssertNotEqual(fallbackPort, busyPort)

        // And it actually serves on the fallback port.
        let (client, _) = makeClient(name: "fallback")
        client.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fallbackPort)!))
        XCTAssertTrue(waitUntil { second.speakers.count == 1 })
        XCTAssertTrue(first.speakers.isEmpty)
    }

    func testBrieflyBusyFixedPortIsRetriedNotAbandoned() throws {
        let first = try makeServer(ring: RingBuffer())
        let port = try waitForPort(first)

        let second = HostServer(ring: RingBuffer(), serviceName: "Second", sessionID: "s2", timePort: 1,
                                identity: .generate())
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
            let next = HostServer(ring: RingBuffer(), serviceName: "Next", sessionID: "s\(round)", timePort: 1,
                                  identity: .generate())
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
        var keys: [String] = []
        for name in ["one", "two"] {
            let key = IdentityKey.generate()
            let (client, _) = makeClient(name: name, identity: key)
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.speakers.contains { $0.id == key.fingerprint } })
            keys.append(key.fingerprint)
        }
        let (third, recorder) = makeClient(name: "three")
        third.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        // A full Host refuses before any handshake, so in plaintext: the reason is shown, but as an
        // unauthenticated refusal, not as a `.bye`.
        recorder.read { r in
            XCTAssertEqual(r.failure, "refused by host: too many speakers")
            XCTAssertEqual(r.byes, [])
            XCTAssertNil(r.welcome)
        }
        XCTAssertEqual(server.speakers.map(\.id), keys)
    }

    func testOversizedHelloFieldsAreRejected() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)

        let name = String(repeating: "n", count: WireLimits.maxStringBytes)
        let fitsKey = IdentityKey.generate()
        let (fits, _) = makeClient(name: "fits", identity: fitsKey,
                                   hello: HelloMsg(deviceName: name, appVersion: "1"))
        fits.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == [fitsKey.fingerprint] },
                      "a hello at the limit must be accepted")
        // Accepted, but listed cut to the display cap (WireText.displayName: 64 characters).
        XCTAssertEqual(server.speakers.first?.name, String(repeating: "n", count: 64))

        let (tooLong, recorder) = makeClient(name: "huge", hello: HelloMsg(deviceName: name + "n", appVersion: "1"))
        tooLong.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        // Rejected by the codec itself (WireCodec.decode bounds hello strings), inside the channel.
        XCTAssertEqual(recorder.read { $0.byes },
                       ["protocol error: \(SecureChannelError.wire(.malformed("hello too long")))"])
        XCTAssertEqual(server.speakers.map(\.id), [fitsKey.fingerprint])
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

        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "held", identity: key)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })
        let code = try XCTUnwrap(recorder.read { $0.codes.first })
        XCTAssertEqual(server.pendingSpeakers, [PendingSpeaker(fingerprint: key.fingerprint, name: "Speaker held",
                                                               address: "127.0.0.1", code: code)])
        XCTAssertTrue(waitUntil { pendingUpdates.last?.map(\.id) == [key.fingerprint] })

        // Held: nothing but `pending`, even while audio and timeline updates keep flowing.
        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)
        server.updateTimeline(timeline)
        _ = waitUntil(timeout: 0.2) { false }
        recorder.read { r in
            XCTAssertEqual(r.pendings, ["Waiting for Loopback Host to accept this Mac"])
            XCTAssertEqual(r.kinds.filter { $0 != 8 }, [9], "pairing messages are handled inside the client")
            XCTAssertNil(r.welcome)
            XCTAssertEqual(r.audioFrames, 0)
            XCTAssertEqual(r.states, [.connecting, .connected])
        }
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertTrue(speakerUpdates.isEmpty, "a held Speaker is not listed")
        XCTAssertFalse(server.approvedKeys.contains(key.fingerprint))

        // Approve → the normal join: welcome, timeline, nowPlaying, backlog, then live audio.
        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == [key.fingerprint] })
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        XCTAssertTrue(waitUntil { pendingUpdates.last == [] })
        XCTAssertTrue(server.approvedKeys.contains(key.fingerprint))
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

        // Remembered: the same key reconnects without asking again.
        client.disconnect()
        XCTAssertTrue(waitUntil { server.speakers.isEmpty })
        let (again, againRecorder) = makeClient(name: "held", identity: key)
        again.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { againRecorder.read { $0.welcome != nil } })
        XCTAssertEqual(againRecorder.read { $0.pendings }, [])
        XCTAssertEqual(againRecorder.read { $0.codes }, [])
    }

    func testPairingCodeMatchesOnBothSidesAndApprovalAdmits() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "pairing", identity: key)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })

        let pending = try XCTUnwrap(server.pendingSpeakers.first)
        let code = try XCTUnwrap(recorder.read { $0.codes.first })
        XCTAssertEqual(pending.code, code, "both screens show the same code")
        XCTAssertNotNil(code.range(of: #"^[0-9]{3} [0-9]{3}$"#, options: .regularExpression), code)
        XCTAssertEqual(pending.fingerprint, key.fingerprint)
        XCTAssertEqual(pending.id, key.fingerprint)
        recorder.read { r in
            XCTAssertEqual(r.codes.count, 1)
            XCTAssertEqual(r.codesAtPending, [1], "the code is reported before the pending that follows it")
        }
        XCTAssertEqual(client.hostFingerprint, server.identityFingerprint)

        // Another connection gets fresh nonces, so another code (equal only by a 10^-6 chance).
        let (other, otherRecorder) = makeClient(name: "pairing-2")
        other.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 2 })
        let otherCode = try XCTUnwrap(otherRecorder.read { $0.codes.first })
        XCTAssertEqual(server.pendingSpeakers.last?.code, otherCode)

        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(server.speakers.map(\.fingerprint), [key.fingerprint])
        XCTAssertTrue(server.approvedKeys.contains(key.fingerprint))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertNil(otherRecorder.read { $0.welcome }, "approving one key admits only that key")
    }

    func testImpostorCopyingAnApprovedSpeakersHelloStaysPending() throws {
        let ring = RingBuffer()
        let writer = FrameWriter(ring: ring, start: 0, seed: 0x1DE7)
        writer.append(frames: Self.sampleRate / 2)
        let timeline = TimelineMsg(segments: [
            SegmentInfo(id: 1, startFrame: 0, endFrame: nil, anchorHostNs: 1_000_000_000, anchorFrame: 0,
                        framesPerSecond: Double(Self.sampleRate)),
        ])
        let trusted = IdentityKey.generate()
        let impostorKey = IdentityKey.generate()
        let server = try makeServer(ring: ring) {
            $0.requiresApproval = true
            $0.approvedKeys = [trusted.fingerprint]
        }
        server.updateTimeline(timeline)
        server.updateNowPlaying(NowPlayingMsg(source: .files, isPlaying: true, tracks: []))
        let port = try waitForPort(server)

        // Everything in hello is public: the impostor copies it byte for byte.
        let hello = HelloMsg(deviceName: "Living Room", appVersion: "1.0")
        let (real, realRecorder) = makeClient(name: "real", identity: trusted, hello: hello)
        real.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { realRecorder.read { $0.audioFrames > 0 } }, "the approved key joins")

        let (impostor, impostorRecorder) = makeClient(name: "impostor", identity: impostorKey, hello: hello)
        impostor.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertTrue(waitUntil { impostorRecorder.read { !$0.pendings.isEmpty } })

        writer.appendLive(seconds: 0.3, sampleRate: Self.sampleRate)
        server.updateTimeline(timeline)
        _ = waitUntil(timeout: 0.2) { false }
        impostorRecorder.read { r in
            XCTAssertNil(r.welcome)
            XCTAssertEqual(r.audioFrames, 0)
            XCTAssertTrue(r.timelines.isEmpty)
            XCTAssertTrue(r.nowPlaying.isEmpty)
            XCTAssertEqual(r.kinds.filter { $0 != 8 }, [9], "pending and nothing else")
            XCTAssertNil(r.failure)
        }
        let pending = try XCTUnwrap(server.pendingSpeakers.first)
        XCTAssertEqual(pending.fingerprint, impostorKey.fingerprint)
        XCTAssertEqual(pending.name, "Living Room", "same name: only the key tells them apart")

        // The approved Speaker was neither replaced nor disturbed.
        XCTAssertEqual(server.speakers.map(\.fingerprint), [trusted.fingerprint])
        let finalEnd = try XCTUnwrap(ring.writtenEnd)
        XCTAssertTrue(waitUntil { realRecorder.read { $0.nextFrame == finalEnd } })
        realRecorder.read { r in
            XCTAssertEqual(r.states, [.connecting, .connected])
            XCTAssertEqual(r.byes, [])
            XCTAssertEqual(r.gaps, [])
            XCTAssertEqual(r.pendings, [])
        }
    }

    func testPreApprovedKeyJoinsDirectly() throws {
        let known = IdentityKey.generate()
        let server = try makeServer(ring: RingBuffer()) {
            $0.requiresApproval = true
            $0.approvedKeys = [known.fingerprint]
        }
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(name: "known", identity: known)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(recorder.read { $0.pendings }, [])
        XCTAssertEqual(recorder.read { $0.codes }, [], "no pairing for an approved key")
        XCTAssertEqual(server.speakers.map(\.id), [known.fingerprint])
        XCTAssertEqual(server.approvedKeys, [known.fingerprint])

        // Approving by editing the set admits a held Speaker too.
        let newKey = IdentityKey.generate()
        let (other, otherRecorder) = makeClient(name: "new", identity: newKey)
        other.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [newKey.fingerprint] })
        server.approvedKeys.insert(newKey.fingerprint)
        XCTAssertTrue(waitUntil { otherRecorder.read { $0.welcome != nil } })
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
    }

    func testDenyClosesWithAnAuthenticatedNotAccepted() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "unwanted", identity: key)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })

        server.deny(fingerprint: IdentityKey.generate().fingerprint)   // no such pending Speaker: no effect
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key.fingerprint])
        XCTAssertNil(recorder.read { $0.failure })

        server.deny(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            // Delivered as .bye only because it came sealed: plaintext byes never are.
            XCTAssertEqual(r.byes, [HostServer.notAcceptedReason])
            XCTAssertEqual(r.states.last, .failed("closed by host: not accepted"))
            XCTAssertNil(r.welcome)
            XCTAssertNil(r.raw.range(of: Data(HostServer.notAcceptedReason.utf8)), "the bye was encrypted")
        }
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
        XCTAssertTrue(server.speakers.isEmpty)
        XCTAssertFalse(server.approvedKeys.contains(key.fingerprint))
    }

    func testTurningApprovalOffAdmitsEveryonePending() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        var recorders: [ClientRecorder] = []
        var keys: [String] = []
        for name in ["a", "b"] {
            let key = IdentityKey.generate()
            let (client, recorder) = makeClient(name: name, identity: key)
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.pendingSpeakers.contains { $0.id == key.fingerprint } })
            recorders.append(recorder)
            keys.append(key.fingerprint)
        }
        XCTAssertTrue(server.speakers.isEmpty)

        server.requiresApproval = false
        XCTAssertFalse(server.requiresApproval)
        for recorder in recorders {
            XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        }
        XCTAssertTrue(waitUntil { server.speakers.map(\.id) == keys })
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        XCTAssertTrue(server.approvedKeys.isEmpty, "turning approval off approves nobody for later")

        // Back on: new Speakers are held again; the admitted ones stay.
        server.requiresApproval = true
        let lateKey = IdentityKey.generate()
        let (late, lateRecorder) = makeClient(name: "c", identity: lateKey)
        late.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [lateKey.fingerprint] })
        XCTAssertNil(lateRecorder.read { $0.welcome })
        XCTAssertEqual(server.speakers.map(\.id), keys)
    }

    func testAtMostEightSpeakersArePending() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        var keys: [String] = []
        for index in 0..<8 {
            let key = IdentityKey.generate()
            let (client, _) = makeClient(name: "waiting-\(index)", identity: key)
            client.connect(to: Self.endpoint(port))
            XCTAssertTrue(waitUntil { server.pendingSpeakers.count == index + 1 })
            keys.append(key.fingerprint)
        }
        let (extra, recorder) = makeClient(name: "waiting-8")
        extra.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.byes, ["too many pending"])
            XCTAssertEqual(r.pendings, [])
            XCTAssertEqual(r.codes, [], "refused before any pairing")
        }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), keys)
    }

    func testPendingSpeakerPingsAreEchoedSoItStaysConnected() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "patient", identity: key)
        client.pingInterval = 0.05
        client.inactivityTimeout = 0.8
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })

        // Without the echoes the 0.8 s inactivity watchdog would have fired several times over.
        // The Host echoes at most one ping per 250 ms, so of the client's 50 ms pings about one in
        // five comes back: plenty to keep the watchdog quiet.
        _ = waitUntil(timeout: 2.4) { false }
        recorder.read { r in
            XCTAssertNil(r.failure)
            XCTAssertEqual(r.states, [.connecting, .connected])
            XCTAssertGreaterThanOrEqual(r.pings.count, 6)
        }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key.fingerprint])
    }

    func testPendingEntryDisappearsWhenTheConnectionDrops() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        var pendingUpdates: [[PendingSpeaker]] = []
        server.onPendingChanged = { pendingUpdates.append($0) }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (client, _) = makeClient(name: "fickle", identity: key)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { pendingUpdates.last?.map(\.id) == [key.fingerprint] })

        client.disconnect()
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
        XCTAssertTrue(waitUntil { pendingUpdates.last == [] })
        // Approving it afterwards admits nothing (but remembers the key).
        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { server.approvedKeys.contains(key.fingerprint) })
        XCTAssertTrue(server.speakers.isEmpty)
    }

    func testReconnectingPendingSpeakerReplacesItsOldConnection() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (first, firstRecorder) = makeClient(name: "same-mac", identity: key)
        first.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        let (second, secondRecorder) = makeClient(name: "same-mac", identity: key)
        second.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { firstRecorder.read { $0.byes == ["replaced by a newer connection"] } })
        XCTAssertTrue(waitUntil { secondRecorder.read { !$0.pendings.isEmpty } })
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key.fingerprint])
        // The listed code is the new connection's.
        XCTAssertEqual(server.pendingSpeakers.first?.code, secondRecorder.read { $0.codes.first })

        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { secondRecorder.read { $0.welcome != nil } })
        XCTAssertEqual(server.speakers.map(\.id), [key.fingerprint])
    }

    func testReconnectingWithTheSameKeyReplacesTheOldConnectionFromAnyAddress() throws {
        let server = try makeServer(ring: RingBuffer())
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (first, firstRecorder) = makeClient(name: "roaming", identity: key)
        first.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.speakers.map(\.address) == ["127.0.0.1"] })

        // Same key from another address (IPv6 loopback): the old connection goes.
        let (second, secondRecorder) = makeClient(name: "roaming", identity: key)
        second.connect(to: .hostPort(host: "::1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { firstRecorder.read { $0.byes == ["replaced by a newer connection"] } })
        XCTAssertTrue(waitUntil { secondRecorder.read { $0.welcome != nil } })
        XCTAssertTrue(waitUntil { server.speakers.count == 1 && server.speakers.first?.address == "::1" },
                      "\(server.speakers)")
        XCTAssertEqual(server.speakers.first?.id, key.fingerprint)

        // Another key from the same address replaces nothing.
        let (third, thirdRecorder) = makeClient(name: "roaming")
        third.connect(to: .hostPort(host: "::1", port: NWEndpoint.Port(rawValue: port)!))
        XCTAssertTrue(waitUntil { server.speakers.count == 2 })
        XCTAssertTrue(waitUntil { thirdRecorder.read { $0.welcome != nil } })
        XCTAssertEqual(secondRecorder.read { $0.byes }, [])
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

        let key = IdentityKey.generate()
        let (client, recorder) = makeClient(name: "renamed", identity: key)
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })
        XCTAssertEqual(recorder.read { $0.pendings }, ["Waiting for Loopback Host (2) to accept this Mac"])
        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(recorder.read { $0.welcome?.hostName }, "Loopback Host (2)")

        server.applyServiceRegistration(.remove(renamed))
        XCTAssertNil(server.advertisedName)
        server.applyServiceRegistration(.add(renamed))
        server.stop()
        XCTAssertNil(server.advertisedName, "not advertising once stopped")
    }

    // MARK: Pairing misuse

    func testPairNonceOutOfTurnClosesTheConnection() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let hello = HelloMsg(deviceName: "Scripted", appVersion: "test")
        let speakerNonce = PairingCode.makeNonce()

        // From a joined Speaker that was never sent a commitment (its key is approved).
        let known = IdentityKey.generate()
        server.approvedKeys = [known.fingerprint]
        let joined = SecurePeer(port: port, identity: known, hello: hello)
        defer { joined.cancel() }
        XCTAssertTrue(waitUntil { joined.received.map(\.typeByte).contains(2) })
        joined.send(.pairNonce(speakerNonce))
        XCTAssertTrue(waitUntil { joined.isClosed })
        XCTAssertEqual(joined.received.last, .bye("unexpected message type 11"))
        XCTAssertFalse(joined.received.map(\.typeByte).contains(10))

        // Twice: the first one completes the exchange, the second is out of turn.
        let twice = SecurePeer(port: port, hello: hello)
        defer { twice.cancel() }
        XCTAssertTrue(waitUntil { twice.received.map(\.typeByte) == [10] })
        twice.send(.pairNonce(speakerNonce))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        XCTAssertTrue(waitUntil { twice.received.map(\.typeByte) == [10, 12, 9] })
        // The exchange follows PairingCode exactly: the reveal opens the commitment, and the
        // Host lists the code computed from both nonces and this handshake.
        guard case .pairCommit(let commitment) = twice.received[0], case .pairReveal(let hostNonce) = twice.received[1],
              let handshakeHash = twice.handshakeHash else { return XCTFail("\(twice.received)") }
        XCTAssertTrue(PairingCode.verify(commitment: commitment, handshakeHash: handshakeHash, hostNonce: hostNonce))
        XCTAssertEqual(server.pendingSpeakers.first?.code,
                       PairingCode.code(handshakeHash: handshakeHash, hostNonce: hostNonce, speakerNonce: speakerNonce))

        twice.send(.pairNonce(speakerNonce))
        XCTAssertTrue(waitUntil { twice.isClosed })
        XCTAssertEqual(twice.received.last, .bye("unexpected message type 11"))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })

        // Before hello: hello must be the first record.
        let early = SecurePeer(port: port, hello: nil)
        defer { early.cancel() }
        XCTAssertTrue(waitUntil { early.isEstablished })
        early.send(.pairNonce(speakerNonce))
        XCTAssertTrue(waitUntil { early.isClosed })
        XCTAssertEqual(early.received, [.bye("expected hello")])
    }

    func testNonceAlreadyOnItsWayWhenAdmittedIsIgnoredOnce() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let peer = SecurePeer(port: port, hello: HelloMsg(deviceName: "Racing", appVersion: "test"))
        defer { peer.cancel() }
        XCTAssertTrue(waitUntil { peer.received.map(\.typeByte) == [10] })

        // Approval goes off mid-exchange: admitted at once, without a code.
        server.requiresApproval = false
        XCTAssertTrue(waitUntil { peer.received.map(\.typeByte).contains(2) })
        XCTAssertEqual(server.speakers.count, 1)
        XCTAssertTrue(server.pendingSpeakers.isEmpty)

        // The nonce a real Speaker had already sent in reply to the commitment is not an error...
        peer.send(.pairNonce(PairingCode.makeNonce()))
        peer.send(.ping(5))
        XCTAssertTrue(waitUntil { peer.received.contains(.ping(5)) })
        XCTAssertFalse(peer.isClosed)
        XCTAssertFalse(peer.received.map(\.typeByte).contains(12), "no reveal once admitted")
        XCTAssertEqual(server.speakers.count, 1)

        // ...but a second one is.
        peer.send(.pairNonce(PairingCode.makeNonce()))
        XCTAssertTrue(waitUntil { peer.isClosed })
        XCTAssertEqual(peer.received.last, .bye("unexpected message type 11"))
    }

    func testPairingExchangesAreLimitedForTheWholeHost() throws {
        // The budget runs on a clock that only the test moves, with a long interval: on a loaded
        // machine a slow attempt must not earn a token back halfway through.
        let clock = FakeUptime()
        let server = try makeServer(ring: RingBuffer()) {
            $0.requiresApproval = true
            $0.pairingAttemptBurst = 3
            $0.pairingAttemptInterval = 60
            $0.uptimeNs = clock.read
        }
        let port = try waitForPort(server)
        let hello = HelloMsg(deviceName: "Living Room", appVersion: "test")
        let key = IdentityKey.generate()

        // A relay grinding for a code that matches the real Speaker's: it reconnects with the same
        // key (each connection replaces the last, so the Host lists one row) for a fresh code.
        var peers: [SecurePeer] = []
        defer { peers.forEach { $0.cancel() } }
        for attempt in 0..<3 {
            let peer = SecurePeer(port: port, identity: key, hello: hello)
            peers.append(peer)
            XCTAssertTrue(waitUntil { peer.received.map(\.typeByte) == [10] }, "attempt \(attempt)")
            peer.send(.pairNonce(PairingCode.makeNonce()))
            XCTAssertTrue(waitUntil { peer.received.map(\.typeByte) == [10, 12, 9] }, "attempt \(attempt)")
        }
        XCTAssertEqual(server.pendingSpeakers.map(\.id), [key.fingerprint])

        // The budget is spent: no commitment, so no code to try, just a sealed refusal.
        let refused = SecurePeer(port: port, identity: key, hello: hello)
        // A fresh key doesn't get around it (keys cost nothing, so the budget is the Host's).
        let fresh = SecurePeer(port: port, hello: hello)
        peers += [refused, fresh]
        for peer in [refused, fresh] {
            XCTAssertTrue(waitUntil { peer.isClosed })
            XCTAssertEqual(peer.received, [.bye("too many pairing attempts")])
        }

        // It refills at one exchange per interval: one interval later there is room for exactly one
        // more.
        clock.advance(seconds: 60)
        let later = SecurePeer(port: port, hello: hello)
        let tooSoon = SecurePeer(port: port, hello: hello)
        peers += [later, tooSoon]
        XCTAssertTrue(waitUntil { later.received.map(\.typeByte) == [10] || tooSoon.received.map(\.typeByte) == [10] })
        XCTAssertTrue(waitUntil { later.isClosed || tooSoon.isClosed })
        let (admitted, turnedAway) = later.isClosed ? (tooSoon, later) : (later, tooSoon)
        XCTAssertEqual(admitted.received.map(\.typeByte), [10])
        XCTAssertEqual(turnedAway.received, [.bye("too many pairing attempts")])
    }

    func testPairingBudgetCarriesOverToTheNextServer() throws {
        // Stop and Start Hosting must not refill it: a relay holding the Speaker's side would get a
        // fresh burst of codes to set against the one the Speaker shows.
        let clock = FakeUptime()
        let budget = PairingBudget()
        func configure(_ server: HostServer) {
            server.requiresApproval = true
            server.pairingAttemptBurst = 2
            server.pairingAttemptInterval = 60   // no refill during the test
            server.uptimeNs = clock.read
        }
        let hello = HelloMsg(deviceName: "Relay", appVersion: "test")
        var peers: [SecurePeer] = []
        defer { peers.forEach { $0.cancel() } }
        let first = try makeServer(ring: RingBuffer(), pairingBudget: budget, configure: configure)
        let firstPort = try waitForPort(first)
        for attempt in 0..<2 {
            let peer = SecurePeer(port: firstPort, hello: hello)
            peers.append(peer)
            XCTAssertTrue(waitUntil { peer.received.map(\.typeByte) == [10] }, "attempt \(attempt)")
        }
        first.stop()

        let second = try makeServer(ring: RingBuffer(), pairingBudget: budget, configure: configure)
        let refused = SecurePeer(port: try waitForPort(second), hello: hello)
        peers.append(refused)
        XCTAssertTrue(waitUntil { refused.isClosed })
        XCTAssertEqual(refused.received, [.bye("too many pairing attempts")])

        // A server with a budget of its own starts an exchange.
        let fresh = try makeServer(ring: RingBuffer(), configure: configure)
        let admitted = SecurePeer(port: try waitForPort(fresh), hello: hello)
        peers.append(admitted)
        XCTAssertTrue(waitUntil { admitted.received.map(\.typeByte) == [10] })
    }

    func testPeersThatNeverAnswerTheCommitmentAreClosed() throws {
        let server = try makeServer(ring: RingBuffer()) {
            $0.requiresApproval = true
            $0.helloTimeout = 0.5
            $0.pairingAttemptBurst = 9
        }
        let port = try waitForPort(server)
        // Eight peers take every held slot: each completes the handshake and hello, gets the
        // commitment and then says nothing (not even pings). Unlisted, so the user can't deny them.
        let silent = (0..<8).map { _ in SecurePeer(port: port, hello: HelloMsg(deviceName: "Silent", appVersion: "test")) }
        defer { silent.forEach { $0.cancel() } }
        for peer in silent {
            XCTAssertTrue(waitUntil { peer.received.map(\.typeByte) == [10] })
        }
        XCTAssertTrue(server.pendingSpeakers.isEmpty)
        for peer in silent {
            XCTAssertTrue(waitUntil { peer.isClosed })
            XCTAssertEqual(peer.received.map(\.typeByte), [10, 7])
            XCTAssertEqual(peer.received.last, .bye("pairing timed out"))
        }

        // Turning approval off has no hidden peers left to admit.
        server.requiresApproval = false
        _ = waitUntil(timeout: 0.3) { false }
        XCTAssertTrue(server.speakers.isEmpty)
        server.requiresApproval = true

        // A real Speaker gets a slot, and its exchange (answered at once) isn't cut short.
        let (client, recorder) = makeClient(name: "after-the-squatters")
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        _ = waitUntil(timeout: 1) { false }
        recorder.read { r in
            XCTAssertNil(r.failure)
            XCTAssertEqual(r.codes.count, 1)
        }
        XCTAssertEqual(server.pendingSpeakers.first?.code, recorder.read { $0.codes.first })
    }

    func testRevealThatDoesNotOpenTheCommitmentFailsTheSpeaker() throws {
        let committed = PairingCode.makeNonce()
        let host = try FakeHost { message, link in
            switch message {
            case .hello:
                guard let handshakeHash = link.channel.handshakeHash else { return }
                link.send(.pairCommit(PairingCode.commitment(handshakeHash: handshakeHash, hostNonce: committed)))
            case .pairNonce:
                // A Host in the middle that wants to pick the code after seeing the Speaker's nonce.
                link.send(.pairReveal(PairingCode.makeNonce()))
                link.send(.pending("Waiting"))
            default:
                break
            }
        }
        defer { host.cancel() }
        let (client, recorder) = makeClient(name: "lied-to")
        client.connect(to: Self.endpoint(try waitForPort(host)))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.failure, "pairing failed: the code from the Host did not verify")
            XCTAssertEqual(r.codes, [], "no code is shown")
            XCTAssertEqual(r.pendings, [])
            XCTAssertEqual(r.byes, [])
        }
    }

    func testPairingMessagesOutOfTurnFailTheSpeaker() throws {
        let nonce = PairingCode.makeNonce()
        let cases: [(String, [WireMessage], String)] = [
            ("reveal without a commitment", [.pairReveal(nonce)], "protocol error: unexpected message type 12"),
            ("commitment twice", [.pairCommit(nonce), .pairCommit(nonce)], "protocol error: unexpected message type 10"),
            ("pending before the code", [.pending("Waiting")], "protocol error: pending before the pairing code"),
            ("commitment after welcome",
             [.welcome(WelcomeMsg(hostName: "Fake", sessionID: "s", timePort: 1)), .pairCommit(nonce)],
             "protocol error: unexpected message type 10"),
            ("nonce from the Host", [.pairNonce(nonce)], "protocol error: unexpected message type 11"),
        ]
        for (label, script, expected) in cases {
            let host = try FakeHost { message, link in
                if case .hello = message { script.forEach { link.send($0) } }
            }
            defer { host.cancel() }
            let (client, recorder) = makeClient(name: "misuse")
            client.connect(to: Self.endpoint(try waitForPort(host)))
            XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } }, label)
            recorder.read { r in
                XCTAssertEqual(r.failure, expected, label)
                XCTAssertEqual(r.codes, [], label)
                XCTAssertEqual(r.pendings, [], label)
            }
            client.disconnect()
        }
    }

    func testSpeakerThatMayNotPairSendsNothing() throws {
        let host = try FakeHost { message, link in
            guard case .hello = message, let handshakeHash = link.channel.handshakeHash else { return }
            link.send(.pairCommit(PairingCode.commitment(handshakeHash: handshakeHash, hostNonce: PairingCode.makeNonce())))
        }
        defer { host.cancel() }
        let (client, recorder) = makeClient(name: "capped")
        var asked = 0   // the client's queue
        client.shouldAnswerPairing = { asked += 1; return false }
        client.connect(to: Self.endpoint(try waitForPort(host)))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.failure, SpeakerClient.pairingLimitReason)
            XCTAssertEqual(r.codes, [])
            XCTAssertEqual(r.byes, [])
            XCTAssertEqual(asked, 1)
        }
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(host.received.map(\.typeByte), [1], "hello, and no pairNonce")
        XCTAssertFalse(AppModel.isDeclined(SpeakerClient.pairingLimitReason), "not the Host's user declining")
    }

    func testPairingHookIsAskedForEveryCommitment() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let (client, recorder) = makeClient(name: "one-exchange")
        var asked = 0   // the client's queue
        client.shouldAnswerPairing = { asked += 1; return asked <= 1 }
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { !$0.pendings.isEmpty } })
        XCTAssertEqual(server.pendingSpeakers.map(\.code), recorder.read { $0.codes })

        // The next connection gets a fresh commitment, and this time the answer is no.
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { recorder.read { $0.failure != nil } })
        recorder.read { r in
            XCTAssertEqual(r.failure, SpeakerClient.pairingLimitReason)
            XCTAssertEqual(r.codes.count, 1, "no second code")
            XCTAssertEqual(r.pendings.count, 1)
            XCTAssertEqual(asked, 2)
        }
        // The Host never got a nonce, so it has nothing to list.
        XCTAssertTrue(waitUntil { server.pendingSpeakers.isEmpty })
    }

    func testSpeakerNamesAreCleanedBeforeTheHostListsThem() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        // A bidi override, a line break, a zero-width space, and far too long.
        let hostile = "Kitchen\u{202E}\n\u{200B}Mac " + String(repeating: "z", count: 100)
        let (client, _) = makeClient(name: "hostile", identity: key, hello: HelloMsg(deviceName: hostile, appVersion: "1"))
        client.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.count == 1 })
        let expected = "Kitchen Mac " + String(repeating: "z", count: 64 - 12)
        XCTAssertEqual(server.pendingSpeakers.first?.name, expected)
        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { server.speakers.map(\.name) == [expected] })

        // Nothing printable left: listed under a placeholder rather than as an empty row.
        let (blank, _) = makeClient(name: "blank", hello: HelloMsg(deviceName: "\u{2066}\u{200D} \t", appVersion: "1"))
        blank.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.name) == ["Unnamed Mac"] })
    }

    func testHostNameInWelcomeIsCleanedOnTheSpeaker() throws {
        let host = try FakeHost { message, link in
            guard case .hello = message else { return }
            link.send(.welcome(WelcomeMsg(hostName: "Studio\u{202E}\r\nMac\u{200B}", sessionID: "s", timePort: 1)))
        }
        defer { host.cancel() }
        let (client, recorder) = makeClient(name: "cleaned")
        client.connect(to: Self.endpoint(try waitForPort(host)))
        XCTAssertTrue(waitUntil { recorder.read { $0.welcome != nil } })
        XCTAssertEqual(recorder.read { $0.welcome?.hostName }, "Studio Mac")
    }

    func testBonjourNamesAreCleanedBeforeTheyAreShown() {
        // Service names are whatever someone on the LAN advertised (up to 63 bytes), and the
        // Speaker shows them next to the pairing code until the Host's own name arrives in welcome.
        let raw = "Studio\u{202E}\u{2028}to accept\u{200B}"
        let spoofed = NWEndpoint.service(name: raw, type: bonjourServiceType, domain: "local.", interface: nil)
        let blank = NWEndpoint.service(name: "\u{2066}\u{3164}", type: bonjourServiceType, domain: "local.", interface: nil)
        let hosts = HostBrowser.hosts(from: [spoofed, spoofed, blank, .hostPort(host: "127.0.0.1", port: 1)])
        XCTAssertEqual(hosts.map(\.name), ["Studio to accept", "Unnamed Mac"])
        // Dialling and telling services apart still use the name as advertised.
        XCTAssertEqual(hosts.first?.endpoint, spoofed)
        XCTAssertEqual(hosts.first?.id, "\(raw).\(bonjourServiceType).local.")
    }

    func testPingsAndStatusesAreRateLimitedPerPeer() throws {
        // Every time the server looks at the clock it is 100 ms later, so each message sees a known
        // gap: one ping (and one status) in three is acted on, given the 250 ms limits.
        let clock = FakeUptime(step: 100_000_000)
        let server = try makeServer(ring: RingBuffer()) { $0.uptimeNs = clock.read }
        var speakerUpdates: [[ConnectedSpeaker]] = []
        server.onSpeakersChanged = { speakerUpdates.append($0) }   // main queue
        let port = try waitForPort(server)
        let peer = SecurePeer(port: port, hello: HelloMsg(deviceName: "Flooder", appVersion: "test"))
        defer { peer.cancel() }
        XCTAssertTrue(waitUntil { peer.received.map(\.typeByte).contains(2) })

        // Six pings in one write: t = 0 echoed, 100 and 200 ignored, 300 echoed, 400 and 500
        // ignored. Then one more at 600: echoed, and since it comes after the others on the same
        // connection, the ones dropped before it have certainly been seen.
        peer.send((1...6).map { WireMessage.ping($0) })
        peer.send([.ping(7)])
        XCTAssertTrue(waitUntil { peer.received.contains(.ping(7)) })
        let echoes = peer.received.compactMap { message -> Int64? in
            if case .ping(let t) = message { return t } else { return nil }
        }
        XCTAssertEqual(echoes, [1, 4, 7])
        XCTAssertFalse(peer.isClosed, "ignored, not a protocol error")

        // The same for status (its own limit): only statuses 0 and 3 of the burst, then 6.
        let statuses = (0...6).map { i in
            StatusMsg(clockSynced: true, clockRttMs: 1, clockJitterMs: 0, syncErrorMs: 0, playing: true, bufferedMs: 0,
                      underruns: UInt64(i), channelMode: .stereo, volume: 1, trimMs: 0, outputDevice: "Out",
                      outputLatencyMs: 0)
        }
        peer.send(statuses.prefix(6).map { WireMessage.status($0) })
        peer.send([.status(statuses[6])])
        XCTAssertTrue(waitUntil { speakerUpdates.last?.first?.status == statuses[6] })
        XCTAssertEqual(speakerUpdates.compactMap { $0.first?.status?.underruns }, [0, 3, 6],
                       "one onSpeakersChanged per status acted on")
        XCTAssertEqual(server.speakers.first?.status, statuses[6])
    }

    func testReconnectingPendingSpeakerKeepsItsPlaceInTheList() throws {
        let server = try makeServer(ring: RingBuffer()) { $0.requiresApproval = true }
        var pendingUpdates: [[PendingSpeaker]] = []
        server.onPendingChanged = { pendingUpdates.append($0) }   // main queue
        let port = try waitForPort(server)
        let (a, b, c) = (IdentityKey.generate(), IdentityKey.generate(), IdentityKey.generate())

        let (first, firstRecorder) = makeClient(name: "a", identity: a)
        first.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [a.fingerprint] })
        let oldCode = try XCTUnwrap(server.pendingSpeakers.first?.code)
        let (other, _) = makeClient(name: "b", identity: b)
        other.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [a.fingerprint, b.fingerprint] })

        // A reconnects: the new connection replaces the old one, and its row comes back where it
        // was, with the new connection's code.
        let (again, againRecorder) = makeClient(name: "a", identity: a)
        again.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { firstRecorder.read { $0.byes == ["replaced by a newer connection"] } })
        let newCode = try XCTUnwrap(waitFor { againRecorder.read { $0.codes.first } })
        XCTAssertTrue(waitUntil {
            server.pendingSpeakers.map(\.id) == [a.fingerprint, b.fingerprint] && server.pendingSpeakers.first?.code == newCode
        }, "\(server.pendingSpeakers)")
        XCTAssertNotEqual(newCode, oldCode, "fresh nonces (equal only by a 10^-6 chance)")
        XCTAssertTrue(waitUntil { pendingUpdates.last?.map(\.id) == [a.fingerprint, b.fingerprint] })
        XCTAssertFalse(pendingUpdates.contains { $0.map(\.id) == [b.fingerprint, a.fingerprint] }, "never listed below B")

        // A new key goes to the bottom.
        let (late, _) = makeClient(name: "c", identity: c)
        late.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [a.fingerprint, b.fingerprint, c.fingerprint] })
    }

    func testRefusedReconnectionLeavesTheListedSpeakerAlone() throws {
        let server = try makeServer(ring: RingBuffer()) {
            $0.requiresApproval = true
            $0.maxPendingSpeakers = 1
            $0.pairingAttemptBurst = 2
            $0.pairingAttemptInterval = 60   // no refill during the test
        }
        let port = try waitForPort(server)
        let key = IdentityKey.generate()
        let (first, firstRecorder) = makeClient(name: "a", identity: key)
        first.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.id) == [key.fingerprint] })

        // The held list is full, but only with this key's own row, which a reconnection replaces:
        // admitted, and it spends the second (last) exchange of the budget — only one.
        let (second, secondRecorder) = makeClient(name: "a", identity: key)
        second.connect(to: Self.endpoint(port))
        XCTAssertTrue(waitUntil { firstRecorder.read { $0.byes == ["replaced by a newer connection"] } })
        let code = try XCTUnwrap(waitFor { secondRecorder.read { $0.codes.first } })
        XCTAssertTrue(waitUntil { server.pendingSpeakers.map(\.code) == [code] })
        let listed = server.pendingSpeakers

        // The budget is spent: a third connection with the key is refused, and nothing else
        // happens — the listed connection and its row and code stay.
        let hello = HelloMsg(deviceName: "Speaker a", appVersion: "test")
        let third = SecurePeer(port: port, identity: key, hello: hello)
        defer { third.cancel() }
        XCTAssertTrue(waitUntil { third.isClosed })
        XCTAssertEqual(third.received, [.bye("too many pairing attempts")])
        // Another key finds the held list full.
        let stranger = SecurePeer(port: port, hello: hello)
        defer { stranger.cancel() }
        XCTAssertTrue(waitUntil { stranger.isClosed })
        XCTAssertEqual(stranger.received, [.bye("too many pending")])

        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(server.pendingSpeakers, listed)
        secondRecorder.read { r in
            XCTAssertNil(r.failure)
            XCTAssertEqual(r.byes, [])
            XCTAssertEqual(r.states, [.connecting, .connected])
        }
        server.approve(fingerprint: key.fingerprint)
        XCTAssertTrue(waitUntil { secondRecorder.read { $0.welcome != nil } }, "still there to be admitted")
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

    private func makeServer(ring: RingBuffer, pairingBudget: PairingBudget = PairingBudget(),
                            configure: (HostServer) -> Void = { _ in }) throws -> HostServer {
        let server = HostServer(ring: ring, serviceName: "Loopback Host", sessionID: "session-1", timePort: 4242,
                                identity: .generate(), pairingBudget: pairingBudget)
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

    private func waitForPort(_ host: FakeHost, file: StaticString = #filePath, line: UInt = #line) throws -> UInt16 {
        XCTAssertTrue(waitUntil { host.port != nil }, "listener never became ready", file: file, line: line)
        return try XCTUnwrap(host.port, file: file, line: line)
    }

    /// A Speaker with its own key (a fresh one unless given) whose hello says "Speaker <name>"
    /// unless `hello` is given.
    private func makeClient(name: String, identity: IdentityKey = .generate(), proto: Int = wireProtocolVersion,
                            hello: HelloMsg? = nil) -> (SpeakerClient, ClientRecorder) {
        let queue = DispatchQueue(label: "test.speaker.\(name)")
        let hello = hello ?? HelloMsg(proto: proto, deviceName: "Speaker \(name)", appVersion: "test")
        let client = SpeakerClient(queue: queue, hello: hello, identity: identity)
        let recorder = ClientRecorder(queue: queue)
        client.onState = { recorder.record(state: $0) }
        client.onMessage = { recorder.record(message: $0) }
        client.onPairingCode = { recorder.record(code: $0) }
        client.onRawBytes = { recorder.record(raw: $0) }
        clients.append(client)
        return (client, recorder)
    }

    /// waitUntil for a value: the first non-nil result of `value`, or nil on timeout.
    private func waitFor<T>(timeout: TimeInterval = 5, _ value: () -> T?) -> T? {
        var result: T?
        _ = waitUntil(timeout: timeout) {
            result = value()
            return result != nil
        }
        return result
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
        /// onPairingCode calls.
        var codes: [String] = []
        /// `codes.count` when each `pending` arrived.
        var codesAtPending: [Int] = []
        /// Every byte read from the socket, before decryption (onRawBytes).
        var raw = Data()
        /// The decrypted samples of every audio chunk, in arrival order.
        var audio = Data()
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

    func record(code: String) {
        snapshot.codes.append(code)
    }

    func record(raw: Data) {
        snapshot.raw.append(raw)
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
        case .pending(let text):
            snapshot.pendings.append(text)
            snapshot.codesAtPending.append(snapshot.codes.count)
        case .ping(let value): snapshot.pings.append(value)
        case .audio(let chunk): record(chunk)
        case .hello, .status, .pairCommit, .pairNonce, .pairReveal: break   // kinds shows them, should any leak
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
        snapshot.audio.append(chunk.samples)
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

/// A hand-driven Speaker: real TCP and its own initiator SecureChannel, but it says `hello` (when
/// given) as soon as the handshake completes and otherwise only what the test sends. Records every
/// decrypted message until the connection closes.
private final class SecurePeer {
    private let connection: NWConnection
    private let channel: SecureChannel
    private let hello: HelloMsg?
    private let queue = DispatchQueue(label: "test.secure-peer")
    private var messages: [WireMessage] = []
    private var byes: [String] = []
    private var closed = false

    init(port: UInt16, identity: IdentityKey = .generate(), hello: HelloMsg?) {
        channel = SecureChannel(role: .initiator, identity: identity)
        self.hello = hello
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state, let first = try? self.channel.start() else { return }
            self.write(first)
        }
        connection.start(queue: queue)
        receive()
    }

    var received: [WireMessage] { queue.sync { messages } }
    var plaintextByes: [String] { queue.sync { byes } }
    var isClosed: Bool { queue.sync { closed } }
    var isEstablished: Bool { queue.sync { channel.isEstablished } }
    var handshakeHash: Data? { queue.sync { channel.handshakeHash } }

    /// Sealed (dropped before the handshake is done).
    func send(_ message: WireMessage) {
        send([message])
    }

    /// Sealed and written together, in one send.
    func send(_ messages: [WireMessage]) {
        queue.async {
            var records = Data()
            for message in messages {
                guard let record = try? self.channel.seal(message) else { return }
                records.append(record)
            }
            self.write(records)
        }
    }

    func cancel() {
        connection.cancel()
    }

    private func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                guard let events = try? self.channel.receive(data) else {
                    self.closed = true
                    self.connection.cancel()
                    return
                }
                for event in events {
                    switch event {
                    case .send(let bytes):
                        self.write(bytes)
                    case .established:
                        if let hello = self.hello, let record = try? self.channel.seal(.hello(hello)) {
                            self.write(record)
                        }
                    case .message(let message):
                        self.messages.append(message)
                    case .plaintextBye(let reason):
                        self.byes.append(reason)
                    case .legacyHello:
                        break
                    }
                }
            }
            if isComplete || error != nil {
                self.closed = true
            } else {
                self.receive()
            }
        }
    }
}

/// A scripted Host: accepts connections on loopback, runs a responder SecureChannel on each, sends
/// `greeting` (raw) the moment a connection arrives, and lets `script` answer every decrypted
/// message. Everything runs on its private queue.
private final class FakeHost {
    final class Link {
        let channel: SecureChannel
        let connection: NWConnection

        init(channel: SecureChannel, connection: NWConnection) {
            self.channel = channel
            self.connection = connection
        }

        /// Sealed. Call from `script` (the host's queue).
        func send(_ message: WireMessage) {
            guard let record = try? channel.seal(message) else { return }
            sendRaw(record)
        }

        func sendRaw(_ data: Data) {
            connection.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    let identity = IdentityKey.generate()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.fake-host")
    private let greeting: Data?
    private let script: (WireMessage, Link) -> Void
    private var links: [Link] = []
    private var messages: [WireMessage] = []

    init(greeting: Data? = nil, script: @escaping (WireMessage, Link) -> Void = { _, _ in }) throws {
        self.greeting = greeting
        self.script = script
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let link = Link(channel: SecureChannel(role: .responder, identity: self.identity), connection: connection)
            self.links.append(link)
            connection.start(queue: self.queue)
            if let greeting = self.greeting { link.sendRaw(greeting) }
            self.receive(on: link)
        }
        listener.start(queue: queue)
    }

    var port: UInt16? { queue.sync { listener.port.map(\.rawValue).flatMap { $0 == 0 ? nil : $0 } } }
    /// Every decrypted message from every connection, in arrival order.
    var received: [WireMessage] { queue.sync { messages } }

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
                    case .send(let bytes): link.sendRaw(bytes)
                    case .message(let message):
                        self.messages.append(message)
                        self.script(message, link)
                    case .established, .plaintextBye, .legacyHello: break
                    }
                }
            }
            if !isComplete && error == nil {
                self.receive(on: link)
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

/// HostServer.uptimeNs for tests: stands still unless advanced, or moves on by `step` ns every
/// time it is read. Thread-safe (the server reads it on its queue).
private final class FakeUptime {
    private let lock = NSLock()
    private var now: UInt64 = 1_000_000_000_000
    private let step: UInt64

    init(step: UInt64 = 0) { self.step = step }

    func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let value = now
        now += step
        return value
    }

    func advance(seconds: Double) {
        lock.lock()
        now += UInt64(seconds * 1e9)
        lock.unlock()
    }
}
