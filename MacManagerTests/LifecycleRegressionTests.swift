import AppKit
import CryptoKit
import MacManagerCore
import QuickLookUI
import Testing

/// Checks that a titled window qualifies only after it receives the main scene identifier.
@MainActor @Test func onlyTheMainSceneWindowMatchesMainWindowIdentity() {
    let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    #expect(!MainWindow.matches(window))
    window.identifier = NSUserInterfaceItemIdentifier(MainWindow.id)
    #expect(MainWindow.matches(window))
}

@MainActor private final class UnclippedRow: NSView {
    override var visibleRect: NSRect { bounds.insetBy(dx: -200, dy: -200) }
}

/// Reproduces a reported visible rectangle that covers a neighboring row.
@MainActor @Test func launcherContextMenuCannotSelectANeighborOutsideRowBounds() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 200),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let monitor = LauncherRowMenuMonitor()
    defer { monitor.stop(); window.close() }
    let root = try #require(window.contentView)
    let upper = UnclippedRow(frame: NSRect(x: 0, y: 100, width: 100, height: 50))
    let lower = UnclippedRow(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
    root.addSubview(upper); root.addSubview(lower)
    var selections: [String] = []
    let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 25, y: 25),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1))
    monitor.add(upper) { _ in selections.append("upper"); return true }
    #expect(!monitor.handle(event))
    #expect(selections.isEmpty)
    monitor.add(lower) { _ in selections.append("lower"); return true }
    #expect(monitor.handle(event))
    #expect(selections == ["lower"])
    lower.isHidden = true
    #expect(!monitor.handle(event))
    #expect(selections == ["lower"])
}

@MainActor private final class ActivationStub: ApplicationActivationPolicySetting {
    var isRunning = true
    var policy: NSApplication.ActivationPolicy = .regular
    var rejectsChanges = false
    func activationPolicy() -> NSApplication.ActivationPolicy { policy }
    func setActivationPolicy(_ value: NSApplication.ActivationPolicy) -> Bool {
        guard !rejectsChanges else { return false }
        policy = value; return true
    }
    func activate() {}
}

@MainActor private final class LoginStub: LoginItemServiceProviding {
    var status: LoginItemServiceStatus = .enabled
    var rejectsChanges = true
    var unregisterCount = 0
    private enum Failure: Error { case rejected }
    func register() throws {
        if rejectsChanges { throw Failure.rejected }
        status = .enabled
    }
    func unregister() throws {
        unregisterCount += 1
        if rejectsChanges { throw Failure.rejected }
        status = .notRegistered
    }
    func openSystemSettings() {}
}

@MainActor private struct SessionFixture {
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    let monitor: SystemSessionMonitor
    init() {
        monitor = SystemSessionMonitor(initialState: .init(), workspaceCenter: workspace,
            distributedCenter: distributed, center: NotificationCenter())
        monitor.start()
    }
}

@MainActor private final class LauncherExecutorStub: LauncherActionExecuting {
    var entries: [LauncherEntry] = []
    func execute(_ entry: LauncherEntry, options: LauncherPreferences, clipboard: ClipboardService?) async -> LauncherActionExecutor.Outcome {
        entries.append(entry)
        return .copied
    }
}

/// Changes the lifecycle before queued actions can enter the executor on the main actor.
@MainActor @Test func launcherCancelsQueuedActionsAndRejectsSuspendedShortcuts() async throws {
    let suite = "LauncherLifecycle-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let session = SessionFixture(), executor = LauncherExecutorStub()
    let controller = LauncherController(preferences: PreferencesStore(defaults: defaults), testing: true,
        actionExecutor: executor, sessionMonitor: session.monitor)
    defer { controller.stop(); session.monitor.stop() }
    let entry = LauncherEntry(id: "fixture", title: "Fixture", action: .copy("123"))
    controller.start()
    let closedAction = controller.execute(entry)
    controller.hide(restoreFocus: false)
    #expect(!controller.executing)
    await closedAction?.value
    #expect(executor.entries.isEmpty)
    let stoppedAction = controller.execute(entry)
    controller.stop()
    controller.start()
    await stoppedAction?.value
    #expect(executor.entries.isEmpty)
    let lockedAction = controller.execute(entry)
    session.distributed.post(name: .init("com.apple.screenIsLocked"), object: nil)
    session.distributed.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
    await lockedAction?.value
    #expect(executor.entries.isEmpty)
    session.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    let suspendedAction = controller.execute(entry)
    #expect(suspendedAction == nil)
    await suspendedAction?.value
    #expect(executor.entries.isEmpty)
    session.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    await controller.execute(entry)?.value
    #expect(executor.entries == [entry])
    #expect(!controller.executing)
}

