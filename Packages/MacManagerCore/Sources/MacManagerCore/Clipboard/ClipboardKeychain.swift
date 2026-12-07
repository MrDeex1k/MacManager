import CryptoKit
import Foundation
import LocalAuthentication
import Security
import OSLog

public protocol ClipboardKeyProviding: Sendable {
    /// Returns the v2 key used for every new write. The repository passes `createIfMissing`
    /// only when no v2 record or v2 ciphertext exists, so an existing key is never replaced.
    func key(createIfMissing: Bool) throws -> SymmetricKey
    /// Returns the read-only v1 key for history written before v2. Never creates a key.
    func legacyKey() throws -> SymmetricKey
}

public extension ClipboardKeyProviding {
    func legacyKey() throws -> SymmetricKey { throw ClipboardFailure.keyUnavailable }
}

public enum ClipboardKeyDiagnostic: String, CaseIterable, Sendable {
    case keyMissing, keyAccessDenied, keyTemporarilyUnavailable, keyReadFailed
    case keyEnvelopeInvalid, keyHardwareUnavailable, keyHardwareFailed, keyWriteFailed
    case keyEntitlementMissing, keyRandomFailed
}

/// SecItem entry points, injectable so create-once and failure handling can be tested
/// without touching a real Keychain.
protocol ClipboardKeychainBackend: Sendable {
    func copy(_ query: [String: Any]) -> (OSStatus, Data?)
    func add(_ attributes: [String: Any]) -> OSStatus
}

/// The process-wide Keychain user interaction switch.
private protocol KeychainInteractionSwitch: Sendable {
    func isAllowed() -> Bool?
    func setAllowed(_ allowed: Bool) -> OSStatus
}

/// SecKeychain is deprecated, but nothing replaces this switch for the file-based Keychain.
/// Its use is confined here and reached only through `KeychainInteractionSwitch`.
private struct DeprecatedKeychainInteractionSwitch: KeychainInteractionSwitch {
    @available(macOS, deprecated: 10.10)
    func isAllowed() -> Bool? {
        var allowed = DarwinBoolean(true)
        return SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess ? allowed.boolValue : nil
    }
    @available(macOS, deprecated: 10.10)
    func setAllowed(_ allowed: Bool) -> OSStatus { SecKeychainSetUserInteractionAllowed(allowed) }
}

struct SystemClipboardKeychainBackend: ClipboardKeychainBackend {
    /// Serializes the process-wide Keychain interaction switch around each read.
    private static let interactionLock = NSLock()
    private static let interaction: any KeychainInteractionSwitch = DeprecatedKeychainInteractionSwitch()

    /// Reads with Keychain user interaction disabled. In the file-based Keychain neither an
    /// `LAContext` with `interactionNotAllowed` nor `kSecUseAuthenticationUIFail` suppresses
    /// the ACL dialog shown when the item does not trust the running build, for example after
    /// an ad hoc rebuild (verified on macOS 27.2). With interaction disabled the read fails
    /// with errSecAuthFailed instead, so a build is never granted the key through a prompt
    /// the user did not expect. The switch is process-wide and deprecated. It is held only for
    /// this read and then restored, and this type is the only Keychain client in the process.
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        Self.interactionLock.lock()
        defer { Self.interactionLock.unlock() }
        let previous = Self.interaction.isAllowed() ?? true
        // Fail closed: never read while a dialog could still appear.
        guard Self.interaction.setAllowed(false) == errSecSuccess else { return (errSecInteractionNotAllowed, nil) }
        defer { _ = Self.interaction.setAllowed(previous) }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item as? Data)
    }
    func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }
}

/// The ML-KEM-768 decapsulation key that wraps the v2 data key. Production code uses only
/// `SecureEnclaveClipboardKEM`; tests inject a fake so no real hardware key is created.
protocol ClipboardKEM: Sendable {
    var isAvailable: Bool { get }
    /// Creates a new key and returns its opaque representation and public key.
    func create(context: LAContext) throws -> (representation: Data, publicKey: MLKEM768.PublicKey)
    func decapsulate(_ encapsulated: Data, representation: Data, context: LAContext) throws -> SymmetricKey
}

