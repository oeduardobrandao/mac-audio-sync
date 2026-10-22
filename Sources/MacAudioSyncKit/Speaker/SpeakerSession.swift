import AppKit
import Foundation
import Network
import SyncCore

public struct SpeakerStatus: Equatable, Sendable {
    public var connection: SpeakerClientState
    public var hostName: String?
    public var clockSynced: Bool
    public var clockOffsetMs: Double?
    public var clockRttMs: Double?
    public var clockJitterMs: Double?
    public var clockSkewPpm: Double?
    public var render: RenderStats
    public var bufferedMs: Double
    public var nowPlaying: NowPlayingDisplay?
    /// Connected, but the Host has not accepted this Mac yet (`.pending` received).
    public var awaitingApproval: Bool = false
    /// While `awaitingApproval`: the six-digit pairing code ("123 456"). The Host's user sees the
    /// same code next to this Mac's name; nil otherwise.
    public var pairingCode: String?
    /// KeyFingerprint of the Host's key, proven by the handshake of the current connection (nil
    /// before it completes and while disconnected).
    public var hostFingerprint: String?
    /// The session gave up by itself and won't retry until the next connect(): `connection` is
    /// .failed with the reason (the Host's user declined this Mac, pairing was interrupted too
    /// often, or nobody accepted it in time).
    public var stoppedRetrying: Bool = false

    public init(connection: SpeakerClientState = .idle, hostName: String? = nil, clockSynced: Bool = false,
                clockOffsetMs: Double? = nil, clockRttMs: Double? = nil, clockJitterMs: Double? = nil,
                clockSkewPpm: Double? = nil, render: RenderStats = RenderStats(), bufferedMs: Double = 0,
                nowPlaying: NowPlayingDisplay? = nil) {
        self.connection = connection; self.hostName = hostName; self.clockSynced = clockSynced
        self.clockOffsetMs = clockOffsetMs; self.clockRttMs = clockRttMs; self.clockJitterMs = clockJitterMs
        self.clockSkewPpm = clockSkewPpm; self.render = render; self.bufferedMs = bufferedMs; self.nowPlaying = nowPlaying
    }
}

/// Speaker role: connects to a Host, syncs the clock, receives the stream and plays it.
///
/// Behaviour (serial queue):
///  - connect(): SpeakerClient(hello, identity) → on `welcome`: fresh RingBuffer attached to output,
///    TimeSyncClient(host: client.remoteHost, port: welcome.timePort) started.
///  - status.hostFingerprint: the Host key the client's handshake authenticated (for display).
///  - `pending` (the Host holds this Mac for approval): status.awaitingApproval until `welcome`,
///    with status.pairingCode — the code the client worked out in the pairing exchange just before,
///    which the Host's user compares with the one shown next to this Mac's name. The handshake
///    watchdog doesn't fire meanwhile (the client's ping watchdog still catches a dead link).
///  - `bye("not accepted")` — only ever a sealed one, i.e. from the Host this Mac completed the
///    handshake with: stop retrying, connection = .failed("<host> declined this Mac"). A plaintext
///    `bye` before the handshake (an older or full Host, or anyone on the LAN: it is unauthenticated)
///    reaches us as the client failing with "refused by host…" and is retried like any other loss.
///  - Pairing bound, per connect() (what the user clicked), not per connection: automatic retries
///    don't reset it. At most `pairingAttemptsPerConnect` pairing exchanges are answered — each new
///    code is another 10^-6 chance, per code on the Host's list, for a relay in the middle — and
///    the one after that stops the session (.failed("Pairing with <host> was interrupted too
///    often…")) before any nonce of ours goes out. And once a `pending` has arrived, approval is
///    waited for at most `approvalTimeout` (a `welcome` or the next connect() restarts that clock,
///    reconnects don't): then bye, .failed("<host> didn't accept this Mac within 10 minutes…").
///    Neither reads as a decline (AppModel.isDeclined); status.stoppedRetrying is set for all three.
///  - timeline / clock updates → output.publish(segments, clock: estimate) once the clock is
///    converged; until then publish [] (silence).
///  - Sleep: the local clock (mach_absolute_time) stops while the Mac sleeps, so the estimate is
///    off by the sleep time afterwards. On wake (NSWorkspace notification, or the sleep counter
///    moving between status ticks) and when a converged estimate jumps by > 20 ms, the clock
///    client is restarted and the output plays silence until it has re-converged.
///  - audio chunks → ring.write. Every 1 s send `status` to the Host.
///  - Connection loss: stop clock client, publish [] and detach the ring ~50 ms later (the renderer
///    fades out a vanished segment while its frames are still in the ring), keep retrying every 2 s
///    until disconnect() (or until one of the bounds above stops it). The reason shown is cleaned
///    and cut to `maxReasonCharacters` (WireText): part of it can come from the network.
///  - onStatus on the main queue at ~4 Hz while connected (and on every state change).
///
/// Threading: all state lives on a private serial queue. `connect(to:)` is asynchronous;
/// `disconnect()` is synchronous so that the output is guaranteed detached when it returns
/// (the caller may hand the same OutputEngine to a HostEngine right after). It publishes silence
/// and waits ~50 ms for the fade-out before detaching.
public final class SpeakerSession {
    /// `identity`: this Mac's key for the handshake; the Host approves Speakers by its fingerprint
    /// (the app passes its stored key; the default lasts for this session only).
    public init(output: OutputEngine, deviceName: String = DeviceIdentity.name,
                identity: IdentityKey = IdentityKey.generate()) {
        self.output = output
        self.deviceName = deviceName
        self.identity = identity
        queue.setSpecific(key: queueKey, value: ())
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.systemDidWake()
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        // Queue blocks only hold weak references, so nothing else can be running for us here.
        statusTimer?.cancel()
        retryItem?.cancel()
        detachItem?.cancel()
        timeSync?.stop()
        client?.disconnect()
        if outputAttached {
            output.publish(segments: [], clock: nil)
            output.attach(ring: nil)
        }
    }

