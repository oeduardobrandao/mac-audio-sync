import Darwin
import Network
import SyncCore
import XCTest
@testable import MacAudioSyncKit

final class TimeSyncTests: XCTestCase {
    // MARK: - End to end over loopback

    func testConvergesOverIPv4Loopback() throws {
        try assertConverges(host: .ipv4(.loopback))
    }

    func testConvergesOverIPv6Loopback() throws {
        try assertConverges(host: .ipv6(.loopback))
    }

    func testConvergesWithResolvedName() throws {
        try assertConverges(host: .name("localhost", nil))
    }

    /// Server and client share this process' clock, so the true offset is 0.
    private func assertConverges(host: NWEndpoint.Host, file: StaticString = #filePath, line: UInt = #line) throws {
        let server = TimeSyncServer()
        let port = try server.start(port: 0)
        defer { server.stop() }
        XCTAssertGreaterThan(port, 0, file: file, line: line)
        XCTAssertEqual(server.port, port, file: file, line: line)

        let client = TimeSyncClient(host: host, port: port)
        defer { client.stop() }
        let converged = expectation(description: "clock converged")
        converged.assertForOverFulfill = false
        client.onUpdate = { estimate, isConverged in
            if isConverged && estimate != nil { converged.fulfill() }
        }
        let started = sc_real_now_ns()
        try client.start()
        wait(for: [converged], timeout: 3)
        XCTAssertLessThan(sc_real_now_ns() - started, 3_000_000_000, file: file, line: line)

        XCTAssertTrue(client.isConverged, file: file, line: line)
        XCTAssertLessThan(client.consecutiveQueryFailures, 3, file: file, line: line)
        let estimate = try XCTUnwrap(client.currentEstimate, file: file, line: line)
        XCTAssertLessThan(abs(estimate.offsetNs), 300_000, file: file, line: line)
        XCTAssertLessThan(estimate.minRttNs, 2_000_000, file: file, line: line)
        XCTAssertGreaterThan(estimate.minRttNs, 0, file: file, line: line)
    }

    // MARK: - Lifecycle

    func testServerStopIsPromptAndIdempotent() throws {
        let server = TimeSyncServer()
        server.stop() // never started
        try server.start()
        let begin = sc_real_now_ns()
        server.stop()
        XCTAssertLessThan(sc_real_now_ns() - begin, 300_000_000)
        server.stop()

        // Restartable on the same port.
        let port = try server.start()
        server.stop()
        XCTAssertEqual(try server.start(port: port), port)
        server.stop()
    }

