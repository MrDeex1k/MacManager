// Quick Look panel controller for Launcher file search and clipboard history.
// Inspired by Tinycast 8ecfcffecd / d24fbaf0a3.
import AppKit
import MacManagerCore
import QuickLookUI

@MainActor
final class LauncherQuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let tempStore: LauncherQuickLookTempStore
    private var previewURL: URL?
    private var previewTitle: String?
    private var previewTask: Task<Void, Never>?
    private var previewGeneration = 0
    private var previewClipboardID: UUID?
    private var keyObserver: (any NSObjectProtocol)?
    /// The preview closed on its own terms, so the launcher should take key again.
    var onClose: (() -> Void)?
    /// Key left both the preview and the launcher, for example after a click in another app.
    var onKeyLost: (() -> Void)?

    private(set) var isOpen = false

    init(tempStore: LauncherQuickLookTempStore = LauncherQuickLookTempStore()) {
        self.tempStore = tempStore
        super.init()
    }

    func toggle(
        entry: LauncherEntry,
        options: LauncherPreferences,
        clipboard: ClipboardService?
    ) {
        if isOpen, let current = previewURL, currentMatch(entry: entry, currentURL: current) {
            close(restoreFocus: true)
            return
        }
        show(entry: entry, options: options, clipboard: clipboard)
    }

    func show(
        entry: LauncherEntry,
        options: LauncherPreferences,
        clipboard: ClipboardService?
    ) {
        let damaged: (UUID) -> Bool = { id in
            clipboard?.entries.first(where: { $0.id == id })?.damaged ?? true
        }
        guard LauncherQuickLookPolicy.canPreview(
            entry,
            filesEnabled: options.filesEnabled,
            folders: options.folders,
            clipboardSuspended: clipboard?.suspended ?? true,
            clipboardEntryDamaged: damaged
        ) else {
            return
        }

        let hadOpenPreview = isOpen
        if case .clipboard = entry.action, hadOpenPreview {
            close(restoreFocus: false)
        }

        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        let token = previewGeneration

        switch entry.action {
        case .file(let url):
            tempStore.clearCurrent()
            let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
            present(url: resolvedURL, title: entry.title, clipboardID: nil)
        case .clipboard(let id):
            guard let clipboard else {
                if hadOpenPreview { onClose?() }
                return
            }
            let title = entry.title
            previewTask = Task { [weak self] in
                guard let self else { return }
                guard let content = await clipboard.content(id),
                      !Task.isCancelled,
                      self.previewGeneration == token,
                      !clipboard.suspended else {
                    if hadOpenPreview, self.previewGeneration == token, !Task.isCancelled {
                        self.onClose?()
                    }
                    return
                }
                let ext = content.kind == .image ? "png" : "txt"
                guard let tempURL = try? self.tempStore.writePreview(data: content.data, fileExtension: ext, id: id) else {
                    if hadOpenPreview, self.previewGeneration == token, !Task.isCancelled {
                        self.onClose?()
                    }
                    return
                }
                guard !Task.isCancelled, self.previewGeneration == token, !clipboard.suspended else {
                    self.tempStore.clearCurrent()
                    if hadOpenPreview, self.previewGeneration == token, !Task.isCancelled {
                        self.onClose?()
                    }
                    return
                }
                self.present(url: tempURL, title: title, clipboardID: id)
            }
        default:
            break
        }
    }

    func close(restoreFocus: Bool = false) {
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        let wasOpen = isOpen
        resetPreview()
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(),
           panel.isVisible,
           panel.dataSource === self {
            panel.orderOut(nil)
        }
        tempStore.clearCurrent()
        if wasOpen && restoreFocus {
            onClose?()
        }
    }

    /// Closes a clipboard preview whose entry was deleted, expired or became unreadable.
    func closeIfClipboardEntryIsGone(in clipboard: ClipboardService?) {
        guard let id = previewClipboardID else { return }
        guard let entry = clipboard?.entries.first(where: { $0.id == id }), !entry.damaged else {
            close(restoreFocus: true)
            return
        }
    }

    /// Ends any preview and removes the private directory with everything left in it.
    func shutdown() {
        close()
        tempStore.cleanupAll()
    }

    /// Key moves between the launcher and the preview, so wait until the new key window is known.
    func noteKeyLost() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isOpen else { return }
            if let key = NSApp.keyWindow {
                let isAppWindow = key.canBecomeMain && key.styleMask.contains(.titled)
                    && key.level == .normal && !(key is NSPanel)
                guard isAppWindow else { return }
            }
            self.onKeyLost?()
        }
    }

    var acceptsControl: Bool { previewURL != nil }

    func beginControl(for panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        removeKeyObserver()
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteKeyLost() }
        }
    }

    func endControl(for panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
        if panel.delegate === self { panel.delegate = nil }
        removeKeyObserver()
        // The preview was closed from its own window, so also drop a load still in flight.
        previewTask?.cancel()
        previewTask = nil
        previewGeneration += 1
        let wasOpen = isOpen
        resetPreview()
        tempStore.clearCurrent()
        if wasOpen {
            onClose?()
        }
    }

    private func currentMatch(entry: LauncherEntry, currentURL: URL) -> Bool {
        switch entry.action {
        case .file(let url):
            return url.standardizedFileURL.resolvingSymlinksInPath() == currentURL.standardizedFileURL.resolvingSymlinksInPath()
        case .clipboard(let id):
            return currentURL.deletingPathExtension().lastPathComponent == id.uuidString
        default:
            return false
        }
    }

    private func resetPreview() {
        isOpen = false
        previewURL = nil
        previewTitle = nil
        previewClipboardID = nil
    }

    private func removeKeyObserver() {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
    }

    private func present(url: URL, title: String, clipboardID: UUID?) {
        guard let panel = QLPreviewPanel.shared() else {
            tempStore.clearCurrent()
            return
        }
        previewURL = url
        previewTitle = title
        previewClipboardID = clipboardID
        isOpen = true
        // Like the launcher, the preview must take key without activating the app.
        panel.styleMask.insert(.nonactivatingPanel)
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        if panel.isVisible, panel.dataSource === self { panel.reloadData() }
        // The responder chain hands over control through LauncherPanel.beginPreviewPanelControl.
        panel.makeKeyAndOrderFront(nil)
        if panel.dataSource !== self { panel.updateController() }
        guard panel.dataSource === self else {
            // Nothing granted control: never leave an empty panel or clipboard file behind.
            resetPreview()
            panel.orderOut(nil)
            tempStore.clearCurrent()
            return
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let item: LauncherQuickLookItem? = MainActor.assumeIsolated {
            guard index == 0, let previewURL else { return nil }
            return LauncherQuickLookItem(url: previewURL, title: previewTitle)
        }
        return item
    }

    // MARK: - QLPreviewPanelDelegate

    /// The same ⌘Y that opened the preview closes it. Quick Look handles Space and Escape itself.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown, event.keyCode == 16,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return false }
        // Holding the shortcut must not close the preview it just opened.
        if !event.isARepeat { MainActor.assumeIsolated { close(restoreFocus: true) } }
        return true
    }
}

private final class LauncherQuickLookItem: NSObject, QLPreviewItem, Sendable {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String?) {
        previewItemURL = url
        previewItemTitle = title
        super.init()
    }
}
