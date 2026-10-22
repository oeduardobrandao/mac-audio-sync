import CoreAudio
import XCTest
@testable import MacAudioSyncKit

/// AppModel with a virtual output (no sound) and an ephemeral host port. Models stay in the Host
/// role: the Speaker role starts a Bonjour browse.
@MainActor
final class AppModelTests: XCTestCase {
    private var models: [AppModel] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for model in models {
            let done = expectation(description: "shutdown")
            model.shutdown { done.fulfill() }
            await fulfillment(of: [done], timeout: 5)
        }
        models = []
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
        try await super.tearDown()
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "AppModelTests.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeModel(_ defaults: UserDefaults? = nil) -> AppModel {
        let model = AppModel(defaults: defaults ?? freshDefaults(), outputBackend: .virtual(wavURL: nil),
                             hostTCPPort: 0, hostServiceName: "AppModelTests \(UUID().uuidString.prefix(8))")
        model.advertisesHost = false
        models.append(model)
        return model
    }

    /// Spins the main run loop until `condition` holds (main-queue callbacks need it).
    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    // MARK: Hosting lifecycle

    func testStopHostingReturnsAtOnceAndRestartWaitsForTheStop() throws {
        let model = makeModel()
        model.selectedSource = .clicks
        model.startHosting()
        XCTAssertTrue(model.isHosting)
        let first = try XCTUnwrap(model.hostEngine)

        let started = Date()
        model.stopHosting()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.15, "the graceful stop must not run on main")
        XCTAssertFalse(model.isHosting)
        XCTAssertTrue(model.isStopping)
        XCTAssertNil(model.hostEngine)
        XCTAssertEqual(model.activeSource, .none)
        XCTAssertTrue(model.speakers.isEmpty)

        // Starting again while the old engine still holds the output is deferred, not dropped.
        model.startHosting()
        XCTAssertFalse(model.isHosting)
        waitUntil("the deferred start") { model.isHosting }
        XCTAssertFalse(model.isStopping)
        let second = try XCTUnwrap(model.hostEngine)
        XCTAssertFalse(first === second)
        waitUntil("the clicks source") { model.activeSource == .clicks }
    }

    func testShutdownStopsTheHostThenTheOutput() throws {
        let model = makeModel()
        model.startHosting()
        XCTAssertTrue(model.needsGracefulShutdown)
        XCTAssertTrue(model.output.isRunning)

        let done = expectation(description: "shutdown")
        model.shutdown { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertNil(model.hostEngine)
        XCTAssertFalse(model.output.isRunning)
        XCTAssertFalse(model.needsGracefulShutdown)
        // Idempotent; hosting can't start again.
        let again = expectation(description: "second shutdown")
        model.shutdown { again.fulfill() }
        wait(for: [again], timeout: 1)
        model.startHosting()
        XCTAssertFalse(model.isHosting)
    }

    // MARK: Mute ownership

    func testUserMuteIsTheOnlyThingThatDrivesOutputMuted() throws {
        let model = makeModel()
        model.muted = true
        model.playLocally = false
        model.startHosting()
        let engine = try XCTUnwrap(model.hostEngine)
        XCTAssertTrue(model.output.muted)

        // "Also play on this Mac" back on must not un-mute, not even for a moment.
        model.playLocally = true
        XCTAssertTrue(model.output.muted)
        engine.queue.sync {}
        XCTAssertTrue(model.output.muted)

        XCTAssertFalse(model.output.playbackSuppressed)

        model.muted = false
        XCTAssertFalse(model.output.muted)
        // Local playback off goes through HostEngine (playbackSuppressed), never the user's Mute.
        model.playLocally = false
        engine.queue.sync {}
        XCTAssertFalse(model.output.muted)
        XCTAssertTrue(model.output.playbackSuppressed)
        XCTAssertFalse(model.muted)

        // Stopping hands the output back unsuppressed (e.g. for the Speaker role).
        model.stopHosting()
        waitUntil("the stop") { !model.isStopping }
        XCTAssertFalse(model.output.playbackSuppressed)
        XCTAssertFalse(model.output.muted)
    }

    // MARK: System audio

    func testCaptureLossShowsInterruptedAndRestartRecovers() throws {
        guard SystemAudioSource.isSupported else { throw XCTSkip("system audio needs macOS 14.2") }
        let model = makeModel()
        let source = model.systemAudioSource
        let failing = FailSwitch()
        var captures: [StubTapCapture] = []
        source.runsTimer = false
        source.rebuildRetryDelay = .milliseconds(10)
        source.makeCapture = { _, _ in
            if failing.on { throw SystemAudioError.aggregateDeviceFailed(-1) }
            let capture = StubTapCapture()
            captures.append(capture)
            return capture
        }
        model.selectedSource = .systemAudio
        model.startHosting()
        let engine = try XCTUnwrap(model.hostEngine)
        waitUntil("capture") { model.systemAudioCapturing }
        XCTAssertFalse(model.systemAudioInterrupted)
        XCTAssertNil(model.lastError)

        // The capture's layout breaks and no rebuild succeeds: the capture is lost.
        failing.on = true
        captures.last?.layoutMismatches = 1
        engine.queue.sync { source.tick() }
        waitUntil("the loss to show") { model.systemAudioInterrupted }
        XCTAssertFalse(model.systemAudioCapturing)
        XCTAssertEqual(model.activeSource, .systemAudio, "the engine still runs the (recoverable) source")
        XCTAssertNotNil(model.systemAudioStopReason)
        XCTAssertEqual(model.lastError, model.systemAudioStopReason)
        XCTAssertFalse(model.isProducingAudio)

        // Restart Capture works again: the UI and the banner follow.
        failing.on = false
        model.restartSystemAudio()
        waitUntil("capture again") { model.systemAudioCapturing }
        XCTAssertFalse(model.systemAudioInterrupted)
        XCTAssertNil(model.systemAudioStopReason)
        XCTAssertNil(model.lastError)
    }

    // MARK: Error banner

    func testErrorClearsOnlyWhenTheSameOperationLaterSucceeds() {
        let model = makeModel()
        model.report("Audio output could not start", .output)
        model.startOutput() // the virtual output is running: success
        XCTAssertNil(model.lastError)

        model.report("Could not tap system audio", .source)
        model.startOutput()
        XCTAssertEqual(model.lastError, "Could not tap system audio", "an unrelated success keeps the message")

        model.report("Could not start hosting", .hosting)
        model.selectedSource = .clicks
        model.startHosting()
        XCTAssertNil(model.lastError)

        model.report("Could not tap system audio", .source)
        model.selectedSource = .files
        model.selectedSource = .clicks // re-activates the clicks source: confirmed asynchronously
        waitUntil("the source confirmation") { model.lastError == nil }
        XCTAssertEqual(model.activeSource, .clicks)
    }

    // MARK: Approval

    func testApprovalSettingsPersistAndCanBeForgotten() throws {
        let defaults = freshDefaults()
        let model = makeModel(defaults)
        XCTAssertTrue(model.requireApproval, "asking is the default")
        XCTAssertTrue(model.approvedSpeakers.isEmpty)

        model.requireApproval = false
        model.allow(PendingSpeaker(id: "dev-1", name: "Kitchen", address: "10.0.0.2"))
        model.allow(PendingSpeaker(id: "dev-2", name: "Desk", address: "10.0.0.3"))
        XCTAssertEqual(model.approvedSpeakers, ["dev-1": "Kitchen", "dev-2": "Desk"])

        let reopened = makeModel(defaults)
        XCTAssertFalse(reopened.requireApproval)
        XCTAssertEqual(reopened.approvedSpeakers, ["dev-1": "Kitchen", "dev-2": "Desk"])

        // The engine gets both before it starts, and follows later changes.
        reopened.startHosting()
        let engine = try XCTUnwrap(reopened.hostEngine)
        XCTAssertFalse(engine.requiresApproval)
        XCTAssertEqual(engine.approvedDeviceIDs, ["dev-1", "dev-2"])
        reopened.requireApproval = true
        XCTAssertTrue(engine.requiresApproval)

        reopened.forgetApprovedSpeaker(id: "dev-1")
        XCTAssertEqual(reopened.approvedSpeakers, ["dev-2": "Desk"])
        XCTAssertEqual(engine.approvedDeviceIDs, ["dev-2"])
        reopened.allow(PendingSpeaker(id: "dev-3", name: "Den", address: "10.0.0.4"))
        XCTAssertEqual(engine.approvedDeviceIDs, ["dev-2", "dev-3"])
        reopened.forgetAllApprovedSpeakers()
        XCTAssertTrue(reopened.approvedSpeakers.isEmpty)
        XCTAssertEqual(engine.approvedDeviceIDs, [])
        XCTAssertTrue(makeModel(defaults).approvedSpeakers.isEmpty)
    }

    func testReachabilityIsPublishedWhileHosting() {
        let model = makeModel()
        model.startHosting()
        waitUntil("the listening port") { model.listeningPort != nil }
        XCTAssertNotEqual(model.listeningPort, 0)
        XCTAssertEqual(model.hostEndpoints.count, model.localAddresses.count)
        XCTAssertNil(model.advertisedName, "not advertising in tests")
        XCTAssertFalse(model.discoveryUnavailable, "registration gets a grace period")
        waitUntil("the missing Bonjour name to be reported", timeout: 6) { model.discoveryUnavailable }
        model.stopHosting()
        XCTAssertNil(model.listeningPort)
        XCTAssertFalse(model.discoveryUnavailable)
        XCTAssertTrue(model.hostEndpoints.isEmpty)
    }

    func testDeclinedReasonIsRecognized() {
        XCTAssertTrue(AppModel.isDeclined("Studio declined this Mac"))
        XCTAssertTrue(AppModel.isDeclined("Host ended the session: not accepted"))
        XCTAssertFalse(AppModel.isDeclined("Host ended the session: host stopped"))
        XCTAssertFalse(AppModel.isDeclined("Connection closed"))
    }
}

