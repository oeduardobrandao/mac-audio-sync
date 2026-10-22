import Foundation
import Network
import os

/// A Speaker held for approval, after the pairing exchange.
public struct PendingSpeaker: Identifiable, Equatable, Sendable {
    /// KeyFingerprint of the Speaker's key, proven by the handshake (what approve() remembers).
    public var fingerprint: String
    public var name: String
    public var address: String
    /// The pairing code ("123 456") the Speaker shows too: the same code on both screens means
    /// the Host's user is about to admit the Mac in front of them, not someone in between.
    public var code: String

    public var id: String { fingerprint }

    public init(fingerprint: String, name: String, address: String, code: String) {
        self.fingerprint = fingerprint; self.name = name; self.address = address; self.code = code
    }
}

public struct ConnectedSpeaker: Identifiable, Equatable, Sendable {
    /// `fingerprint`, or "fingerprint#serial" should the same key ever be listed twice.
    public var id: String
    public var name: String
    public var address: String
    /// KeyFingerprint of the Speaker's key, proven by the handshake.
    public var fingerprint: String
    public var status: StatusMsg?
    public var lastStatusAt: Date?

    public init(id: String, name: String, address: String, fingerprint: String, status: StatusMsg? = nil,
                lastStatusAt: Date? = nil) {
        self.id = id; self.name = name; self.address = address; self.fingerprint = fingerprint
        self.status = status; self.lastStatusAt = lastStatusAt
    }
}

/// The Host's pairing budget (see HostServer) as a token bucket. Kept by whatever outlives one
/// HostServer — HostEngine across its restarts, AppModel across engines — so stopping and starting
/// hosting doesn't hand a relay a fresh burst. Only state: the size, the rate and the clock are
/// the server's (`pairingAttemptBurst`, `pairingAttemptInterval`, `uptimeNs`). Thread-safe.
public final class PairingBudget: @unchecked Sendable {
    public init() {}

    private let lock = NSLock()
    /// The uptime (ns) at which the budget is full again; each exchange started pushes it one
    /// interval further out.
    private var fullAt: UInt64 = 0

    /// Spends one exchange: `burst` at once, then one per `interval`. False when it is used up.
    func take(nowNs now: UInt64, burst: Int, interval: TimeInterval) -> Bool {
        let intervalNs = UInt64(max(0, interval) * 1e9)
        lock.lock()
        defer { lock.unlock() }
        let next = max(fullAt, now) + intervalNs
        guard next - now <= UInt64(max(0, burst)) * intervalNs else { return false }
        fullAt = next
        return true
    }
}

