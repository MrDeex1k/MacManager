# MacManager security policy for these references

This project-specific policy governs how the imported security examples are applied. Explicit user instructions take precedence. Read the current implementation and build/entitlement settings before judging a design.

## Storage boundaries

The clipboard uses SQLite metadata and AES-256-GCM payload files. New ciphertext (v2, `<id>.payload2` and `<id>.preview2`) uses a random 32-byte data key. `ClipboardKeychain` wraps it with AES key wrap (RFC 3394) under a key-encryption key derived by HKDF-SHA-256 (fixed salt and a purpose, algorithm and version info string) from the shared secret of a `SecureEnclave.MLKEM768.PrivateKey` encapsulation. The enclave key is created with an explicit `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` access control and every request uses an `LAContext` with `interactionNotAllowed`. The file-based Keychain stores only a versioned envelope (opaque enclave key representation, encapsulated secret, wrapped data key) as a generic password, account `clipboard-history-v2`, never synchronizable, with `kSecUseDataProtectionKeychain` explicitly false. For that backend `interactionNotAllowed` does not suppress the ACL dialog shown to a build the item does not trust, so `SystemClipboardKeychainBackend.copy` also disables Keychain user interaction (`SecKeychainSetUserInteractionAllowed(false)`, serialized and restored after each read). A build the item does not trust, such as a new ad hoc build, gets errSecAuthFailed and the key stays unavailable; it is never replaced. There is no data protection Keychain, software or P256 backend for v2; without a Secure Enclave the key is unavailable and capture fails closed.

Older ciphertext (v1, `<id>.payload` and `<id>.preview`) uses a CryptoKit Secure Enclave P256 key-agreement envelope in the file-based Keychain (account `clipboard-history-v1`). It is read only, never created or modified. `ClipboardRepository.load` migrates v1 rows one at a time: decrypt, write separate v2 files, read back and compare, then switch the SQLite `format` column. The v1 files are removed in the same load after the v2 copy verifies again; a row whose v2 copy fails keeps its v1 files and its `migrated` mark as a fallback. The v1 Keychain item is kept; deleting it needs a separate, explicitly scoped change.

The SQLite store is schema 2 (`PRAGMA user_version`). Opening a schema 0 or 1 store upgrades it in one `BEGIN IMMEDIATE` transaction; unknown versions are refused unchanged. Builds before schema 2 refuse to open it, so there is no rollback to a pre-v2 binary: they report a storage error instead of reading v2 rows as damaged and pruning them.

Choose a Keychain backend based on the actual attributes, signing, entitlements, deployment, and required protection semantics. Data protection Keychain examples apply when that backend is intentionally selected; omission of `kSecUseDataProtectionKeychain` is not by itself a finding. Changing the backend can hide existing items and needs a migration with verified readback and decryptability. Likewise, `kSecAttrAccessible` and `kSecAttrAccessControl` are not interchangeable universal dictionary requirements; validate which API/backend consumes each attribute.

## Data preservation

A missing UserDefaults flag does not prove that keys are stale or that deletion is safe. Never delete Keychain items at startup merely because preferences are absent. Preserve existing keys and ciphertext during lock/unlock, reinstall, preferences reset, upgrade, and transient access failures.

Cleanup belongs to an explicitly requested data reset or a verified migration with a defined retention/rollback policy. Scope any authorized deletion to the exact item class, service/account or key tag, and intended backend/access group. Never use class-only deletion, wildcard synchronizable deletion, or broad shared-group cleanup.

For create-once encryption keys, handle `errSecDuplicateItem` by re-reading the winning existing item; blindly updating it can orphan ciphertext. Credential replacement may use add-or-update when replacement is actually intended. Handle relevant OSStatus results without treating temporary inaccessibility as absence.

## Execution and review

Keep blocking Keychain work off the UI execution path; choose actors, queues, or existing synchronization according to the target's concurrency settings. Preserve justified C/framework interop.

Use Keychain-bound access control when protecting a secret with user authentication. Evaluate LAContext-only UI checks according to the asset they protect; they are not universally a credential-storage vulnerability.

Use authenticated encryption, unique nonces per key, and context/key separation. A random-nonce constructor or a non-security digest is a search lead, not proof of vulnerability. Demonstrate misuse before assigning severity.

The app controls external Music/Podcasts players and performs bounded network requests; it is not assumed to implement accounts, OAuth, cloud sync, certificate pinning, or a backend. Load those reference branches only for actual features.
