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

/// Bonjour browser for Hosts (`bonjourServiceType`). onChange fires on the main queue.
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
        var seen = Set<String>()
        var hosts: [DiscoveredHost] = []
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            // One service can show up once per interface; list it once.
            let id = "\(name).\(type).\(domain)"
            if seen.insert(id).inserted {
                hosts.append(DiscoveredHost(id: id, name: name, endpoint: result.endpoint))
            }
        }
        hosts.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(hosts)
        }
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
/// Behaviour: TCP_NODELAY + keepalive; on ready sends `hello`; de-frames with WireFramer; any
/// protocol error → disconnect with .failed. `remoteHost` is the resolved peer address from
/// `connection.currentPath?.remoteEndpoint` (needed for UDP clock sync). Sends a ping every 2 s;
/// no bytes for 6 s → .failed("timeout"). Before `welcome` only `pending`, `bye` and ping echoes are
/// accepted (a Host holding this Mac for approval sends nothing else).
public final class SpeakerClient {
    public init(queue: DispatchQueue, hello: HelloMsg) {
        self.queue = queue
        self.hello = hello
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

    /// Resolved peer address once connected.
    public var remoteHost: NWEndpoint.Host? {
        lock.lock(); defer { lock.unlock() }
        return lockedRemoteHost
    }

    // MARK: State — confined to `queue` unless noted

    /// One shared key (value = the queue's identity), so creating many clients on one queue
    /// doesn't pile up queue-specific entries.
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    private var connection: NWConnection?
    private var framer = WireFramer()
    private var state: SpeakerClientState = .idle
    /// Bumped whenever the current connection is torn down; stale callbacks compare against it.
    private var generation: UInt64 = 0
    private var isReady = false
    private var receivedWelcome = false
    /// One-shot: connect timeout until ready, then the inactivity watchdog (re-armed on every read).
    private var watchdog: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?

    private let lock = NSLock()
    private var lockedRemoteHost: NWEndpoint.Host?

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

    public func send(_ message: WireMessage) {
        let data = WireCodec.encode(message)
        perform { self.sendData(data) }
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
        framer = WireFramer()
        receivedWelcome = false
        setRemoteHost(nil)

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
            // hello goes out before anyone hears about .connected, so it is always the first message.
            sendData(WireCodec.encode(.hello(hello)))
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
                let messages: [WireMessage]
                do {
                    messages = try self.framer.push(data)
                } catch {
                    self.fail("protocol error: \(error)")
                    return
                }
                for message in messages {
                    self.deliver(message)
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

    /// Validates and forwards one message from the Host. May tear the connection down.
    private func deliver(_ message: WireMessage) {
        switch message {
        case .welcome(let welcome):
            guard !receivedWelcome else { return fail("protocol error: duplicate welcome") }
            guard welcome.proto == wireProtocolVersion else {
                return fail("protocol mismatch: host speaks \(welcome.proto), this app \(wireProtocolVersion)")
            }
            receivedWelcome = true
            onMessage?(message)
        case .bye(let reason):
            let gen = generation
            onMessage?(message)
            guard generation == gen else { return }   // the callback already disconnected
            fail(reason.isEmpty ? "closed by host" : "closed by host: \(reason)")
        case .pending:
            // Allowed before welcome: the Host holds us until its user accepts this Mac.
            guard !receivedWelcome else { return fail("protocol error: pending after welcome") }
            onMessage?(message)
        case .ping:
            // The echo of our own ping; a Host holding us for approval echoes them before welcome.
            onMessage?(message)
        case .hello, .status:
            fail("protocol error: unexpected message type \(message.typeByte)")
        case .timeline, .audio, .nowPlaying:
            guard receivedWelcome else { return fail("protocol error: expected welcome") }
            onMessage?(message)
        }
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
            self.sendData(WireCodec.encode(.ping(HostClock.nowNs())))
        }
        pingTimer = timer
        timer.resume()
    }

    private func setRemoteHost(_ host: NWEndpoint.Host?) {
        lock.lock(); lockedRemoteHost = host; lock.unlock()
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