/// TCP server for Speakers. Advertises `bonjourServiceType` with `serviceName`.
///
/// Behaviour:
///  - NWListener on `port`, TCP_NODELAY, keepalive. A busy fixed port is retried a few times
///    (a listener that was just cancelled releases its socket asynchronously) before falling back
///    to an ephemeral port.
///  - Every connection runs a SecureChannel (Noise XX, this Host as responder with `identity`): the
///    handshake proves which key the Speaker holds, then every message in both directions is an
///    encrypted, authenticated record, sealed right before it is sent, on the serial queue. A `bye`
///    is sealed once the handshake is done and plaintext before (SecureChannel.plaintextBye).
///    The UDP clock sync (TimeSyncServer) is separate and stays unauthenticated.
///  - Per connection: wait for the handshake and `hello`, which must be the first record (close
///    after 5 s without both, or on proto mismatch / oversized fields with a `bye`). A v1 Speaker's
///    plaintext hello gets a plaintext `bye` asking for a newer version. At most `maxPeers`
///    connections at a time; more get a plaintext `bye` right away. A record from a Speaker may be
///    at most 64 KB (SecureChannel), and each receive callback reads at most 16 KB.
///  - The Speaker's name (`hello.deviceName`) is cleaned with WireText.displayName before it is
///    listed or logged; StatusMsg.outputDevice is cleaned by WireCodec.
///  - Approval: with `requiresApproval` on, a Speaker whose key fingerprint — from the handshake,
///    never from anything in `hello` — is not in `approvedKeys` is held. It first goes through the
///    pairing exchange (PairingCode): `pairCommit` → the Speaker's `pairNonce` → `pairReveal`, then
///    `pending`, and only then appears in `pendingSpeakers`, with the code its own screen shows.
///    A held peer gets nothing else (its pings are still echoed, so the Speaker's inactivity
///    watchdog stays quiet) until approve() / deny() / approval being turned off / its key being
///    added to `approvedKeys`; a peer admitted in the middle of the exchange joins at once. At most
///    `maxPendingSpeakers` are held (pending or mid-exchange); a held peer that disconnects leaves
///    the pending list, and one that doesn't send its `pairNonce` within `helloTimeout` of the
///    `pairCommit` is closed (`bye("pairing timed out")`), so unlisted peers can't hold slots.
///    `pendingSpeakers` is ordered by when each key was first held: a Speaker that reconnects
///    keeps its row's place (with the new code), new keys go to the bottom. Between the two codes
///    — until the new connection's `pairNonce`, at most `helloTimeout` — the key has no row, so
///    the rows below it move up meanwhile (the confirmation in the UI names the row it was for).
///  - Pairing budget: each exchange gives a relay in the middle one 10^-6 chance at a code that
///    matches the Speaker's, so the Host starts at most `pairingAttemptBurst` exchanges at once
///    and then one per `pairingAttemptInterval` — for all Speakers together, since keys cost
///    nothing, and across servers sharing `pairingBudget`. Beyond that: a sealed
///    `bye("too many pairing attempts")` before any `pairCommit` (the Speaker retries like after
///    any other loss).
///  - A connection whose key matches an existing connection's replaces it (joined or held,
///    whatever its address) once it has said hello: a Speaker reconnecting before its old socket
///    timed out. Only the holder of that private key can do this. When the newcomer needs
///    approval, the held cap (not counting the connections it would replace) and the pairing
///    budget are checked first: if either refuses, only the newcomer is closed and the older
///    connection keeps its place and its listed code.
///  - Join (on hello, or when a held peer is admitted) — on the server's serial queue — send welcome,
///    the latest timeline, the latest nowPlaying, then a backlog of audio from the ring:
///    frames [max(ring.firstFrame, broadcastEnd - joinBacklogFrames), broadcastEnd), then add the
///    connection to the broadcast set so it receives every later chunk contiguously.
///  - Audio pump: a 10 ms timer on the serial queue sends ring frames [broadcastEnd, ring.writtenEnd)
///    in chunks of <= AppConstants.maxFramesPerChunk, encoded once (WireCodec.encodeBody) and sealed
///    per joined connection. If ring.firstFrame > broadcastEnd (gap), jump broadcastEnd forward.
///  - Back-pressure: track unacknowledged bytes per connection; > 8 MB → send bye and close it.
///  - `status` messages update ConnectedSpeaker.status. `ping` is echoed back. Per peer at most
///    one of each per 250 ms is acted on; extras are ignored silently (Peer.lastPingEchoNs).
///  - onSpeakersChanged fires on the main queue on join/leave/status; onPendingChanged on the main
///    queue whenever the pending list changes.
///  - Validates every message; protocol errors (a failed handshake or decryption included) close
///    only that connection.
public final class HostServer {
    /// `pairingBudget`: shared with the servers before and after this one (the default is this
    /// server's alone).
    public init(ring: RingBuffer, serviceName: String, sessionID: String, timePort: UInt16, identity: IdentityKey,
                pairingBudget: PairingBudget = PairingBudget()) {
        self.ring = ring
        self.serviceName = serviceName
        self.sessionID = sessionID
        self.timePort = timePort
        self.identity = identity
        self.pairingBudget = pairingBudget
        identityFingerprint = identity.fingerprint
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        // Nothing else can reference self here, so touching queue-confined state is safe.
        pumpTimer?.cancel()
        listener?.cancel()
        for peer in peers.values { peer.connection.cancel() }
    }

    public let ring: RingBuffer
    public let serviceName: String
    public let sessionID: String
    public let timePort: UInt16
    /// KeyFingerprint of this Host's key (what each Speaker's handshake authenticates).
    public let identityFingerprint: String
    /// Spent by every pairing exchange this server starts (takePairingAttempt()).
    let pairingBudget: PairingBudget

    public var onSpeakersChanged: (([ConnectedSpeaker]) -> Void)?

    /// The `bye` reason deny() sends (sealed); a Speaker receiving it stops retrying.
    static let notAcceptedReason = "not accepted"
    /// The plaintext `bye` reason for a v1 Speaker (it can't do the handshake).
    static let legacySpeakerReason = "this Host needs Mac Audio Sync 2.0 or newer"

    // MARK: Approval (pairing)

    /// When true, a Speaker whose key is not in `approvedKeys` is held after `hello`: after the
    /// pairing exchange it gets `.pending("Waiting for <host> to accept this Mac")`, appears in
    /// `pendingSpeakers` and receives nothing else until approve()/deny(). Thread-safe; can change
    /// at any time (turning it off admits everyone held).
    public var requiresApproval: Bool {
        get { locked { lockedRequiresApproval } }
        set {
            locked { lockedRequiresApproval = newValue }
            queue.async { [weak self] in self?.admitAllowedHeld() }
        }
    }
    /// Key fingerprints (KeyFingerprint) admitted without asking. Thread-safe. approve() inserts
    /// into it; adding a held Speaker's key admits it.
    public var approvedKeys: Set<String> {
        get { locked { lockedApprovedKeys } }
        set {
            locked { lockedApprovedKeys = newValue }
            queue.async { [weak self] in self?.admitAllowedHeld() }
        }
    }
    /// Main queue, whenever the pending list changes.
    public var onPendingChanged: (([PendingSpeaker]) -> Void)?
    /// Thread-safe snapshot: one entry per key, in the order the keys were first held; a key that
    /// reconnects keeps its place (with the new connection's code, once its exchange is done).
    public var pendingSpeakers: [PendingSpeaker] { locked { lockedPending } }
    /// Admit the held Speakers with this key, and remember the key. Thread-safe.
    public func approve(fingerprint: String) {
        locked { _ = lockedApprovedKeys.insert(fingerprint) }
        queue.async { [weak self] in
            guard let self else { return }
            // By key, even if `approvedKeys` was replaced in the meantime.
            self.admitHeld { $0.fingerprint == fingerprint }
            self.admitAllowedHeld()
        }
    }
    /// Reject the held Speakers with this key: a sealed `bye("not accepted")`, then close.
    /// Thread-safe.
    public func deny(fingerprint: String) {
        queue.async { [weak self] in
            guard let self else { return }
            for peer in self.peersInOrder() where peer.isHeld && peer.fingerprint == fingerprint {
                self.close(peer, bye: Self.notAcceptedReason)
            }
        }
    }
    /// The Bonjour name actually registered (may differ from `serviceName` after a conflict
    /// rename); nil until registered or when not advertising. Thread-safe.
    public var advertisedName: String? { locked { lockedAdvertisedName } }

