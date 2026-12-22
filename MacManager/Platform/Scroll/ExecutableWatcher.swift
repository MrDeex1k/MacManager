import AppKit
import Darwin
import MacManagerCore
import Security

/// Owns the launch file descriptor and serializes identity decisions on the main actor.
@MainActor
protocol ExecutableWatching: AnyObject {
    var onInvalidation: (@MainActor () -> Void)? { get set }
    func start()
    func stop()
    func setRelevant(_ relevant: Bool)
    @discardableResult func check() -> Bool
    func validateReplacement() async -> Bool
    var bundleURL: URL { get }
}

@MainActor
final class ExecutableWatcher: ExecutableWatching {
    var onInvalidation: (@MainActor () -> Void)?
    let bundleURL: URL
    private let path: String
    private let bundleIdentifier: String?
    private let requirement: String?
    private var original: ExecutableIdentity?
    private var descriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var timer: Task<Void, Never>?
    private var running = false
    private var invalidated = false
    private var relevant = false

    init(bundle: Bundle = .main) {
        bundleURL = bundle.bundleURL
        path = bundle.executableURL?.path ?? ""
        bundleIdentifier = bundle.bundleIdentifier
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirementRef: SecRequirement?
        var text: CFString?
        if SecCodeCopySelf([], &code) == errSecSuccess, let code,
           SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
           SecCodeCopyDesignatedRequirement(staticCode, [], &requirementRef) == errSecSuccess,
           let requirementRef, SecRequirementCopyString(requirementRef, [], &text) == errSecSuccess {
            requirement = text as String?
        } else {
            requirement = nil
        }
        var info = stat()
        if !path.isEmpty && stat(path, &info) == 0 {
            original = Self.identity(info)
        }
    }

    #if DEBUG
    /// Isolated file fixture; it cannot authorize a production relaunch.
    init(fixtureExecutableURL: URL) {
        bundleURL = fixtureExecutableURL.deletingLastPathComponent()
        path = fixtureExecutableURL.path
        bundleIdentifier = nil
        requirement = nil
        var info = stat()
        if stat(path, &info) == 0 { original = Self.identity(info) }
    }
    #endif

    func start() {
        guard !running else { return }
        running = true
        descriptor = open(path, O_EVTONLY)
        if descriptor >= 0 {
            let fd = descriptor
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.delete, .rename, .revoke, .write], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { _ = self?.check() } }
            source.setCancelHandler { close(fd) }
            self.source = source
            source.resume()
        }
        _ = check()
        updateTimer()
    }

    func stop() {
        running = false
        timer?.cancel(); timer = nil
        source?.cancel(); source = nil
        descriptor = -1
        onInvalidation = nil
    }

    func setRelevant(_ relevant: Bool) {
        self.relevant = relevant
        updateTimer()
    }

    private func updateTimer() {
        timer?.cancel(); timer = nil
        guard running, relevant, !invalidated else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5), tolerance: .seconds(1)) } catch { return }
                guard let self else { return }
                if self.check() { return }
            }
        }
    }

    @discardableResult func check() -> Bool {
        if invalidated { return true }
        guard running else { return true }
        var current = stat()
        var opened = stat()
        let atPath = stat(path, &current) == 0 ? Self.identity(current) : nil
        // The open descriptor follows a moved file; an unlinked executable has no links.
        let exists = descriptor >= 0 && fstat(descriptor, &opened) == 0 && opened.st_nlink > 0
        guard let original, ExecutableIdentityState.evaluate(original: original, atLaunchPath: atPath,
                                                               runningFileExists: exists) != .invalidated else {
            invalidated = true
            timer?.cancel(); timer = nil
            source?.cancel(); source = nil
            descriptor = -1
            onInvalidation?()
            return true
        }
        return false
    }

    func validateReplacement() async -> Bool {
        guard let requirement, let bundleIdentifier, !bundleIdentifier.isEmpty, let original else { return false }
        let url = bundleURL
        let executablePath = path
        return await Task.detached(priority: .utility) {
            guard !Task.isCancelled,
                  let bundle = Bundle(url: url), bundle.bundleIdentifier == bundleIdentifier,
                  bundle.executableURL?.standardizedFileURL == URL(fileURLWithPath: executablePath).standardizedFileURL else { return false }
            var before = stat()
            guard stat(executablePath, &before) == 0 else { return false }
            let candidate = ExecutableIdentity(device: UInt64(truncatingIfNeeded: before.st_dev), inode: UInt64(before.st_ino))
            guard candidate != original else { return false }
            var requirementRef: SecRequirement?
            guard SecRequirementCreateWithString(requirement as CFString, [], &requirementRef) == errSecSuccess,
                  let requirementRef else { return false }
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
            guard SecStaticCodeCheckValidity(code, flags, requirementRef) == errSecSuccess else { return false }
            var after = stat()
            guard stat(executablePath, &after) == 0 else { return false }
            return candidate == ExecutableIdentity(device: UInt64(truncatingIfNeeded: after.st_dev), inode: UInt64(after.st_ino))
        }.value
    }

    private static func identity(_ info: stat) -> ExecutableIdentity {
        ExecutableIdentity(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino))
    }
}

#if DEBUG
/// Explicit fixture: never reads or launches an installed application.
@MainActor
final class FixtureExecutableWatcher: ExecutableWatching {
    var onInvalidation: (@MainActor () -> Void)?
    var bundleURL = URL(fileURLWithPath: "/fixture/MacManager.app")
    var invalidated = false
    var validationResult = false
    var validations = 0
    var validation: (@MainActor () async -> Bool)?
    var running = false
    func start() { running = true }
    func stop() { running = false; onInvalidation = nil }
    func setRelevant(_ relevant: Bool) {}
    func check() -> Bool { invalidated || !running }
    func validateReplacement() async -> Bool {
        validations += 1
        if let validation { return await validation() }
        return validationResult
    }
    func invalidate() {
        guard running, !invalidated else { return }
        invalidated = true
        onInvalidation?()
    }
}
#endif
