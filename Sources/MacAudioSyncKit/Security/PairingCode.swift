import CryptoKit
import Foundation

/// The six-digit code both Macs show the first time a Speaker asks to join.
///
/// A code computed only from the handshake would let a man in the middle grind its own key until
/// the two codes collide (a million tries take seconds). So the Host commits to a random nonce
/// before it sees the Speaker's nonce, as in Bluetooth numeric comparison:
///
///     Host → Speaker:  pairCommit  C = SHA-256(label ‖ h ‖ Nh)
///     Speaker → Host:  pairNonce   Ns
///     Host → Speaker:  pairReveal  Nh            (Speaker checks C)
///     code = SHA-256(label ‖ h ‖ Nh ‖ Ns) → 6 digits
///
/// h is the Noise handshake hash, which differs on each side of a relay. Whoever sits in the
/// middle must fix one side's nonce before learning the other's, so the two codes match with
/// probability 10^-6 per attempt.
public enum PairingCode {
    public static let nonceBytes = 32

    private static let commitLabel = Data("MacAudioSync pairing commitment v1".utf8)
    private static let codeLabel = Data("MacAudioSync pairing code v1".utf8)

    public static func makeNonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public static func commitment(handshakeHash: Data, hostNonce: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: commitLabel)
        hasher.update(data: handshakeHash)
        hasher.update(data: hostNonce)
        return Data(hasher.finalize())
    }

    /// Constant-time check of a revealed nonce against its commitment.
    public static func verify(commitment: Data, handshakeHash: Data, hostNonce: Data) -> Bool {
        let expected = Self.commitment(handshakeHash: handshakeHash, hostNonce: hostNonce)
        guard expected.count == commitment.count else { return false }
        return zip(expected, commitment).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// "123 456"
    public static func code(handshakeHash: Data, hostNonce: Data, speakerNonce: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: codeLabel)
        hasher.update(data: handshakeHash)
        hasher.update(data: hostNonce)
        hasher.update(data: speakerNonce)
        let digest = Array(hasher.finalize())
        // 64 bits mod 10^6: bias below 10^-13.
        let value = digest.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000
        return String(format: "%03llu %03llu", value / 1000, value % 1000)
    }
}