    // MARK: Tunables (internal so tests can shrink them; set before start())

    /// false skips the Bonjour advertisement (tests: avoids mDNS / local-network prompts).
    var advertisesService = true
    /// For the handshake and `hello` together, and again for the Speaker's `pairNonce` once
    /// `pairCommit` is sent.
    var helloTimeout: TimeInterval = 5
    var maxPendingBytes = 8 * 1024 * 1024
    /// Concurrent connections (handshaking, pending and joined). Each joined Speaker can tie up
    /// ~maxPendingBytes of send buffer, so this bounds the Host's memory against a flood.
    var maxPeers = 16
    var maxPendingSpeakers = 8
    /// Pairing exchanges started at once (enough to fill the pending list), then one per
    /// `pairingAttemptInterval`. This bounds the Host side; the Speaker bounds its side per Connect
    /// click (SpeakerSession), which together give the per-click bound in DESIGN.md "Security".
    var pairingAttemptBurst = 8
    var pairingAttemptInterval: TimeInterval = 30
    /// Monotonic ns for the pairing budget and the per-peer rate limits (tests use a fake one).
    /// Called on the server's queue.
    var uptimeNs: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    /// Attempts on a busy fixed port before falling back to an ephemeral one.
    var fixedPortRetries = 5
    var fixedPortRetryDelay: TimeInterval = 0.2

    // MARK: State — everything below is confined to `queue` unless noted

    private let queue = DispatchQueue(label: "MacAudioSync.HostServer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let log = Logger(subsystem: "MacAudioSync", category: "HostServer")
    /// The static key of every handshake (immutable, so not queue-confined).
    private let identity: IdentityKey

    private var running = false
    private var listener: NWListener?
    private var requestedPort: NWEndpoint.Port = .any
    private var usesEphemeralPort = false
    /// Busy-port retries spent on the fixed port since start() or the last successful bind.
    private var portRetriesUsed = 0
    private var advertising = true
    private var pumpTimer: DispatchSourceTimer?

    private var peers: [UInt64: Peer] = [:]
    private var nextPeerSerial: UInt64 = 0
    /// Where each held key is listed in `pendingSpeakers`: taken when a connection with that key
    /// first becomes held, kept while any connection with it is held (so a Speaker that reconnects
    /// keeps its row's place), dropped when none is. New keys go to the bottom.
    private var pendingOrder: [String: UInt64] = [:]
    private var nextPendingOrder: UInt64 = 0
    /// Exclusive end of the frames already sent to the broadcast set. nil until the ring has data.
    private var broadcastEnd: Int64?
    private var latestTimeline: TimelineMsg?
    private var latestNowPlaying: NowPlayingMsg?

    /// Guards the `locked*` properties (read and written from any thread).
    private let lock = NSLock()
    private var lockedPort: UInt16?
    private var lockedSpeakers: [ConnectedSpeaker] = []
    private var lockedRequiresApproval = false
    private var lockedApprovedKeys: Set<String> = []
    private var lockedPending: [PendingSpeaker] = []
    private var lockedAdvertisedName: String?

    /// Per receive callback. Speakers send little, and this bounds the work one callback does on
    /// the queue every connection (and the audio pump) shares.
    private static let receiveMaxBytes = 16 * 1024
    /// Per peer: at most one ping echoed and one status handled per this many ns (Peer).
    static let pingEchoIntervalNs: UInt64 = 250_000_000
    static let statusIntervalNs: UInt64 = 250_000_000
    private static let pumpInterval = DispatchTimeInterval.milliseconds(10)
    private static let listenerRetryDelay: TimeInterval = 2
    /// Give a `bye` this long to drain before the connection is cancelled regardless.
    private static let byeGracePeriod: TimeInterval = 1

    // MARK: Public API

    /// Start listening + advertising. Returns once the listener is set up (not necessarily ready).
    public func start(port: UInt16 = AppConstants.tcpPort) throws {
        try onQueue {
            if running { stopOnQueue() }
            running = true
            requestedPort = NWEndpoint.Port(rawValue: port) ?? .any
            usesEphemeralPort = false
            portRetriesUsed = 0
            advertising = advertisesService
            do {
                try startListener()
            } catch {
                running = false
                throw error
            }
            startPump()
        }
    }

    public func stop() {
        onQueue { stopOnQueue() }
    }

    /// Actual listening port once ready (nil before).
    public var listeningPort: UInt16? {
        locked { lockedPort }
    }

    /// Stores the message for future joiners and broadcasts it now. Thread-safe.
    public func updateTimeline(_ message: TimelineMsg) {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestTimeline = message
            self.broadcast(.timeline(message))
        }
    }