// MARK: - Pure helpers

final class SpeakerHealthTests: XCTestCase {
    private func status(synced: Bool = true, playing: Bool, errorMs: Double = 0, bufferedMs: Double = 0,
                        underruns: UInt64 = 0) -> StatusMsg {
        StatusMsg(clockSynced: synced, clockRttMs: 2, clockJitterMs: 0.1, syncErrorMs: errorMs, playing: playing,
                  bufferedMs: bufferedMs, underruns: underruns, channelMode: .stereo, volume: 1, trimMs: 0,
                  outputDevice: "Test", outputLatencyMs: 5)
    }

    func testStarvedSpeakerIsNeverGreen() {
        // What a starving Speaker reports: not playing, error 0, buffer 0, underruns rising.
        let starved = status(playing: false, underruns: 839)
        for producing in [false, true] {
            let health = SpeakerHealth(status: starved, recentDropouts: true, hostProducing: producing)
            XCTAssertEqual(health, .noAudio)
            XCTAssertEqual(health.badge.level, .bad)
        }
        let summary = StatusSummary(hosting: true, stopping: false,
                                    speakers: [SpeakerHealth(status: starved, recentDropouts: true, hostProducing: true)])
        XCTAssertEqual(summary.health, .bad)
        XCTAssertFalse(summary.text.contains("in sync"), summary.text)
        XCTAssertTrue(summary.text.contains("1 without audio"), summary.text)
    }

