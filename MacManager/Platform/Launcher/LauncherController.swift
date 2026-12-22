// Focus recovery inspired by Tinycast 62abccdfc6cc06df7fc027099a4defe551386a88.
// Modified 2026-10-12: owned AppKit menus, presentation guards and selection/IME protection.
import AppKit
import MacManagerCore
import Observation
import SwiftUI

@MainActor @Observable
final class LauncherController: ApplicationLifecycleParticipant {
    let model = LauncherSearchModel()
    var clipboard: ClipboardService?
    private(set) var clipboardMode = false
    var fileFilter = LauncherFileFilter.all
    var focusControlsRequest = 0
    var customizationEntry: LauncherEntry? {
        didSet {
            if oldValue != nil && customizationEntry == nil { restoreSearchFocus(after: presentationID) }
        }
    }
    @ObservationIgnored private var rowMenuOpen = false
    @ObservationIgnored private var searchSelection: (query: String, range: NSRange)?
    var focusPresentationID: UUID { presentationID }
    var options: LauncherPreferences { preferences.launcher }
    var showsResults: Bool { clipboardMode || !model.query.isEmpty }
    @ObservationIgnored private let clipboardSearch = ClipboardSearchModel()
    @ObservationIgnored private let calculator = LocalCalculatorWorker()
    @ObservationIgnored private let files = LauncherFileSearch()
    @ObservationIgnored private let applicationIcons = LauncherIconCache()
    @ObservationIgnored let quickLook = LauncherQuickLookController()
    var catalogRefreshSeconds: Double = 60 { didSet { model.catalogRefreshSeconds = catalogRefreshSeconds } }
    @ObservationIgnored private var shortcutCleanup: Task<Void, Never>?

    @ObservationIgnored private let itemHotKeys = LauncherItemShortcuts()
    private(set) var itemShortcutFailures: Set<String> = []
    private(set) var shortcutFailed = false
    private(set) var actionFailed = false
    private(set) var visible = false
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored var navigate: ((String) -> Void)?
    @ObservationIgnored private let preferences: PreferencesStore
    @ObservationIgnored private let actionExecutor: any LauncherActionExecuting
    @ObservationIgnored private let sessionMonitor: SystemSessionMonitor
    @ObservationIgnored private let hotKey = LauncherHotKey()
    @ObservationIgnored private var panel: LauncherPanel?
    @ObservationIgnored private var hosting: NSHostingView<AnyView>?
    @ObservationIgnored private var previousApplication: NSRunningApplication?
    @ObservationIgnored private let observers = NotificationTokens()
    @ObservationIgnored private let testing: Bool
    private var usesRealShortcut: Bool { !testing || UITestConfiguration.current.contains("--launcher-live-testing") }
    @ObservationIgnored private var running = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var displayID: UInt32?
    #if DEBUG
    @ObservationIgnored private var testDisplays: [LauncherPanelGeometry.Display]?
    #endif
    @ObservationIgnored private var presentationID = UUID()
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    private(set) var executing = false
    var strings: AppStrings { AppStrings(languageCode: preferences.language.resolvedCode()) }

