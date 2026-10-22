import Foundation
import Network
import SyncCore

/// Host side: answers clock requests on a UDP port (kernel-timestamped), on its own thread.
public final class TimeSyncServer {
    public init() {}

    deinit {
        stop()
    }

    public private(set) var port: UInt16 = 0

    private struct Running {
        let fd: Int32
        /// Heap-allocated so the C loop can poll it after `stop()` without touching Swift objects.
        let stopFlag: UnsafeMutablePointer<Int32>
        let exited: DispatchSemaphore
    }

    private let lock = NSLock()
    private var running: Running?

    /// Opens the socket (port 0 = ephemeral) and starts the answering thread. Returns the bound port.
    /// Calling it while already running returns the current port.
    @discardableResult
    public func start(port: UInt16 = 0) throws -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        if running != nil {
            return self.port
        }

        var boundPort: UInt16 = 0
        let fd = sc_timesync_server_open(port, &boundPort)
        guard fd >= 0 else { throw TimeSyncError.socketFailed }

        let stopFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopFlag.initialize(to: 0)
        let exited = DispatchSemaphore(value: 0)
        let thread = Thread {
            sc_timesync_server_run(fd, stopFlag)
            exited.signal()
        }
        thread.name = "MacAudioSync.TimeSyncServer"
        thread.qualityOfService = .userInteractive
        thread.start()

        running = Running(fd: fd, stopFlag: stopFlag, exited: exited)
        self.port = boundPort
        return boundPort
    }

    /// Stops the thread (returns within ~100 ms) and closes the socket. Idempotent.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard let running else { return }
        self.running = nil

        // The C loop re-reads the flag (atomic acquire load) at least every 100 ms.
        sc_timesync_server_request_stop(running.stopFlag)
        running.exited.wait()
        sc_timesync_close(running.fd)
        running.stopFlag.deinitialize(count: 1)
        running.stopFlag.deallocate()
    }
}

public enum TimeSyncError: Error {
    case badAddress
    case socketFailed
}

/// Speaker side: polls the Host clock server on a dedicated thread and maintains a ClockEstimator.
/// Polls every 50 ms until converged (or for the first 2 s), then every 250 ms.
public final class TimeSyncClient {
    public init(host: NWEndpoint.Host, port: UInt16) {
        self.host = host
        self.port = port
    }

    deinit {
        stop()
    }

    public let host: NWEndpoint.Host
    public let port: UInt16

    /// Called on the client's internal thread after every accepted sample.
    public var onUpdate: ((ClockEstimate?, Bool) -> Void)? {
        get { stateLock.withCriticalSection { updateHandler } }
        set { stateLock.withCriticalSection { updateHandler = newValue } }
    }

    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard poller == nil else { return }