    func testNotPlayingIsNotGreen() {
        let idle = status(playing: false)
        XCTAssertEqual(SpeakerHealth(status: idle, recentDropouts: false, hostProducing: false), .ready)
        XCTAssertEqual(SpeakerHealth(status: idle, recentDropouts: false, hostProducing: false).badge.level, .idle)
        XCTAssertEqual(SpeakerHealth(status: idle, recentDropouts: false, hostProducing: true), .waitingForAudio)
        XCTAssertEqual(SpeakerHealth(status: idle, recentDropouts: false, hostProducing: true).badge.level, .warning)
        XCTAssertEqual(SpeakerHealth(status: nil, recentDropouts: false, hostProducing: true), .connecting)
        XCTAssertEqual(SpeakerHealth(status: status(synced: false, playing: false), recentDropouts: false,
                                     hostProducing: true), .syncingClock)
    }

    func testPlayingSpeakers() {
        let good = SpeakerHealth(status: status(playing: true, errorMs: -0.3, bufferedMs: 2_900),
                                 recentDropouts: false, hostProducing: true)
        XCTAssertEqual(good, .playing(errorMs: 0.3))
        XCTAssertEqual(good.badge.text, "In sync")
        XCTAssertEqual(good.badge.level, .good)

        let dropouts = SpeakerHealth(status: status(playing: true, errorMs: 0.3, bufferedMs: 2_900),
                                     recentDropouts: true, hostProducing: true)
        XCTAssertEqual(dropouts, .dropouts)
        XCTAssertEqual(dropouts.badge.level, .warning)

        let low = SpeakerHealth(status: status(playing: true, errorMs: 0.3, bufferedMs: 4),
                                recentDropouts: false, hostProducing: true)
        XCTAssertEqual(low, .lowBuffer)

        let off = SpeakerHealth(status: status(playing: true, errorMs: 7, bufferedMs: 300),
                                recentDropouts: false, hostProducing: true)
        XCTAssertEqual(off.badge.level, .bad)
    }

