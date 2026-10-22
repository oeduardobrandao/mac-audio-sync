import CryptoKit
import Foundation
import IOKit
import os
import Security

/// This install's long-term identity: an X25519 key pair. Hosts remember Speakers by the
/// fingerprint of its public key, which the Noise handshake proves the peer holds.
public struct IdentityKey: @unchecked Sendable {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init(privateKey: Curve25519.KeyAgreement.PrivateKey) {
        self.privateKey = privateKey
    }

    public init(rawRepresentation: Data) throws {
        privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation)
    }

    public static func generate() -> IdentityKey {
        IdentityKey(privateKey: Curve25519.KeyAgreement.PrivateKey())
    }

    public var publicKeyData: Data { privateKey.publicKey.rawRepresentation }

    public var fingerprint: String { KeyFingerprint.of(publicKey: publicKeyData) }
}

public enum KeyFingerprint {
    /// Lowercase hex SHA-256 of a 32-byte X25519 public key (64 characters).
    public static func of(publicKey: Data) -> String {
        SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
    }

    /// First 16 hex digits in groups of 4 ("3fa2 91c0 77de 0b14"), for showing in the UI.
    public static func short(_ fingerprint: String) -> String {
        let digits = Array(fingerprint.prefix(16))
        return stride(from: 0, to: digits.count, by: 4)
            .map { String(digits[$0..<min($0 + 4, digits.count)]) }
            .joined(separator: " ")
    }

    public static func isValid(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Where the identity key lives.
public protocol IdentityStore {
    /// Never fails: falls back to a key that only lasts for this run if storage is unusable.
    func loadIdentity() -> IdentityKey
}

/// A new key every time (tests, the command line).
public struct EphemeralIdentityStore: IdentityStore {
    public init() {}
    public func loadIdentity() -> IdentityKey { .generate() }
}

/// The app's store: a generic-password item in the login keychain (not synchronizable, so
/// iCloud Keychain never copies it), with a 0600 file in Application Support as a fallback for
/// when the keychain refuses to store it.
///
/// Each Mac must have its own key, but a login keychain or an Application Support folder can be
/// copied to another Mac (Migration Assistant, a restored backup). So both names carry this Mac's
/// hardware UUID — account "device-key-<IOPlatformUUID>", file "identity-<IOPlatformUUID>.key" —
/// and a copy is simply not found on another Mac, which then creates its own key. (Keychain
/// "ThisDeviceOnly" accessibility would not help: it has no effect on the file-based login
/// keychain.) Without a hardware UUID the names are "device-key" and "identity.key".
///
/// Order: keychain item → fallback file → create (keychain, else file). If the keychain item
/// exists but can't be read (the user clicked Deny), the file is used if present, otherwise a
/// key for this run only — never a new stored key that would replace the old identity. The file
/// is created 0600 in a 0700 directory and never read or written through a symlink.
public struct KeychainIdentityStore: IdentityStore {
    public static let defaultService = "com.eduardosouza.MacAudioSync.identity"

    public let service: String
    public let account: String
    public let fallbackFile: URL
    /// false: the file only, the keychain is never touched (tests).
    let usesKeychain: Bool

    public init(service: String = KeychainIdentityStore.defaultService,
                account: String = KeychainIdentityStore.defaultAccount,
                fallbackFile: URL = KeychainIdentityStore.defaultFallbackFile) {
        self.init(service: service, account: account, fallbackFile: fallbackFile, usesKeychain: true)
    }

    /// Tests: `usesKeychain: false` exercises the fallback file without any keychain call.
    init(service: String = KeychainIdentityStore.defaultService,
         account: String = KeychainIdentityStore.defaultAccount,
         fallbackFile: URL, usesKeychain: Bool) {
        self.service = service
        self.account = account
        self.fallbackFile = fallbackFile
        self.usesKeychain = usesKeychain
    }

    /// "device-key-<IOPlatformUUID>", or "device-key" without one.
    public static var defaultAccount: String {
        hardwareUUID().map { "device-key-\($0)" } ?? "device-key"
    }

    /// Application Support/MacAudioSync/identity-<IOPlatformUUID>.key (identity.key without one).
    public static var defaultFallbackFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let name = hardwareUUID().map { "identity-\($0).key" } ?? "identity.key"
        return base.appendingPathComponent("MacAudioSync", isDirectory: true).appendingPathComponent(name)
    }

    /// This Mac's hardware UUID (IOPlatformExpertDevice's IOPlatformUUID), the same across
    /// reinstalls and users but different on every Mac; nil if IOKit doesn't provide one or it
    /// isn't plain hex and dashes (it ends up in a file name).
    static func hardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let property = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString,
                                                             kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let uuid = property as? String, !uuid.isEmpty, uuid.utf8.count <= 64,
              uuid.allSatisfy({ $0.isASCII && ($0 == "-" || $0.isHexDigit) })
        else { return nil }
        return uuid
    }

    private static let log = Logger(subsystem: "MacAudioSync", category: "Identity")

    public func loadIdentity() -> IdentityKey {
        switch usesKeychain ? readKeychain() : .notFound {
        case .found(let key):
            return key
        case .notFound:
            if let key = readFile() { return key }
            let key = IdentityKey.generate()
            if (usesKeychain && addToKeychain(key)) || writeFile(key) { return key }
            Self.log.error("could not store the identity key; using one for this run only")
            return key
        case .failed(let status):
            Self.log.error("keychain read failed (\(status, privacy: .public))")
            if let key = readFile() { return key }
            return .generate()
        }
    }

    /// Removes the stored key (keychain item and file). Tests only.
    func deleteStoredIdentity() {
        if usesKeychain {
            SecItemDelete(baseQuery() as CFDictionary)
        }
        try? FileManager.default.removeItem(at: fallbackFile)
    }

    // MARK: Keychain

    private enum ReadResult {
        case found(IdentityKey)
        case notFound
        case failed(OSStatus)
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func readKeychain() -> ReadResult {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let key = try? IdentityKey(rawRepresentation: data) else {
                return .failed(errSecDecode)
            }
            return .found(key)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    private func addToKeychain(_ key: IdentityKey) -> Bool {
        var query = baseQuery()
        query[kSecValueData as String] = key.privateKey.rawRepresentation
        query[kSecAttrLabel as String] = "Mac Audio Sync device key"
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            Self.log.error("keychain add failed (\(status, privacy: .public))")
        }
        return status == errSecSuccess
    }

    // MARK: Fallback file

    /// Never through a symlink (O_NOFOLLOW), like writeFile.
    private func readFile() -> IdentityKey? {
        let fd = open(fallbackFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // One byte more than a key, so a longer file is refused rather than cut.
        var bytes = [UInt8](repeating: 0, count: 33)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == 32 else { return nil }
        return try? IdentityKey(rawRepresentation: Data(bytes.prefix(32)))
    }

    private func writeFile(_ key: IdentityKey) -> Bool {
        do {
            try FileManager.default.createDirectory(at: fallbackFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return false
        }
        // 0600 from creation on (no window with wider permissions); never through a symlink.
        let fd = open(fallbackFile.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { return false }
        let bytes = key.privateKey.rawRepresentation
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return written == bytes.count && fsync(fd) == 0
    }
}