@MainActor private final class GatedLauncherExecutor: LauncherActionExecuting {
    let outcome: LauncherActionExecutor.Outcome
    private var pending: CheckedContinuation<LauncherActionExecutor.Outcome, Never>?
    var hasStarted: Bool { pending != nil }

    init(outcome: LauncherActionExecutor.Outcome) { self.outcome = outcome }

    func execute(_ entry: LauncherEntry, options: LauncherPreferences,
                 clipboard: ClipboardService?) async -> LauncherActionExecutor.Outcome {
        await withCheckedContinuation { pending = $0 }
    }

    /// Delivers the outcome even when the caller has been cancelled.
    func finish() {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: outcome)
    }
}

/// Simulates an executor that returns after cancellation and after a new presentation has begun.
@MainActor @Test(.serialized, arguments: [LauncherActionExecutor.Outcome.failed, .copied])
func launcherIgnoresAnInFlightOutcomeAfterReopening(_ outcome: LauncherActionExecutor.Outcome) async throws {
    let suite = "LauncherLifecycle-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let session = SessionFixture(), executor = GatedLauncherExecutor(outcome: outcome)
    let controller = LauncherController(preferences: PreferencesStore(defaults: defaults), testing: true,
        actionExecutor: executor, sessionMonitor: session.monitor)
    defer { controller.stop(); executor.finish(); session.monitor.stop() }

    controller.start()
    controller.show()
    try #require(controller.visible)
    let entry = LauncherEntry(id: "fixture", title: "Fixture", action: .copy("123"))
    let action = try #require(controller.execute(entry))
    let deadline = ContinuousClock.now + .seconds(2)
    while !executor.hasStarted && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(executor.hasStarted)

    controller.hide(restoreFocus: false)
    #expect(!controller.visible)
    #expect(action.isCancelled)
    controller.show()
    try #require(controller.visible)
    #expect(!controller.actionFailed)

    executor.finish()
    await action.value
    #expect(controller.visible)
    #expect(!controller.actionFailed)
    #expect(!controller.executing)
}

@MainActor @Test func failedDockChangeIsNotReplayedWhenWindowReopens() {
    let application = ActivationStub()
    let controller = DockController(showsDockIcon: true, mainWindowVisible: true, application: application)
    controller.start()
    application.rejectsChanges = true
    #expect(!controller.setVisible(false))
    #expect(controller.state == .failed)
    application.rejectsChanges = false
    #expect(controller.setMainWindowVisible(false))
    #expect(application.policy == .accessory)
    #expect(controller.setMainWindowVisible(true))
    #expect(application.policy == .regular)
    controller.stop()
}

@MainActor @Test func failedUnregisterPreservesSystemStateAndCanBeRetried() throws {
    let suite = "LoginController-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = PreferencesStore(defaults: defaults), diagnostics = DiagnosticsStore(), service = LoginStub()
    let controller = LoginItemController(preferences: preferences, service: service, diagnostics: diagnostics)
    controller.start()
    #expect(!controller.setEnabled(false))
    #expect(controller.state == .enabled)
    #expect(controller.failedOperation == .unregister)
    #expect(!preferences.appIntegration.requestsLaunchAtLogin)
    #expect(diagnostics.lastErrors[.lifecycle]?.kind == "loginUnregisterFailed")
    service.rejectsChanges = false
    controller.retry()
    #expect(controller.state == .disabled && controller.failedOperation == nil)
    #expect(service.unregisterCount == 2)
    service.rejectsChanges = true
    #expect(!controller.setEnabled(true))
    #expect(controller.state == .disabled && controller.failedOperation == .register)
    controller.stop()
}