    func testHostSummary() {
        XCTAssertEqual(StatusSummary(hosting: false, stopping: false, speakers: []).text, "Not hosting")
        XCTAssertEqual(StatusSummary(hosting: false, stopping: true, speakers: []).text, "Stopping…")
        XCTAssertEqual(StatusSummary(hosting: true, stopping: false, speakers: []).text, "Hosting · 0 speakers")

        let synced = StatusSummary(hosting: true, stopping: false,
                                   speakers: [.playing(errorMs: 0.2), .playing(errorMs: 0.6)])
        XCTAssertEqual(synced.text, "Hosting · 2 speakers · in sync")
        XCTAssertEqual(synced.health, .good)

        let mixed = StatusSummary(hosting: true, stopping: false, speakers: [.playing(errorMs: 0.2), .waitingForAudio])
        XCTAssertEqual(mixed.health, .warning)
        XCTAssertFalse(mixed.text.contains("in sync"), mixed.text)

        let shaky = StatusSummary(hosting: true, stopping: false, speakers: [.playing(errorMs: 0.2), .dropouts])
        XCTAssertEqual(shaky.text, "Hosting · 2 speakers · 1 with dropouts")

        let idle = StatusSummary(hosting: true, stopping: false, speakers: [.ready])
        XCTAssertEqual(idle.text, "Hosting · 1 speaker · ready")
    }

    func testSpeakerSummary() {
        var s = SpeakerStatus(connection: .connected, clockSynced: false)
        s.awaitingApproval = true
        let waiting = StatusSummary(speaker: s, hostName: "Studio", connectionRequested: true, declinedBy: nil,
                                    hasDropouts: false)
        XCTAssertEqual(waiting.text, "Waiting for Studio to accept this Mac…")
        XCTAssertEqual(waiting.health, .warning)

        let declined = StatusSummary(speaker: SpeakerStatus(), hostName: "host", connectionRequested: false,
                                     declinedBy: "Studio", hasDropouts: false)
        XCTAssertEqual(declined.text, "Studio didn't accept this Mac")
        XCTAssertEqual(declined.health, .bad)

        let synced = SpeakerStatus(connection: .connected, hostName: "Studio", clockSynced: true)
        let starving = StatusSummary(speaker: synced, hostName: "Studio", connectionRequested: true, declinedBy: nil,
                                     hasDropouts: true)
        XCTAssertEqual(starving.health, .bad)
        XCTAssertTrue(starving.text.contains("no audio"), starving.text)

        var scheduled = synced
        scheduled.nowPlaying = NowPlayingDisplay(source: .files, isPlaying: true, title: "Song", artist: nil,
                                                 positionSec: 12, durationSec: 200)
        let starting = StatusSummary(speaker: scheduled, hostName: "Studio", connectionRequested: true,
                                     declinedBy: nil, hasDropouts: false)
        XCTAssertEqual(starting.health, .warning)

        let ready = StatusSummary(speaker: synced, hostName: "Studio", connectionRequested: true, declinedBy: nil,
                                  hasDropouts: false)
        XCTAssertEqual(ready.text, "Connected to Studio · ready")
        XCTAssertNotEqual(ready.health, .good)
    }
}