    /// Accepts an executor and session monitor for isolated tests, with system-backed defaults.
    init(preferences: PreferencesStore, testing: Bool = false,
         actionExecutor: (any LauncherActionExecuting)? = nil,
         sessionMonitor: SystemSessionMonitor = .shared) {
        self.preferences = preferences; self.testing = testing
        self.actionExecutor = actionExecutor ?? LauncherActionExecutor(testing: testing)
        self.sessionMonitor = sessionMonitor
    }
    /// Registers shortcuts and session observers once. Session suspension hides the panel and
    /// cancels its work before a later wake or unlock can accept another action.
    func start() {
        guard !running else { return }; running = true
        // A crash can leave a decrypted clipboard preview behind.
        LauncherQuickLookTempStore.removeAbandonedDirectories()
        model.onCatalogLoaded = { [weak self] entries in self?.reconcileCatalogApplications(entries) }
        hotKey.onPress = { [weak self] in self?.toggle() }
        if usesRealShortcut { shortcutFailed = !hotKey.register(preferences.launcherShortcut) }
        model.additionalResults = { [weak self] query in
            guard let self, self.visible else { return [] }
            if self.clipboardMode {
                guard let clipboard = self.clipboard, !clipboard.suspended else { return [] }
                let entries = try await self.clipboardSearch.search(.init(query: query, service: clipboard), service: clipboard, limit: 40)
                try Task.checkCancellation()
                guard self.visible, self.clipboardMode, !clipboard.suspended else { return [] }
                return entries.map {
                        LauncherEntry(id: "clipboard:" + $0.id.uuidString,
                            title: $0.text.map { String($0.prefix(200)) } ?? self.strings("clipboard.image"),
                            subtitle: self.strings("clipboard.restore"), symbol: $0.record.kind == .text ? "doc.plaintext" : "photo",
                            action: .clipboard($0.id))
                    }
            }
            let context = LocalCalculator.Context(language: self.preferences.language.resolvedCode())
            var results = try await self.calculator.result(query, context: context).map { [$0] } ?? []
            try Task.checkCancellation()
            let options = self.preferences.launcher, filter = self.fileFilter
            if results.isEmpty && options.filesEnabled && query.count >= 2 {
                try await Task.sleep(for: .milliseconds(120))
                results += try await self.files.search(query, roots: options.folders, filter: filter)
            }
            return results
        }
        registerItemShortcuts()
        reconcileApplicationShortcuts()
        sessionMonitor.subscribe(in: observers) { [weak self] state in
            guard let self else { return }
            self.suspended = state.suspended
            guard state.suspended else { return }
            self.hide(restoreFocus: false); self.model.cancel()
            self.shortcutCleanup?.cancel(); self.shortcutCleanup = nil
        }
        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
        observers.append((.default, screenToken))
    }
    func stop() {
        running = false; hide(restoreFocus: false); quickLook.shutdown(); hotKey.stop()
        presentationID = UUID(); executing = false
        model.cancel(); shortcutCleanup?.cancel(); shortcutCleanup = nil
        applicationIcons.clear()
        panel?.rowMenus.stop()
        panel?.contentView = nil; hosting = nil
        itemHotKeys.stop()
        observers.removeAll()
    }
    @discardableResult func updateShortcut(_ value: LauncherShortcut) -> Bool {
        guard value.isValid else { return false }
        if value.enabled && preferences.launcher.items.values.contains(where: {
            $0.shortcut?.enabled == true && $0.shortcut?.keyCode == value.keyCode && $0.shortcut?.modifiers == value.modifiers
        }) { shortcutFailed = true; return false }
        let success = !usesRealShortcut || hotKey.register(value)
        shortcutFailed = !success
        if success { preferences.launcherShortcut = value }
        return success
    }
    func toggle() { visible ? hide() : show() }
    /// Returns true only when `application` is a live process other than self and self is currently frontmost.
    static func shouldActivateTarget(
        _ application: NSRunningApplication?,
        selfPID: pid_t,
        frontmostPID: pid_t?
    ) -> Bool {
        guard let application,
              !application.isTerminated,
              application.processIdentifier != selfPID,
              frontmostPID == selfPID else { return false }
        return true
    }

    static func capturableTarget(
        _ application: NSRunningApplication?,
        selfPID: pid_t
    ) -> NSRunningApplication? {
        guard let application,
              !application.isTerminated,
              application.processIdentifier != selfPID else { return nil }
        return application
    }