@MainActor @Test func activationRefreshClearsOnlyConfirmedLoginItemFailures() throws {
    let suite = "LoginController-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = PreferencesStore(defaults: defaults)
    preferences.markLaunchAtLoginDefaultAttempted()
    let service = LoginStub()
    service.status = .notRegistered
    let controller = LoginItemController(preferences: preferences, service: service)
    controller.start()
    defer { controller.stop() }

    func reportOnActivation(_ status: LoginItemServiceStatus) {
        service.status = status
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    for (status, expectedState) in [(LoginItemServiceStatus.enabled, LaunchAtLoginState.enabled),
                                   (.requiresApproval, .requiresApproval)] {
        reportOnActivation(.notRegistered)
        #expect(!controller.setEnabled(true))
        reportOnActivation(.notFound)
        #expect(controller.state == .unavailable && controller.failedOperation == .register)
        reportOnActivation(status)
        #expect(controller.state == expectedState && controller.failedOperation == nil)
    }

    #expect(!controller.setEnabled(false))
    reportOnActivation(.notFound)
    #expect(controller.state == .unavailable && controller.failedOperation == .unregister)
    reportOnActivation(.notRegistered)
    #expect(controller.state == .disabled && controller.failedOperation == nil)
}

private actor DelayedSampler: MetricsSampling {
    private var continuation: CheckedContinuation<MetricsSnapshot, Never>?
    private(set) var started = false
    private var released = false
    func reset() {}
    func sample() async -> MetricsSnapshot {
        if released { return MetricsSnapshot(uptime: 2, readings: [:]) }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            started = true
        }
    }
    func finish() {
        released = true
        continuation?.resume(returning: MetricsSnapshot(uptime: 1, readings: [
            .cpu: .init(kind: .cpu, value: 77, status: .available, source: "fixture")
        ]))
        continuation = nil
    }
}

