import Foundation
import Network
import os

public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var endpoint: NWEndpoint

    public init(id: String, name: String, endpoint: NWEndpoint) {
        self.id = id; self.name = name; self.endpoint = endpoint
    }
}

/// Bonjour browser for Hosts (`bonjourServiceType`). onChange fires on the main queue, with each
/// service's name cleaned for display (see hosts(from:)).
public final class HostBrowser {
    public init() {}

    deinit {
        browser?.cancel()
    }

    public var onChange: (([DiscoveredHost]) -> Void)?

    private let queue = DispatchQueue(label: "MacAudioSync.HostBrowser", qos: .utility)
    private let log = Logger(subsystem: "MacAudioSync", category: "HostBrowser")
    // Confined to `queue`.
    private var browser: NWBrowser?
    private var running = false

    private static let restartDelay: TimeInterval = 2

    public func start() {
        queue.sync {
            guard !running else { return }
            running = true
            startBrowser()
        }
    }

    public func stop() {
        queue.sync {
            running = false
            browser?.cancel()
            browser = nil
        }
    }

    private func startBrowser() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: bonjourServiceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, browser === self.browser else { return }
            self.publish(results)
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, browser === self.browser else { return }
            switch state {
            case .failed(let error):
                self.log.error("browser failed: \(SpeakerClient.describe(error), privacy: .public)")
                browser.cancel()
                self.browser = nil
                self.queue.asyncAfter(deadline: .now() + Self.restartDelay) { [weak self] in
                    guard let self, self.running, self.browser == nil else { return }
                    self.startBrowser()
                }
            case .waiting(let error):
                self.log.error("browser waiting: \(SpeakerClient.describe(error), privacy: .public)")
            default:
                break
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    private func publish(_ results: Set<NWBrowser.Result>) {
        let hosts = Self.hosts(from: results.map(\.endpoint))
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(hosts)
        }
    }

    /// One entry per service, sorted by name. Anyone on the LAN can advertise a service under any
    /// name, so `name` is cleaned (WireText.displayName) before it is shown — next to the pairing
    /// code, too, while this Mac waits for approval; `id` and `endpoint` keep the raw name, which
    /// is what dialling and telling services apart need.
    static func hosts(from endpoints: [NWEndpoint]) -> [DiscoveredHost] {
        var seen = Set<String>()
        var hosts: [DiscoveredHost] = []
        for endpoint in endpoints {
            guard case .service(let name, let type, let domain, _) = endpoint else { continue }
            // One service can show up once per interface; list it once.
            let id = "\(name).\(type).\(domain)"
            if seen.insert(id).inserted {
                hosts.append(DiscoveredHost(id: id, name: WireText.displayName(name), endpoint: endpoint))
            }
        }
        hosts.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        return hosts
    }
}

public enum SpeakerClientState: Equatable, Sendable {
    case idle
    case connecting
    case connected
    case failed(String)
}