    /// Brings the existing panel forward or starts a new presentation with a fresh action state.
    func show() {
        guard running, !suspended, let display = targetDisplay(preferredID: visible ? displayID : nil) else { return }
        if visible { panel?.makeKeyAndOrderFront(nil); return }
        reconcileApplicationShortcuts()
        applicationIcons.refreshIfNeeded(after: catalogRefreshSeconds)
        previousApplication = Self.capturableTarget(
            NSWorkspace.shared.frontmostApplication,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        actionTask?.cancel(); actionTask = nil
        actionFailed = false; executing = false; presentationID = UUID()
        model.preferences = preferences.launcher
        model.load(providers: [ApplicationProvider(), SystemSettingsProvider()],
                   language: preferences.language.resolvedCode(), commands: [])
        let panel = self.panel ?? LauncherPanel()
        self.panel = panel
        panel.quickLookController = quickLook
        quickLook.onClose = { [weak self] in
            guard let self, self.visible, let panel = self.panel else { return }
            // Quick Look fades out while still key, so take key back explicitly.
            panel.makeKey()
            self.restoreSearchFocus(after: self.presentationID)
        }
        quickLook.onKeyLost = { [weak self] in self?.hide(restoreFocus: false) }
        panel.onEscape = { [weak self] in
            guard let self else { return }
            if self.quickLook.isOpen { self.quickLook.close(restoreFocus: true); return }
            if self.model.query.isEmpty { self.hide() } else { self.model.search("") }
        }
        panel.navigationEnabled = { [weak self] in self?.customizationEntry == nil && self?.rowMenuOpen == false }
        panel.onTab = { [weak self] in self?.toggleMode() }
        panel.onFocusControls = { [weak self] in self?.focusControlsRequest += 1 }
        panel.onArrow = { [weak self] in self?.model.moveSelection($0) }
        panel.onSubmit = { [weak self] in self?.performSelected() }
        panel.onQuickLook = { [weak self] in self?.toggleQuickLookSelected() }
        panel.onResign = { [weak self] in
            guard let self else { return }
            guard self.customizationEntry == nil, !self.rowMenuOpen else { return }
            if self.quickLook.isOpen { self.quickLook.noteKeyLost() } else { self.hide(restoreFocus: false) }
        }
        let root = AnyView(LauncherView(controller: self)
            .environment(\.locale, preferences.locale).preferredColorScheme(.dark).tint(AppTheme.accent))
        let hosting = self.hosting ?? NSHostingView(rootView: root)
        hosting.rootView = root
        hosting.sizingOptions = []
        self.hosting = hosting
        if panel.contentView !== hosting { panel.contentView = hosting }
        displayID = display.id
        panel.setFrame(LauncherPanelGeometry.frame(in: display.visibleFrame, expanded: showsResults), display: false)
        visible = true
        panel.makeKeyAndOrderFront(nil)
        restoreSearchFocus(after: presentationID)
    }
    func beginRowMenu() -> UUID {
        rowMenuOpen = true
        searchSelection = panel?.searchSelection().map { (model.query, $0) }
        return presentationID
    }
    func endRowMenu(_ token: UUID) {
        guard token == presentationID else { return }
        rowMenuOpen = false
        // A file preview chosen from this menu already holds key.
        if customizationEntry == nil, !quickLook.isOpen, panel?.isKeyWindow != true {
            hide(restoreFocus: false)
            return
        }
        restoreSearchFocus(after: token)
    }
    func openCustomization(_ entry: LauncherEntry) {
        if !rowMenuOpen { searchSelection = panel?.searchSelection().map { (model.query, $0) } }
        customizationEntry = entry
    }
    func restoreSearchFocus(after token: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.visible, self.presentationID == token,
                  !self.rowMenuOpen, self.customizationEntry == nil,
                  let panel = self.panel, panel.isVisible, panel.isKeyWindow else { return }
            let selection = self.searchSelection
            panel.focusSearchField(selection: selection?.query == self.model.query ? selection?.range : nil)
            self.searchSelection = nil
        }
    }

    func toggleMode(clipboard: Bool? = nil) {
        quickLook.close()
        clipboardSearch.reset()
        clipboardMode = clipboard ?? !clipboardMode
        model.onlyAdditionalResults = clipboardMode
        model.search("")
        resize(rowCount: model.results.count)
    }
    func refreshResults() {
        model.preferences = preferences.launcher
        model.search(model.query)
    }
    func clipboardContentsChanged() {
        quickLook.closeIfClipboardEntryIsGone(in: clipboard)
        if clipboardMode { refreshResults() }
    }
    func setFileFilter(_ filter: LauncherFileFilter) {
        guard fileFilter != filter else { return }
        fileFilter = filter
        quickLook.close()
        model.clearResults()
        refreshResults()
    }
    func updateOptions(_ value: LauncherPreferences) {
        let fileScopeChanged = preferences.launcher.filesEnabled != value.filesEnabled
            || preferences.launcher.folders != value.folders
        preferences.launcher = value
        if fileScopeChanged {
            quickLook.close()
            model.clearResults()
        }
        refreshResults()
    }
    func canQuickLook(_ entry: LauncherEntry) -> Bool {
        LauncherQuickLookPolicy.canPreview(
            entry,
            filesEnabled: preferences.launcher.filesEnabled,
            folders: preferences.launcher.folders,
            clipboardSuspended: clipboard?.suspended ?? true,
            clipboardEntryDamaged: { [weak self] id in
                self?.clipboard?.entries.first(where: { $0.id == id })?.damaged ?? true
            }
        )
    }
    func toggleQuickLookSelected() {
        guard visible, showsResults, let entry = model.selected else { return }
        quickLook.toggle(entry: entry, options: preferences.launcher, clipboard: clipboard)
    }
    func previewEntry(_ entry: LauncherEntry) {
        guard visible else { return }
        quickLook.toggle(entry: entry, options: preferences.launcher, clipboard: clipboard)
    }
    func canCustomize(_ entry: LauncherEntry) -> Bool {
        switch entry.action { case .application, .section, .systemSettings: true; default: false }
    }
    @discardableResult func saveCustomization(_ value: LauncherCustomization) -> Bool {
        guard registerCustomization(value) else { return false }
        var bounded = value; bounded.alias = String(value.alias.prefix(100))
        preferences.launcher.items[value.entry.id] = bounded
        refreshResults()
        return true
    }

