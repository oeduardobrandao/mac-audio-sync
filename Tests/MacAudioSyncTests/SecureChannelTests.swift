import CryptoKit
import Foundation
@testable import MacAudioSyncKit
import XCTest

final class SecureChannelTests: XCTestCase {
    // MARK: Noise spec conformance

    /// The Noise_XX_25519_ChaChaPoly_SHA256 vector from the cacophony test suite
    /// (haskell-cryptography/cacophony, vectors/cacophony.txt): handshake with payloads, then
    /// three transport messages.
    func testNoiseXXMatchesCacophonyVector() throws {
        let prologue = hex("4a6f686e2047616c74")
        let initiatorStatic = try key("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1")
        let initiatorEphemeral = try key("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a")
        let responderStatic = try key("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893")
        let responderEphemeral = try key("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b")
        let messages: [(payload: String, ciphertext: String)] = [
            ("4c756477696720766f6e204d69736573",
             "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573"),
            ("4d757272617920526f746862617264",
             "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f14480884381cbad1f276e038c48378ffce2b65285e08d6b68aaa3629a5a8639392490e5b9bd5269c2f1e4f488ed8831161f19b7815528f8982ffe09be9b5c412f8a0db50f8814c7194e83f23dbd8d162c9326ad"),
            ("462e20412e20486179656b",
             "c7195ffacac1307ff99046f219750fc47693e23c3cb08b89c2af808b444850a80ae475b9df0f169ae80a89be0865b57f58c9fea0d4ec82a286427402f113e4b6ae769a1d95941d49b25030"),
            ("4361726c204d656e676572", "96763ed773f8e47bb3712f0e29b3060ffc956ffc146cee53d5e1df"),
            ("4a65616e2d426170746973746520536179",
             "3e40f15f6f3a46ae446b253bf8b1d9ffb6ed9b174d272328ff91a7e2e5c79c07f5"),
            ("457567656e2042f6686d20766f6e2042617765726b",
             "eb3f3515110702e047a6c9da4478b6ead94873c11c0f2d710ddb3f09fce024b3a58502ae3f"),
        ]

        var initiator = NoiseXXHandshake(role: .initiator, staticKey: initiatorStatic, prologue: prologue,
                                         ephemeral: initiatorEphemeral)
        var responder = NoiseXXHandshake(role: .responder, staticKey: responderStatic, prologue: prologue,
                                         ephemeral: responderEphemeral)
        for (index, message) in messages.prefix(3).enumerated() {
            let senderIsInitiator = index % 2 == 0
            let wire = senderIsInitiator
                ? try initiator.writeMessage(payload: hex(message.payload))
                : try responder.writeMessage(payload: hex(message.payload))
            XCTAssertEqual(wire, hex(message.ciphertext), "handshake message \(index)")
            let payload = senderIsInitiator ? try responder.readMessage(wire) : try initiator.readMessage(wire)
            XCTAssertEqual(payload, hex(message.payload), "handshake payload \(index)")
        }
        XCTAssertTrue(initiator.isComplete)
        XCTAssertTrue(responder.isComplete)
        let expectedHash = hex("c8e5f64e846193be2a834104c2a009868d6c9f3bd3c186299888b488b2f1f58e")
        XCTAssertEqual(initiator.handshakeHash, expectedHash)
        XCTAssertEqual(responder.handshakeHash, expectedHash)
        XCTAssertEqual(initiator.remoteStatic?.rawRepresentation, responderStatic.publicKey.rawRepresentation)
        XCTAssertEqual(responder.remoteStatic?.rawRepresentation, initiatorStatic.publicKey.rawRepresentation)

        var (initiatorSend, initiatorReceive) = try initiator.split()
        var (responderSend, responderReceive) = try responder.split()
        // After XX the responder speaks next (message 3), then they alternate.
        for (index, message) in messages.enumerated().dropFirst(3) {
            let responderSends = index % 2 == 1
            let wire = responderSends
                ? try responderSend.encrypt(ad: Data(), plaintext: hex(message.payload))
                : try initiatorSend.encrypt(ad: Data(), plaintext: hex(message.payload))
            XCTAssertEqual(wire, hex(message.ciphertext), "transport message \(index)")
            let plaintext = responderSends
                ? try initiatorReceive.decrypt(ad: Data(), ciphertext: wire)
                : try responderReceive.decrypt(ad: Data(), ciphertext: wire)
            XCTAssertEqual(plaintext, hex(message.payload))
        }
    }