    func testClientStopIsPromptAndIdempotent() throws {
        let server = TimeSyncServer()
        let port = try server.start()
        defer { server.stop() }

        let client = TimeSyncClient(host: .ipv4(.loopback), port: port)
        client.stop() // never started
        try client.start()
        Thread.sleep(forTimeInterval: 0.3)
        let begin = sc_real_now_ns()
        client.stop()
        XCTAssertLessThan(sc_real_now_ns() - begin, 300_000_000)
        client.stop()
        XCTAssertNotNil(client.currentEstimate) // the last estimate stays readable

        // No more updates after stop() returned.
        let updates = UpdateCounter()
        client.onUpdate = { _, _ in updates.increment() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(updates.value, 0)
    }

    func testClientWithoutServerStopsPromptly() throws {
        let client = TimeSyncClient(host: .ipv4(.loopback), port: try unusedUDPPort())
        try client.start()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(client.currentEstimate)
        XCTAssertFalse(client.isConverged)
        XCTAssertGreaterThan(client.consecutiveQueryFailures, 0) // "no clock replies", not "converging"
        let begin = sc_real_now_ns()
        client.stop()
        XCTAssertLessThan(sc_real_now_ns() - begin, 300_000_000)
    }

    func testStopFromUpdateHandlerDoesNotDeadlock() throws {
        let server = TimeSyncServer()
        let port = try server.start()
        defer { server.stop() }
        let client = TimeSyncClient(host: .ipv4(.loopback), port: port)
        let firstUpdate = expectation(description: "first update")
        client.onUpdate = { [weak client] _, _ in
            client?.stop()
            firstUpdate.fulfill() // over-fulfilling would mean updates continued after stop()
        }
        try client.start()
        wait(for: [firstUpdate], timeout: 2)
        Thread.sleep(forTimeInterval: 0.2)
    }

    func testStartWithUnresolvableNameThrows() {
        let client = TimeSyncClient(host: .name("a..b", nil), port: 1234) // rejected locally, no DNS
        XCTAssertThrowsError(try client.start()) { error in
            guard case TimeSyncError.badAddress = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    // MARK: - socketAddress

    func testSocketAddressIPv4() throws {
        let (storage, length) = try XCTUnwrap(TimeSyncClient.socketAddress(host: .ipv4(IPv4Address("192.168.1.42")!), port: 52741))
        XCTAssertEqual(Int(length), MemoryLayout<sockaddr_in>.size)
        let sin = cast(storage, to: sockaddr_in.self)
        XCTAssertEqual(Int32(sin.sin_family), AF_INET)
        XCTAssertEqual(Int(sin.sin_len), MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(UInt16(bigEndian: sin.sin_port), 52741)
        XCTAssertEqual(sin.sin_addr.s_addr, inet_addr("192.168.1.42"))
    }

    func testSocketAddressIPv6WithScope() throws {
        let address = try XCTUnwrap(IPv6Address("fe80::1%lo0"))
        let (storage, length) = try XCTUnwrap(TimeSyncClient.socketAddress(host: .ipv6(address), port: 4000))
        XCTAssertEqual(Int(length), MemoryLayout<sockaddr_in6>.size)
        let sin6 = cast(storage, to: sockaddr_in6.self)
        XCTAssertEqual(Int32(sin6.sin6_family), AF_INET6)
        XCTAssertEqual(Int(sin6.sin6_len), MemoryLayout<sockaddr_in6>.size)
        XCTAssertEqual(UInt16(bigEndian: sin6.sin6_port), 4000)
        XCTAssertEqual(sin6.sin6_scope_id, if_nametoindex("lo0"))
        XCTAssertNotEqual(sin6.sin6_scope_id, 0)
        var expected = in6_addr()
        XCTAssertEqual(inet_pton(AF_INET6, "fe80::1", &expected), 1)
        XCTAssertEqual(bytes(of: sin6.sin6_addr), bytes(of: expected))
    }

    func testSocketAddressIPv6WithoutScope() throws {
        let (storage, _) = try XCTUnwrap(TimeSyncClient.socketAddress(host: .ipv6(.loopback), port: 4001))
        let sin6 = cast(storage, to: sockaddr_in6.self)
        XCTAssertEqual(Int32(sin6.sin6_family), AF_INET6)
        XCTAssertEqual(sin6.sin6_scope_id, 0)
        XCTAssertEqual(bytes(of: sin6.sin6_addr), bytes(of: in6addr_loopback))
    }

    func testSocketAddressNamePrefersIPv4() throws {
        let (storage, length) = try XCTUnwrap(TimeSyncClient.socketAddress(host: .name("localhost", nil), port: 4002))
        XCTAssertEqual(Int(length), MemoryLayout<sockaddr_in>.size)
        let sin = cast(storage, to: sockaddr_in.self)
        XCTAssertEqual(Int32(sin.sin_family), AF_INET)
        XCTAssertEqual(UInt16(bigEndian: sin.sin_port), 4002)
        XCTAssertEqual(sin.sin_addr.s_addr, inet_addr("127.0.0.1"))
    }

    // MARK: - C layer

    func testRawExchangeHasOrderedTimestamps() throws {
        let server = TimeSyncServer()
        let port = try server.start()
        defer { server.stop() }
        let fd = try openClient(host: .ipv6(.loopback), port: port)
        defer { sc_timesync_close(fd) }

        for seq in UInt32(1)...20 {
            var sample = sc_time_sample()
            XCTAssertEqual(sc_timesync_client_query(fd, seq, 200, &sample), 0)
            // One shared clock: send < host receive <= host send < client receive.
            XCTAssertLessThan(sample.t0, sample.t1)
            XCTAssertLessThanOrEqual(sample.t1, sample.t2)
            XCTAssertLessThan(sample.t2, sample.t3)
            XCTAssertLessThan(sample.t3 - sample.t0, 50_000_000)
        }
    }

    func testQueryIgnoresStaleRepliesAndTimesOut() throws {
        // A fake "server" that answers with a wrong seq, then a wrong t0 echo, then garbage.
        var bound: UInt16 = 0
        let serverFD = sc_timesync_server_open(0, &bound)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { sc_timesync_close(serverFD) }
        let fd = try openClient(host: .ipv4(.loopback), port: bound)
        defer { sc_timesync_close(fd) }

        let responder = Thread {
            guard let request = receiveTimestamped(serverFD, timeoutMs: 1000) else { return }
            var reply = [UInt8](repeating: 0, count: 36)
            reply.replaceSubrange(0..<20, with: request.bytes.prefix(20))
            reply[4] = 2
            var wrongSeq = reply
            wrongSeq[8] ^= 0xFF
            var wrongEcho = reply
            wrongEcho[12] ^= 0xFF
            for datagram in [wrongSeq, wrongEcho, [UInt8](repeating: 7, count: 36), Array(reply.prefix(20))] {
                sendDatagram(datagram, from: serverFD, to: request.from, length: request.fromLength)
            }
        }
        responder.start()

        var sample = sc_time_sample()
        let begin = sc_real_now_ns()
        XCTAssertEqual(sc_timesync_client_query(fd, 42, 150, &sample), -1)
        let elapsed = sc_real_now_ns() - begin
        XCTAssertGreaterThanOrEqual(elapsed, 140_000_000)
        XCTAssertLessThan(elapsed, 400_000_000)
    }

    /// Both sockets must deliver SCM_TIMESTAMP_MONOTONIC (mach ticks) with every datagram.
    func testSocketsDeliverKernelReceiveTimestamps() throws {
        var bound: UInt16 = 0
        let serverFD = sc_timesync_server_open(0, &bound)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { sc_timesync_close(serverFD) }
        let clientFD = try openClient(host: .ipv4(.loopback), port: bound)
        defer { sc_timesync_close(clientFD) }

        let sentAt = sc_now_ns()
        XCTAssertEqual(Darwin.send(clientFD, [UInt8](repeating: 1, count: 8), 8, 0), 8)
        let atServer = try XCTUnwrap(receiveTimestamped(serverFD, timeoutMs: 1000))
        let serverTicks = try XCTUnwrap(atServer.kernelTicks, "server socket has no kernel timestamps")
        let serverRxNs = sc_ticks_to_ns(serverTicks)
        XCTAssertGreaterThanOrEqual(serverRxNs, sentAt)
        XCTAssertLessThanOrEqual(serverRxNs, sc_now_ns())

        sendDatagram([UInt8](repeating: 2, count: 8), from: serverFD, to: atServer.from, length: atServer.fromLength)
        let atClient = try XCTUnwrap(receiveTimestamped(clientFD, timeoutMs: 1000))
        let clientTicks = try XCTUnwrap(atClient.kernelTicks, "client socket has no kernel timestamps")
        XCTAssertGreaterThanOrEqual(sc_ticks_to_ns(clientTicks), serverRxNs)
    }

    // MARK: - Hostile replies

    /// A Host that echoes seq/t0 but answers with t1/t2 near the Int64 limits. Such replies used to
    /// be accepted (offset ~±9.22e18) and the Speaker trapped converting times with that estimate.
    func testForgedRepliesNeverProduceAnEstimate() throws {
        var bound: UInt16 = 0
        let serverFD = sc_timesync_server_open(0, &bound)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        let responder = ForgingResponder(fd: serverFD)
        responder.start()
        defer {
            responder.stopAndJoin()
            sc_timesync_close(serverFD)
        }

        let client = TimeSyncClient(host: .ipv4(.loopback), port: bound)
        defer { client.stop() }
        try client.start()
        let deadline = sc_real_now_ns() + 3_000_000_000
        while responder.replies < 16 && sc_real_now_ns() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        client.stop()
        XCTAssertGreaterThanOrEqual(responder.replies, 16)
        XCTAssertNil(client.currentEstimate)
        XCTAssertFalse(client.isConverged)
    }

    // MARK: - Reply source address

    /// The Speaker's socket is connected to the address it reached the Host at, and the kernel drops
    /// datagrams from any other source. On one Mac, a client bound to one local address and connected
    /// to another reproduces a multi-homed Host: the route back to the client prefers a different
    /// source address than the one the request was sent to. lo0 carries both ::1 and fe80::1.
    func testRepliesComeFromTheRequestedAddressIPv6Loopback() throws {
        try assertRepliesComeFromRequestedAddress(local: "::1", remote: "fe80::1%lo0")
        try assertRepliesComeFromRequestedAddress(local: "fe80::1%lo0", remote: "::1")
    }

    /// IPv4 arrives on the dual-stack socket as v4-mapped; uses the first LAN IPv4 address (skipped
    /// when there is none) as the non-loopback local address.
    func testRepliesComeFromTheRequestedAddressIPv4() throws {
        guard let lan = Self.firstLANIPv4Address() else {
            throw XCTSkip("no non-loopback IPv4 address on this Mac")
        }
        try assertRepliesComeFromRequestedAddress(local: "127.0.0.1", remote: lan)
        try assertRepliesComeFromRequestedAddress(local: lan, remote: "127.0.0.1")
    }

    private func assertRepliesComeFromRequestedAddress(local: String, remote: String,
                                                       file: StaticString = #filePath, line: UInt = #line) throws {
        let server = TimeSyncServer()
        let port = try server.start()
        defer { server.stop() }
        guard let client = Self.udpSocket(boundTo: local, connectedTo: remote, port: port) else {
            throw XCTSkip("\(local) / \(remote) not usable on this Mac")
        }
        defer { sc_timesync_close(client) }
        var answered = 0
        for seq in UInt32(1)...5 {
            var sample = sc_time_sample()
            if sc_timesync_client_query(client, seq, 200, &sample) == 0 { answered += 1 }
        }
        XCTAssertEqual(answered, 5, "client @\(local) connected to \(remote)", file: file, line: line)

        // An unconnected observer sees where the reply really comes from.
        let observer = try XCTUnwrap(Self.udpSocket(boundTo: local, connectedTo: nil, port: 0), file: file, line: line)
        defer { sc_timesync_close(observer) }
        let (destination, destinationLength) = try XCTUnwrap(Self.numericSocketAddress(remote, port: port), file: file, line: line)
        var request: [UInt8] = [0x4D, 0x41, 0x53, 0x31, 1, 1, 0, 0, 7, 0, 0, 0]
        withUnsafeBytes(of: sc_now_ns().littleEndian) { request.append(contentsOf: $0) }
        sendDatagram(request, from: observer, to: destination, length: destinationLength)
        let reply = try XCTUnwrap(receiveTimestamped(observer, timeoutMs: 1000), "no reply to \(remote)", file: file, line: line)
        XCTAssertEqual(reply.bytes.count, 36, file: file, line: line)
        let source = withUnsafePointer(to: reply.from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Self.numericHost($0, length: reply.fromLength) }
        }
        XCTAssertEqual(source, remote, "request sent to \(remote) from \(local)", file: file, line: line)
    }

    // MARK: - Clock

    func testTickConversionIsExact() {
        var timebase = mach_timebase_info_data_t()
        XCTAssertEqual(mach_timebase_info(&timebase), KERN_SUCCESS)
        let now = mach_absolute_time()
        for ticks: UInt64 in [0, 1, 2, 3, 1_000_003, now, now * 1000, 1 << 56] {
            let product = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
            let expected = UInt64(timebase.denom).dividingFullWidth(product).quotient
            XCTAssertEqual(sc_ticks_to_real_ns(ticks), Int64(expected), "ticks \(ticks)")
        }
        XCTAssertEqual(HostClock.ticksToNs(now), sc_ticks_to_ns(now))
    }

    func testUnperturbedClockIsIdentityAndMonotonic() {
        XCTAssertEqual(sc_real_ns_to_local_ns(123_456_789), 123_456_789)
        var previous = sc_now_ns()
        for _ in 0..<1000 {
            let real = sc_real_now_ns()
            let local = sc_now_ns()
            XCTAssertGreaterThanOrEqual(local, real)
            XCTAssertGreaterThanOrEqual(local, previous)
            XCTAssertLessThan(local - real, 1_000_000)
            previous = local
        }
    }

    /// The fake clock is meant to be set once at process start; here it is set and then restored
    /// to identity, with no SyncCore threads of this test class running.
    func testFakeClockAppliesOffsetAndSkew() {
        sc_clock_set_fake(1_000_000_000, 100)
        defer { sc_clock_set_fake(0, 0) }

        let real = sc_real_now_ns()
        let local = sc_real_ns_to_local_ns(real)
        XCTAssertEqual(Double(local - real), 1e9, accuracy: 10_000) // skew term ~0 right after the call
        // 10 s later on the real clock, the local clock has advanced 10 s * (1 + 100 ppm).
        XCTAssertEqual(sc_real_ns_to_local_ns(real + 10_000_000_000) - local, 10_001_000_000, accuracy: 1)
        XCTAssertEqual(sc_real_ns_to_local_ns(real - 10_000_000_000) - local, -10_001_000_000, accuracy: 1)

        XCTAssertEqual(Double(sc_now_ns() - sc_real_now_ns()), 1e9, accuracy: 1_000_000)
        let ticks = mach_absolute_time()
        XCTAssertEqual(sc_ticks_to_ns(ticks), sc_real_ns_to_local_ns(sc_ticks_to_real_ns(ticks)))

        sc_clock_set_fake(0, 0)
        XCTAssertEqual(sc_real_ns_to_local_ns(real), real)
    }

    // MARK: - Helpers

    private func openClient(host: NWEndpoint.Host, port: UInt16) throws -> Int32 {
        let (address, length) = try XCTUnwrap(TimeSyncClient.socketAddress(host: host, port: port))
        let fd = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sc_timesync_client_open($0, length) }
        }
        XCTAssertGreaterThanOrEqual(fd, 0)
        return fd
    }

    private func unusedUDPPort() throws -> UInt16 {
        var port: UInt16 = 0
        let fd = sc_timesync_server_open(0, &port)
        XCTAssertGreaterThanOrEqual(fd, 0)
        sc_timesync_close(fd)
        return port
    }

    /// Numeric host (incl. "%scope") → socket address; nil if it doesn't parse.
    private static func numericSocketAddress(_ host: String, port: UInt16) -> (sockaddr_storage, socklen_t)? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let list, let address = list.pointee.ai_addr else { return nil }
        defer { freeaddrinfo(list) }
        var storage = sockaddr_storage()
        let length = Int(list.pointee.ai_addrlen)
        guard length <= MemoryLayout<sockaddr_storage>.size else { return nil }
        withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: length)) }
        return (storage, socklen_t(length))
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: host)
    }

    /// A UDP socket bound to `local` and, if given, connected to `remote`:`port`, with kernel receive
    /// timestamps (like sc_timesync_client_open, plus a chosen source address). nil when an address
    /// isn't configured here.
    private static func udpSocket(boundTo local: String, connectedTo remote: String?, port: UInt16) -> Int32? {
        guard let (localAddress, localLength) = numericSocketAddress(local, port: 0) else { return nil }
        let fd = socket(Int32(localAddress.ss_family), SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &one, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: localAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, localLength) }
        }
        guard bound == 0 else {
            close(fd)
            return nil
        }
        if let remote {
            guard let (remoteAddress, remoteLength) = numericSocketAddress(remote, port: port),
                  withUnsafePointer(to: remoteAddress, {
                      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, remoteLength) }
                  }) == 0 else {
                close(fd)
                return nil
            }
        }
        return fd
    }

    /// First IPv4 address of an up, running, non-loopback, non-point-to-point (VPN) interface.
    private static func firstLANIPv4Address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = list
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            let flags = Int32(entry.pointee.ifa_flags)
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0 else { continue }
            if let host = numericHost(address, length: socklen_t(address.pointee.sa_len)) {
                return host
            }
        }
        return nil
    }

    private func cast<T>(_ storage: sockaddr_storage, to type: T.Type) -> T {
        withUnsafeBytes(of: storage) { $0.loadUnaligned(as: T.self) }
    }

    private func bytes<T>(of value: T) -> [UInt8] {
        withUnsafeBytes(of: value) { Array($0) }
    }
}

