import AppKit
import MacManagerCore

@MainActor
final class ScrollController: ApplicationLifecycleParticipant {
    private let service: ScrollService
    private let diagnostics: DiagnosticsStore
    private let watcher: any ExecutableWatching
    private let launch: @MainActor (URL) async -> Bool
    private let terminate: @MainActor () -> Void
    private let session: SystemSessionMonitor
    private var running = false
    private var loop: Task<Void, Never>?
    private let observers = NotificationTokens()
    private let observation = ObservationSubscription()
    private var reportedStatus: ScrollStatus?
    private var relaunchTask: Task<Void, Never>?
    private var invalidated = false
    private var suspended = true
    private var attempts = 0
    private var launchAttempted = false
    /// Set from a successful launch until this instance terminates, possibly across a suspension.
    private var replacementLaunched = false
    private var relaunchGeneration = 0
    private let maxAttempts: Int
    private let retryDelay: Duration

    init(service: ScrollService, diagnostics: DiagnosticsStore, watcher: any ExecutableWatching,
         session: SystemSessionMonitor = .shared,
         maxAttempts: Int = 30, retryDelay: Duration = .seconds(1),
         launch: @escaping @MainActor (URL) async -> Bool = { url in
             let configuration = NSWorkspace.OpenConfiguration()
             configuration.createsNewApplicationInstance = true
             configuration.activates = false
             do {
                 _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                 return true
             } catch { return false }
         }, terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }) {
        self.service = service
        self.diagnostics = diagnostics
        self.watcher = watcher
        self.session = session
        self.maxAttempts = maxAttempts
        self.retryDelay = retryDelay
        self.launch = launch
        self.terminate = terminate
    }

    /// Observes session state, refreshes permissions on activation, and tracks driver status.
    func start() {
        guard !running else { return }
        running = true
        watcher.onInvalidation = { [weak self] in self?.executableWasInvalidated() }
        watcher.start()
        session.subscribe(in: observers) { [weak self] state in
            guard let self else { return }
            self.suspended = state.suspended
            // A wake can occur while the session remains locked.
            _ = self.watcher.check()
            self.service.setSuspended(state.suspended)
            if state.suspended {
                self.relaunchGeneration += 1
                self.relaunchTask?.cancel(); self.relaunchTask = nil
            }
            else if self.invalidated {
                self.terminateIfReplaced()
                self.beginRelaunch()
            }
        }
        let appCenter = NotificationCenter.default
        let token = appCenter.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.service.refresh() }
        }
        observers.append((appCenter, token))
        observation.start(read: { [service] in service.status }, apply: { [weak self] status in
            self?.updateState(status)
        })
    }

    /// Replaces the permission check when status changes. Checks more often while permissions
    /// are missing and stops polling while reversal is off or suspended.
    private func updateState(_ status: ScrollStatus) {
        guard status != reportedStatus else { return }
        recordState(status)
        watcher.setRelevant(service.enabled && status != .suspended && status != .executableReplaced)
        loop?.cancel(); loop = nil
        guard status != .off, status != .suspended, status != .executableReplaced else { return }
        // TCC has no public permission-change notification. Keep a slow safety check,
        // with a shorter retry while the user is granting permission in Settings.
        let delay = status == .permissionRequired || status == .inputMonitoringRequired ? 2 : 30
        loop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(200)) }
                catch { return }
                guard let self else { return }
                self.service.refresh()
            }
        }
    }

    /// Stops observation and polling before shutting down the service.
    func stop() {
        running = false
        relaunchGeneration += 1
        relaunchTask?.cancel(); relaunchTask = nil
        watcher.stop()
        observation.stop()
        loop?.cancel()
        loop = nil
        observers.removeAll()
        service.shutdown()
    }

    private func executableWasInvalidated() {
        guard running, !invalidated else { return }
        invalidated = true
        service.invalidateExecutable()
        diagnostics.record(.scroll, kind: "executableReplaced")
        if !suspended { beginRelaunch() }
    }

    private func beginRelaunch() {
        guard running, invalidated, !suspended, !launchAttempted, relaunchTask == nil, attempts < maxAttempts else { return }
        relaunchGeneration += 1
        let generation = relaunchGeneration
        relaunchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.relaunchGeneration == generation { self.relaunchTask = nil } }
            while self.running, !self.suspended, !Task.isCancelled, self.attempts < self.maxAttempts {
                self.attempts += 1
                let valid = await self.watcher.validateReplacement()
                guard self.running, !self.suspended, !Task.isCancelled else { return }
                if valid {
                    self.launchAttempted = true
                    let launched = await self.launch(self.watcher.bundleURL)
                    // A suspension cancels this task but cannot undo the launch, so its result counts.
                    guard self.running else { return }
                    if launched {
                        self.replacementLaunched = true
                        self.terminateIfReplaced()
                    } else { self.diagnostics.record(.scroll, kind: "relaunchFailed") }
                    return
                }
                guard self.attempts < self.maxAttempts else { break }
                do { try await Task.sleep(for: self.retryDelay) } catch { return }
            }
            if self.running && !Task.isCancelled { self.diagnostics.record(.scroll, kind: "replacementValidationFailed") }
        }
    }

    /// Hands over to the launched replacement once, as soon as the session is active.
    private func terminateIfReplaced() {
        guard running, !suspended, replacementLaunched else { return }
        replacementLaunched = false
        terminate()
    }

    /// Records the transition and adds a diagnostic for driver failure or interruption.
    private func recordState(_ status: ScrollStatus) {
        reportedStatus = status
        switch status {
        case .failed:
            diagnostics.record(.scroll, kind: "driverFailed")
            MacManagerLog.scroll.error("Scroll driver failed")
        case .interrupted:
            diagnostics.record(.scroll, kind: "interrupted")
            MacManagerLog.scroll.error("Scroll driver interrupted")
        default:
            MacManagerLog.scroll.info("Scroll state changed: \(status.rawValue, privacy: .public)")
        }
    }
}
