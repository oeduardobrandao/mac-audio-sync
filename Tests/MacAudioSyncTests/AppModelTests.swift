import CoreAudio
import XCTest
@testable import MacAudioSyncKit

/// AppModel with a virtual output (no sound), an ephemeral host port and a key that never touches
/// the keychain. Models start in the Host role; the tests that switch to the Speaker role turn its
/// Bonjour browse off first.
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

    private func makeModel(_ defaults: UserDefaults? = nil,
                           identityStore: IdentityStore = EphemeralIdentityStore()) -> AppModel {
        let model = AppModel(defaults: defaults ?? freshDefaults(), outputBackend: .virtual(wavURL: nil),
                             hostTCPPort: 0, hostServiceName: "AppModelTests \(UUID().uuidString.prefix(8))",
                             identityStore: identityStore)
        model.advertisesHost = false
        model.browsesForHosts = false
        models.append(model)
        return model
    }

    /// A model in the Speaker role (no Bonjour browse).
    private func makeSpeakerModel() -> AppModel {
        let model = makeModel()
        model.role = .speaker
        return model
    }

    /// What the Host's user does: the row is listed (as the engine would publish it), then allowed.
    /// allow() only acts on a row that is listed with the same code.
    private func allowListed(_ model: AppModel, _ speaker: PendingSpeaker) {
        model.pendingChanged(model.pendingSpeakers + [speaker])
        model.allow(speaker)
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
        XCTAssertTrue(first.pairingBudget === second.pairingBudget, "a restart doesn't refill the pairing budget")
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

    // MARK: Approval (pairing)

    func testPairedSpeakersPersistByFingerprintAndCanBeForgotten() throws {
        let defaults = freshDefaults()
        let model = makeModel(defaults)
        XCTAssertTrue(model.requireApproval, "asking is the default")
        XCTAssertTrue(model.pairedSpeakers.isEmpty)

        let kitchen = IdentityKey.generate().fingerprint
        let desk = IdentityKey.generate().fingerprint
        let den = IdentityKey.generate().fingerprint
        model.requireApproval = false
        allowListed(model, PendingSpeaker(fingerprint: kitchen, name: "Kitchen", address: "10.0.0.2", code: "111 111"))
        allowListed(model, PendingSpeaker(fingerprint: desk, name: "Desk", address: "10.0.0.3", code: "222 222"))
        XCTAssertEqual(model.pairedSpeakers, [kitchen: "Kitchen", desk: "Desk"])
        XCTAssertEqual(defaults.dictionary(forKey: "pairedSpeakers") as? [String: String],
                       [kitchen: "Kitchen", desk: "Desk"])

        let reopened = makeModel(defaults)
        XCTAssertFalse(reopened.requireApproval)
        XCTAssertEqual(reopened.pairedSpeakers, [kitchen: "Kitchen", desk: "Desk"])

        // The engine gets both before it starts, and follows later changes.
        reopened.startHosting()
        let engine = try XCTUnwrap(reopened.hostEngine)
        XCTAssertFalse(engine.requiresApproval)
        XCTAssertEqual(engine.approvedKeys, [kitchen, desk])
        reopened.requireApproval = true
        XCTAssertTrue(engine.requiresApproval)

        reopened.forgetPairedSpeaker(fingerprint: kitchen)
        XCTAssertEqual(reopened.pairedSpeakers, [desk: "Desk"])
        XCTAssertEqual(engine.approvedKeys, [desk])
        allowListed(reopened, PendingSpeaker(fingerprint: den, name: "Den", address: "10.0.0.4", code: "333 333"))
        XCTAssertEqual(engine.approvedKeys, [desk, den])
        reopened.forgetAllPairedSpeakers()
        XCTAssertTrue(reopened.pairedSpeakers.isEmpty)
        XCTAssertEqual(engine.approvedKeys, [])
        XCTAssertTrue(makeModel(defaults).pairedSpeakers.isEmpty)
    }

    func testOldDeviceIDApprovalsAreRemovedNotMigrated() {
        let defaults = freshDefaults()
        let paired = IdentityKey.generate().fingerprint
        // What the consent-only version stored: self-reported device IDs, which anyone could copy.
        defaults.set(["9F2C-device-id": "Kitchen"], forKey: "approvedSpeakers")
        defaults.set([paired: "Desk", "not-a-fingerprint": "Garage", paired.uppercased(): "Shouty"],
                     forKey: "pairedSpeakers")

        let model = makeModel(defaults)
        XCTAssertNil(defaults.object(forKey: "approvedSpeakers"), "the old key is removed on load")
        XCTAssertEqual(model.pairedSpeakers, [paired: "Desk"], "only real key fingerprints are kept")

        model.startHosting()
        XCTAssertEqual(model.hostEngine?.approvedKeys, [paired])
    }

    func testIdentityIsLoadedOnceAndOnlyWhenFirstNeeded() throws {
        let store = CountingIdentityStore()
        let model = makeModel(identityStore: store)
        XCTAssertEqual(store.loads, 0, "never in init: the keychain may ask the user first")
        XCTAssertNil(model.identityFingerprint)
        XCTAssertNil(model.shortIdentityFingerprint)

        // Entering the Speaker role doesn't need the key yet; only connecting does.
        model.role = .speaker
        XCTAssertEqual(store.loads, 0)
        XCTAssertNil(model.session, "the session comes with the first connection")
        model.role = .host
        XCTAssertEqual(store.loads, 0)

        model.startHosting()
        XCTAssertEqual(store.loads, 1)
        let engine = try XCTUnwrap(model.hostEngine)
        XCTAssertEqual(engine.identityFingerprint, store.key.fingerprint)
        XCTAssertEqual(model.identityFingerprint, store.key.fingerprint)
        XCTAssertEqual(model.shortIdentityFingerprint, KeyFingerprint.short(store.key.fingerprint))

        model.stopHosting()
        model.startHosting()
        waitUntil("the restarted Host") { model.isHosting }
        XCTAssertEqual(store.loads, 1, "loaded once per launch")
        XCTAssertEqual(model.hostEngine?.identityFingerprint, store.key.fingerprint)

        // Connecting as a Speaker uses the same key.
        model.role = .speaker
        model.manualAddress = "127.0.0.1:9"
        model.connectManually()
        let session = try XCTUnwrap(model.session)
        XCTAssertEqual(session.identity.fingerprint, store.key.fingerprint)
        XCTAssertEqual(store.loads, 1)
        model.disconnect()
    }

    func testPairingWithACodeOnBothScreensThenAllowAndDeny() throws {
        let host = makeModel()
        host.selectedSource = .clicks
        host.startHosting()
        waitUntil("the listening port") { host.listeningPort != nil }
        let address = "127.0.0.1:\(try XCTUnwrap(host.listeningPort))"

        // A new Mac: held, with the same code on both screens.
        let speaker = makeSpeakerModel()
        speaker.manualAddress = address
        speaker.connectManually()
        waitUntil("the Host to hold the Speaker") { !host.pendingSpeakers.isEmpty }
        waitUntil("the Speaker's code") { speaker.speakerStatus.pairingCode != nil }
        let pending = try XCTUnwrap(host.pendingSpeakers.first)
        XCTAssertEqual(pending.fingerprint, speaker.identityFingerprint, "held by the key the handshake proved")
        XCTAssertTrue(speaker.speakerStatus.awaitingApproval)
        XCTAssertEqual(speaker.speakerStatus.pairingCode, pending.code)
        XCTAssertEqual(pending.code.count, 7, pending.code)
        waitUntil("the Host key on the Speaker") { speaker.speakerStatus.hostFingerprint != nil }
        XCTAssertEqual(speaker.speakerStatus.hostFingerprint, host.identityFingerprint)

        // A confirmation naming another code (the row changed since) does nothing at all.
        let digit = pending.code.first == "1" ? "2" : "1"
        host.allow(PendingSpeaker(fingerprint: pending.fingerprint, name: pending.name, address: pending.address,
                                  code: digit + pending.code.dropFirst()))
        XCTAssertTrue(host.pairedSpeakers.isEmpty)
        XCTAssertEqual(host.hostEngine?.approvedKeys, [])
        XCTAssertEqual(host.pendingSpeakers, [pending])

        // Allow pairs it: remembered by key, and it plays.
        host.allow(pending)
        XCTAssertEqual(host.pairedSpeakers, [pending.fingerprint: pending.name])
        waitUntil("the Speaker to join") { host.speakers.map(\.fingerprint) == [pending.fingerprint] }
        waitUntil("the Speaker's session") { speaker.speakerStatus.hostName != nil }
        XCTAssertFalse(speaker.speakerStatus.awaitingApproval)
        XCTAssertNil(speaker.speakerStatus.pairingCode, "the code is gone once the Host has accepted")
        XCTAssertNil(speaker.declinedBy)

        // Another Mac is denied: an authenticated decline, so it stops for good.
        let other = makeSpeakerModel()
        other.manualAddress = address
        other.connectManually()
        let otherKey = try XCTUnwrap(other.identityFingerprint)
        XCTAssertNotEqual(otherKey, pending.fingerprint)
        waitUntil("the second Speaker to be held") { host.pendingSpeakers.map(\.fingerprint) == [otherKey] }
        let denied = try XCTUnwrap(host.pendingSpeakers.first)
        waitUntil("the second Speaker's code") { other.speakerStatus.pairingCode == denied.code }
        host.deny(denied)
        waitUntil("the decline") { other.declinedBy != nil }
        XCTAssertEqual(other.declinedBy, address)
        XCTAssertNil(other.connectedHost)
        XCTAssertEqual(host.pairedSpeakers.count, 1, "deny remembers nothing")
    }

    func testAllowOnlyActsOnTheCodeStillListed() {
        let model = makeModel()
        let key = IdentityKey.generate().fingerprint
        let confirmed = PendingSpeaker(fingerprint: key, name: "Kitchen", address: "10.0.0.2", code: "111 111")
        model.pendingChanged([confirmed])
        // The Speaker reconnected while the confirmation was up: same key, a code nobody compared.
        let fresh = PendingSpeaker(fingerprint: key, name: "Kitchen", address: "10.0.0.2", code: "222 222")
        model.pendingChanged([fresh])
        model.allow(confirmed)
        XCTAssertTrue(model.pairedSpeakers.isEmpty)
        XCTAssertEqual(model.pendingSpeakers, [fresh], "the row stays, with its new code")

        // A row that is gone: nothing either.
        model.allow(PendingSpeaker(fingerprint: IdentityKey.generate().fingerprint, name: "Gone", address: "10.0.0.9",
                                   code: "222 222"))
        XCTAssertTrue(model.pairedSpeakers.isEmpty)

        // The code on screen now.
        model.allow(fresh)
        XCTAssertEqual(model.pairedSpeakers, [key: "Kitchen"])
        XCTAssertTrue(model.pendingSpeakers.isEmpty)
    }

    func testSpeakerThatStopsWaitingShowsAConnectionError() throws {
        let model = makeSpeakerModel()
        model.manualAddress = "127.0.0.1:9"
        model.connectManually()
        XCTAssertNotNil(model.connectedHost)

        // A failure the session keeps retrying is no error.
        model.speakerStatusChanged(SpeakerStatus(connection: .failed("Connection refused")))
        XCTAssertNil(model.lastError)
        XCTAssertNotNil(model.connectedHost)

        // One it gave up on is, and it ends the connection; it isn't a decline.
        let reason = SpeakerSession.notAcceptedInTimeReason(host: "127.0.0.1", timeout: 600)
        var gaveUp = SpeakerStatus(connection: .failed(reason))
        gaveUp.stoppedRetrying = true
        model.speakerStatusChanged(gaveUp)
        XCTAssertEqual(model.lastError, reason)
        XCTAssertNil(model.connectedHost)
        XCTAssertNil(model.declinedBy)

        // Connect again starts fresh.
        model.connectManually()
        XCTAssertNil(model.lastError)
        XCTAssertNotNil(model.connectedHost)
        model.disconnect()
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
        XCTAssertTrue(AppModel.isDeclined(SpeakerSession.declinedReason(host: "Studio")))
        XCTAssertTrue(AppModel.isDeclined("192.168.1.5 declined this Mac"))
        XCTAssertFalse(AppModel.isDeclined("Host ended the session: host stopped"))
        XCTAssertFalse(AppModel.isDeclined("Connection closed"))
        // Text alone never counts: only SpeakerSession's wording for a sealed bye("not accepted").
        XCTAssertFalse(AppModel.isDeclined("Host ended the session: not accepted"))
        XCTAssertFalse(AppModel.isDeclined("refused by host"))
        XCTAssertFalse(AppModel.isDeclined("refused by host: Studio declined this Mac"))
        XCTAssertFalse(AppModel.isDeclined(SpeakerClient.refusal("not accepted")))
        XCTAssertFalse(AppModel.isDeclined(SpeakerClient.refusal("Studio declined this Mac")))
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
        s.pairingCode = "123 456"
        let withCode = StatusSummary(speaker: s, hostName: "Studio", connectionRequested: true, declinedBy: nil,
                                     hasDropouts: false)
        // The code before the Host's name, which is network text: the line is cut at its end, so a
        // name can't push the real code out of sight or put a fake one in front of it.
        XCTAssertEqual(withCode.text, "Code 123 456 · waiting for Studio to accept this Mac…")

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

        let lost = StatusSummary(speaker: SpeakerStatus(connection: .failed("timeout")), hostName: "Studio",
                                 connectionRequested: true, declinedBy: nil, hasDropouts: false)
        XCTAssertEqual(lost.text, "Connection lost: timeout · retrying")
        // Given up: no "retrying" that won't happen.
        var stopped = SpeakerStatus(connection: .failed("Pairing with Studio was interrupted too often."))
        stopped.stoppedRetrying = true
        let gaveUp = StatusSummary(speaker: stopped, hostName: "Studio", connectionRequested: true, declinedBy: nil,
                                   hasDropouts: false)
        XCTAssertEqual(gaveUp.text, "Pairing with Studio was interrupted too often.")
        XCTAssertEqual(gaveUp.health, .bad)
    }
}