@MainActor @Test func sameTurnSleepWakeInvalidatesPendingMetricsWithEnergyPolicy() async throws {
    let session = SessionFixture(), sampler = DelayedSampler(), energy = EnergyPolicy()
    energy.systemLowPower = true
    let service = MetricsService(sampler: sampler, interval: .one, now: { 2 })
    let controller = MetricsController(service: service, diagnostics: DiagnosticsStore(), energy: energy,
                                       sessionMonitor: session.monitor)
    controller.start()
    #expect(service.effectiveIntervalSeconds == 1)
    for _ in 0..<1_000 {
        if await sampler.started { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(await sampler.started)
    session.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(service.suspended)
    session.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(!service.suspended)
    await sampler.finish()
    try await Task.sleep(for: .milliseconds(30))
    #expect(service.snapshot[.cpu].value != 77)
    #expect(service.history.points(for: .cpu).isEmpty)
    controller.stop()
    energy.systemLowPower = false
    try await Task.sleep(for: .milliseconds(20))
    #expect(service.suspended)
    session.monitor.stop()
}

private struct MemoryKey: ClipboardKeyProviding {
    let value = SymmetricKey(size: .bits256)
    func key(createIfMissing: Bool) throws -> SymmetricKey { value }
}

@MainActor private final class PasteboardStub: ClipboardPasteboard {
    var changeCount = 0
    var access: ClipboardAccess { .allowed }
    var captures = 0
    func requestAccess() {}
    func capture(exclusions: Set<String>) -> ClipboardCapture { captures += 1; return .skipped }
    func restore(_ content: ClipboardRestoredContent) throws {}
}

@MainActor @Test func clipboardLockImmediatelyStopsCaptureAndUnlockSkipsLockedCopy() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClipboardController-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    try await exerciseClipboardSession(directory: directory)
}

@MainActor private func exerciseClipboardSession(directory: URL) async throws {
    let session = SessionFixture(), pasteboard = PasteboardStub()
    let repository = ClipboardRepository(directory: directory, keys: MemoryKey())
    let service = ClipboardService(preferences: .init(), pasteboard: pasteboard, repository: repository, storageExists: false)
    let controller = ClipboardController(service: service, repository: repository, sessionMonitor: session.monitor)
    controller.start()
    try await Task.sleep(for: .milliseconds(30))
    session.distributed.post(name: .init("com.apple.screenIsLocked"), object: nil)
    #expect(service.suspended)
    pasteboard.changeCount += 1
    service.poll()
    #expect(pasteboard.captures == 0)
    // Unlock before the MainActor has had a chance to run any queued task.
    session.distributed.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
    #expect(service.suspended)
    for _ in 0..<1_000 {
        if !service.suspended { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(!service.suspended)
    service.poll()
    #expect(pasteboard.captures == 0)
    pasteboard.changeCount += 1
    service.poll()
    #expect(pasteboard.captures == 1)
    session.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    session.distributed.post(name: .init("com.apple.screenIsLocked"), object: nil)
    session.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(20))
    #expect(service.suspended) // Waking cannot clear a separate lock reason.
    controller.stop()
    session.monitor.stop()
    await service.setSuspended(true)
}

@MainActor private final class LifecycleStub: ApplicationLifecycleParticipant {
    var starts = 0, stops = 0
    func start() { starts += 1 }
    func stop() { stops += 1 }
}

/// Exercises a display accessibility notification while the visible clipboard search is active.
@MainActor @Test func islandKeepsClipboardQueryWhenDisplayAccessibilityChanges() throws {
    let suite = "IslandDisplay-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = PreferencesStore(defaults: defaults)
    preferences.island.showsInFullScreen = true
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    let repository = ClipboardRepository(directory: directory, keys: MemoryKey())
    let clipboard = ClipboardService(preferences: .init(), pasteboard: PasteboardStub(),
                                     repository: repository, storageExists: false)
    let island = IslandCoordinator(preferences: preferences)
    island.connectClipboard(clipboard)
    island.start()
    defer { island.stop() }
    island.showFromKeyboard()
    try #require(island.visible)
    island.query = "fixture query"
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(island.visible)
    #expect(island.query == "fixture query")
    #expect(island.clipboardModel?.active == true)
}

private actor MusicStub: MusicPlayerAdapter {
    func read() -> MusicSnapshot { .init() }
    func perform(_ command: MusicCommand) -> MusicAvailability { .idle }
    func requestAccess() -> MusicAvailability { .idle }
    func releaseArtwork() {}
}

@MainActor private final class ScrollStub: ScrollDriving {
    var permission: ScrollPermission { .granted }
    var state: ScrollDriverState { .stopped }
    func start() {}
    func stop() {}
    func requestPermission() {}
    func openPermissionSettings() {}
    func setAxes(_ axes: ScrollAxes) {}
}

/// Checks explicit startup, continuous metrics, and on-demand temperatures.
@MainActor @Test func injectedAppStateKeepsSamplingIndependentOfMenuBarDisplay() async throws {
    func energyReaches(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            if condition() { return true }
            await Task.yield()
        } while ContinuousClock.now < deadline
        return condition()
    }

    let suite = "AppState-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = PreferencesStore(defaults: defaults), diagnostics = DiagnosticsStore(), energy = EnergyPolicy()
    let session = SessionFixture(), lifecycleProbe = LifecycleStub()
    defer { session.monitor.stop() }
    let repository = ClipboardRepository(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite), keys: MemoryKey())
    let clipboard = ClipboardService(preferences: .init(), pasteboard: PasteboardStub(), repository: repository, storageExists: false)
    let updates = UpdateService(preferences: preferences, installedVersion: "0.8.11", diagnostics: diagnostics)
    let dependencies = AppDependencies(preferences: preferences, island: IslandCoordinator(preferences: preferences),
        music: MusicService(adapter: MusicStub()), podcasts: MusicService(adapter: MusicStub()),
        launcher: LauncherController(preferences: preferences, testing: true),
        clipboardController: ClipboardController(service: clipboard, repository: repository, sessionMonitor: session.monitor),
        scroll: ScrollService(enabled: false, driver: ScrollStub()), network: NetworkService(enabled: false),
        metrics: MetricsService(sampler: DelayedSampler()),
        dock: DockController(showsDockIcon: true, mainWindowVisible: true, application: ActivationStub()),
        loginItem: LoginItemController(preferences: preferences, service: LoginStub()),
        updates: updates, updateController: UpdateController(service: updates),
        lifecycle: ApplicationLifecycleCoordinator(participants: [lifecycleProbe]))
    let state = AppState(dependencies: dependencies, energy: energy, diagnostics: diagnostics,
                         artworkAccess: PodcastArtworkAccess(), launchContext: .manual)
    #expect(lifecycleProbe.starts == 0)
    state.start(observeSystemEvents: false); state.start(observeSystemEvents: false)
    #expect(lifecycleProbe.starts == 1)
    let background = MetricSamplingRequest(cpuTemperature: false, gpuTemperature: false, fans: true)
    #expect(energy.request == background)
    state.section = .sensors
    #expect(await energyReaches { energy.request == .full })
    state.mainWindowContentVisible = false
    #expect(await energyReaches { energy.request == background && !energy.pausesMetrics })
    state.section = nil
    state.setMainWindowVisible(false)
    preferences.appIntegration.menuBar.showsRAM = true
    preferences.appIntegration.menuBar.showsPower = true
    state.menuBarPanelVisible = true
    preferences.showsLocalIPInMenuBar = true
    #expect(await energyReaches { energy.request == background && energy.networkVisible })
    state.menuBarPanelVisible = false
    preferences.appIntegration.menuBar.showsCPUTemperature = true
    var withCPUTemperature = background
    withCPUTemperature.cpuTemperature = true
    #expect(await energyReaches { energy.request == withCPUTemperature && !energy.networkVisible })
    state.stop(); state.stop()
    #expect(lifecycleProbe.stops == 1)
    preferences.appIntegration.menuBar.showsCPUTemperature = false
    try await Task.sleep(for: .milliseconds(20))
    #expect(energy.request == withCPUTemperature)
}