struct SecureEnclaveClipboardKEM: ClipboardKEM {
    var isAvailable: Bool { SecureEnclave.isAvailable }

    func create(context: LAContext) throws -> (representation: Data, publicKey: MLKEM768.PublicKey) {
        // Explicit, never the CryptoKit default (AfterFirstUnlock): the key works only while
        // this Mac is unlocked and never leaves this device. No user presence is required.
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [], nil) else {
            throw ClipboardFailure.keyUnavailable
        }
        let key = try SecureEnclave.MLKEM768.PrivateKey(accessControl: access, authenticationContext: context)
        return (key.dataRepresentation, key.publicKey)
    }

    func decapsulate(_ encapsulated: Data, representation: Data, context: LAContext) throws -> SymmetricKey {
        try SecureEnclave.MLKEM768.PrivateKey(dataRepresentation: representation, authenticationContext: context)
            .decapsulate(encapsulated)
    }
}

/// Clipboard history keys.
///
/// v2 (all new writes): a random AES-256 data key, wrapped with AES key wrap (RFC 3394). The
/// key-encryption key is derived with HKDF-SHA-256 from an ML-KEM-768 shared secret whose
/// decapsulation key lives in the Secure Enclave (`WhenUnlockedThisDeviceOnly`). The
/// file-based Keychain stores only the versioned envelope (opaque enclave key representation,
/// encapsulated secret, wrapped data key) as a generic password, account
/// `clipboard-history-v2`, never synchronizable. The envelope cannot be opened on another Mac
/// or while this one is locked. There is no software fallback. Reads never show a Keychain
/// prompt, so a build the item's access list does not trust (for example a new ad hoc build)
/// gets errSecAuthFailed and the key stays unavailable instead of being replaced.
///
/// v1 (read-only): a Secure Enclave P256 key-agreement envelope in the file-based Keychain,
/// account `clipboard-history-v1`. It is read only to migrate or display older history and
/// is never created or modified.
public struct ClipboardKeychain: ClipboardKeyProviding {
    static let legacyAccount = "clipboard-history-v1"
    static let currentAccount = "clipboard-history-v2"
    static let currentEnvelopeVersion = 2
    /// HKDF inputs. The info string names the purpose, wrap algorithm and envelope version so
    /// the shared secret can never produce a key for another context.
    static let kekSalt = Data("MacManager.clipboard.kek.salt".utf8)
    static let kekInfo = "MacManager.clipboard|v2|ML-KEM-768|HKDF-SHA-256|AES-KW-256"

    private struct LegacyEnvelope: Codable {
        let version: Int
        let enclaveKey: Data
        let peerPublicKey: Data
    }
    struct Envelope: Codable, Equatable {
        let version: Int
        /// Opaque Secure Enclave key blob. Usable only by this Mac's Secure Enclave.
        let enclaveKey: Data
        /// ML-KEM-768 ciphertext (1088 bytes).
        let encapsulated: Data
        /// RFC 3394 wrapped 32-byte data key (40 bytes).
        let wrappedKey: Data
    }
    private let service: String
    private let backend: any ClipboardKeychainBackend
    private let kem: any ClipboardKEM
    private let random: @Sendable () -> Data?
    private let diagnostic: @Sendable (ClipboardKeyDiagnostic) -> Void

    public init(service: String, diagnostic: @escaping @Sendable (ClipboardKeyDiagnostic) -> Void = { _ in }) {
        self.init(service: service, backend: SystemClipboardKeychainBackend(), kem: SecureEnclaveClipboardKEM(),
                  random: Self.randomKeyBytes, diagnostic: diagnostic)
    }