/// One TCP connection to a Host. All callbacks are delivered on `queue`.
///
/// Behaviour: TCP_NODELAY + keepalive; on ready starts a SecureChannel handshake (Noise XX, this
/// Mac as initiator with `identity`). Once it completes, `hostFingerprint` is set and `hello` goes
/// out as the first record; everything sent afterwards (pings, status, pairNonce, bye) is sealed,
/// and nothing is sent before. Any protocol, handshake or decryption error → disconnect with
/// .failed("protocol error: …"). A plaintext `bye` before the handshake completes (an older or
/// full Host — or anyone on the LAN, it is unauthenticated) → .failed("refused by host: …") with
/// the text sanitised so it never reads as the Host's user declining this Mac, and it is not
/// delivered to onMessage. `remoteHost` is the resolved peer address from
/// `connection.currentPath?.remoteEndpoint` (needed for UDP clock sync). Sends a ping every 2 s;
/// no bytes for 6 s → .failed("timeout").
///
/// Pairing (see PairingCode) is handled here and never reaches onMessage: one `pairCommit`
/// before `welcome` is answered with a fresh `pairNonce` (if `shouldAnswerPairing` allows it;
/// otherwise .failed(pairingLimitReason) and nothing is sent); the `pairReveal` that follows must
/// match the commitment (else .failed("pairing failed: …")), and then onPairingCode reports the
/// code before the `pending` that comes next is delivered. Before `welcome` only the pairing messages,
/// `pending` (after the code), `bye` and ping echoes are accepted (a Host holding this Mac for
/// approval sends nothing else). `welcome.hostName` is passed on cleaned (WireText.displayName).
public final class SpeakerClient {
    public init(queue: DispatchQueue, hello: HelloMsg, identity: IdentityKey) {
        self.queue = queue
        self.hello = hello
        self.identity = identity
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(queue))
    }

    deinit {
        watchdog?.cancel()
        pingTimer?.cancel()
        connection?.cancel()
    }

    public let queue: DispatchQueue
    public let hello: HelloMsg

    public var onState: ((SpeakerClientState) -> Void)?
    public var onMessage: ((WireMessage) -> Void)?
    /// The six-digit pairing code ("123 456") while the Host holds this Mac for approval; the
    /// Host's user sees the same code next to this Mac's name. Called on `queue`, before the
    /// `.pending` that follows it reaches onMessage.
    public var onPairingCode: ((String) -> Void)?
    /// Asked on `queue` when a valid `pairCommit` arrives, before a nonce is generated or sent.
    /// false → the client sends nothing and fails with `pairingLimitReason`; nil allows every
    /// exchange. Lets the owner cap how many codes one user-initiated connect can produce.
    public var shouldAnswerPairing: (() -> Bool)?
    /// The failure reason when `shouldAnswerPairing` refuses an exchange.
    public static let pairingLimitReason = "pairing limit reached"
    /// The failure reason when the Host is a v1 build, which can't read the handshake.
    public static let olderHostReason = "the Host runs an older version of Mac Audio Sync: update it to 2.0"

    /// Resolved peer address once connected.
    public var remoteHost: NWEndpoint.Host? {
        lock.lock(); defer { lock.unlock() }
        return lockedRemoteHost
    }

    /// KeyFingerprint of the Host's key, proven by the handshake; set once it completes (nil
    /// before, and from the next connect() on). Thread-safe.
    public var hostFingerprint: String? {
        lock.lock(); defer { lock.unlock() }
        return lockedHostFingerprint
    }

    /// Tests: every chunk read from the socket, before decryption. Called on `queue`.
    var onRawBytes: ((Data) -> Void)?

    // MARK: State — confined to `queue` unless noted

    /// One shared key (value = the queue's identity), so creating many clients on one queue
    /// doesn't pile up queue-specific entries.
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    /// This Mac's static key for the handshake (immutable).
    private let identity: IdentityKey
    private var connection: NWConnection?
    /// The current connection's handshake and record state (a new one per connection).
    private var channel: SecureChannel?
    private var pairing = PairingStage.none
    private var state: SpeakerClientState = .idle
    /// Bumped whenever the current connection is torn down; stale callbacks compare against it.
    private var generation: UInt64 = 0
    private var isReady = false
    private var receivedWelcome = false
    /// One-shot: connect timeout until ready, then the inactivity watchdog (re-armed on every read).
    private var watchdog: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?

    /// Where the current connection is in the pairing exchange (see PairingCode).
    private enum PairingStage {
        case none
        /// `pairCommit` received and our `pairNonce` sent; the Host's `pairReveal` is due.
        case committed(commitment: Data, speakerNonce: Data)
        /// The reveal matched: the code has been reported.
        case revealed
    }

    private let lock = NSLock()
    private var lockedRemoteHost: NWEndpoint.Host?
    private var lockedHostFingerprint: String?

    // Tunables (internal so tests can shrink them; set before connect()).
    var connectTimeout: TimeInterval = 10
    var inactivityTimeout: TimeInterval = 6
    var pingInterval: TimeInterval = 2

    private static let receiveMaxBytes = 256 * 1024

    // MARK: Public API

    public func connect(to endpoint: NWEndpoint) {
        perform { self.connectOnQueue(endpoint) }
    }

    public func disconnect() {
        perform {
            self.tearDown()
            self.setState(.idle)
        }
    }

    /// Sealed and sent once the handshake is done; dropped before that (like anything sent before
    /// the connection is ready).
    public func send(_ message: WireMessage) {
        let body = WireCodec.encodeBody(message)
        perform { self.sendRecord(body) }
    }

    /// "192.168.1.5", "192.168.1.5:52740", "[fe80::1%en0]:52740", "macbook.local" → endpoint
    /// (default port AppConstants.tcpPort). nil if unparsable.
    public static func endpoint(fromManualAddress text: String) -> NWEndpoint? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }

        let hostText: Substring
        var portText: Substring?
        if input.hasPrefix("[") {
            // "[v6]" or "[v6]:port"
            guard let close = input.firstIndex(of: "]") else { return nil }
            hostText = input[input.index(after: input.startIndex)..<close]
            let rest = input[input.index(after: close)...]
            if !rest.isEmpty {
                guard rest.first == ":" else { return nil }
                portText = rest.dropFirst()
            }
            guard IPv6Address(String(hostText)) != nil else { return nil }
        } else {
            let colons = input.filter { $0 == ":" }.count
            if colons > 1 {
                // Bare IPv6, no port.
                hostText = Substring(input)
                guard IPv6Address(input) != nil else { return nil }
            } else {
                if colons == 1, let colon = input.firstIndex(of: ":") {
                    hostText = input[..<colon]
                    portText = input[input.index(after: colon)...]
                } else {
                    hostText = Substring(input)
                }
                guard isValidHostName(hostText) else { return nil }
            }
        }

        var port = NWEndpoint.Port(rawValue: AppConstants.tcpPort) ?? .any
        if let portText {
            guard !portText.isEmpty, portText.allSatisfy(\.isASCIIDigitCharacter),
                  let value = UInt16(portText), value > 0,
                  let parsed = NWEndpoint.Port(rawValue: value) else { return nil }
            port = parsed
        }
        return .hostPort(host: NWEndpoint.Host(String(hostText)), port: port)
    }

    // MARK: Connection lifecycle

    private func connectOnQueue(_ endpoint: NWEndpoint) {
        tearDown()
        let gen = generation
        channel = SecureChannel(role: .initiator, identity: identity)
        pairing = .none
        receivedWelcome = false
        setRemoteHost(nil)
        setHostFingerprint(nil)

        let connection = NWConnection(to: endpoint, using: Self.makeTCPParameters())
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.generation == gen else { return }
            self.handle(state, of: connection, generation: gen)
        }
        armWatchdog(after: connectTimeout, generation: gen)
        setState(.connecting)
        guard generation == gen else { return }   // onState may have disconnected
        connection.start(queue: queue)
    }

    private func handle(_ state: NWConnection.State, of connection: NWConnection, generation gen: UInt64) {
        switch state {
        case .preparing:
            setState(.connecting)
        case .ready:
            isReady = true
            setRemoteHost(Self.resolvedHost(of: connection))
            // The handshake starts before anyone hears about .connected; hello follows as the first
            // record once it completes (nothing can be sealed before).
            guard let channel else { return }
            do {
                sendData(try channel.start())
            } catch {
                return fail("protocol error: \(error)")
            }
            armWatchdog(after: inactivityTimeout, generation: gen)
            startPing(generation: gen)
            receive(on: connection, generation: gen)
            setState(.connected)
        case .waiting(let error), .failed(let error):
            fail(Self.describe(error))
        default:
            break
        }
    }

    private func receive(on connection: NWConnection, generation gen: UInt64) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveMaxBytes) {
            [weak self] data, _, isComplete, error in
            guard let self, self.generation == gen else { return }
            if let data, !data.isEmpty {
                self.armWatchdog(after: inactivityTimeout, generation: gen)
                self.onRawBytes?(data)
                guard self.generation == gen, let channel = self.channel else { return }
                let events: [SecureChannel.Event]
                do {
                    events = try channel.receive(data)
                } catch {
                    self.fail("protocol error: \(error)")
                    return
                }
                // In order: the handshake's reply must go out before hello is sealed.
                for event in events {
                    self.handle(event)
                    guard self.generation == gen else { return }
                }
            }
            if let error {
                self.fail(Self.describe(error))
            } else if isComplete {
                self.fail("connection closed by host")
            } else {
                self.receive(on: connection, generation: gen)
            }
        }
    }

    /// Acts on one channel event. May tear the connection down.
    private func handle(_ event: SecureChannel.Event) {
        switch event {
        case .send(let data):
            sendData(data)   // a handshake message
        case .established:
            setHostFingerprint(channel?.remoteFingerprint)
            sendRecord(WireCodec.encodeBody(.hello(hello)))
        case .message(let message):
            deliver(message)
        case .plaintextBye(let reason):
            // Unauthenticated: no onMessage(.bye), so it can't count as the Host declining us.
            fail(Self.refusal(reason))
        case .legacyHello:
            fail("protocol error: unexpected hello")   // only a responder sees one
        }
    }

    /// Validates and forwards one message from the Host. May tear the connection down.
    private func deliver(_ message: WireMessage) {
        switch message {
        case .welcome(var welcome):
            guard !receivedWelcome else { return fail("protocol error: duplicate welcome") }
            guard welcome.proto == wireProtocolVersion else {
                return fail("protocol mismatch: host speaks \(welcome.proto), this app \(wireProtocolVersion)")
            }
            receivedWelcome = true
            // Shown in the UI: one clean line, whatever the Host sent.
            welcome.hostName = WireText.displayName(welcome.hostName)
            onMessage?(.welcome(welcome))
        case .bye(let reason):
            let gen = generation
            onMessage?(message)
            guard generation == gen else { return }   // the callback already disconnected
            fail(reason.isEmpty ? "closed by host" : "closed by host: \(reason)")
        case .pending:
            // Allowed before welcome: the Host holds us until its user accepts this Mac — always
            // right after the pairing exchange, so the code is on screen first.
            guard !receivedWelcome else { return fail("protocol error: pending after welcome") }
            guard case .revealed = pairing else { return fail("protocol error: pending before the pairing code") }
            onMessage?(message)
        case .pairCommit(let commitment):
            // Once per connection: the Host is committed to its nonce before it sees ours.
            guard !receivedWelcome, case .none = pairing else {
                return fail("protocol error: unexpected message type \(message.typeByte)")
            }
            // Asked before anything of ours is generated or sent: a refusal leaves the Host with
            // no nonce, so this exchange gives nobody a code to try.
            if let shouldAnswerPairing {
                let gen = generation
                let allowed = shouldAnswerPairing()
                guard generation == gen else { return }   // the callback disconnected
                guard allowed else { return fail(Self.pairingLimitReason) }
            }
            let speakerNonce = PairingCode.makeNonce()
            pairing = .committed(commitment: commitment, speakerNonce: speakerNonce)
            sendRecord(WireCodec.encodeBody(.pairNonce(speakerNonce)))
        case .pairReveal(let hostNonce):
            guard !receivedWelcome, case .committed(let commitment, let speakerNonce) = pairing,
                  let handshakeHash = channel?.handshakeHash else {
                return fail("protocol error: unexpected message type \(message.typeByte)")
            }
            guard PairingCode.verify(commitment: commitment, handshakeHash: handshakeHash, hostNonce: hostNonce) else {
                return fail("pairing failed: the code from the Host did not verify")
            }
            pairing = .revealed
            onPairingCode?(PairingCode.code(handshakeHash: handshakeHash, hostNonce: hostNonce,
                                            speakerNonce: speakerNonce))
        case .ping:
            // The echo of our own ping; a Host holding us for approval echoes them before welcome.
            onMessage?(message)
        case .hello, .status, .pairNonce:
            fail("protocol error: unexpected message type \(message.typeByte)")
        case .timeline, .audio, .nowPlaying:
            guard receivedWelcome else { return fail("protocol error: expected welcome") }
            onMessage?(message)
        }
    }

    /// Seals an encoded message (WireCodec.encodeBody) and sends it. Before the handshake is done
    /// there is nothing to seal with, and the message is dropped. A sealed record has used up a
    /// nonce, so it always goes out, in sealing order (everything here runs on `queue`).
    private func sendRecord(_ body: Data) {
        guard isReady, connection != nil, let channel, channel.isEstablished else { return }
        let record: Data
        do {
            record = try channel.seal(body: body)
        } catch {
            return fail("protocol error: \(error)")
        }
        sendData(record)
    }

    /// The failure reason for a plaintext `bye`. Anyone on the LAN can inject one before the
    /// handshake completes, so its text is only a hint: printable ASCII, bounded, and dropped
    /// entirely when it could read as the Host's user declining this Mac (AppModel.isDeclined
    /// would then stop retrying). A v1 Host can't parse the handshake frame and answers
    /// "protocol error: unknownType(64)": that one is reported as `olderHostReason`.
    static func refusal(_ reason: String) -> String {
        let printable = String(String.UnicodeScalarView(reason.unicodeScalars.filter { (0x20...0x7E).contains($0.value) }))
        let text = String(printable.prefix(200)).trimmingCharacters(in: .whitespaces)
        if text.contains("unknownType(\(SecureChannel.handshakeKind))") {
            return olderHostReason
        }
        let lowered = text.lowercased()
        guard !text.isEmpty, !lowered.contains(HostServer.notAcceptedReason), !lowered.contains("declined") else {
            return "refused by host"
        }
        return "refused by host: \(text)"
    }

    private func sendData(_ data: Data) {
        guard isReady, let connection else { return }
        let gen = generation
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, let error, self.generation == gen else { return }
            self.fail(Self.describe(error))
        })
    }

    private func fail(_ reason: String) {
        tearDown()
        setState(.failed(reason))
    }

    /// Cancels the connection and timers without reporting anything.
    private func tearDown() {
        generation &+= 1
        isReady = false
        watchdog?.cancel()
        watchdog = nil
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        channel = nil
    }

    private func setState(_ newState: SpeakerClientState) {
        guard newState != state else { return }
        state = newState
        onState?(newState)
    }

    private func armWatchdog(after seconds: TimeInterval, generation gen: UInt64) {
        if let watchdog {
            watchdog.schedule(deadline: .now() + seconds)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.fail("timeout")
        }
        watchdog = timer
        timer.resume()
    }

    private func startPing(generation gen: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingInterval, repeating: pingInterval,
                       leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.sendRecord(WireCodec.encodeBody(.ping(HostClock.nowNs())))
        }
        pingTimer = timer
        timer.resume()
    }

    private func setRemoteHost(_ host: NWEndpoint.Host?) {
        lock.lock(); lockedRemoteHost = host; lock.unlock()
    }

    private func setHostFingerprint(_ fingerprint: String?) {
        lock.lock(); lockedHostFingerprint = fingerprint; lock.unlock()
    }

    /// Runs inline when already on `queue`, otherwise asynchronously on it (never blocks the caller).
    private func perform(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(queue) {
            body()
        } else {
            queue.async(execute: body)
        }
    }

    private static func resolvedHost(of connection: NWConnection) -> NWEndpoint.Host? {
        if case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint {
            return normalized(host)
        }
        if case .hostPort(let host, _) = connection.endpoint {
            return normalized(host)
        }
        return nil
    }

    private static func isValidHostName(_ name: Substring) -> Bool {
        guard !name.isEmpty, name.count <= 253 else { return false }
        if name.allSatisfy({ $0.isASCIIDigitCharacter || $0 == "." }) {
            // Looks numeric: must be a strict dotted quad (IPv4Address accepts "1.2.3" as 1.2.0.3).
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts.allSatisfy { part in
                !part.isEmpty && part.count <= 3 && (Int(part).map { $0 <= 255 } ?? false)
            }
        }
        var labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty == true {
            labels.removeLast()   // fully-qualified trailing dot
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }
}