    private func registerCustomization(_ value: LauncherCustomization) -> Bool {
        guard canCustomize(value.entry) else { return false }
        let id = value.entry.id
        if let shortcut = value.shortcut, shortcut.enabled {
            let palette = preferences.launcherShortcut
            let duplicate = palette.enabled && palette.keyCode == shortcut.keyCode && palette.modifiers == shortcut.modifiers
                || preferences.launcher.items.contains { key, item in
                    key != id && item.shortcut?.enabled == true && item.shortcut?.keyCode == shortcut.keyCode && item.shortcut?.modifiers == shortcut.modifiers
                }
            guard !duplicate, shortcut.isValid else { itemShortcutFailures.insert(id); return false }
            guard itemHotKeys.register(id: id, shortcut: shortcut, enabled: usesRealShortcut, action: { [weak self] in
                guard let self, let current = self.preferences.launcher.items[id] else { return }
                self.execute(current.entry)
            }) else { itemShortcutFailures.insert(id); return false }
        } else { itemHotKeys.remove(id) }
        itemShortcutFailures.remove(id)
        return true
    }
    func removeCustomization(_ id: String) {
        itemHotKeys.remove(id)
        preferences.launcher.items.removeValue(forKey: id)
        itemShortcutFailures.remove(id)
        refreshResults()
    }
    private func registerItemShortcuts() {
        for value in preferences.launcher.items.values { _ = registerCustomization(value) }
    }

    func applicationIcon(at url: URL) -> NSImage { applicationIcons.image(at: url) }

    private func reconcileCatalogApplications(_ entries: [LauncherEntry]) {
        var updated = preferences.launcher
        for entry in entries {
            guard case .application = entry.action, var item = updated.items[entry.id], item.entry != entry else { continue }
            if case .application(let oldURL) = item.entry.action {
                applicationIcons.remove(oldURL)
            }
            item.entry = entry
            updated.items[entry.id] = item
        }
        if updated != preferences.launcher {
            preferences.launcher = updated
            model.preferences = updated
        }
    }