final class UnderrunTrackerTests: XCTestCase {
    func testIncreasesStayFlaggedForTheWindow() {
        var tracker = UnderrunTracker()
        let s: Int64 = 1_000_000_000
        tracker.record(id: "a", underruns: 500, nowNs: 10 * s) // baseline: old underruns don't count
        XCTAssertFalse(tracker.hasRecentIncrease(id: "a", nowNs: 10 * s))

        tracker.record(id: "a", underruns: 593, nowNs: 11 * s)
        XCTAssertTrue(tracker.hasRecentIncrease(id: "a", nowNs: 11 * s))
        tracker.record(id: "a", underruns: 593, nowNs: 12 * s)
        XCTAssertTrue(tracker.hasRecentIncrease(id: "a", nowNs: 12 * s), "still flagged after a quiet report")
        XCTAssertEqual(tracker.recentIncreases(nowNs: 12 * s), ["a"])
        XCTAssertFalse(tracker.hasRecentIncrease(id: "a", nowNs: 11 * s + UnderrunTracker.recentWindowNs + 1))

        // A new session restarts the counter: a new baseline, not an increase.
        tracker.record(id: "b", underruns: 40, nowNs: 20 * s)
        tracker.record(id: "b", underruns: 0, nowNs: 21 * s)
        XCTAssertFalse(tracker.hasRecentIncrease(id: "b", nowNs: 21 * s))
        tracker.record(id: "b", underruns: 3, nowNs: 22 * s)
        XCTAssertTrue(tracker.hasRecentIncrease(id: "b", nowNs: 22 * s))

        tracker.retain(ids: ["a"])
        XCTAssertFalse(tracker.hasRecentIncrease(id: "b", nowNs: 22 * s))
    }
}

final class LocalAddressesTests: XCTestCase {
    private let up = UInt32(IFF_UP | IFF_RUNNING)

    func testOnlyLANAddressesEthernetAndWiFiFirst() {
        let interfaces: [LocalAddresses.Interface] = [
            .init(name: "lo0", address: "127.0.0.1", flags: up | UInt32(IFF_LOOPBACK)),
            .init(name: "bridge100", address: "192.168.64.1", flags: up),
            .init(name: "en10", address: "10.0.0.7", flags: up),
            .init(name: "utun3", address: "10.8.0.2", flags: up | UInt32(IFF_POINTOPOINT)),
            .init(name: "en1", address: "172.16.0.9", flags: UInt32(IFF_UP)), // not running
            .init(name: "en5", address: "169.254.3.3", flags: up),           // link-local
            .init(name: "en0", address: "192.168.1.20", flags: up),
            .init(name: "en2", address: "192.168.1.20", flags: up),          // duplicate
        ]
        XCTAssertEqual(LocalAddresses.usable(interfaces), ["192.168.1.20", "10.0.0.7", "192.168.64.1"])
        XCTAssertEqual(LocalAddresses.endpoints(addresses: ["192.168.1.20", "10.0.0.7"], port: 52740),
                       ["192.168.1.20:52740", "10.0.0.7:52740"])
    }

    func testThisMacsAddressesAreIPv4AndNotLoopback() {
        for address in LocalAddresses.ipv4() {
            XCTAssertFalse(address.hasPrefix("127."), address)
            var parsed = in_addr()
            XCTAssertEqual(inet_pton(AF_INET, address, &parsed), 1, address)
        }
    }

    func testReachabilityText() {
        XCTAssertEqual(HostReachability.text(port: nil, endpoints: []), "Opening a network port…")
        XCTAssertEqual(HostReachability.text(port: 52740, endpoints: ["192.168.1.20:52740"]),
                       "Speakers can connect to 192.168.1.20:52740")
        XCTAssertEqual(HostReachability.text(port: 52740, endpoints: ["192.168.1.20:52740", "10.0.0.7:52740"]),
                       "Speakers can connect to 192.168.1.20:52740 (or 10.0.0.7:52740)")
        XCTAssertTrue(HostReachability.text(port: 52740, endpoints: []).contains("No network"))
    }
}

// MARK: - System audio stubs

private final class FailSwitch {
    var on = false
}

/// A capture that never delivers; `layoutMismatches` makes the source rebuild it.
private final class StubTapCapture: TapCaptureSession {
    var layoutMismatches: UInt64 = 0
    var outputDevice: AudioDeviceID { 0 }
    var outputRate: Double { 48_000 }
    var nominalRate: Double { 48_000 }
    func snapshot() -> TapSnapshot { TapSnapshot(count: 0, latest: nil, start: nil, layoutMismatches: layoutMismatches) }
    func detach() {}
    func stop() {}
    func isHealthy(hasDelivered: Bool) -> Bool { true }
    func otherProcessesPlaying() -> Bool { false }
}