@MainActor @Test func islandSpaceReachesTheFocusedEditorBeforePlayback() throws {
    let panel = IslandPanel()
    defer { panel.close() }
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
    panel.contentView = editor
    var playbackCount = 0
    panel.onSpace = { playbackCount += 1; return true }
    let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: " ",
        charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))

    #expect(panel.makeFirstResponder(editor))
    panel.sendEvent(space)
    #expect(editor.string == " " && playbackCount == 0)

    #expect(panel.makeFirstResponder(nil))
    panel.sendEvent(space)
    #expect(playbackCount == 1)
}

@MainActor @Test func launcherSearchFieldCellKeepsEditorVerticallyCentered() throws {
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 32))
    let cell = VerticallyCenteredTextFieldCell(textCell: "Search query")
    cell.font = .systemFont(ofSize: 23)
    cell.isEditable = true
    cell.isSelectable = true
    cell.isScrollable = true
    cell.usesSingleLineMode = true
    field.cell = cell
    field.isBezeled = false
    field.drawsBackground = false

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView?.addSubview(field)

    let bounds = field.bounds
    let staticTitleRect = cell.titleRect(forBounds: bounds)
    let staticDrawingRect = cell.drawingRect(forBounds: bounds)
    #expect(abs(staticTitleRect.midY - bounds.midY) <= 1.5)
    #expect(abs(staticDrawingRect.midY - bounds.midY) <= 1.5)
    #expect(staticTitleRect.height <= bounds.height)

    #expect(window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor())
    let editorRect = field.convert(editor.frame, from: editor.superview)
    #expect(abs(editorRect.midY - staticTitleRect.midY) <= 1.5)
    #expect(editorRect.height <= bounds.height)
    #expect(window.makeFirstResponder(nil))
}