    private func reconcileApplicationShortcuts() {
        guard shortcutCleanup == nil else { return }
        let saved = preferences.launcher.items
        let candidates = saved.values.filter {
            if case .application = $0.entry.action { return $0.shortcut != nil }
            return false
        }
        guard !candidates.isEmpty else { return }
        shortcutCleanup = Task { [weak self] in
            let scan = Task.detached(priority: .utility) {
                candidates.filter { item in
                    if case .application(let url) = item.entry.action {
                        guard !Task.isCancelled else { return false }
                        let parts = url.pathComponents
                        if parts.count > 2, parts[1] == "Volumes",
                           !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) { return false }
                        return !FileManager.default.fileExists(atPath: url.path)
                    }
                    return false
                }
            }
            let missing = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard let self, self.running, !Task.isCancelled else { return }
            defer { self.shortcutCleanup = nil }
            var updated = self.preferences.launcher
            var replacements: [String: LauncherEntry] = [:]
            var removed = Set<String>()
            for item in missing where updated.items[item.entry.id] == item {
                // An app outside our scan scopes, or moved to another folder, is not deleted.
                let bundleID = item.entry.bundleID ?? String(item.entry.id.dropFirst("app:".count))
                let replacement = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                let installed = replacement.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                updated.reconcileApplication(id: item.entry.id, installedURL: installed)
                if installed == nil { removed.insert(item.entry.id) }
                else { replacements[item.entry.id] = updated.items[item.entry.id]?.entry }
                self.itemHotKeys.remove(item.entry.id)
                self.itemShortcutFailures.remove(item.entry.id)
                if let value = updated.items[item.entry.id], installed != nil { _ = self.registerCustomization(value) }
            }
            if updated != self.preferences.launcher {
                self.preferences.launcher = updated
                self.model.reconcileApplications(replacements: replacements, removed: removed)
                if self.visible { self.refreshResults() }
            }
        }
    }

    func resize(rowCount: Int) {
        reposition()
    }
    private var displays: [LauncherPanelGeometry.Display] {
        #if DEBUG
        if let testDisplays { return testDisplays }
        #endif
        return NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return .init(id: number.uint32Value, frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }
    private func targetDisplay(preferredID: UInt32?) -> LauncherPanelGeometry.Display? {
        LauncherPanelGeometry.display(in: displays, preferredID: preferredID, pointer: NSEvent.mouseLocation)
    }
    private func reposition() {
        guard running, visible, !suspended, let panel else { return }
        guard let display = targetDisplay(preferredID: displayID) else { hide(restoreFocus: false); return }
        displayID = display.id
        // Recompute both axes from current screen metadata, never from a stale panel frame.
        let frame = LauncherPanelGeometry.frame(in: display.visibleFrame, expanded: showsResults)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true, animate: false)
    }
    #if DEBUG
    func simulateDisplayChangeForTesting(_ scenario: String) {
        guard testing, UITestConfiguration.current.enabled else { return }
        testDisplays = nil
        let current = displays
        switch scenario {
        case "constrained":
            testDisplays = current.map {
                let available = CGRect(origin: $0.visibleFrame.origin,
                    size: CGSize(width: min(500, $0.visibleFrame.width), height: min(400, $0.visibleFrame.height)))
                return .init(id: $0.id, frame: $0.frame, visibleFrame: available)
            }
        case "removed": testDisplays = current.filter { $0.id != displayID }
        case "none": testDisplays = []
        default: break
        }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
    #endif
    /// Cancels action work even when a shortcut queued it with the panel hidden.
    /// If the panel was visible, clears its private view and optionally restores focus.
    func hide(restoreFocus: Bool = true) {
        quickLook.close()
        clipboardSearch.reset()
        // Item shortcuts can enqueue actions while the panel is already hidden.
        actionTask?.cancel(); actionTask = nil
        presentationID = UUID(); executing = false
        guard visible else { return }
        visible = false
        rowMenuOpen = false; searchSelection = nil
        panel?.orderOut(nil)
        // Reuse the host, but release the private mode's SwiftUI subtree immediately.
        if clipboardMode { hosting?.rootView = AnyView(Color.clear) }
        model.cancel(); model.onlyAdditionalResults = false; clipboardMode = false; customizationEntry = nil; actionFailed = false
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if restoreFocus, Self.shouldActivateTarget(previousApplication, selfPID: selfPID, frontmostPID: frontmostPID) {
            previousApplication?.activate()
        }
        previousApplication = nil
    }
    func performSelected() { if showsResults, let entry = model.selected { perform(entry) } }
    func perform(_ entry: LauncherEntry) {
        guard visible, !executing, model.canPerform(entry) else { return }
        execute(entry)
    }
    /// Starts one action for the current presentation and returns its task, or nil when blocked.
    /// Checks ownership before executing and again before applying the asynchronous outcome.
    @discardableResult func execute(_ entry: LauncherEntry) -> Task<Void, Never>? {
        guard running, !suspended, !executing else { return nil }
        executing = true
        let token = presentationID
        actionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if token == presentationID { executing = false; actionTask = nil }
            }
            guard running, !suspended,
                  token == self.presentationID, !Task.isCancelled else { return }
            let outcome = await actionExecutor.execute(entry, options: preferences.launcher, clipboard: clipboard)
            guard running, !suspended, token == presentationID, !Task.isCancelled else { return }
            executing = false; actionTask = nil
            switch outcome {
            case .copied: hide()
            case .opened: hide(restoreFocus: false)
            case .failed: actionFailed = true
            case .section(let section):
                if section == "clipboard" {
                    if !visible { show() }
                    toggleMode(clipboard: true)
                } else {
                    hide(restoreFocus: false); navigate?(section); openMainWindow?(); NSApp.activate()
                }
            }
        }
        return actionTask
    }
}