    init(service: String, backend: any ClipboardKeychainBackend, kem: any ClipboardKEM,
         random: @escaping @Sendable () -> Data? = Self.randomKeyBytes,
         diagnostic: @escaping @Sendable (ClipboardKeyDiagnostic) -> Void = { _ in }) {
        self.service = service; self.backend = backend; self.kem = kem
        self.random = random; self.diagnostic = diagnostic
    }

    /// 32 bytes from the system CSPRNG, or nil if it reports a failure.
    static let randomKeyBytes: @Sendable () -> Data? = {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        return status == errSecSuccess ? bytes : nil
    }

    static func readDiagnostic(_ status: OSStatus) -> ClipboardKeyDiagnostic {
        switch status {
        case errSecItemNotFound: .keyMissing
        case errSecAuthFailed, errSecUserCanceled: .keyAccessDenied
        case errSecInteractionNotAllowed, errSecNotAvailable: .keyTemporarilyUnavailable
        case errSecMissingEntitlement: .keyEntitlementMissing
        default: .keyReadFailed
        }
    }

    static func keyEncryptionKey(_ sharedSecret: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: sharedSecret, salt: kekSalt, info: Data(kekInfo.utf8),
                               outputByteCount: 32)
    }

    /// Identity of the v2 item. Every query names the file-based backend, service, account and
    /// synchronizable state explicitly, so it cannot match a data protection or iCloud item.
    func currentQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain as String: false,
         kSecAttrService as String: service,
         kSecAttrAccount as String: Self.currentAccount,
         kSecAttrSynchronizable as String: false]
    }

    public func key(createIfMissing: Bool) throws -> SymmetricKey {
        let signposter = OSSignposter(subsystem: "dev.macmanager.MacManager", category: "PointsOfInterest")
        let interval = signposter.beginInterval("ClipboardReadAndUnwrapKey", id: signposter.makeSignpostID())
        defer { signposter.endInterval("ClipboardReadAndUnwrapKey", interval) }
        let context = Self.noninteractiveContext()
        if let key = try readCurrent(context: context) { return key }
        guard createIfMissing else { diagnostic(.keyMissing); throw ClipboardFailure.keyUnavailable }
        guard kem.isAvailable else { diagnostic(.keyHardwareUnavailable); throw ClipboardFailure.keyUnavailable }
        guard let bytes = random(), bytes.count == 32 else { diagnostic(.keyRandomFailed); throw ClipboardFailure.keyUnavailable }
        let dataKey = SymmetricKey(data: bytes)
        let envelope: Data
        do {
            let enclave = try kem.create(context: context)
            let encapsulation = try enclave.publicKey.encapsulate()
            let wrapped = try AES.KeyWrap.wrap(dataKey, using: Self.keyEncryptionKey(encapsulation.sharedSecret))
            envelope = try JSONEncoder().encode(Envelope(version: Self.currentEnvelopeVersion,
                                                         enclaveKey: enclave.representation,
                                                         encapsulated: encapsulation.encapsulated,
                                                         wrappedKey: wrapped))
            // Prove the enclave can unwrap the envelope before it is stored.
            guard try open(envelope, context: context) == dataKey else { throw ClipboardFailure.keyUnavailable }
        } catch { diagnostic(.keyHardwareFailed); throw ClipboardFailure.keyUnavailable }
        var insert = currentQuery()
        // The file-based Keychain ignores kSecAttrAccessible. Device binding and the unlocked
        // requirement come from the Secure Enclave key's own access control.
        insert[kSecAttrLabel as String] = "MacManager clipboard history"
        insert[kSecValueData as String] = envelope
        let result = backend.add(insert)
        switch result {
        case errSecSuccess:
            // Read back the stored item rather than trusting the in-memory copy.
            guard let stored = try readCurrent(context: context) else { diagnostic(.keyWriteFailed); throw ClipboardFailure.keyUnavailable }
            return stored
        case errSecDuplicateItem:
            // Another writer won the race. Use its key; never overwrite a create-once key.
            guard let winner = try readCurrent(context: context) else { diagnostic(.keyReadFailed); throw ClipboardFailure.keyUnavailable }
            return winner
        case errSecMissingEntitlement:
            diagnostic(.keyEntitlementMissing); throw ClipboardFailure.keyUnavailable
        case errSecInteractionNotAllowed, errSecNotAvailable:
            diagnostic(.keyTemporarilyUnavailable); throw ClipboardFailure.keyUnavailable
        default:
            diagnostic(.keyWriteFailed); throw ClipboardFailure.keyUnavailable
        }
    }

    private static func noninteractiveContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    /// Returns nil only for errSecItemNotFound. Every other failure, including a locked
    /// session, denied access, an invalid envelope or a failed unwrap, throws and must not
    /// trigger creation.
    private func readCurrent(context: LAContext) throws -> SymmetricKey? {
        var read = currentQuery()
        read[kSecUseAuthenticationContext as String] = context
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = backend.copy(read)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else {
            diagnostic(Self.readDiagnostic(status)); throw ClipboardFailure.keyUnavailable
        }
        return try open(data, context: context)
    }

    private func open(_ data: Data, context: LAContext) throws -> SymmetricKey {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard envelope.version == Self.currentEnvelopeVersion, envelope.wrappedKey.count == 40 else {
                throw ClipboardFailure.keyUnavailable
            }
        } catch { diagnostic(.keyEnvelopeInvalid); throw ClipboardFailure.keyUnavailable }
        let shared: SymmetricKey
        do {
            shared = try kem.decapsulate(envelope.encapsulated, representation: envelope.enclaveKey, context: context)
        } catch { diagnostic(.keyHardwareFailed); throw ClipboardFailure.keyUnavailable }
        do {
            // AES key wrap is authenticated: a modified envelope fails here instead of
            // producing a wrong key.
            let key = try AES.KeyWrap.unwrap(envelope.wrappedKey, using: Self.keyEncryptionKey(shared))
            guard key.bitCount == 256 else { throw ClipboardFailure.keyUnavailable }
            return key
        } catch { diagnostic(.keyEnvelopeInvalid); throw ClipboardFailure.keyUnavailable }
    }

    public func legacyKey() throws -> SymmetricKey {
        let signposter = OSSignposter(subsystem: "dev.macmanager.MacManager", category: "PointsOfInterest")
        let interval = signposter.beginInterval("ClipboardReadAndDeriveLegacyKey", id: signposter.makeSignpostID())
        defer { signposter.endInterval("ClipboardReadAndDeriveLegacyKey", interval) }
        let context = Self.noninteractiveContext()
        // The v1 envelope lives in the file-based Keychain. Its device binding and lock
        // protection come from the Secure Enclave key, not from Keychain attributes.
        let read: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: false,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.legacyAccount,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let (status, data) = backend.copy(read)
        guard status == errSecSuccess, let data else {
            diagnostic(Self.readDiagnostic(status)); throw ClipboardFailure.keyUnavailable
        }
        return try unlockLegacy(data, context: context)
    }

    private func unlockLegacy(_ data: Data, context: LAContext) throws -> SymmetricKey {
        let envelope: LegacyEnvelope
        do {
            envelope = try JSONDecoder().decode(LegacyEnvelope.self, from: data)
            guard envelope.version == 1 else { throw ClipboardFailure.keyUnavailable }
        } catch { diagnostic(.keyEnvelopeInvalid); throw ClipboardFailure.keyUnavailable }
        do {
            let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: envelope.enclaveKey,
                                                                         authenticationContext: context)
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: envelope.peerPublicKey)
            let secret = try enclave.sharedSecretFromKeyAgreement(with: peer)
            return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(service.utf8),
                sharedInfo: Data("MacManager.clipboard.AES256.v1".utf8), outputByteCount: 32)
        } catch { diagnostic(.keyHardwareFailed); throw ClipboardFailure.keyUnavailable }
    }
}