// MARK: - Shared networking helpers (used by HostServer and HostBrowser too)

extension SpeakerClient {
    /// TCP parameters for both ends of the Host ⇄ Speaker stream.
    static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 4
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // No AWDL: peer-to-peer Wi-Fi makes the radio hop channels, adding latency spikes.
        parameters.includePeerToPeer = false
        // .responsiveData, not .interactiveVoice/.interactiveVideo: those map to the Wi-Fi
        // voice/video access categories, meant for small real-time (UDP) packets, and typically
        // lose frame aggregation — bad for a 1.5 Mbit/s TCP stream that the Speakers buffer by
        // hundreds of ms anyway. responsiveData still marks the flow latency-sensitive.
        parameters.serviceClass = .responsiveData
        return parameters
    }

    /// IPv4-mapped IPv6 ("::ffff:a.b.c.d") → plain IPv4; IPv4 loses its interface scope
    /// ("192.168.1.5%en0" from a Bonjour resolve), which means nothing for IPv4. IPv6 keeps its
    /// scope (link-local addresses need it).
    static func normalized(_ host: NWEndpoint.Host) -> NWEndpoint.Host {
        switch host {
        case .ipv6(let address):
            if let v4 = address.asIPv4, let plain = IPv4Address(v4.rawValue) {
                return .ipv4(plain)
            }
            return host
        case .ipv4(let address):
            if address.interface != nil, let plain = IPv4Address(address.rawValue) {
                return .ipv4(plain)
            }
            return host
        default:
            return host
        }
    }

    /// "192.168.1.5", "fe80::1%en0", "macbook.local".
    static func describe(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return "\(host)"
        }
    }

    /// Short human-readable text for the UI ("Connection refused").
    static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code): return String(cString: strerror(code.rawValue))
        case .dns(let code): return "DNS error \(code)"
        default: return error.localizedDescription
        }
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
