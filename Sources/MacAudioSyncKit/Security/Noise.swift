import CryptoKit
import Foundation

// Noise_XX_25519_ChaChaPoly_SHA256, written directly from the Noise Protocol Framework spec
// (revision 34, sections 5 and 7.5) so it can be checked line by line against it:
//
//   XX:
//     -> e
//     <- e, ee, s, es
//     -> s, se
//
// The Speaker is the initiator, the Host the responder. Each side ends up with the other's static
// public key, authenticated by the DH it took part in, plus forward-secret transport keys.
// Verified against the cacophony test vector in SecureChannelTests.

public enum NoiseError: Error, Equatable, CustomStringConvertible {
    case decryptFailed
    case malformed(String)
    case wrongState
    case nonceExhausted
    case invalidKey

    public var description: String {
        switch self {
        case .decryptFailed: return "decryption failed"
        case .malformed(let what): return "malformed handshake (\(what))"
        case .wrongState: return "handshake message out of order"
        case .nonceExhausted: return "nonce exhausted"
        case .invalidKey: return "invalid key"
        }
    }
}

/// CipherState: a ChaChaPoly key and a 64-bit message counter. Without a key it passes data through.
struct NoiseCipherState {
    static let tagBytes = 16

    private let key: SymmetricKey?
    private(set) var nonce: UInt64 = 0

    init(key: SymmetricKey? = nil) {
        self.key = key
    }

    var hasKey: Bool { key != nil }

    mutating func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        // 2^64-1 is reserved by the spec.
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.chachaNonce(nonce), authenticating: ad)
        nonce += 1
        var out = Data(capacity: plaintext.count + Self.tagBytes)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    /// The counter only advances on success (the caller drops the connection on failure anyway).
    mutating func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= Self.tagBytes else { throw NoiseError.decryptFailed }
        let split = ciphertext.endIndex - Self.tagBytes
        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.chachaNonce(nonce),
                                               ciphertext: ciphertext[ciphertext.startIndex..<split],
                                               tag: ciphertext[split...])
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
        } catch {
            throw NoiseError.decryptFailed
        }
        nonce += 1
        return plaintext
    }

    /// 32 bits of zeros followed by the little-endian 64-bit counter (ChaChaPoly in Noise).
    static func chachaNonce(_ n: UInt64) -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        var le = n.littleEndian
        withUnsafeBytes(of: &le) { bytes.replaceSubrange(4..<12, with: $0) }
        // 12 bytes is always a valid ChaChaPoly nonce.
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

/// SymmetricState: chaining key, handshake hash and the current CipherState.
struct NoiseSymmetricState {
    static let hashLength = 32

    private(set) var ck: Data
    private(set) var h: Data
    private var cipher = NoiseCipherState()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        if name.count <= Self.hashLength {
            h = name + Data(count: Self.hashLength - name.count)
        } else {
            h = Data(SHA256.hash(data: name))
        }
        ck = h
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (newCk, tempK) = Self.hkdf(chainingKey: ck, inputKeyMaterial: inputKeyMaterial)
        ck = newCk
        cipher = NoiseCipherState(key: SymmetricKey(data: tempK))
    }

    mutating func mixHash(_ data: Data) {
        var hasher = SHA256()
        hasher.update(data: h)
        hasher.update(data: data)
        h = Data(hasher.finalize())
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encrypt(ad: h, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decrypt(ad: h, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    /// (initiator → responder, responder → initiator)
    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = Self.hkdf(chainingKey: ck, inputKeyMaterial: Data())
        return (NoiseCipherState(key: SymmetricKey(data: k1)), NoiseCipherState(key: SymmetricKey(data: k2)))
    }

    /// HKDF(chaining_key, input_key_material, 2) from the spec (HMAC-SHA256 based).
    static func hkdf(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: inputKeyMaterial,
                                                                              using: SymmetricKey(data: chainingKey))))
        let output1 = Data(HMAC<SHA256>.authenticationCode(for: Data([0x01]), using: tempKey))
        let output2 = Data(HMAC<SHA256>.authenticationCode(for: output1 + Data([0x02]), using: tempKey))
        return (output1, output2)
    }
}

/// HandshakeState for the XX pattern.
struct NoiseXXHandshake {
    enum Role { case initiator, responder }

    static let protocolName = "Noise_XX_25519_ChaChaPoly_SHA256"
    static let dhLength = 32

    let role: Role
    private var symmetric: NoiseSymmetricState
    private let localStatic: Curve25519.KeyAgreement.PrivateKey
    private var localEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var presetEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private(set) var remoteStatic: Curve25519.KeyAgreement.PublicKey?
    /// Index of the next handshake message (0...2); 3 once complete.
    private(set) var messageIndex = 0

    /// `ephemeral` is for test vectors only; normally a fresh key is generated.
    init(role: Role, staticKey: Curve25519.KeyAgreement.PrivateKey, prologue: Data,
         ephemeral: Curve25519.KeyAgreement.PrivateKey? = nil) {
        self.role = role
        self.localStatic = staticKey
        self.presetEphemeral = ephemeral
        symmetric = NoiseSymmetricState(protocolName: Self.protocolName)
        symmetric.mixHash(prologue)
    }