        guard let (address, length) = Self.socketAddress(host: host, port: port) else {
            throw TimeSyncError.badAddress
        }
        let fd = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sc_timesync_client_open($0, length) }
        }
        guard fd >= 0 else { throw TimeSyncError.socketFailed }

        stateLock.withCriticalSection {
            estimator.reset()
            queryFailures = 0
        }
        let poller = Poller(fd: fd, client: self)
        self.poller = poller
        poller.start()
    }

    /// Idempotent; returns after the polling thread has exited.
    public func stop() {
        // Join outside the lock: onUpdate may itself call stop() on the polling thread.
        let poller = lifecycleLock.withCriticalSection { () -> Poller? in
            defer { self.poller = nil }
            return self.poller
        }
        poller?.stopAndJoin()
    }

    /// Thread-safe snapshot.
    public var currentEstimate: ClockEstimate? {
        stateLock.withCriticalSection { estimator.estimate }
    }

    /// Thread-safe.
    public var isConverged: Bool {
        stateLock.withCriticalSection { estimator.isConverged }
    }

    /// Queries in a row that got no valid reply (timeout, refused, unreachable); 0 after any reply.
    /// Tells "the Host's clock server doesn't answer" apart from "still converging". Thread-safe.
    public var consecutiveQueryFailures: Int {
        stateLock.withCriticalSection { queryFailures }
    }

    /// Convert an NWEndpoint host (IPv4, IPv6 incl. scope/interface, or a name resolved with
    /// getaddrinfo) to a socket address.
    public static func socketAddress(host: NWEndpoint.Host, port: UInt16) -> (sockaddr_storage, socklen_t)? {
        switch host {
        case .ipv4(let address):
            return ipv4SocketAddress(address.rawValue, port: port)
        case .ipv6(let address):
            let scope = address.interface.map { UInt32(truncatingIfNeeded: $0.index) } ?? 0
            return ipv6SocketAddress(address.rawValue, port: port, scopeID: scope)
        case .name(let name, let interface):
            return resolve(name: name, port: port, interface: interface)
        @unknown default:
            return nil
        }
    }

    // MARK: - Private

    private static let queryTimeoutMs: Int32 = 200
    private static let fastPollInterval = DispatchTimeInterval.milliseconds(50)
    private static let slowPollInterval = DispatchTimeInterval.milliseconds(250)
    private static let minFastPollingNs: UInt64 = 2_000_000_000

    /// Guards `estimator`, `queryFailures` and `updateHandler`.
    private let stateLock = NSLock()
    private let estimator = ClockEstimator()
    private var queryFailures = 0
    private var updateHandler: ((ClockEstimate?, Bool) -> Void)?

    /// Guards `poller`; serializes start/stop.
    private let lifecycleLock = NSLock()
    private var poller: Poller?

    /// Feeds one sample to the estimator, notifies, and returns whether the estimate has converged.
    fileprivate func ingest(_ sample: ClockSample) -> Bool {
        let (estimate, converged, handler) = stateLock.withCriticalSection {
            queryFailures = 0
            return (estimator.add(sample), estimator.isConverged, updateHandler)
        }
        handler?(estimate, converged)
        return converged
    }

    /// Counts a query without a valid reply and returns whether the estimate has converged.
    fileprivate func queryFailed() -> Bool {
        stateLock.withCriticalSection {
            queryFailures += 1
            return estimator.isConverged
        }
    }

    /// The polling thread's state. Owns the socket: it is closed by the thread on exit, so a
    /// query can never run on a closed (or reused) descriptor.
    private final class Poller {
        let fd: Int32
        weak var client: TimeSyncClient?
        private weak var thread: Thread?
        private let wake = DispatchSemaphore(value: 0)
        private let exited = DispatchSemaphore(value: 0)
        private let stopLock = NSLock()
        private var stopRequested = false

        init(fd: Int32, client: TimeSyncClient) {
            self.fd = fd
            self.client = client
        }

        func start() {
            let thread = Thread { [self] in run() }
            thread.name = "MacAudioSync.TimeSyncClient"
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }

        func stopAndJoin() {
            stopLock.withCriticalSection { stopRequested = true }
            wake.signal()
            // stop() may be called from onUpdate (or the client's deinit) on the polling thread itself.
            if Thread.current !== thread {
                exited.wait()
            }
        }

        private var isStopRequested: Bool {
            stopLock.withCriticalSection { stopRequested }
        }

        private func run() {
            let started = DispatchTime.now()
            var seq: UInt32 = 0
            while !isStopRequested {
                seq &+= 1
                let queryStart = DispatchTime.now()
                var raw = sc_time_sample()
                let ok = sc_timesync_client_query(fd, seq, TimeSyncClient.queryTimeoutMs, &raw) == 0
                if isStopRequested { break }

                let converged: Bool
                if let client {
                    converged = ok
                        ? client.ingest(ClockSample(t0: raw.t0, t1: raw.t1, t2: raw.t2, t3: raw.t3))
                        : client.queryFailed()
                } else {
                    break
                }

                let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
                let fast = !converged || elapsed < TimeSyncClient.minFastPollingNs
                let interval = fast ? TimeSyncClient.fastPollInterval : TimeSyncClient.slowPollInterval
                if wake.wait(timeout: queryStart + interval) == .success { break }
            }
            sc_timesync_close(fd)
            exited.signal()
        }
    }

    private static func ipv4SocketAddress(_ raw: Data, port: UInt16) -> (sockaddr_storage, socklen_t)? {
        guard raw.count == 4 else { return nil }
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &sin.sin_addr) { $0.copyBytes(from: raw) }
        return (storage(from: sin), socklen_t(MemoryLayout<sockaddr_in>.size))
    }

    private static func ipv6SocketAddress(_ raw: Data, port: UInt16, scopeID: UInt32) -> (sockaddr_storage, socklen_t)? {
        guard raw.count == 16 else { return nil }
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        sin6.sin6_scope_id = scopeID
        withUnsafeMutableBytes(of: &sin6.sin6_addr) { $0.copyBytes(from: raw) }
        return (storage(from: sin6), socklen_t(MemoryLayout<sockaddr_in6>.size))
    }

    private static func storage<T>(from address: T) -> sockaddr_storage {
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { destination in
            withUnsafeBytes(of: address) { destination.copyMemory(from: $0) }
        }
        return storage
    }

    /// Resolves with getaddrinfo, preferring IPv4.
    private static func resolve(name: String, port: UInt16, interface: NWInterface?) -> (sockaddr_storage, socklen_t)? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        hints.ai_flags = AI_NUMERICSERV
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, String(port), &hints, &list) == 0, let list else { return nil }
        defer { freeaddrinfo(list) }

        var chosen: UnsafeMutablePointer<addrinfo>?
        var cursor: UnsafeMutablePointer<addrinfo>? = list
        while let info = cursor {
            if info.pointee.ai_family == AF_INET {
                chosen = info
                break
            }
            if chosen == nil && info.pointee.ai_family == AF_INET6 {
                chosen = info
            }
            cursor = info.pointee.ai_next
        }
        guard let info = chosen, let address = info.pointee.ai_addr else { return nil }
        let length = Int(info.pointee.ai_addrlen)
        guard length > 0, length <= MemoryLayout<sockaddr_storage>.size else { return nil }

        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) {
            $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: length))
        }
        if storage.ss_family == sa_family_t(AF_INET6), let interface {
            withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    if sin6.pointee.sin6_scope_id == 0 {
                        sin6.pointee.sin6_scope_id = UInt32(truncatingIfNeeded: interface.index)
                    }
                }
            }
        }
        return (storage, socklen_t(length))
    }
}

private extension NSLock {
    func withCriticalSection<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
