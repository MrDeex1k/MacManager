import AppKit
import MacManagerCore
import Testing

@MainActor private final class ExecutableTestDriver: ScrollDriving {
    var permission: ScrollPermission = .granted
    var state: ScrollDriverState = .stopped
    var starts = 0
    func start() { starts += 1; state = .active }
    func stop() { state = .stopped }
    func requestPermission() {}
    func openPermissionSettings() {}
    func setAxes(_ axes: ScrollAxes) {}
}

@MainActor private func executableTestSession(workspace: NotificationCenter = NotificationCenter()) -> SystemSessionMonitor {
    let session = SystemSessionMonitor(initialState: .init(), workspaceCenter: workspace,
                                       distributedCenter: NotificationCenter(), center: NotificationCenter())
    session.start()
    return session
}

@Suite(.serialized) struct ScrollExecutableTests {
    @MainActor @Test func stoppedWorkerRejectsQueuedRecovery() {
        let worker = ScrollTapWorker(onStateChange: {}, requestRecovery: { _, _ in })
        worker.stop()
        worker.finishRecovery(gesture: true)
        worker.finishRecovery(gesture: false)
        #expect(worker.state == .stopped)
    }

    @MainActor @Test func fileWatcherDistinguishesMoveAndReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("executable")
        let moved = directory.appendingPathComponent("moved")
        try Data("original".utf8).write(to: path)
        let watcher = ExecutableWatcher(fixtureExecutableURL: path)
        var invalidations = 0
        watcher.onInvalidation = { invalidations += 1 }
        watcher.start()
        #expect(!watcher.check())
        try FileManager.default.moveItem(at: path, to: moved)
        #expect(!watcher.check())
        try Data("replacement".utf8).write(to: path)
        #expect(watcher.check() && watcher.check() && invalidations == 1)
        #expect(!(await watcher.validateReplacement()))
        watcher.stop()
    }

    @MainActor @Test func fileWatcherDetectsRemoval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("executable")
        try Data("original".utf8).write(to: path)
        let watcher = ExecutableWatcher(fixtureExecutableURL: path)
        var invalidations = 0
        watcher.onInvalidation = { invalidations += 1 }
        watcher.start()
        try FileManager.default.removeItem(at: path)
        #expect(watcher.check() && invalidations == 1)
        watcher.stop()
    }

    @MainActor @Test func failedValidationIsBoundedAndNeverLaunches() async {
        let session = executableTestSession()
        let driver = ExecutableTestDriver(), watcher = FixtureExecutableWatcher()
        let service = ScrollService(enabled: true, driver: driver)
        var launches = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, maxAttempts: 3, retryDelay: .zero,
            launch: { _ in launches += 1; return true }, terminate: {})
        controller.start()
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            watcher.validation = {
                if watcher.validations == 3 { finished.resume() }
                return false
            }
            watcher.invalidate()
        }
        await Task.yield()
        #expect(watcher.validations == 3 && launches == 0)
        #expect(service.enabled && service.status == .executableReplaced && driver.state == .stopped)
        service.retry(); service.refresh(); watcher.invalidate()
        #expect(driver.starts == 1 && watcher.validations == 3)
        controller.stop(); session.stop()
    }

    @MainActor @Test func validatedReplacementLaunchesOnce() async {
        let session = executableTestSession()
        let watcher = FixtureExecutableWatcher(), service = ScrollService(enabled: true, driver: ExecutableTestDriver())
        var launches = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, maxAttempts: 3, retryDelay: .zero,
            launch: { _ in launches += 1; return true }, terminate: {})
        controller.start()
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            watcher.validation = { finished.resume(); return true }
            watcher.invalidate()
        }
        await Task.yield()
        #expect(watcher.validations == 1 && launches == 1)
        controller.stop(); session.stop()
    }

    @MainActor @Test func failedLaunchIsNotRetried() async {
        let session = executableTestSession()
        let watcher = FixtureExecutableWatcher(), service = ScrollService(enabled: true, driver: ExecutableTestDriver())
        watcher.validationResult = true
        var launches = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, retryDelay: .zero,
            launch: { _ in launches += 1; return false }, terminate: {})
        controller.start()
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            watcher.validation = { finished.resume(); return true }
            watcher.invalidate()
        }
        await Task.yield()
        watcher.invalidate(); service.retry(); service.refresh()
        #expect(launches == 1 && watcher.validations == 1 && service.status == .executableReplaced)
        controller.stop(); session.stop()
    }

    /// The launch result arrives while suspended or after the wake that follows.
    @MainActor @Test(arguments: [(true, true), (true, false), (false, true)])
    func launchResultSurvivesSuspension(launched: Bool, wakesBeforeResult: Bool) async {
        let workspace = NotificationCenter()
        let session = executableTestSession(workspace: workspace)
        let watcher = FixtureExecutableWatcher(), service = ScrollService(enabled: true, driver: ExecutableTestDriver())
        watcher.validationResult = true
        var pending: CheckedContinuation<Bool, Never>?
        var started: CheckedContinuation<Void, Never>?
        var launches = 0, terminations = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, launch: { _ in
                launches += 1
                return await withCheckedContinuation { pending = $0; started?.resume() }
            }, terminate: { terminations += 1 })
        controller.start()
        await withCheckedContinuation { started = $0; watcher.invalidate() }
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        if wakesBeforeResult { workspace.post(name: NSWorkspace.didWakeNotification, object: nil) }
        pending?.resume(returning: launched)
        for _ in 0..<10 { await Task.yield() }
        #expect(terminations == (launched && wakesBeforeResult ? 1 : 0))
        for _ in 0..<2 {
            workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
            for _ in 0..<10 { await Task.yield() }
        }
        #expect(launches == 1 && terminations == (launched ? 1 : 0))
        controller.stop(); session.stop()
    }

    @MainActor @Test func stopRejectsLateLaunchResult() async {
        let session = executableTestSession()
        let watcher = FixtureExecutableWatcher(), service = ScrollService(enabled: true, driver: ExecutableTestDriver())
        watcher.validationResult = true
        var pending: CheckedContinuation<Bool, Never>?
        var started: CheckedContinuation<Void, Never>?
        var terminations = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, launch: { _ in
                await withCheckedContinuation { pending = $0; started?.resume() }
            }, terminate: { terminations += 1 })
        controller.start()
        await withCheckedContinuation { started = $0; watcher.invalidate() }
        controller.stop()
        pending?.resume(returning: true)
        for _ in 0..<10 { await Task.yield() }
        #expect(terminations == 0)
        session.stop()
    }

    @MainActor @Test func stopRejectsLateValidationResult() async {
        let session = executableTestSession()
        let watcher = FixtureExecutableWatcher(), service = ScrollService(enabled: true, driver: ExecutableTestDriver())
        var pending: CheckedContinuation<Bool, Never>?
        var launches = 0
        let controller = ScrollController(service: service, diagnostics: DiagnosticsStore(), watcher: watcher,
            session: session, launch: { _ in launches += 1; return true }, terminate: {})
        controller.start()
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            watcher.validation = {
                await withCheckedContinuation { continuation in
                    pending = continuation
                    started.resume()
                }
            }
            watcher.invalidate()
        }
        controller.stop()
        pending?.resume(returning: true)
        await Task.yield()
        #expect(launches == 0 && !watcher.running)
        session.stop()
    }
}