    // MARK: Channel

    func testHandshakeEstablishesBothSidesAndAuthenticatesStaticKeys() throws {
        let speakerKey = IdentityKey.generate()
        let hostKey = IdentityKey.generate()
        let pair = try Self.connect(speaker: speakerKey, host: hostKey)
        XCTAssertTrue(pair.speaker.isEstablished)
        XCTAssertTrue(pair.host.isEstablished)
        XCTAssertEqual(pair.host.remoteFingerprint, speakerKey.fingerprint)
        XCTAssertEqual(pair.speaker.remoteFingerprint, hostKey.fingerprint)
        XCTAssertEqual(pair.speaker.handshakeHash, pair.host.handshakeHash)
        XCTAssertEqual(pair.speaker.handshakeHash?.count, 32)
    }

    func testMessagesRoundTripBothWaysAndAreNotPlaintext() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        // A recognisable PCM pattern must not survive encryption.
        let pattern = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let chunk = AudioChunk(startFrame: 12_345, frameCount: pattern.count / 4, samples: pattern)
        let sealed = try pair.host.seal(.audio(chunk))
        XCTAssertNil(sealed.range(of: pattern.prefix(32)), "audio samples visible on the wire")
        XCTAssertNil(sealed.range(of: WireCodec.encodeBody(.audio(chunk)).prefix(16)))
        XCTAssertEqual(try pair.speaker.receive(sealed), [.message(.audio(chunk))])