/// Wording that depends on the setting or the role, and what VoiceOver reads.
final class ApprovalTextTests: XCTestCase {
    func testPairingCodeIsSpokenDigitByDigit() {
        XCTAssertEqual(PairingCodeText.spokenLabel("041 074"), "Pairing code 0 4 1, 0 7 4")
        XCTAssertEqual(PairingCodeText.spokenLabel("900 001"), "Pairing code 9 0 0, 0 0 1")
    }

    func testAllowedMacsNeverClaimAskingWhileItIsOff() {
        XCTAssertEqual(AllowedMacsView.summary(count: 1, asking: true), "1 Mac is allowed to connect without asking")
        XCTAssertEqual(AllowedMacsView.summary(count: 3, asking: true), "3 Macs are allowed to connect without asking")
        XCTAssertEqual(AllowedMacsView.summary(count: 3, asking: false),
                       "3 Macs are remembered; with asking on they connect without a code")
        XCTAssertEqual(AllowedMacsView.summary(count: 1, asking: false),
                       "1 Mac is remembered; with asking on it connects without a code")
        for text in [AllowedMacsView.forgetHelp(asking: false), AllowedMacsView.footer(asking: false)] {
            XCTAssertTrue(text.hasPrefix("With asking on"), text)
        }
        XCTAssertEqual(AllowedMacsView.forgetHelp(asking: true), "Ask again the next time this Mac connects")
    }

    func testIdentityFooterHelpFollowsTheRole() {
        XCTAssertEqual(IdentityFooter.help(for: .host), "Speakers show this as “Host key”; compare it if in doubt.")
        XCTAssertEqual(IdentityFooter.help(for: .speaker), "Hosts recognise this Mac by its key, not its name.")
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

// MARK: - Identity stub

/// Hands out one fixed key and counts how often it was asked (on the main actor).
private final class CountingIdentityStore: IdentityStore {
    let key = IdentityKey.generate()
    private(set) var loads = 0

    func loadIdentity() -> IdentityKey {
        loads += 1
        return key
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