    var isComplete: Bool { messageIndex >= 3 }

    /// Initiator writes messages 0 and 2, responder message 1.
    var isOurTurnToWrite: Bool {
        !isComplete && ((messageIndex % 2 == 0) == (role == .initiator))
    }

    /// The handshake hash h; after the last message it uniquely identifies this session
    /// (both static keys, both ephemerals, the prologue and every payload).
    var handshakeHash: Data { symmetric.h }

    mutating func writeMessage(payload: Data = Data()) throws -> Data {
        guard isOurTurnToWrite else { throw NoiseError.wrongState }
        var out = Data()
        switch messageIndex {
        case 0:   // -> e
            out.append(writeEphemeral())
        case 1:   // <- e, ee, s, es
            out.append(writeEphemeral())
            symmetric.mixKey(try dh(try requireLocalEphemeral(), try requireRemoteEphemeral()))
            out.append(try symmetric.encryptAndHash(localStatic.publicKey.rawRepresentation))
            symmetric.mixKey(try dh(localStatic, try requireRemoteEphemeral()))           // es (responder side)
        default:  // -> s, se
            out.append(try symmetric.encryptAndHash(localStatic.publicKey.rawRepresentation))
            symmetric.mixKey(try dh(localStatic, try requireRemoteEphemeral()))           // se (initiator side)
        }
        out.append(try symmetric.encryptAndHash(payload))
        messageIndex += 1
        return out
    }

    /// Returns the (decrypted) payload.
    mutating func readMessage(_ message: Data) throws -> Data {
        guard !isComplete, !isOurTurnToWrite else { throw NoiseError.wrongState }
        var reader = Reader(message)
        switch messageIndex {
        case 0:   // -> e
            try readEphemeral(&reader)
        case 1:   // <- e, ee, s, es
            try readEphemeral(&reader)
            symmetric.mixKey(try dh(try requireLocalEphemeral(), try requireRemoteEphemeral()))
            try readStatic(&reader)
            symmetric.mixKey(try dh(try requireLocalEphemeral(), try requireRemoteStatic()))  // es (initiator side)
        default:  // -> s, se
            try readStatic(&reader)
            symmetric.mixKey(try dh(try requireLocalEphemeral(), try requireRemoteStatic()))  // se (responder side)
        }
        let payload = try symmetric.decryptAndHash(reader.rest)
        messageIndex += 1
        return payload
    }

    /// (send, receive) transport cipher states for this side. Only valid once complete.
    func split() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        guard isComplete else { throw NoiseError.wrongState }
        let (initiatorToResponder, responderToInitiator) = symmetric.split()
        return role == .initiator
            ? (initiatorToResponder, responderToInitiator)
            : (responderToInitiator, initiatorToResponder)
    }

    // MARK: Tokens

    private mutating func writeEphemeral() -> Data {
        let key = presetEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
        presetEphemeral = nil
        localEphemeral = key
        let pub = key.publicKey.rawRepresentation
        symmetric.mixHash(pub)
        return pub
    }

    private mutating func readEphemeral(_ reader: inout Reader) throws {
        let bytes = try reader.take(Self.dhLength, "e")
        remoteEphemeral = try Self.publicKey(bytes)
        symmetric.mixHash(bytes)
    }

    private mutating func readStatic(_ reader: inout Reader) throws {
        // Encrypted under the key from the previous DH: 32 bytes + tag.
        let sealed = try reader.take(Self.dhLength + NoiseCipherState.tagBytes, "s")
        remoteStatic = try Self.publicKey(try symmetric.decryptAndHash(sealed))
    }

    private func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey,
                    _ publicKey: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        do {
            let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
            let bytes = shared.withUnsafeBytes { Data($0) }
            // A low-order public key yields an all-zero result: no contribution from the peer.
            guard bytes.contains(where: { $0 != 0 }) else { throw NoiseError.invalidKey }
            return bytes
        } catch {
            throw NoiseError.invalidKey
        }
    }

    private func requireLocalEphemeral() throws -> Curve25519.KeyAgreement.PrivateKey {
        guard let localEphemeral else { throw NoiseError.wrongState }
        return localEphemeral
    }

    private func requireRemoteEphemeral() throws -> Curve25519.KeyAgreement.PublicKey {
        guard let remoteEphemeral else { throw NoiseError.wrongState }
        return remoteEphemeral
    }

    private func requireRemoteStatic() throws -> Curve25519.KeyAgreement.PublicKey {
        guard let remoteStatic else { throw NoiseError.wrongState }
        return remoteStatic
    }

    private static func publicKey(_ bytes: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes)
        } catch {
            throw NoiseError.invalidKey
        }
    }

    private struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            offset = data.startIndex
        }

        mutating func take(_ count: Int, _ what: String) throws -> Data {
            guard data.endIndex - offset >= count else { throw NoiseError.malformed("short \(what)") }
            defer { offset += count }
            return Data(data[offset..<(offset + count)])
        }

        var rest: Data { Data(data[offset...]) }
    }
}