    public let output: OutputEngine
    public let deviceName: String
    public let identity: IdentityKey

    public var onStatus: ((SpeakerStatus) -> Void)?

    public func connect(to endpoint: NWEndpoint) {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsConnection = true
            self.endpoint = endpoint
            // A fresh start, from the user: the pairing bounds count from here.
            self.pairingExchanges = 0
            self.awaitingSinceNs = nil
            self.cancelRetry()
            self.dropClient(sendBye: true)
            self.teardownSession()
            self.startStatusTimer()
            self.startClient()
        }
    }

    public func disconnect() {
        performSync {
            wantsConnection = false
            endpoint = nil
            awaitingSinceNs = nil
            cancelRetry()
            dropClient(sendBye: true)
            teardownSession()
            detachOutputAfterFade()
            stopStatusTimer()
            connection = .idle
            publishStatus()
        }
    }

    /// Thread-safe snapshot.
    public func status() -> SpeakerStatus {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshot
    }

    // MARK: - Tunables and test hooks (internal; set before connect())

    /// A client that has not received `welcome` (nor `pending`) this long after creation is
    /// restarted. Covers a connection that stays in "waiting" (e.g. refused) without ever
    /// reporting `.failed`.
    var handshakeTimeoutNs: Int64 = 10_000_000_000
    /// Pairing exchanges answered per connect() (see the class comment).
    var pairingAttemptsPerConnect = 3
    /// Seconds to wait for the Host's user, from the first `pending` after connect() or `welcome`.
    var approvalTimeout: TimeInterval = 600
    /// Delay before reconnecting after a lost or failed connection.
    var retryDelay: TimeInterval = 2
    /// Total time the Mac has slept since boot (injectable so tests can simulate a sleep).
    var sleepTotalNs: () -> Int64 = SpeakerSession.systemSleepTotalNs

    /// Called on wake from sleep (by the NSWorkspace observer). Thread-safe, asynchronous.
    func systemDidWake() {
        queue.async { [weak self] in self?.restartClockIfSlept() }
    }

    /// How often clock sync was restarted after a sleep or a clock jump. Thread-safe.
    var clockRestartCount: Int {
        performSync { clockRestarts }
    }

    // MARK: - State (queue only)

    private let queue = DispatchQueue(label: "MacAudioSync.SpeakerSession", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private var wakeObserver: NSObjectProtocol?

    private var wantsConnection = false
    private var endpoint: NWEndpoint?
    private var client: SpeakerClient?
    /// Local ns when the current client was created; used for the handshake watchdog.
    private var clientStartedNs: Int64 = 0
    private var connection: SpeakerClientState = .idle
    private var awaitingApproval = false
    /// From the current client's pairing exchange; shown only while awaitingApproval.
    private var pairingCode: String?
    /// Pairing exchanges answered since connect() (retries don't reset it, `welcome` doesn't either).
    private var pairingExchanges = 0
    /// Local ns of the first `pending` since connect() or the last `welcome`; nil when not waiting.
    /// Kept across reconnects, so dropping a held connection doesn't buy more time.
    private var awaitingSinceNs: Int64?
    private var retryItem: DispatchWorkItem?

    private var hostName: String?
    /// Non-nil while a session (welcome received) is live.
    private var ring: RingBuffer?
    /// The output holds our ring: the live one, or the previous one until its fade-out detach.
    private var outputAttached = false
    private var detachItem: DispatchWorkItem?
    /// Local ns when the output was last silenced for a teardown.
    private var silencedAtNs: Int64 = 0
    private var timeSync: TimeSyncClient?
    /// sleepTotalNs() when the current clock client started.
    private var clockSleepBaseNs: Int64?
    private var clockRestarts = 0
    private var estimate: ClockEstimate?
    private var converged = false
    private var latestSegments: [SegmentInfo] = []
    private var nowPlaying: NowPlayingMsg?

    private var statusTimer: DispatchSourceTimer?
    private var tickCount = 0
    private var lastRender = RenderStats()

    private let snapshotLock = NSLock()
    private var snapshot = SpeakerStatus()

    private static let statusInterval: DispatchTimeInterval = .milliseconds(250)
    /// Ticks between StatusMsg sends (4 × 250 ms = 1 s).
    private static let hostStatusEveryTicks = 4
    /// Silence → detach delay: comfortably longer than the renderer's 10 ms segment-end fade plus
    /// one device buffer.
    private static let fadeOutNs: Int64 = 50_000_000
    /// A failure reason (a Host's `bye` text included) is shown cut to this many characters.
    static let maxReasonCharacters = 200
    /// Growth of the sleep counter that counts as "the Mac slept".
    static let sleepDetectThresholdNs: Int64 = 100_000_000
    /// A converged estimate moving by more than this (or 20 × its jitter) restarts clock sync.
    static let clockJumpThresholdNs: Double = 20_000_000

    private func performSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return work()
        }
        return queue.sync(execute: work)
    }

    // MARK: - Connection

    private func startClient() {
        guard wantsConnection, client == nil, let endpoint else { return }
        let hello = HelloMsg(deviceName: deviceName, appVersion: AppConstants.appVersion)
        let client = SpeakerClient(queue: queue, hello: hello, identity: identity)
        // Callbacks from a client we already dropped can still be queued; ignore them.
        client.onState = { [weak self, weak client] state in
            guard let self, let client, client === self.client else { return }
            self.clientStateChanged(state)
        }
        client.onMessage = { [weak self, weak client] message in
            guard let self, let client, client === self.client else { return }
            self.received(message, from: client)
        }
        // Always just before the `pending` that publishes it.
        client.onPairingCode = { [weak self, weak client] code in
            guard let self, let client, client === self.client else { return }
            self.pairingCode = code
        }
        client.shouldAnswerPairing = { [weak self, weak client] in
            guard let self, let client, client === self.client else { return false }
            return self.mayAnswerPairing()
        }
        self.client = client
        clientStartedNs = HostClock.nowNs()
        awaitingApproval = false
        pairingCode = nil
        connection = .connecting
        publishStatus()
        client.connect(to: endpoint)
    }

    /// Disconnects and forgets the current client (its late callbacks are then ignored).
    private func dropClient(sendBye: Bool) {
        guard let client else { return }
        self.client = nil
        if sendBye {
            client.send(.bye("speaker disconnected"))
        }
        client.disconnect()
    }

    private func clientStateChanged(_ state: SpeakerClientState) {
        switch state {
        case .connecting, .connected:
            guard connection != state else { return }
            connection = state
            publishStatus()
        case .idle:
            // Only meaningful as "the link went away" once it was up; a client that drops back to
            // idle while still connecting is caught by the handshake watchdog.
            if connection == .connected {
                connectionLost("Connection closed")
            }
        case .failed(let reason):
            connectionLost(reason)
        }
    }

    private func received(_ message: WireMessage, from client: SpeakerClient) {
        switch message {
        case .welcome(let welcome):
            handleWelcome(welcome, from: client)
        case .timeline(let timeline):
            latestSegments = timeline.segments
            republish()
        case .audio(let chunk):
            ring?.write(startFrame: chunk.startFrame, int16Interleaved: chunk.samples)
        case .nowPlaying(let message):
            nowPlaying = message
        case .bye(let reason):
            // SpeakerClient delivers only sealed byes: this one comes from the Host we shook hands
            // with. (A plaintext refusal arrives as a client failure and is retried.)
            if reason == HostServer.notAcceptedReason {
                declined()
            } else {
                // The Host may be restarting, so keep retrying like any other loss. Its text is
                // shown, so it is cleaned like any other text from the network.
                let text = WireText.displayText(reason, maxCharacters: Self.maxReasonCharacters)
                connectionLost(text.isEmpty ? "Host ended the session" : "Host ended the session: \(text)")
            }
        case .pending:
            guard ring == nil, !awaitingApproval else { return }
            awaitingApproval = true
            if awaitingSinceNs == nil { awaitingSinceNs = HostClock.nowNs() }
            publishStatus()
        case .hello, .status, .ping, .pairCommit, .pairNonce, .pairReveal:
            break
        }
    }

    private func handleWelcome(_ welcome: WelcomeMsg, from client: SpeakerClient) {
        guard let remoteHost = client.remoteHost else {
            connectionLost("Host address unknown")
            return
        }
        if ring != nil {
            // A second welcome on the same connection: start the session state over.
            teardownSession()
        }
        hostName = welcome.hostName
        awaitingApproval = false
        pairingCode = nil
        // Admitted: should this Mac ever have to wait again, that wait gets its own clock.
        awaitingSinceNs = nil

        let ring = RingBuffer()
        self.ring = ring
        // Replaces a previous ring still fading out; its delayed detach must not undo this.
        detachItem?.cancel()
        detachItem = nil
        output.attach(ring: ring)
        outputAttached = true

        guard startClock(host: remoteHost, port: welcome.timePort) else { return }
        republish()
        publishStatus()
    }

    /// The Host's user refused this Mac: give up instead of knocking every 2 s.
    private func declined() {
        stopRetrying(Self.declinedReason(host: Self.hostLabel(for: endpoint)), sendBye: false)
    }

    /// Asked by the client when a `pairCommit` arrives, before it makes or sends a nonce. Past the
    /// bound the session stops here, so the refused exchange gives nobody a code to try.
    private func mayAnswerPairing() -> Bool {
        guard pairingExchanges < pairingAttemptsPerConnect else {
            // Disconnects the client from inside its callback, which it allows.
            stopRetrying(Self.pairingInterruptedReason(host: Self.hostLabel(for: endpoint)), sendBye: false)
            return false
        }
        pairingExchanges += 1
        return true
    }

    /// Gives up until the next connect(): no more retries, connection = .failed(reason), which
    /// status.stoppedRetrying marks as final.
    private func stopRetrying(_ reason: String, sendBye: Bool) {
        wantsConnection = false
        endpoint = nil
        awaitingSinceNs = nil
        cancelRetry()
        dropClient(sendBye: sendBye)
        teardownSession()
        stopStatusTimer()
        connection = .failed(reason)
        publishStatus()
    }

    /// Every failure the UI and the CLI show as "Connection lost: <reason>" passes through here,
    /// and some of its text can come from the network (a Host's `bye`, a decoding error), so it is
    /// cleaned and cut like any other text from the other Mac.
    private func connectionLost(_ reason: String) {
        let reason = WireText.displayText(reason, maxCharacters: Self.maxReasonCharacters)
        dropClient(sendBye: false)
        teardownSession()
        connection = .failed(reason)
        publishStatus()
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard wantsConnection else { return }
        cancelRetry()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryItem = nil
            self.startClient()
        }
        retryItem = item
        queue.asyncAfter(deadline: .now() + retryDelay, execute: item)
    }

    private func cancelRetry() {
        retryItem?.cancel()
        retryItem = nil
    }

    /// Stops the clock client and silences the output; the ring is detached ~50 ms later so the
    /// renderer can fade out. Idempotent; leaves the connection itself alone.
    private func teardownSession() {
        if let timeSync {
            self.timeSync = nil
            timeSync.stop()
        }
        clockSleepBaseNs = nil
        estimate = nil
        converged = false
        latestSegments = []
        nowPlaying = nil
        hostName = nil
        awaitingApproval = false
        pairingCode = nil
        if ring != nil {
            output.publish(segments: [], clock: nil)
            silencedAtNs = HostClock.nowNs()
            let item = DispatchWorkItem { [weak self] in self?.detachOutput() }
            detachItem?.cancel()
            detachItem = item
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.fadeOutNs)), execute: item)
        }
        ring = nil
        lastRender = RenderStats()
    }

    private func detachOutput() {
        detachItem?.cancel()
        detachItem = nil
        guard outputAttached else { return }
        output.attach(ring: nil)
        outputAttached = false
    }

    /// Detaches now, after letting the fade-out started by teardownSession() finish.
    private func detachOutputAfterFade() {
        guard outputAttached else { return }
        let remainingNs = silencedAtNs + Self.fadeOutNs - HostClock.nowNs()
        if remainingNs > 0 {
            Thread.sleep(forTimeInterval: Double(remainingNs) / 1e9)
        }
        detachOutput()
    }

    // MARK: - Clock + timeline

    @discardableResult
    private func startClock(host: NWEndpoint.Host, port: UInt16) -> Bool {
        let timeSync = TimeSyncClient(host: host, port: port)
        timeSync.onUpdate = { [weak self, weak timeSync] estimate, converged in
            // Called on the clock client's thread.
            self?.queue.async { [weak self] in
                guard let self, let timeSync, timeSync === self.timeSync else { return }
                self.clockUpdated(estimate: estimate, converged: converged)
            }
        }
        do {
            try timeSync.start()
        } catch {
            connectionLost("Clock sync failed: \(error)")
            return false
        }
        self.timeSync = timeSync
        clockSleepBaseNs = sleepTotalNs()
        return true
    }

    /// Fresh clock client and estimator; silence until it has converged again. The old estimator's
    /// window can't be trusted (it spans a sleep, or a step), so it is not reused.
    private func restartClock() {
        guard ring != nil, let old = timeSync else { return }
        timeSync = nil
        old.stop()
        estimate = nil
        converged = false
        clockRestarts += 1
        republish()
        guard startClock(host: old.host, port: old.port) else { return }
        publishStatus()
    }

    /// Restarts clock sync if the Mac slept since the current clock client started (checked on
    /// wake notifications and on every status tick, so it also works without AppKit's run loop).
    private func restartClockIfSlept() {
        guard timeSync != nil, let base = clockSleepBaseNs else { return }
        if sleepTotalNs() - base > Self.sleepDetectThresholdNs {
            restartClock()
        }
    }

    private func clockUpdated(estimate: ClockEstimate?, converged: Bool) {
        let isConverged = converged && estimate != nil
        // Only between two converged estimates of the same client (restartClock clears the old one).
        if self.converged, isConverged, let previous = self.estimate, let estimate,
           Self.clockJumped(from: previous, to: estimate, atLocalNs: HostClock.nowNs()) {
            restartClock()
            return
        }
        self.estimate = estimate
        let wasConverged = self.converged
        self.converged = isConverged
        republish()
        if wasConverged != self.converged {
            publishStatus()
        }
    }

    /// Plays the timeline only once the Host clock is known; silence until then.
    private func republish() {
        guard ring != nil else { return }
        if converged, let estimate {
            output.publish(segments: latestSegments, clock: estimate)
        } else {
            output.publish(segments: [], clock: nil)
        }
    }

    // MARK: - Status

    private func startStatusTimer() {
        guard statusTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.statusInterval, repeating: Self.statusInterval,
                       leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.statusTick() }
        timer.resume()
        statusTimer = timer
        tickCount = 0
    }

    private func stopStatusTimer() {
        statusTimer?.cancel()
        statusTimer = nil
    }

    private func statusTick() {
        // Also between reconnects: the clock runs from the first `pending`, whatever happened since.
        if let since = awaitingSinceNs, Double(HostClock.nowNs() - since) >= approvalTimeout * 1e9 {
            stopRetrying(Self.notAcceptedInTimeReason(host: Self.hostLabel(for: endpoint), timeout: approvalTimeout),
                         sendBye: true)
            return
        }
        // While held for approval the link is alive (the Host echoes our pings), so wait.
        if client != nil, ring == nil, !awaitingApproval, HostClock.nowNs() - clientStartedNs > handshakeTimeoutNs {
            connectionLost("Timed out waiting for the Host")
            return
        }
        restartClockIfSlept()
        tickCount += 1
        if ring != nil {
            lastRender = output.stats()
        }
        let status = publishStatus()
        if tickCount % Self.hostStatusEveryTicks == 0 {
            sendHostStatus(status)
        }
    }

    /// Rebuilds the snapshot from the current state (using the last render stats, so state-change
    /// notifications don't reset the output's peak meters) and notifies onStatus on main.
    @discardableResult
    private func publishStatus() -> SpeakerStatus {
        let status = Self.makeStatus(connection: connection, hostName: hostName, converged: converged,
                                     estimate: estimate, render: lastRender, writtenEnd: ring?.writtenEnd,
                                     segments: latestSegments, nowPlaying: nowPlaying,
                                     nowLocalNs: HostClock.nowNs(), awaitingApproval: awaitingApproval,
                                     pairingCode: pairingCode, hostFingerprint: client?.hostFingerprint,
                                     // Only stopRetrying() leaves anything but .idle behind it.
                                     stoppedRetrying: !wantsConnection && connection != .idle)
        snapshotLock.lock()
        snapshot = status
        snapshotLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?(status)
        }
        return status
    }

    private func sendHostStatus(_ status: SpeakerStatus) {
        // Only after `welcome`: the Host expects nothing but `hello` before that.
        guard let client, ring != nil else { return }
        let message = Self.statusMessage(status: status, channelMode: output.channelMode, volume: output.volume,
                                         trimMs: output.trimMs, outputDevice: output.deviceName,
                                         outputLatencyMs: output.outputLatencyMs)
        client.send(.status(message))
    }

    // MARK: - Pure helpers (internal for tests)

    static func makeStatus(connection: SpeakerClientState, hostName: String?, converged: Bool,
                           estimate: ClockEstimate?, render: RenderStats, writtenEnd: Int64?,
                           segments: [SegmentInfo], nowPlaying: NowPlayingMsg?, nowLocalNs: Int64,
                           awaitingApproval: Bool = false, pairingCode: String? = nil,
                           hostFingerprint: String? = nil, stoppedRetrying: Bool = false) -> SpeakerStatus {
        var status = SpeakerStatus(connection: connection, hostName: hostName, clockSynced: converged, render: render)
        status.awaitingApproval = awaitingApproval
        status.stoppedRetrying = stoppedRetrying
        // The code means something only while the Host is holding this Mac.
        status.pairingCode = awaitingApproval ? pairingCode : nil
        status.hostFingerprint = hostFingerprint
        if let estimate {
            // Current offset, including the skew term accumulated since the fit's reference time.
            let offsetNs = estimate.offsetNs + estimate.skew * Double(nowLocalNs - estimate.refLocalNs)
            status.clockOffsetMs = offsetNs / 1e6
            status.clockRttMs = estimate.minRttNs / 1e6
            status.clockJitterMs = estimate.jitterNs / 1e6
            status.clockSkewPpm = estimate.skew * 1e6
        }
        status.bufferedMs = bufferedMs(writtenEnd: writtenEnd, positionFrame: render.positionFrame, segments: segments)
        if let estimate {
            status.nowPlaying = NowPlayingResolver.display(nowPlaying: nowPlaying, segments: segments,
                                                           hostNs: estimate.hostNs(fromLocal: nowLocalNs))
        } else {
            // Without a clock there is no meaningful position: show the latest track only.
            status.nowPlaying = NowPlayingResolver.display(nowPlaying: nowPlaying, segments: [], hostNs: 0)
        }
        return status
    }

    /// Audio received but not yet played, in ms at the newest segment's rate; 0 if unknown.
    static func bufferedMs(writtenEnd: Int64?, positionFrame: Double?, segments: [SegmentInfo]) -> Double {
        guard let writtenEnd, let positionFrame, positionFrame.isFinite,
              let newest = segments.max(by: { $0.startFrame < $1.startFrame }),
              newest.framesPerSecond > 0 else { return 0 }
        return max(0, (Double(writtenEnd) - positionFrame) / newest.framesPerSecond * 1000)
    }

    /// JSON can't encode NaN/inf (the encode would silently produce an empty payload the Host
    /// rejects), so every Double is sanitized.
    static func statusMessage(status: SpeakerStatus, channelMode: ChannelMode, volume: Float, trimMs: Double,
                              outputDevice: String, outputLatencyMs: Double) -> StatusMsg {
        func finite(_ value: Double?) -> Double {
            guard let value, value.isFinite else { return 0 }
            return value
        }
        return StatusMsg(clockSynced: status.clockSynced, clockRttMs: finite(status.clockRttMs),
                         clockJitterMs: finite(status.clockJitterMs), syncErrorMs: finite(status.render.errorMs),
                         playing: status.render.playing, bufferedMs: finite(status.bufferedMs),
                         underruns: status.render.underruns, channelMode: channelMode,
                         volume: volume.isFinite ? volume : 0, trimMs: finite(trimMs),
                         outputDevice: outputDevice, outputLatencyMs: finite(outputLatencyMs))
    }

    /// Whether two converged estimates disagree about the Host time "now" by more than
    /// max(20 ms, 20 × jitter) — the estimator's own step threshold, so a noisy link whose fit
    /// wanders a little doesn't keep restarting clock sync.
    static func clockJumped(from old: ClockEstimate, to new: ClockEstimate, atLocalNs now: Int64) -> Bool {
        let delta = abs(Double(new.hostNs(fromLocal: now)) - Double(old.hostNs(fromLocal: now)))
        let threshold = max(clockJumpThresholdNs, 20 * max(old.jitterNs, new.jitterNs))
        return delta > threshold
    }

    /// The failure reason after the Host's user declined this Mac ("Studio declined this Mac").
    /// The host label comes from the endpoint this Mac dialled, never from the wire.
    static func declinedReason(host: String) -> String {
        host + declinedSuffix
    }

    /// See AppModel.isDeclined.
    static let declinedSuffix = " declined this Mac"

    /// The failure reason when more than `pairingAttemptsPerConnect` exchanges were needed.
    static func pairingInterruptedReason(host: String) -> String {
        "Pairing with \(host) was interrupted too often. Click Connect to try again."
    }

    /// The failure reason when nobody accepted this Mac within `timeout` seconds.
    static func notAcceptedInTimeReason(host: String, timeout: TimeInterval) -> String {
        let seconds = Int(timeout.rounded())
        let span = seconds >= 60 && seconds % 60 == 0
            ? (seconds == 60 ? "1 minute" : "\(seconds / 60) minutes")
            : (seconds == 1 ? "1 second" : "\(seconds) seconds")
        return "\(host) didn't accept this Mac within \(span). Click Connect to try again."
    }

    /// "Studio" for a Bonjour service, the address for a manual endpoint. A service name is
    /// whatever someone on the LAN advertised, so it is cleaned like any other name from the network.
    static func hostLabel(for endpoint: NWEndpoint?) -> String {
        switch endpoint {
        case .service(let name, _, _, _)?: return WireText.displayName(name)
        case .hostPort(let host, _)?: return SpeakerClient.describe(host)
        default: return "The Host"
        }
    }

    /// Total time this Mac has slept since boot, in ns. mach_absolute_time — and with it HostClock,
    /// kernel packet timestamps and dispatch timers — stops while the Mac sleeps; mach_continuous_time
    /// doesn't. A duration, not a timestamp: it deliberately bypasses HostClock (the test fake clock
    /// must not leak into it); sc_ticks_to_real_ns only scales ticks to ns.
    static func systemSleepTotalNs() -> Int64 {
        var best: UInt64 = 0
        for _ in 0..<4 {
            // Bracket the continuous reading; a preemption between the reads would otherwise look
            // like sleep. continuous − after ≤ true sleep ≤ continuous − before.
            let before = mach_absolute_time()
            let continuous = mach_continuous_time()
            let after = mach_absolute_time()
            guard continuous >= after else { return 0 }
            best = continuous - after
            if sc_ticks_to_real_ns(after - before) < 1_000_000 { break }
        }
        return sc_ticks_to_real_ns(best)
    }
}