@MainActor @Test func launcherTargetApplicationGuardRejectsSelfAndInactiveFrontmost() {
    let selfPID = ProcessInfo.processInfo.processIdentifier
    let selfApp = NSRunningApplication.current
    #expect(LauncherController.capturableTarget(nil, selfPID: selfPID) == nil)
    #expect(LauncherController.capturableTarget(selfApp, selfPID: selfPID) == nil)
    #expect(!LauncherController.shouldActivateTarget(nil, selfPID: selfPID, frontmostPID: selfPID))
    #expect(!LauncherController.shouldActivateTarget(selfApp, selfPID: selfPID, frontmostPID: selfPID))
}

/// Drives the real Quick Look panel through the launcher's responder chain.
@MainActor @Test func launcherQuickLookKeepsLauncherOpenAndReturnsFocus() async throws {
    let suite = "LauncherQuickLook-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("note.txt")
    try Data("preview".utf8).write(to: file)
    let preferences = PreferencesStore(defaults: defaults)
    preferences.launcher.filesEnabled = true
    preferences.launcher.folders = [root]
    let session = SessionFixture()
    let controller = LauncherController(preferences: preferences, testing: true, sessionMonitor: session.monitor)
    defer { controller.stop(); session.monitor.stop() }
    controller.start()
    controller.show()
    let launcher = try #require(NSApp.windows.compactMap { $0 as? LauncherPanel }.first { $0.isVisible })
    #expect(await waitForLauncher { launcher.isKeyWindow })

    // Same order as the row menu: the action runs before the menu call returns.
    let menu = controller.beginRowMenu()
    controller.previewEntry(LauncherEntry(id: "file:note", title: "note.txt", action: .file(file)))
    controller.endRowMenu(menu)
    #expect(controller.visible)
    #expect(controller.quickLook.isOpen)
    let preview = try #require(QLPreviewPanel.shared())
    #expect(preview.dataSource === controller.quickLook)
    #expect(await waitForLauncher { preview.isKeyWindow })
    try await Task.sleep(for: .milliseconds(100))
    #expect(controller.visible && controller.quickLook.isOpen)

    controller.quickLook.close(restoreFocus: true)
    #expect(!controller.quickLook.isOpen)
    #expect(await waitForLauncher { launcher.isKeyWindow && !preview.isVisible })
    #expect(controller.visible)

    controller.previewEntry(LauncherEntry(id: "file:note", title: "note.txt", action: .file(file)))
    #expect(controller.quickLook.isOpen)
    controller.hide(restoreFocus: false)
    #expect(!controller.quickLook.isOpen && !controller.visible)
    #expect(await waitForLauncher { !preview.isVisible })
}