        let status = WireMessage.pending("Kitchen")
        XCTAssertEqual(try pair.host.receive(try pair.speaker.seal(status)), [.message(status)])
        XCTAssertEqual(try pair.speaker.receive(try pair.host.seal(.bye("done"))), [.message(.bye("done"))])
    }

    func testRecordsSplitAcrossReadsAndCoalesced() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        var stream = Data()
        for i in 0..<5 { stream.append(try pair.host.seal(.ping(Int64(i)))) }
        var events: [SecureChannel.Event] = []
        var offset = 0
        while offset < stream.count {
            let end = min(stream.count, offset + 7)
            events += try pair.speaker.receive(stream.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertEqual(events, (0..<5).map { .message(.ping(Int64($0))) })
    }

    func testTamperedRecordIsRejected() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        var sealed = try pair.host.seal(.pending("hi"))
        sealed[6] ^= 0x01   // first ciphertext byte
        XCTAssertThrowsError(try pair.speaker.receive(sealed)) {
            XCTAssertEqual($0 as? SecureChannelError, .decryptFailed)
        }
    }

    func testTruncatedRecordWithAMatchingLengthIsRejected() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        let sealed = try pair.host.seal(.pending("hello there"))
        // Drop the last byte and fix the length to match: the frame still parses, but its last 16
        // bytes are no longer the tag, so it fails to authenticate. (This is truncation; that the
        // header itself is authenticated is checked below.)
        var shorter = sealed.prefix(sealed.count - 1)
        let length = UInt32(shorter.count - 4).bigEndian
        withUnsafeBytes(of: length) { shorter.replaceSubrange(shorter.startIndex..<(shorter.startIndex + 4), with: $0) }
        XCTAssertThrowsError(try pair.speaker.receive(Data(shorter))) {
            XCTAssertEqual($0 as? SecureChannelError, .decryptFailed)
        }
    }

    func testCipherStateBindsAssociatedData() throws {
        let key = SymmetricKey(size: .bits256)
        var sender = NoiseCipherState(key: key)
        let sealed = try sender.encrypt(ad: Data([0, 0, 0, 9, 0x41]), plaintext: Data("payload".utf8))
        // Same key, same nonce, same ciphertext and tag; only the associated data differs.
        var other = NoiseCipherState(key: key)
        XCTAssertThrowsError(try other.decrypt(ad: Data([0, 0, 0, 9, 0x40]), ciphertext: sealed)) {
            XCTAssertEqual($0 as? NoiseError, .decryptFailed)
        }
        XCTAssertEqual(other.nonce, 0, "a failed decryption doesn't use up the nonce")
        var receiver = NoiseCipherState(key: key)
        XCTAssertEqual(try receiver.decrypt(ad: Data([0, 0, 0, 9, 0x41]), ciphertext: sealed), Data("payload".utf8))
    }

    func testRecordSealedUnderAnotherHeaderIsRejected() throws {
        // No edit of the 5 header bytes alone leaves a parseable record (the length is pinned by the
        // body, the kind must be 0x41), so seal by hand: the Host's own key and next nonce (a copy of
        // its cipher state), the real header in front, but the associated data of another header.
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        let body = WireCodec.encodeBody(.pending("hello there"))
        var header = withUnsafeBytes(of: UInt32(1 + body.count + NoiseCipherState.tagBytes).bigEndian) { Data($0) }
        header.append(SecureChannel.recordKind)
        var otherHeader = header
        otherHeader[4] = SecureChannel.handshakeKind

        var forged = try XCTUnwrap(pair.host.sendCipher)
        let wrongAD = header + (try forged.encrypt(ad: otherHeader, plaintext: body))
        XCTAssertThrowsError(try pair.speaker.receive(wrongAD)) {
            XCTAssertEqual($0 as? SecureChannelError, .decryptFailed)
        }

        // The same construction with the real header as associated data is a valid record.
        let fresh = try Self.connect(speaker: .generate(), host: .generate())
        var honest = try XCTUnwrap(fresh.host.sendCipher)
        let rightAD = header + (try honest.encrypt(ad: header, plaintext: body))
        XCTAssertEqual(try fresh.speaker.receive(rightAD), [.message(.pending("hello there"))])
    }

    func testReplayedAndReorderedRecordsAreRejected() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        _ = try pair.host.seal(.ping(1))
        let second = try pair.host.seal(.ping(2))
        XCTAssertThrowsError(try pair.speaker.receive(second), "out of order")

        let pair2 = try Self.connect(speaker: .generate(), host: .generate())
        let a = try pair2.host.seal(.ping(1))
        XCTAssertEqual(try pair2.speaker.receive(a), [.message(.ping(1))])
        XCTAssertThrowsError(try pair2.speaker.receive(a), "replayed")
    }

    func testRecordFromAnotherSessionIsRejected() throws {
        let one = try Self.connect(speaker: .generate(), host: .generate())
        let two = try Self.connect(speaker: .generate(), host: .generate())
        XCTAssertThrowsError(try two.speaker.receive(try one.host.seal(.ping(1))))
    }

    func testSealBeforeHandshakeFails() {
        let channel = SecureChannel(role: .initiator, identity: .generate())
        XCTAssertThrowsError(try channel.seal(.ping(1))) {
            XCTAssertEqual($0 as? SecureChannelError, .notEstablished)
        }
    }

    func testRecordBeforeHandshakeIsRejected() throws {
        let host = SecureChannel(role: .responder, identity: .generate())
        var frame = Data([0, 0, 0, 17, SecureChannel.recordKind])
        frame.append(Data(count: 16))
        XCTAssertThrowsError(try host.receive(frame)) {
            XCTAssertEqual($0 as? SecureChannelError, .unexpectedFrame(SecureChannel.recordKind))
        }
    }

    func testRecordsToTheHostAreBoundedTo64KB() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        XCTAssertEqual(pair.host.maxIncomingRecordBytes, 64 * 1024)
        XCTAssertEqual(pair.speaker.maxIncomingRecordBytes, 1 + wireMaxMessageBytes + NoiseCipherState.tagBytes)

        // Exactly 64 KB (kind + sealed body) is accepted.
        let text = String(repeating: "x", count: 64 * 1024 - 1 - NoiseCipherState.tagBytes - 1)
        let largest = try pair.speaker.seal(.pending(text))
        XCTAssertEqual(largest.count, 4 + 64 * 1024)
        XCTAssertEqual(try pair.host.receive(largest).count, 1)

        // One byte more is refused as soon as the length arrives, without buffering the body.
        XCTAssertThrowsError(try pair.host.receive(Data([0x00, 0x01, 0x00, 0x01]))) {
            XCTAssertEqual($0 as? SecureChannelError, .frameTooLarge(64 * 1024 + 1))
        }
        // A Speaker still takes full-size records (audio): the same length just waits for more.
        XCTAssertEqual(try pair.speaker.receive(Data([0x00, 0x01, 0x00, 0x01, SecureChannel.recordKind])), [])
    }

    func testManyTinyRecordsAreParsedInLinearTime() throws {
        // 10,000 pings in one read: per-frame copying of the rest of the buffer, or rescanning the
        // events gathered so far, would make this quadratic (seconds instead of milliseconds).
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        let count = 10_000
        var stream = Data()
        for i in 0..<count { stream.append(try pair.speaker.seal(.ping(Int64(i)))) }
        let start = DispatchTime.now().uptimeNanoseconds
        let events = try pair.host.receive(stream)
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        XCTAssertEqual(events.count, count)
        XCTAssertEqual(events.last, .message(.ping(Int64(count - 1))))
        XCTAssertLessThan(seconds, 1, "receive took \(seconds) s")
        // Nothing left over: the next record parses on its own.
        XCTAssertEqual(try pair.host.receive(try pair.speaker.seal(.ping(-1))), [.message(.ping(-1))])
    }

    func testOversizedFrameBeforeHandshakeIsRejectedEarly() {
        let host = SecureChannel(role: .responder, identity: .generate())
        // Only the 4-byte length arrives: a 1 MB "handshake" must be refused without buffering it.
        XCTAssertThrowsError(try host.receive(Data([0x00, 0x10, 0x00, 0x00]))) {
            XCTAssertEqual($0 as? SecureChannelError, .frameTooLarge(1 << 20))
        }
    }

    func testDifferentPrologueFailsHandshake() throws {
        let speaker = SecureChannel(role: .initiator, identity: .generate(), prologue: Data("v2".utf8))
        let host = SecureChannel(role: .responder, identity: .generate(), prologue: Data("v3".utf8))
        let msg2 = try XCTUnwrap(Self.sends(try host.receive(try speaker.start())).first)
        XCTAssertThrowsError(try speaker.receive(msg2)) {
            XCTAssertEqual($0 as? SecureChannelError, .handshake(.decryptFailed))
        }
    }

    func testVersionMismatchIsReported() throws {
        let host = SecureChannel(role: .responder, identity: .generate())
        var frame = try SecureChannel(role: .initiator, identity: .generate()).start()
        frame[5] = 3
        XCTAssertThrowsError(try host.receive(frame)) {
            XCTAssertEqual($0 as? SecureChannelError, .versionMismatch(3))
            XCTAssertTrue("\($0)".contains("protocol mismatch"))
        }
    }

    func testLegacyPeersAreRecognised() throws {
        // A v1 Speaker's plaintext hello.
        let host = SecureChannel(role: .responder, identity: .generate())
        var legacyHello = Data([0, 0, 0, 0, 1])
        legacyHello.append(Data(#"{"proto":1,"deviceName":"Old","deviceID":"x","appVersion":"1.0"}"#.utf8))
        let bodyLength = UInt32(legacyHello.count - 4).bigEndian
        withUnsafeBytes(of: bodyLength) { legacyHello.replaceSubrange(0..<4, with: $0) }
        XCTAssertEqual(try host.receive(legacyHello), [.legacyHello])

        // A Host refusing in plaintext (v1, or full).
        let speaker = SecureChannel(role: .initiator, identity: .generate())
        _ = try speaker.start()
        XCTAssertEqual(try speaker.receive(SecureChannel.plaintextBye("too many speakers")),
                       [.plaintextBye("too many speakers")])
        // ... but not once the channel is up: then a plaintext bye is a forgery.
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        XCTAssertThrowsError(try pair.speaker.receive(SecureChannel.plaintextBye("x")))
    }

    func testHandshakeMessagesOutOfOrderAreRejected() throws {
        let host = SecureChannel(role: .responder, identity: .generate())
        let speaker = SecureChannel(role: .initiator, identity: .generate())
        let msg1 = try speaker.start()
        _ = try host.receive(msg1)
        // A second msg1 where msg3 belongs.
        XCTAssertThrowsError(try host.receive(msg1))
        // The initiator can't receive before it has started.
        let fresh = SecureChannel(role: .initiator, identity: .generate())
        XCTAssertThrowsError(try fresh.receive(msg1))
    }

    func testLowOrderEphemeralIsRejected() throws {
        let host = SecureChannel(role: .responder, identity: .generate())
        let speaker = SecureChannel(role: .initiator, identity: .generate())
        var msg1 = try speaker.start()
        // Replace the ephemeral with the all-zero point (a low-order point): the DH result is all
        // zeros, so the host must refuse to build msg2 on it.
        msg1.replaceSubrange(6..<38, with: Data(count: 32))
        XCTAssertThrowsError(try host.receive(msg1)) {
            XCTAssertEqual($0 as? SecureChannelError, .handshake(.invalidKey))
        }
    }

    // MARK: Pairing code

    func testPairingCodeAgreesAndCommitmentBinds() throws {
        let pair = try Self.connect(speaker: .generate(), host: .generate())
        let h = try XCTUnwrap(pair.host.handshakeHash)
        let hostNonce = PairingCode.makeNonce()
        let speakerNonce = PairingCode.makeNonce()
        XCTAssertEqual(hostNonce.count, 32)
        let commitment = PairingCode.commitment(handshakeHash: h, hostNonce: hostNonce)
        XCTAssertTrue(PairingCode.verify(commitment: commitment, handshakeHash: try XCTUnwrap(pair.speaker.handshakeHash),
                                         hostNonce: hostNonce))
        XCTAssertFalse(PairingCode.verify(commitment: commitment, handshakeHash: h, hostNonce: PairingCode.makeNonce()))
        XCTAssertFalse(PairingCode.verify(commitment: Data(commitment.prefix(31)), handshakeHash: h, hostNonce: hostNonce))

        let hostCode = PairingCode.code(handshakeHash: h, hostNonce: hostNonce, speakerNonce: speakerNonce)
        let speakerCode = PairingCode.code(handshakeHash: try XCTUnwrap(pair.speaker.handshakeHash),
                                           hostNonce: hostNonce, speakerNonce: speakerNonce)
        XCTAssertEqual(hostCode, speakerCode)
        XCTAssertNotNil(hostCode.range(of: #"^\d{3} \d{3}$"#, options: .regularExpression))
    }

    func testRelayInTheMiddleSeesDifferentHandshakes() throws {
        // A relay terminates both handshakes with its own key: each side authenticates the relay's
        // key (not the real peer's), and the two handshake hashes differ, so the codes differ.
        let speakerKey = IdentityKey.generate(), hostKey = IdentityKey.generate(), relayKey = IdentityKey.generate()
        let left = try Self.connect(speaker: speakerKey, host: relayKey)
        let right = try Self.connect(speaker: relayKey, host: hostKey)
        XCTAssertEqual(right.host.remoteFingerprint, relayKey.fingerprint)
        XCTAssertNotEqual(right.host.remoteFingerprint, speakerKey.fingerprint)
        XCTAssertNotEqual(left.speaker.handshakeHash, right.host.handshakeHash)
        let nonceH = PairingCode.makeNonce(), nonceS = PairingCode.makeNonce()
        XCTAssertNotEqual(PairingCode.code(handshakeHash: try XCTUnwrap(left.speaker.handshakeHash), hostNonce: nonceH, speakerNonce: nonceS),
                          PairingCode.code(handshakeHash: try XCTUnwrap(right.host.handshakeHash), hostNonce: nonceH, speakerNonce: nonceS))
    }

    func testPairingMessagesValidateLength() throws {
        let nonce = PairingCode.makeNonce()
        for message in [WireMessage.pairCommit(nonce), .pairNonce(nonce), .pairReveal(nonce)] {
            XCTAssertEqual(try WireCodec.decode(body: WireCodec.encodeBody(message)), message)
        }
        XCTAssertThrowsError(try WireCodec.decode(body: Data([10]) + Data(count: 31)))
        XCTAssertThrowsError(try WireCodec.decode(body: Data([12]) + Data(count: 33)))
    }

    // MARK: Identity

    func testFingerprintFormat() {
        let key = IdentityKey.generate()
        XCTAssertTrue(KeyFingerprint.isValid(key.fingerprint))
        XCTAssertEqual(key.fingerprint, KeyFingerprint.of(publicKey: key.publicKeyData))
        XCTAssertNotEqual(key.fingerprint, IdentityKey.generate().fingerprint)
        XCTAssertFalse(KeyFingerprint.isValid(key.fingerprint.uppercased()))
        XCTAssertFalse(KeyFingerprint.isValid(String(key.fingerprint.dropLast())))
        let short = KeyFingerprint.short(key.fingerprint)
        XCTAssertEqual(short.count, 19)
        XCTAssertEqual(short.replacingOccurrences(of: " ", with: ""), String(key.fingerprint.prefix(16)))
    }

    func testIdentityRoundTripsThroughRawRepresentation() throws {
        let key = IdentityKey.generate()
        XCTAssertEqual(try IdentityKey(rawRepresentation: key.privateKey.rawRepresentation).fingerprint, key.fingerprint)
    }

    func testStoredNamesAreBoundToThisMacsHardwareUUID() throws {
        // Read from IOKit; no keychain involved.
        let uuid = try XCTUnwrap(KeychainIdentityStore.hardwareUUID(), "every Mac has an IOPlatformUUID")
        XCTAssertNotNil(uuid.range(of: #"^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$"#, options: .regularExpression), uuid)
        XCTAssertEqual(KeychainIdentityStore.hardwareUUID(), uuid, "stable")
        XCTAssertEqual(KeychainIdentityStore.defaultAccount, "device-key-\(uuid)")
        XCTAssertEqual(KeychainIdentityStore.defaultFallbackFile.lastPathComponent, "identity-\(uuid).key")
        XCTAssertEqual(KeychainIdentityStore.defaultFallbackFile.deletingLastPathComponent().lastPathComponent, "MacAudioSync")
        let store = KeychainIdentityStore()
        XCTAssertEqual(store.account, KeychainIdentityStore.defaultAccount)
        XCTAssertEqual(store.fallbackFile, KeychainIdentityStore.defaultFallbackFile)
        XCTAssertTrue(store.usesKeychain)
    }

    /// The fallback file alone (`usesKeychain: false`): no keychain call, so it always runs.
    func testFallbackFileIsCreatedPrivateAndReused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("MacAudioSync", isDirectory: true)
        let file = dir.appendingPathComponent("identity-test.key")
        let store = KeychainIdentityStore(fallbackFile: file, usesKeychain: false)

        let key = store.loadIdentity()
        XCTAssertEqual(try Data(contentsOf: file), key.privateKey.rawRepresentation)
        XCTAssertEqual(try Self.permissions(file), 0o600)
        XCTAssertEqual(try Self.permissions(dir), 0o700)
        XCTAssertEqual(store.loadIdentity().fingerprint, key.fingerprint)
        XCTAssertEqual(KeychainIdentityStore(fallbackFile: file, usesKeychain: false).loadIdentity().fingerprint,
                       key.fingerprint, "another instance finds the same key")

        // A file that isn't a key (wrong length) is never used as one: it is replaced by a new key.
        let other = dir.appendingPathComponent("identity-other.key")
        try Data("not a key".utf8).write(to: other)
        let replacement = KeychainIdentityStore(fallbackFile: other, usesKeychain: false).loadIdentity()
        XCTAssertNotEqual(replacement.fingerprint, key.fingerprint)
        XCTAssertEqual(try Data(contentsOf: other), replacement.privateKey.rawRepresentation)
    }

    func testFallbackFileIsNeverReadOrWrittenThroughASymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A valid key planted elsewhere, and a symlink to it where the store looks.
        let planted = IdentityKey.generate()
        let target = dir.appendingPathComponent("planted.key")
        try planted.privateKey.rawRepresentation.write(to: target)
        let link = dir.appendingPathComponent("identity-test.key")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let store = KeychainIdentityStore(fallbackFile: link, usesKeychain: false)
        let first = store.loadIdentity()
        XCTAssertNotEqual(first.fingerprint, planted.fingerprint, "the planted key must not be read")
        // Creating the file fails (O_NOFOLLOW), so that key lasts for this run only.
        XCTAssertNotEqual(store.loadIdentity().fingerprint, first.fingerprint)
        XCTAssertEqual(try Data(contentsOf: target), planted.privateKey.rawRepresentation, "target untouched")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    /// Touches the real login keychain, so it only runs with MAS_KEYCHAIN_TESTS=1. Uses its own
    /// service name and removes its item afterwards.
    func testKeychainStorePersistsIdentity() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MAS_KEYCHAIN_TESTS"] == "1",
                          "set MAS_KEYCHAIN_TESTS=1 to exercise the login keychain")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = KeychainIdentityStore(service: "com.eduardosouza.MacAudioSync.identity.tests.\(UUID().uuidString)",
                                          fallbackFile: dir.appendingPathComponent("identity.key"))
        defer {
            store.deleteStoredIdentity()
            try? FileManager.default.removeItem(at: dir)
        }
        let first = store.loadIdentity()
        XCTAssertEqual(store.loadIdentity().fingerprint, first.fingerprint)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fallbackFile.path), "keychain worked: no file")
    }

    /// Searches the real login keychain first (for an item that isn't there, but a locked keychain
    /// can still prompt), so it only runs with MAS_KEYCHAIN_TESTS=1 too.
    func testKeychainMissFallsBackToAnExistingFile() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MAS_KEYCHAIN_TESTS"] == "1",
                          "set MAS_KEYCHAIN_TESTS=1 to exercise the login keychain")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("identity.key")
        let key = IdentityKey.generate()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try key.privateKey.rawRepresentation.write(to: file)
        // A store whose keychain has no item (unique service) prefers an existing file over a new key.
        let store = KeychainIdentityStore(service: "com.eduardosouza.MacAudioSync.identity.absent.\(UUID().uuidString)",
                                          fallbackFile: file)
        XCTAssertEqual(store.loadIdentity().fingerprint, key.fingerprint)
    }

    // MARK: Helpers

    struct Pair {
        let speaker: SecureChannel
        let host: SecureChannel
    }

    /// Runs a full handshake in memory.
    static func connect(speaker speakerKey: IdentityKey, host hostKey: IdentityKey) throws -> Pair {
        let speaker = SecureChannel(role: .initiator, identity: speakerKey)
        let host = SecureChannel(role: .responder, identity: hostKey)
        let msg2 = sends(try host.receive(try speaker.start()))
        let speakerEvents = try speaker.receive(msg2.reduce(Data(), +))
        XCTAssertEqual(speakerEvents.last, .established)
        let hostEvents = try host.receive(sends(speakerEvents).reduce(Data(), +))
        XCTAssertEqual(hostEvents, [.established])
        return Pair(speaker: speaker, host: host)
    }

    private static func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int) & 0o777
    }

    static func sends(_ events: [SecureChannel.Event]) -> [Data] {
        events.compactMap { if case .send(let data) = $0 { return data } else { return nil } }
    }

    private func key(_ hexString: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(hexString))
    }

    private func hex(_ string: String) -> Data {
        var data = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }
}
