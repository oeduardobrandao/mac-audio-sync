import Foundation
import Network
import os

public struct PendingSpeaker: Identifiable, Equatable, Sendable {
    /// The Speaker's deviceID.
    public var id: String
    public var name: String
    public var address: String

    public init(id: String, name: String, address: String) {
        self.id = id; self.name = name; self.address = address
    }
}

public struct ConnectedSpeaker: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var status: StatusMsg?
    public var lastStatusAt: Date?

    public init(id: String, name: String, address: String, status: StatusMsg? = nil, lastStatusAt: Date? = nil) {
        self.id = id; self.name = name; self.address = address; self.status = status; self.lastStatusAt = lastStatusAt
    }
}

/// TCP server for Speakers. Advertises `bonjourServiceType` with `serviceName`.
///
/// Behaviour:
///  - NWListener on `port`, TCP_NODELAY, keepalive. A busy fixed port is retried a few times
///    (a listener that was just cancelled releases its socket asynchronously) before falling back
///    to an ephemeral port.
///  - Per connection: wait for `hello` (close after 5 s without one, or on proto mismatch / oversized
///    fields with a `bye`). At most `maxPeers` connections at a time; more get `bye`.
///  - Approval: with `requiresApproval` on, a hello whose deviceID is not in `approvedDeviceIDs` is
///    held: the peer gets `pending` and nothing else (its pings are still echoed, so the Speaker's
///    inactivity watchdog stays quiet) until approve() / deny() / approval being turned off. At most
///    `maxPendingSpeakers` are held; a held peer that disconnects leaves the pending list.
///  - Join (on hello, or when a held peer is admitted) — on the server's serial queue — send welcome,
///    the latest timeline, the latest nowPlaying, then a backlog of audio from the ring:
///    frames [max(ring.firstFrame, broadcastEnd - joinBacklogFrames), broadcastEnd), then add the
///    connection to the broadcast set so it receives every later chunk contiguously.
///  - Audio pump: a 10 ms timer on the serial queue sends ring frames [broadcastEnd, ring.writtenEnd)
///    in chunks of <= AppConstants.maxFramesPerChunk, encoded once and sent to all joined
///    connections. If ring.firstFrame > broadcastEnd (gap), jump broadcastEnd forward.
///  - Back-pressure: track unacknowledged bytes per connection; > 8 MB → send bye and close it.
///  - `status` messages update ConnectedSpeaker.status. `ping` is echoed back.
///  - onSpeakersChanged fires on the main queue on join/leave/status; onPendingChanged on the main
///    queue whenever the pending list changes.
///  - Validates every message; protocol errors close only that connection.
public final class HostServer {
    public init(ring: RingBuffer, serviceName: String, sessionID: String, timePort: UInt16) {
        self.ring = ring
        self.serviceName = serviceName
        self.sessionID = sessionID
        self.timePort = timePort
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

    public var onSpeakersChanged: (([ConnectedSpeaker]) -> Void)?

    /// The `bye` reason deny() sends; a Speaker receiving it stops retrying.
    static let notAcceptedReason = "not accepted"

    // MARK: Approval (pairing)

    /// When true, a Speaker whose deviceID is not in `approvedDeviceIDs` is held after `hello`:
    /// it gets `.pending("Waiting for <host> to accept this Mac")`, appears in `pendingSpeakers`
    /// and receives nothing else until approve()/deny(). Thread-safe; can change at any time
    /// (turning it off admits everyone pending).
    public var requiresApproval: Bool {
        get { locked { lockedRequiresApproval } }
        set {
            locked { lockedRequiresApproval = newValue }
            queue.async { [weak self] in self?.admitAllowedPending() }
        }
    }
    /// Device IDs admitted without asking. Thread-safe. approve() inserts into it.
    public var approvedDeviceIDs: Set<String> {
        get { locked { lockedApprovedIDs } }
        set {
            locked { lockedApprovedIDs = newValue }
            queue.async { [weak self] in self?.admitAllowedPending() }
        }
    }
    /// Main queue, whenever the pending list changes.
    public var onPendingChanged: (([PendingSpeaker]) -> Void)?
    /// Thread-safe snapshot.
    public var pendingSpeakers: [PendingSpeaker] { locked { lockedPending } }
    /// Admit a pending Speaker (and remember its deviceID). Thread-safe.
    public func approve(deviceID: String) {
        locked { _ = lockedApprovedIDs.insert(deviceID) }
        queue.async { [weak self] in
            guard let self else { return }
            // Matching on the pending ID also admits a Speaker that sent no deviceID.
            self.admitPending { $0.pending?.id == deviceID }
            self.admitAllowedPending()
        }
    }
    /// Reject a pending Speaker: `bye("not accepted")` and close. Thread-safe.
    public func deny(deviceID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            for peer in self.peersInOrder() where peer.pending?.id == deviceID {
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
    var helloTimeout: TimeInterval = 5
    var maxPendingBytes = 8 * 1024 * 1024
    /// Concurrent connections (handshaking, pending and joined). Each joined Speaker can tie up
    /// ~maxPendingBytes of send buffer, so this bounds the Host's memory against a flood.
    var maxPeers = 16
    var maxPendingSpeakers = 8
    /// Attempts on a busy fixed port before falling back to an ephemeral one.
    var fixedPortRetries = 5
    var fixedPortRetryDelay: TimeInterval = 0.2

    // MARK: State — everything below is confined to `queue` unless noted

    private let queue = DispatchQueue(label: "MacAudioSync.HostServer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let log = Logger(subsystem: "MacAudioSync", category: "HostServer")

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
    /// Exclusive end of the frames already sent to the broadcast set. nil until the ring has data.
    private var broadcastEnd: Int64?
    private var latestTimeline: TimelineMsg?
    private var latestNowPlaying: NowPlayingMsg?

    /// Guards the `locked*` properties (read and written from any thread).
    private let lock = NSLock()
    private var lockedPort: UInt16?
    private var lockedSpeakers: [ConnectedSpeaker] = []
    private var lockedRequiresApproval = false
    private var lockedApprovedIDs: Set<String> = []
    private var lockedPending: [PendingSpeaker] = []
    private var lockedAdvertisedName: String?

    private static let receiveMaxBytes = 256 * 1024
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
        var framer = WireFramer()
        var hello: HelloMsg?
        /// Remote address, set when the hello arrives.
        var address = ""
        /// Set while held for approval (hello received, not admitted yet).
        var pending: PendingSpeaker?
        /// Set once admitted; these peers are listed in `speakers`.
        var speaker: ConnectedSpeaker?
        /// In the broadcast set (backlog sent).
        var joined = false
        var closed = false
        /// Bytes handed to `send` whose completion has not fired yet.
        var pendingBytes = 0
        var helloTimeout: DispatchWorkItem?

        init(serial: UInt64, connection: NWConnection) {
            self.serial = serial
            self.connection = connection
        }
    }

    private func accept(_ connection: NWConnection) {
        nextPeerSerial += 1
        let peer = Peer(serial: nextPeerSerial, connection: connection)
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
            close(peer, bye: "too many speakers")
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
                let messages: [WireMessage]
                do {
                    messages = try peer.framer.push(data)
                } catch {
                    self.close(peer, bye: "protocol error: \(error)")
                    return
                }
                for message in messages {
                    self.handle(message, from: peer)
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
            guard [hello.deviceName, hello.deviceID, hello.appVersion]
                    .allSatisfy({ $0.utf8.count <= WireLimits.maxStringBytes }) else {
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
            peer.speaker?.status = status
            peer.speaker?.lastStatusAt = Date()
            publishSpeakers()
        case .ping:
            // Also while held for approval: the echo keeps the Speaker's inactivity watchdog quiet.
            send(WireCodec.encode(message), to: peer)
        case .bye:
            drop(peer)
        case .hello, .welcome, .timeline, .audio, .nowPlaying, .pending:
            close(peer, bye: "unexpected message type \(message.typeByte)")
        }
    }

    /// A valid hello: admit the peer, or hold it until the Host's user decides.
    private func greet(_ peer: Peer, hello: HelloMsg) {
        peer.helloTimeout?.cancel()
        peer.helloTimeout = nil
        peer.hello = hello
        peer.address = Self.remoteAddress(of: peer.connection)

        // A Speaker that reconnects before its old socket timed out replaces the old connection
        // (joined or held).
        for other in peersInOrder() where other !== peer && other.hello?.deviceID == hello.deviceID
            && other.address == peer.address {
            close(other, bye: "replaced by a newer connection")
        }

        if needsApproval(peer) {
            hold(peer)
        } else {
            join(peer)
        }
    }

    private func needsApproval(_ peer: Peer) -> Bool {
        guard let hello = peer.hello else { return true }
        return locked { lockedRequiresApproval && !lockedApprovedIDs.contains(hello.deviceID) }
    }

    private func hold(_ peer: Peer) {
        guard let hello = peer.hello else { return }
        guard peers.values.filter({ $0.pending != nil }).count < maxPendingSpeakers else {
            close(peer, bye: "too many pending")
            return
        }
        let id = hello.deviceID.isEmpty ? "speaker-\(peer.serial)" : hello.deviceID
        peer.pending = PendingSpeaker(id: id, name: hello.deviceName, address: peer.address)
        send(WireCodec.encode(.pending("Waiting for \(hostDisplayName) to accept this Mac")), to: peer)
        guard !peer.closed else { return }
        publishPending()
        log.info("speaker awaiting approval: \(hello.deviceName, privacy: .public) @ \(peer.address, privacy: .public)")
    }

    /// Admits every held peer matching `predicate`, oldest first.
    private func admitPending(_ predicate: (Peer) -> Bool) {
        for peer in peersInOrder() where peer.pending != nil && !peer.closed && predicate(peer) {
            join(peer)
        }
    }

    /// Admits the held peers that no longer need approval (approval turned off, or ID approved).
    private func admitAllowedPending() {
        admitPending { !self.needsApproval($0) }
    }

    private func join(_ peer: Peer) {
        guard let hello = peer.hello, !peer.closed else { return }
        if peer.pending != nil {
            peer.pending = nil
            publishPending()
        }

        let baseID = hello.deviceID.isEmpty ? "speaker-\(peer.serial)" : hello.deviceID
        // Same device ID from a different address (e.g. a cloned install): keep both, distinct IDs.
        let idTaken = peers.values.contains { $0 !== peer && $0.speaker?.id == baseID }
        let id = idTaken ? "\(baseID)#\(peer.serial)" : baseID
        peer.speaker = ConnectedSpeaker(id: id, name: hello.deviceName, address: peer.address)

        send(WireCodec.encode(.welcome(WelcomeMsg(hostName: advertisedName ?? serviceName, sessionID: sessionID,
                                                  timePort: timePort))), to: peer)
        if let latestTimeline {
            send(WireCodec.encode(.timeline(latestTimeline)), to: peer)
        }
        if let latestNowPlaying {
            send(WireCodec.encode(.nowPlaying(latestNowPlaying)), to: peer)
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
            send(WireCodec.encode(.audio(AudioChunk(startFrame: frame, frameCount: count, samples: samples))),
                 to: peer)
            frame += Int64(count)
        }
    }

    /// Removes the peer and closes it after a best-effort `bye`.
    private func close(_ peer: Peer, bye reason: String) {
        guard !peer.closed else { return }
        log.info("closing connection: \(reason, privacy: .public)")
        remove(peer)
        let connection = peer.connection
        connection.send(content: WireCodec.encode(.bye(reason)), completion: .contentProcessed { _ in
            connection.cancel()
        })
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
        peers[peer.serial] = nil
        if peer.pending != nil {
            peer.pending = nil
            publishPending()
        }
        if peer.speaker != nil {
            publishSpeakers()
        }
    }

    // MARK: Sending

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

    private func broadcast(_ message: WireMessage) {
        let joined = peers.values.filter { $0.joined }
        guard !joined.isEmpty else { return }
        let data = WireCodec.encode(message)
        for peer in joined {
            send(data, to: peer)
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
            let data = WireCodec.encode(.audio(AudioChunk(startFrame: end, frameCount: count, samples: samples)))
            for peer in targets where peer.joined {
                send(data, to: peer)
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

    /// One entry per pending device ID (the newest connection's name/address), oldest first.
    private func publishPending() {
        var seen = Set<String>()
        var list: [PendingSpeaker] = []
        for peer in peersInOrder().reversed() {
            if let pending = peer.pending, seen.insert(pending.id).inserted {
                list.append(pending)
            }
        }
        list.reverse()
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