@MainActor private func waitForLauncher(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<150 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor private final class CopyingPasteboardStub: ClipboardPasteboard {
    var changeCount = 0
    var access: ClipboardAccess { .allowed }
    func requestAccess() {}
    func capture(exclusions: Set<String>) -> ClipboardCapture {
        .content(ClipboardRawContent(kind: .text, data: Data("private clip".utf8)))
    }
    func restore(_ content: ClipboardRestoredContent) throws {}
}

/// Plaintext written for a clipboard preview must not outlive the preview, its entry or the session.
@MainActor @Test func launcherQuickLookRemovesClipboardPlaintext() async throws {
    let suite = "LauncherClipboardPreview-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer { try? FileManager.default.removeItem(at: base) }
    var settings = ClipboardPreferences(); settings.enabled = true
    let pasteboard = CopyingPasteboardStub()
    let repository = ClipboardRepository(directory: base.appendingPathComponent("history"), keys: MemoryKey())
    let service = ClipboardService(preferences: settings, pasteboard: pasteboard, repository: repository, storageExists: false)
    await service.start()
    defer { service.stop() }
    pasteboard.changeCount += 1
    service.poll()
    #expect(await waitForLauncher { service.entries.count == 1 })
    let id = try #require(service.entries.first?.id)

    let store = LauncherQuickLookTempStore(directory: base.appendingPathComponent("preview"))
    let quickLook = LauncherQuickLookController(tempStore: store)
    let launcher = LauncherPanel()
    launcher.quickLookController = quickLook
    launcher.setFrame(NSRect(x: 100, y: 100, width: 200, height: 80), display: false)
    launcher.makeKeyAndOrderFront(nil)
    defer { quickLook.shutdown(); launcher.orderOut(nil) }
    #expect(await waitForLauncher { launcher.isKeyWindow })
    let entry = LauncherEntry(id: "clipboard:fixture", title: "Clip", action: .clipboard(id))
    func open() async throws -> URL {
        quickLook.show(entry: entry, options: .init(), clipboard: service)
        #expect(await waitForLauncher { quickLook.isOpen })
        let url = try #require(store.currentURL)
        #expect(try Data(contentsOf: url) == Data("private clip".utf8))
        return url
    }

    let closed = try await open()
    quickLook.close()
    #expect(!FileManager.default.fileExists(atPath: closed.path))
    #expect(await waitForLauncher { !QLPreviewPanel.shared().isVisible })
    launcher.makeKey()

    let deleted = try await open()
    quickLook.closeIfClipboardEntryIsGone(in: service)
    #expect(quickLook.isOpen)
    await service.delete(id)
    quickLook.closeIfClipboardEntryIsGone(in: service)
    #expect(!quickLook.isOpen)
    #expect(!FileManager.default.fileExists(atPath: deleted.path))

    quickLook.shutdown()
    #expect(!FileManager.default.fileExists(atPath: store.directoryURL.path))
}

/// Switching Quick Look from an open preview to another clipboard entry whose load fails
/// must close the previous preview, remove its temporary file, and return focus.
@MainActor @Test func launcherQuickLookClosesPreviousPreviewWhenNextClipboardLoadFails() async throws {
    let suite = "LauncherClipboardPreviewFail-\(UUID())"
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer { try? FileManager.default.removeItem(at: base) }
    var settings = ClipboardPreferences(); settings.enabled = true
    let pasteboard = CopyingPasteboardStub()
    let historyDir = base.appendingPathComponent("history")
    let repository = ClipboardRepository(directory: historyDir, keys: MemoryKey())
    let service = ClipboardService(preferences: settings, pasteboard: pasteboard, repository: repository, storageExists: false)
    await service.start()
    defer { service.stop() }
    pasteboard.changeCount += 1
    service.poll()
    #expect(await waitForLauncher { service.entries.count == 1 })
    let firstID = try #require(service.entries.first?.id)

    let store = LauncherQuickLookTempStore(directory: base.appendingPathComponent("preview"))
    let quickLook = LauncherQuickLookController(tempStore: store)
    var closeNotifications = 0
    quickLook.onClose = { closeNotifications += 1 }
    let launcher = LauncherPanel()
    launcher.quickLookController = quickLook
    launcher.setFrame(NSRect(x: 100, y: 100, width: 200, height: 80), display: false)
    launcher.makeKeyAndOrderFront(nil)
    defer { quickLook.shutdown(); launcher.orderOut(nil) }
    #expect(await waitForLauncher { launcher.isKeyWindow })

    let firstEntry = LauncherEntry(id: "clipboard:first", title: "First", action: .clipboard(firstID))
    quickLook.show(entry: firstEntry, options: .init(), clipboard: service)
    #expect(await waitForLauncher { quickLook.isOpen })
    let firstURL = try #require(store.currentURL)
    #expect(FileManager.default.fileExists(atPath: firstURL.path))

    // Remove the underlying encrypted payload so the next clipboard load fails while the entry stays listed.
    if let files = try? FileManager.default.contentsOfDirectory(at: historyDir, includingPropertiesForKeys: nil) {
        for url in files where url.pathExtension == "bin" || url.lastPathComponent.contains(firstID.uuidString) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    let payloadsDir = historyDir.appendingPathComponent("payloads", isDirectory: true)
    try? FileManager.default.removeItem(at: payloadsDir)

    quickLook.show(entry: firstEntry, options: .init(), clipboard: service)
    #expect(!quickLook.isOpen)
    #expect(!FileManager.default.fileExists(atPath: firstURL.path))
    #expect(await waitForLauncher { closeNotifications == 1 })
    #expect(!quickLook.isOpen)
    #expect(store.currentURL == nil)
}