private final class UpdateCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Answers clock requests with seq/t0 echoed but t1/t2 near the Int64 limits (alternately high and
/// negative), like a hostile Host would.
private final class ForgingResponder: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var stopRequested = false
    private var count = 0
    private let exited = DispatchSemaphore(value: 0)

    init(fd: Int32) {
        self.fd = fd
    }

    var replies: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    private var isStopRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    func start() {
        Thread { [self] in
            while !isStopRequested {
                guard let request = receiveTimestamped(fd, timeoutMs: 50),
                      request.bytes.count == 20, request.bytes[4] == 1 else { continue }
                var reply = request.bytes
                reply[4] = 2
                let t1: Int64 = replies % 2 == 0 ? .max - 100_000_000 : -9_000_000_000_000_000_000
                withUnsafeBytes(of: t1.littleEndian) { reply.append(contentsOf: $0) }
                withUnsafeBytes(of: (t1 + 1_000).littleEndian) { reply.append(contentsOf: $0) }
                sendDatagram(reply, from: fd, to: request.from, length: request.fromLength)
                lock.lock()
                count += 1
                lock.unlock()
            }
            exited.signal()
        }.start()
    }

    func stopAndJoin() {
        lock.lock()
        stopRequested = true
        lock.unlock()
        exited.wait()
    }
}