    /// Stores the message for future joiners and broadcasts it now. Thread-safe.
    public func updateNowPlaying(_ message: NowPlayingMsg) {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestNowPlaying = message
            self.broadcast(.nowPlaying(message))
        }
    }

    /// Thread-safe snapshot.
    public var speakers: [ConnectedSpeaker] {
        locked { lockedSpeakers }
    }

    // MARK: Listener

    private func startListener() throws {
        let port = usesEphemeralPort ? NWEndpoint.Port.any : requestedPort
        let parameters = SpeakerClient.makeTCPParameters()
        // SO_REUSEADDR: a quick Host restart must not trip over TIME_WAIT sockets on the fixed
        // port. It does not let a second listener bind the same port.
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port)
        } catch let error as NWError where error == .posix(.EADDRINUSE) && port != .any && !usesEphemeralPort {
            fixedPortBusy()
            return
        }

        if advertising {
            listener.service = NWListener.Service(name: serviceName.isEmpty ? nil : serviceName,
                                                  type: bonjourServiceType)
            listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
                guard let self, let listener, listener === self.listener else { return }
                self.applyServiceRegistration(change)
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, listener === self.listener, self.running else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.handle(state, of: listener)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func handle(_ state: NWListener.State, of listener: NWListener) {
        guard listener === self.listener else { return }
        switch state {
        case .ready:
            let port = listener.port?.rawValue
            portRetriesUsed = 0
            setListeningPort(port)
            log.info("listening on port \(port ?? 0, privacy: .public)")
        case .waiting(let error):
            log.error("listener waiting: \(SpeakerClient.describe(error), privacy: .public)")
        case .failed(let error):
            log.error("listener failed: \(SpeakerClient.describe(error), privacy: .public)")
            listener.cancel()
            self.listener = nil
            setListeningPort(nil)
            setAdvertisedName(nil)
            guard running else { return }
            if error == .posix(.EADDRINUSE) && !usesEphemeralPort && requestedPort != .any {
                fixedPortBusy()
            } else if case .dns = error, advertising {
                // Bonjour registration refused (e.g. local network access denied): keep serving
                // Speakers that connect by address. The re-bind may race the cancelled listener's
                // socket; fixedPortBusy() retries the same port so manual addresses keep working.
                advertising = false
                restartListener(after: 0)
            } else {
                restartListener(after: Self.listenerRetryDelay)
            }
        default:
            break
        }
    }

    /// The fixed port is taken. Usually only briefly — a listener cancelled just before (ours, or a
    /// previous Host's) closes its socket asynchronously — so retry it before moving to an
    /// ephemeral port, which Speakers using a manual address could not find.
    private func fixedPortBusy() {
        if portRetriesUsed < fixedPortRetries {
            portRetriesUsed += 1
            restartListener(after: fixedPortRetryDelay)
        } else {
            log.error("port \(self.requestedPort.rawValue, privacy: .public) busy; using an ephemeral port")
            usesEphemeralPort = true
            restartListener(after: 0)
        }
    }

    private func restartListener(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, self.listener == nil else { return }
            do {
                try self.startListener()
            } catch {
                self.log.error("listener restart failed: \(String(describing: error), privacy: .public)")
                self.restartListener(after: Self.listenerRetryDelay)
            }
        }
    }

    /// Bonjour registration updates (the name may get a " (2)" suffix on a conflict). Runs on
    /// `queue`; internal so tests can feed it without advertising.
    func applyServiceRegistration(_ change: NWListener.ServiceRegistrationChange) {
        onQueue {
            switch change {
            case .add(let endpoint):
                if case .service(let name, _, _, _) = endpoint {
                    setAdvertisedName(name)
                    log.info("registered as \(name, privacy: .public)")
                }
            case .remove(let endpoint):
                if case .service(let name, _, _, _) = endpoint, name == advertisedName {
                    setAdvertisedName(nil)
                }
            @unknown default:
                break
            }
        }
    }

    private func setListeningPort(_ port: UInt16?) {
        locked { lockedPort = port }
    }

    private func setAdvertisedName(_ name: String?) {
        locked { lockedAdvertisedName = name }
    }

    private func stopOnQueue() {
        guard running else { return }
        running = false
        pumpTimer?.cancel()
        pumpTimer = nil
        listener?.cancel()
        listener = nil
        setListeningPort(nil)
        setAdvertisedName(nil)
        for peer in peersInOrder() { close(peer, bye: "host stopped") }
        broadcastEnd = nil
    }

    // MARK: Connections

    private final class Peer {
        let serial: UInt64
        let connection: NWConnection
        /// Handshake, then sealing and opening of every record (confined to `queue`).
        let channel: SecureChannel
        /// KeyFingerprint of the Speaker's key, proven by the handshake; nil until it completes.
        var fingerprint: String?
        var hello: HelloMsg?
        /// Remote address, set when the hello arrives.
        var address = ""
        var pairing = PairingStage.none
        /// Set while listed for approval (pairing exchange done, not admitted yet).
        var pending: PendingSpeaker?
        /// Set once admitted; these peers are listed in `speakers`.
        var speaker: ConnectedSpeaker?
        /// In the broadcast set (backlog sent).
        var joined = false
        var closed = false
        /// Bytes handed to `send` whose completion has not fired yet.
        var pendingBytes = 0
        var helloTimeout: DispatchWorkItem?
        /// Armed with `pairCommit`, until the Speaker's `pairNonce` arrives or the peer is admitted.
        var pairingTimeout: DispatchWorkItem?
        /// Rate limits (HostServer.uptimeNs): when the last ping was echoed and the last `status`
        /// was handled. A Speaker pings every 2 s and reports status every 1 s; anything faster
        /// than one per 250 ms is dropped silently, so one peer can't keep the shared queue busy
        /// with echoes or flood the main queue through onSpeakersChanged.
        var lastPingEchoNs: UInt64?
        var lastStatusNs: UInt64?

        init(serial: UInt64, connection: NWConnection, channel: SecureChannel) {
            self.serial = serial
            self.connection = connection
            self.channel = channel
        }

        /// Hello received, waiting for the Host's user: mid pairing exchange, or pending.
        var isHeld: Bool {
            if pending != nil { return true }
            if case .committed = pairing { return true }
            return false
        }
    }

    /// Where a peer is in the pairing exchange (see PairingCode).
    private enum PairingStage {
        case none
        /// `pairCommit` sent; the Speaker's `pairNonce` is due.
        case committed(hostNonce: Data)
        /// Admitted while its `pairNonce` was already on the way: that one nonce is ignored.
        case admittedBeforeNonce
        /// The exchange is over; any further `pairNonce` is a protocol error.
        case finished
    }

    private func accept(_ connection: NWConnection) {
        nextPeerSerial += 1
        let peer = Peer(serial: nextPeerSerial, connection: connection,
                        channel: SecureChannel(role: .responder, identity: identity))
        let full = peers.count >= maxPeers
        peers[peer.serial] = peer

        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .failed, .waiting, .cancelled:
                self.drop(peer)
            default:
                break
            }
        }
        connection.start(queue: queue)
        if full {
            close(peer, bye: "too many speakers")   // before any handshake: plaintext
            return
        }

        let timeout = DispatchWorkItem { [weak self, weak peer] in
            guard let self, let peer, peer.hello == nil else { return }
            self.close(peer, bye: "no hello received")
        }
        peer.helloTimeout = timeout
        queue.asyncAfter(deadline: .now() + helloTimeout, execute: timeout)
        receive(from: peer)
    }

    private func receive(from peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveMaxBytes) {
            [weak self, weak peer] data, _, isComplete, error in
            guard let self, let peer, !peer.closed else { return }
            if let data, !data.isEmpty {
                let events: [SecureChannel.Event]
                do {
                    events = try peer.channel.receive(data)
                } catch {
                    self.close(peer, bye: "protocol error: \(error)")
                    return
                }
                // In order: the handshake's last message and the hello often arrive together.
                for event in events {
                    self.handle(event, from: peer)
                    if peer.closed { return }
                }
            }
            if isComplete || error != nil {
                self.drop(peer)
                return
            }
            self.receive(from: peer)
        }
    }

    private func handle(_ event: SecureChannel.Event, from peer: Peer) {
        switch event {
        case .send(let data):
            send(data, to: peer)   // a handshake message
        case .established:
            peer.fingerprint = peer.channel.remoteFingerprint
        case .message(let message):
            handle(message, from: peer)
        case .legacyHello:
            close(peer, bye: Self.legacySpeakerReason)
        case .plaintextBye:
            // Only an initiator recognises one; never reaches the Host.
            close(peer, bye: "protocol error: unexpected plaintext bye")
        }
    }

    private func handle(_ message: WireMessage, from peer: Peer) {
        if case .hello(let hello) = message {
            guard peer.hello == nil else {
                close(peer, bye: "duplicate hello")
                return
            }
            guard hello.proto == wireProtocolVersion else {
                close(peer, bye: "protocol mismatch: host speaks \(wireProtocolVersion), speaker \(hello.proto)")
                return
            }
            // The fields end up in the speaker list, the UI and the log.
            guard [hello.deviceName, hello.appVersion].allSatisfy({ $0.utf8.count <= WireLimits.maxStringBytes }) else {
                close(peer, bye: "hello too long")
                return
            }
            greet(peer, hello: hello)
            return
        }
        guard peer.hello != nil else {
            close(peer, bye: "expected hello")
            return
        }
        switch message {
        case .status(let status):
            guard peer.speaker != nil else { return }   // held for approval: nothing to show yet
            guard allow(&peer.lastStatusNs, every: Self.statusIntervalNs) else { return }
            peer.speaker?.status = status
            peer.speaker?.lastStatusAt = Date()
            publishSpeakers()
        case .ping:
            // Also while held for approval: the echo keeps the Speaker's inactivity watchdog quiet.
            guard allow(&peer.lastPingEchoNs, every: Self.pingEchoIntervalNs) else { return }
            send(message, to: peer)
        case .bye:
            drop(peer)
        case .pairNonce(let speakerNonce):
            guard receivedPairNonce(speakerNonce, from: peer) else {
                close(peer, bye: "unexpected message type \(message.typeByte)")
                return
            }
        case .hello, .welcome, .timeline, .audio, .nowPlaying, .pending, .pairCommit, .pairReveal:
            close(peer, bye: "unexpected message type \(message.typeByte)")
        }
    }

    /// A valid hello: admit the peer, or start the pairing exchange that holds it until the Host's
    /// user decides.
    private func greet(_ peer: Peer, hello: HelloMsg) {
        peer.helloTimeout?.cancel()
        peer.helloTimeout = nil
        var hello = hello
        // Peer-supplied: cleaned once, before the name is listed, shown or logged anywhere.
        hello.deviceName = WireText.displayName(hello.deviceName)
        peer.hello = hello
        peer.address = Self.remoteAddress(of: peer.connection)
        // Records only exist after the handshake, so the key is known by now.
        guard let fingerprint = peer.fingerprint else {
            close(peer, bye: "protocol error: no key")
            return
        }
        // The same key again (a Speaker that reconnected before its old socket timed out, maybe
        // from another address): the newer connection replaces the old one, joined or held.
        let older = peersInOrder().filter { $0 !== peer && $0.fingerprint == fingerprint }

        guard needsApproval(peer) else {
            for other in older { close(other, bye: "replaced by a newer connection") }
            join(peer)
            return
        }
        // Every refusal comes before anything is replaced: a newcomer that is turned away leaves
        // the older connection, and its listed row and code, as they were.
        let heldElsewhere = peers.values.filter { $0.isHeld && $0.fingerprint != fingerprint }.count
        guard heldElsewhere < maxPendingSpeakers else {
            close(peer, bye: "too many pending")
            return
        }
        guard let handshakeHash = peer.channel.handshakeHash else {
            close(peer, bye: "protocol error: no handshake")
            return
        }
        // Without a budget a relay could just reconnect (the same key replaces its last attempt, so
        // the Host shows one row) until the code it gets matches the one the real Speaker shows.
        guard takePairingAttempt() else {
            close(peer, bye: "too many pairing attempts")
            return
        }
        // Held from here on, so the key keeps its place in the list while the older connection
        // (whose code is stale now) goes.
        startPairing(peer, fingerprint: fingerprint, handshakeHash: handshakeHash)
        guard !peer.closed else { return }
        for other in older { close(other, bye: "replaced by a newer connection") }
    }

    private func needsApproval(_ peer: Peer) -> Bool {
        guard let fingerprint = peer.fingerprint else { return true }
        return locked { lockedRequiresApproval && !lockedApprovedKeys.contains(fingerprint) }
    }

    /// Holds the peer: commits to a Host nonce before seeing the Speaker's (PairingCode). The
    /// caller has checked the held cap and spent one exchange of the pairing budget.
    private func startPairing(_ peer: Peer, fingerprint: String, handshakeHash: Data) {
        let hostNonce = PairingCode.makeNonce()
        peer.pairing = .committed(hostNonce: hostNonce)
        if pendingOrder[fingerprint] == nil {
            nextPendingOrder += 1
            pendingOrder[fingerprint] = nextPendingOrder
        }
        // Mid-exchange peers count as held but aren't listed yet, so they must not linger.
        let timeout = DispatchWorkItem { [weak self, weak peer] in
            guard let self, let peer, case .committed = peer.pairing else { return }
            self.close(peer, bye: "pairing timed out")
        }
        peer.pairingTimeout = timeout
        queue.asyncAfter(deadline: .now() + helloTimeout, execute: timeout)
        send(.pairCommit(PairingCode.commitment(handshakeHash: handshakeHash, hostNonce: hostNonce)), to: peer)
    }

    /// Spends one exchange of the pairing budget: `pairingAttemptBurst` at once, then one per
    /// `pairingAttemptInterval`. False when it is used up.
    private func takePairingAttempt() -> Bool {
        pairingBudget.take(nowNs: uptimeNs(), burst: pairingAttemptBurst, interval: pairingAttemptInterval)
    }

    private func cancelPairingTimeout(_ peer: Peer) {
        peer.pairingTimeout?.cancel()
        peer.pairingTimeout = nil
    }

    /// Rate limit: true (and `last` = now) when at least `interval` ns have passed since `last`.
    private func allow(_ last: inout UInt64?, every interval: UInt64) -> Bool {
        let now = uptimeNs()
        if let last, now >= last, now - last < interval { return false }
        last = now
        return true
    }

    /// Forgets the key's place in the pending list once no connection with it is held.
    private func releasePendingOrder(of peer: Peer) {
        guard let fingerprint = peer.fingerprint, pendingOrder[fingerprint] != nil else { return }
        let stillHeld = peers.values.contains { !$0.closed && $0.isHeld && $0.fingerprint == fingerprint }
        if !stillHeld {
            pendingOrder[fingerprint] = nil
        }
    }

    /// The Speaker's nonce: reveal ours, then `pending`, and list the peer with the code both
    /// screens now show. False when no nonce was due (the caller closes the connection).
    private func receivedPairNonce(_ speakerNonce: Data, from peer: Peer) -> Bool {
        switch peer.pairing {
        case .committed(let hostNonce):
            guard let hello = peer.hello, let fingerprint = peer.fingerprint,
                  let handshakeHash = peer.channel.handshakeHash else { return false }
            let code = PairingCode.code(handshakeHash: handshakeHash, hostNonce: hostNonce, speakerNonce: speakerNonce)
            peer.pairing = .finished
            cancelPairingTimeout(peer)
            send(.pairReveal(hostNonce), to: peer)
            send(.pending("Waiting for \(hostDisplayName) to accept this Mac"), to: peer)
            guard !peer.closed else { return true }
            peer.pending = PendingSpeaker(fingerprint: fingerprint, name: hello.deviceName, address: peer.address,
                                          code: code)
            publishPending()
            log.info("speaker awaiting approval: \(hello.deviceName, privacy: .public) @ \(peer.address, privacy: .public) key \(KeyFingerprint.short(fingerprint), privacy: .public)")
            return true
        case .admittedBeforeNonce:
            peer.pairing = .finished
            return true
        case .none, .finished:
            return false
        }
    }

    /// Admits every held peer matching `predicate`, oldest first.
    private func admitHeld(_ predicate: (Peer) -> Bool) {
        for peer in peersInOrder() where peer.isHeld && !peer.closed && predicate(peer) {
            join(peer)
        }
    }

    /// Admits the held peers that no longer need approval (approval turned off, or key approved).
    private func admitAllowedHeld() {
        admitHeld { !self.needsApproval($0) }
    }

    private func join(_ peer: Peer) {
        guard let hello = peer.hello, let fingerprint = peer.fingerprint, !peer.closed else { return }
        if case .committed = peer.pairing {
            // Admitted mid-exchange: the Speaker answers the commitment it already has.
            peer.pairing = .admittedBeforeNonce
            cancelPairingTimeout(peer)
        }
        if peer.pending != nil {
            peer.pending = nil
            publishPending()
        }
        releasePendingOrder(of: peer)

        // A newer connection with the same key replaces the old one, so this is only a safeguard.
        let idTaken = peers.values.contains { $0 !== peer && $0.speaker?.id == fingerprint }
        let id = idTaken ? "\(fingerprint)#\(peer.serial)" : fingerprint
        peer.speaker = ConnectedSpeaker(id: id, name: hello.deviceName, address: peer.address, fingerprint: fingerprint)

        send(.welcome(WelcomeMsg(hostName: advertisedName ?? serviceName, sessionID: sessionID, timePort: timePort)),
             to: peer)
        if let latestTimeline {
            send(.timeline(latestTimeline), to: peer)
        }
        if let latestNowPlaying {
            send(.nowPlaying(latestNowPlaying), to: peer)
        }
        // Bring the broadcast set up to date first so the backlog ends right at "now"; the pump
        // can't interleave (same queue), so backlog + live is contiguous by construction.
        pump()
        sendBacklog(to: peer)
        guard !peer.closed else { return }
        peer.joined = true
        publishSpeakers()
        log.info("speaker joined: \(hello.deviceName, privacy: .public) @ \(peer.address, privacy: .public)")
    }

    private func sendBacklog(to peer: Peer) {
        guard let end = broadcastEnd, let first = ring.firstFrame else { return }
        var frame = max(first, end - AppConstants.joinBacklogFrames)
        while frame < end && !peer.closed {
            let count = Int(min(Int64(AppConstants.maxFramesPerChunk), end - frame))
            guard let samples = ring.readInt16(startFrame: frame, frames: count) else {
                // Overwritten while reading: continue from the oldest frame that is still safe.
                guard let oldest = oldestSafeFrame(), oldest > frame else { break }
                frame = oldest
                continue
            }
            send(.audio(AudioChunk(startFrame: frame, frameCount: count, samples: samples)), to: peer)
            frame += Int64(count)
        }
    }

    /// Removes the peer and closes it after a best-effort `bye`: sealed once the handshake is done
    /// (only then can the Speaker trust it), plaintext before.
    private func close(_ peer: Peer, bye reason: String) {
        guard !peer.closed else { return }
        log.info("closing connection: \(reason, privacy: .public)")
        remove(peer)
        let connection = peer.connection
        let bye: Data?
        if peer.channel.isEstablished {
            bye = try? peer.channel.seal(.bye(reason))
        } else {
            bye = SecureChannel.plaintextBye(reason)
        }
        if let bye {
            connection.send(content: bye, completion: .contentProcessed { _ in
                connection.cancel()
            })
        } else {
            connection.cancel()
        }
        // Behind a full send buffer the bye may never drain; don't wait for it.
        queue.asyncAfter(deadline: .now() + Self.byeGracePeriod) {
            connection.cancel()
        }
    }

    /// Removes the peer and cancels its connection immediately (peer left or the socket died).
    private func drop(_ peer: Peer) {
        guard !peer.closed else { return }
        remove(peer)
        peer.connection.cancel()
    }

    private func remove(_ peer: Peer) {
        peer.closed = true
        peer.joined = false
        peer.helloTimeout?.cancel()
        peer.helloTimeout = nil
        cancelPairingTimeout(peer)
        peers[peer.serial] = nil
        releasePendingOrder(of: peer)
        if peer.pending != nil {
            peer.pending = nil
            publishPending()
        }
        if peer.speaker != nil {
            publishSpeakers()
        }
    }

    // MARK: Sending

    /// Bytes as they are: handshake messages (everything else goes through `send(body:to:)`).
    private func send(_ data: Data, to peer: Peer) {
        guard !peer.closed else { return }
        let size = data.count
        peer.pendingBytes += size
        peer.connection.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer else { return }
            peer.pendingBytes -= size
            if error != nil {
                self.drop(peer)
            }
        })
        if peer.pendingBytes > maxPendingBytes {
            close(peer, bye: "slow")
        }
    }

    private func send(_ message: WireMessage, to peer: Peer) {
        send(body: WireCodec.encodeBody(message), to: peer)
    }

    /// Seals an encoded message (WireCodec.encodeBody) for this peer and sends it at once: each
    /// record uses up the channel's next nonce, so a sealed record must never be dropped or
    /// reordered — hence sealing here, on `queue`, right before the send.
    private func send(body: Data, to peer: Peer) {
        guard !peer.closed else { return }
        let record: Data
        do {
            record = try peer.channel.seal(body: body)
        } catch {
            close(peer, bye: "protocol error: \(error)")
            return
        }
        send(record, to: peer)
    }

    private func broadcast(_ message: WireMessage) {
        let joined = peers.values.filter { $0.joined }
        guard !joined.isEmpty else { return }
        let body = WireCodec.encodeBody(message)
        for peer in joined {
            send(body: body, to: peer)
        }
    }

    // MARK: Audio pump

    private func startPump() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pumpInterval, repeating: Self.pumpInterval,
                       leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.pump()
        }
        pumpTimer = timer
        timer.resume()
    }

    /// Sends [broadcastEnd, ring.writtenEnd) to every joined peer and advances broadcastEnd.
    /// Runs (and advances the cursor) even with nobody joined, so a joiner's backlog ends at "now".
    private func pump() {
        guard let first = ring.firstFrame, let written = ring.writtenEnd else { return }
        var end = broadcastEnd ?? first
        // Ring restarted after a gap, or we fell behind the overwrite horizon: jump forward.
        if end < max(first, written - ring.capacity) {
            end = safeStart(first: first, written: written)
        }
        let targets = peers.values.filter { $0.joined }
        if targets.isEmpty {
            broadcastEnd = max(end, written)
            return
        }
        while end < written {
            let count = Int(min(Int64(AppConstants.maxFramesPerChunk), written - end))
            guard let samples = ring.readInt16(startFrame: end, frames: count) else {
                // Overwritten or restarted between the checks and the copy: resync next tick.
                if let oldest = oldestSafeFrame() {
                    end = max(end, oldest)
                }
                break
            }
            let body = WireCodec.encodeBody(.audio(AudioChunk(startFrame: end, frameCount: count, samples: samples)))
            for peer in targets where peer.joined {
                send(body: body, to: peer)
            }
            end += Int64(count)
        }
        broadcastEnd = end
    }

    /// Oldest frame worth reading: inside the current run, with headroom (1/8 of the ring) so the
    /// writer doesn't overwrite it again before we get there.
    private func safeStart(first: Int64, written: Int64) -> Int64 {
        max(first, written - ring.capacity + ring.capacity / 8)
    }

    private func oldestSafeFrame() -> Int64? {
        guard let first = ring.firstFrame, let written = ring.writtenEnd else { return nil }
        return safeStart(first: first, written: written)
    }

    // MARK: Helpers

    /// The name Speakers know this Host by: the registered Bonjour name when advertising.
    private var hostDisplayName: String {
        let name = advertisedName ?? serviceName
        return name.isEmpty ? "the Host" : name
    }

    /// Peers in connection order (a snapshot: closing peers while iterating is fine).
    private func peersInOrder() -> [Peer] {
        peers.keys.sorted().compactMap { peers[$0] }
    }

    private func publishSpeakers() {
        let list = peersInOrder().compactMap { $0.speaker }
        locked { lockedSpeakers = list }
        DispatchQueue.main.async { [weak self] in
            self?.onSpeakersChanged?(list)
        }
    }

    /// One entry per pending key (the newest connection's name/address/code), in the order the
    /// keys were first held (`pendingOrder`), so a row keeps its place when its Speaker reconnects.
    private func publishPending() {
        var newest: [String: PendingSpeaker] = [:]
        for peer in peersInOrder() {
            if let pending = peer.pending { newest[pending.fingerprint] = pending }
        }
        let rank = { (entry: PendingSpeaker) in (self.pendingOrder[entry.fingerprint] ?? .max, entry.fingerprint) }
        let list = newest.values.sorted { rank($0) < rank($1) }
        locked { lockedPending = list }
        DispatchQueue.main.async { [weak self] in
            self?.onPendingChanged?(list)
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    private static func remoteAddress(of connection: NWConnection) -> String {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        if case .hostPort(let host, _) = endpoint {
            return SpeakerClient.describe(SpeakerClient.normalized(host))
        }
        return "\(endpoint)"
    }
}