private struct ReceivedDatagram {
    var bytes: [UInt8]
    var from: sockaddr_storage
    var fromLength: socklen_t
    var kernelTicks: UInt64?
}

/// recvmsg with a control buffer; extracts the SCM_TIMESTAMP_MONOTONIC payload if present.
private func receiveTimestamped(_ fd: Int32, timeoutMs: Int32) -> ReceivedDatagram? {
    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&pfd, 1, timeoutMs) == 1 else { return nil }

    var buffer = [UInt8](repeating: 0, count: 128)
    var control = [UInt8](repeating: 0, count: 256)
    var from = sockaddr_storage()
    var received = -1
    var fromLength: socklen_t = 0
    var controlLength = 0
    buffer.withUnsafeMutableBytes { data in
        control.withUnsafeMutableBytes { controlBytes in
            withUnsafeMutablePointer(to: &from) { fromPointer in
                var iov = iovec(iov_base: data.baseAddress, iov_len: data.count)
                withUnsafeMutablePointer(to: &iov) { iovPointer in
                    var message = msghdr(
                        msg_name: UnsafeMutableRawPointer(fromPointer),
                        msg_namelen: socklen_t(MemoryLayout<sockaddr_storage>.size),
                        msg_iov: iovPointer, msg_iovlen: 1,
                        msg_control: controlBytes.baseAddress, msg_controllen: socklen_t(controlBytes.count),
                        msg_flags: 0)
                    received = recvmsg(fd, &message, 0)
                    fromLength = message.msg_namelen
                    controlLength = Int(message.msg_controllen)
                }
            }
        }
    }
    guard received >= 0 else { return nil }

    // Darwin: cmsghdr is {u32 len, i32 level, i32 type}, payload and headers 4-byte aligned.
    var ticks: UInt64?
    control.withUnsafeBytes { raw in
        var offset = 0
        while offset + 12 <= controlLength {
            let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            let level = raw.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)
            let type = raw.loadUnaligned(fromByteOffset: offset + 8, as: Int32.self)
            if level == SOL_SOCKET && type == SCM_TIMESTAMP_MONOTONIC && length >= 20 {
                ticks = raw.loadUnaligned(fromByteOffset: offset + 12, as: UInt64.self)
            }
            guard length >= 12 else { break }
            offset += (length + 3) & ~3
        }
    }
    return ReceivedDatagram(bytes: Array(buffer.prefix(received)), from: from, fromLength: fromLength, kernelTicks: ticks)
}

private func sendDatagram(_ datagram: [UInt8], from fd: Int32, to address: sockaddr_storage, length: socklen_t) {
    withUnsafePointer(to: address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = sendto(fd, datagram, datagram.count, 0, $0, length)
        }
    }
}
