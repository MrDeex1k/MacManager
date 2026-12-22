import AppKit
import MacManagerCore
import SwiftUI

struct LauncherView: View {
    let controller: LauncherController
    @FocusState private var modeFocused: Bool
    private var model: LauncherSearchModel { controller.model }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Button { controller.toggleMode() } label: {
                    Image(systemName: controller.clipboardMode ? "clipboard" : "magnifyingglass").font(.title2)
                }.buttonStyle(.plain).foregroundStyle(AppTheme.accent)
                    .accessibilityLabel(controller.strings("launcher.switchMode"))
                    .accessibilityIdentifier("launcher.switchMode")
                    .focusable().focused($modeFocused)
                    .onKeyPress(.return) { controller.toggleMode(); return .handled }
                    .onKeyPress(.space) { controller.toggleMode(); return .handled }
                NativeSearchField(text: model.query, placeholder: controller.strings(controller.clipboardMode ? "clipboard.search" : "launcher.placeholder"),
                                  identifier: "launcher.search", style: .launcher, onChange: model.search)
                    .frame(height: 32)
                if model.isLoading || model.isSearching {
                    ProgressView().controlSize(.small).accessibilityIdentifier("launcher.progress")
                }
                Text("esc").font(.caption).foregroundStyle(.primary)
            }
            .padding(.horizontal, 24).frame(height: 90)
            if controller.showsResults {
                Divider().padding(.horizontal, 18)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            if model.results.isEmpty {
                                Text(controller.strings((model.isLoading || model.isSearching) ? "launcher.loading" : "launcher.empty"))
                                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 53)
                            }
                            ForEach(model.results) { entry in
                                Button { controller.perform(entry) } label: {
                                    HStack(spacing: 14) {
                                        icon(entry).frame(width: 30, height: 30)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.title).font(.body.weight(.medium)).lineLimit(1)
                                            Text(entry.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if model.selectedID == entry.id {
                                            Image(systemName: "return").foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 14).frame(height: 53)
                                    .background(model.selectedID == entry.id ? AppTheme.accent.opacity(0.17) : .clear,
                                                in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(!model.resultsAreCurrent)
                                .accessibilityIdentifier("launcher.result." + entry.id)
                                .accessibilityAddTraits(model.selectedID == entry.id ? .isSelected : [])
                                .background { LauncherRowMenu(controller: controller, entry: entry) }
                                .modifier(LauncherRowActions(controller: controller, entry: entry))
                                .id(entry.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(controller.strings("launcher.results"))
                        .accessibilityIdentifier("launcher.results")
                    }
                    .onChange(of: model.selectedID) { _, id in if let id { proxy.scrollTo(id) } }
                }
                HStack {
                    Text(controller.strings(controller.actionFailed ? "launcher.actionFailed" :
                        model.failed ? "launcher.partial" : "launcher.keyboard"))
                        .foregroundStyle(controller.actionFailed || model.failed ? .orange : .primary)
                    Spacer()
                    if controller.clipboardMode {
                        Text(controller.strings("clipboard.status.\(controller.clipboard?.status.rawValue ?? "disabled")"))
                            .foregroundStyle(.secondary)
                    } else if controller.options.filesEnabled {
                        Picker(controller.strings("launcher.files.filter"), selection: Binding(
                            get: { controller.fileFilter }, set: { controller.setFileFilter($0) })) {
                            ForEach(LauncherFileFilter.allCases, id: \.self) {
                                Text(controller.strings("launcher.files." + $0.rawValue)).tag($0)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                .font(.caption.weight(.medium)).padding(.horizontal, 24).frame(height: 30)
                .overlay(alignment: .top) {
                    Divider().padding(.horizontal, 18).accessibilityHidden(true).allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(controller.strings("launcher.title"))
        .accessibilityIdentifier("launcher.content")
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        .popover(item: Binding(get: { controller.customizationEntry }, set: { controller.customizationEntry = $0 })) { entry in
            let presentation = controller.focusPresentationID
            LauncherCustomizationView(controller: controller,
                draft: controller.options.items[entry.id] ?? LauncherCustomization(entry: entry)) {
                    controller.customizationEntry = nil
                }
                .onDisappear { controller.restoreSearchFocus(after: presentation) }
        }
        .onChange(of: controller.focusControlsRequest) { _, _ in modeFocused = true }
        .onChange(of: controller.clipboard?.revision) { _, _ in
            controller.clipboardContentsChanged()
        }
        .onChange(of: controller.clipboard?.suspended) { _, suspended in
            if suspended == true { controller.hide(restoreFocus: false) }
        }
        .onChange(of: controller.showsResults) { _, _ in controller.resize(rowCount: model.results.count) }
    }
    @ViewBuilder private func icon(_ entry: LauncherEntry) -> some View {
        if case .clipboard(let id) = entry.action, let service = controller.clipboard {
            ClipboardThumbnailView(service: service, id: id, kind: entry.symbol == "photo" ? .image : .text, text: entry.title)
        } else if case .application(let url) = entry.action {
            Image(nsImage: controller.applicationIcon(at: url)).resizable().scaledToFit()
        } else {
            Image(systemName: entry.symbol).font(.title2).foregroundStyle(AppTheme.accent)
        }
    }
}


private struct LauncherRowActions: ViewModifier {
    let controller: LauncherController
    let entry: LauncherEntry
    @ViewBuilder func body(content: Content) -> some View {
        if controller.canCustomize(entry) {
            content.accessibilityAction(named: Text(controller.strings("launcher.customize"))) {
                controller.openCustomization(entry)
            }
        } else if case .file(let url) = entry.action {
            content
                .accessibilityAction(named: Text(controller.strings("launcher.quickLook"))) {
                    controller.previewEntry(entry)
                }
                .accessibilityAction(named: Text(controller.strings("launcher.reveal"))) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    controller.hide(restoreFocus: false)
                }
        } else if case .clipboard = entry.action, controller.canQuickLook(entry) {
            content.accessibilityAction(named: Text(controller.strings("launcher.quickLook"))) {
                controller.previewEntry(entry)
            }
        } else { content }
    }
}

// Own only right/control-click tracking; ordinary clicks remain with the SwiftUI result button.
private struct LauncherRowMenu: NSViewRepresentable {
    let controller: LauncherController
    let entry: LauncherEntry
    func makeNSView(context: Context) -> MenuView { MenuView() }
    func updateNSView(_ view: MenuView, context: Context) {
        view.controller = controller
        view.entry = entry
    }
    static func dismantleNSView(_ view: MenuView, coordinator: ()) { view.removeMonitor() }
    @MainActor final class MenuView: NSView {
        weak var controller: LauncherController?
        var entry: LauncherEntry?
        private var actions: [() -> Void] = []
        private weak var menuMonitor: LauncherRowMenuMonitor?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard let panel = window as? LauncherPanel else { return }
            menuMonitor = panel.rowMenus
            panel.rowMenus.add(self) { [weak self] event in
                guard let self, let controller = self.controller, let entry = self.entry,
                      controller.visible, controller.model.resultsAreCurrent else { return false }
                let isFile: Bool
                if case .file = entry.action { isFile = true } else { isFile = false }
                guard controller.canCustomize(entry) || isFile || controller.canQuickLook(entry) else { return false }
                self.rightMouseDown(with: event)
                return true
            }
        }
        func removeMonitor() {
            menuMonitor?.remove(self)
            menuMonitor = nil
        }
        override func rightMouseDown(with event: NSEvent) {
            guard let controller, let entry, controller.model.resultsAreCurrent else { return }
            let menu = NSMenu()
            actions = []
            func addItem(_ title: String, _ handler: @escaping () -> Void) {
                let item = NSMenuItem(title: title, action: #selector(performAction(_:)), keyEquivalent: "")
                item.target = self
                item.tag = actions.count
                actions.append(handler)
                menu.addItem(item)
            }
            if controller.canCustomize(entry) {
                addItem(controller.strings("launcher.customize")) { [weak controller] in
                    controller?.openCustomization(entry)
                }
            } else if case .file(let url) = entry.action {
                if controller.canQuickLook(entry) {
                    addItem(controller.strings("launcher.quickLook")) { [weak controller] in
                        controller?.previewEntry(entry)
                    }
                }
                addItem(controller.strings("launcher.reveal")) { [weak controller] in
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    controller?.hide(restoreFocus: false)
                }
            } else if controller.canQuickLook(entry) {
                addItem(controller.strings("launcher.quickLook")) { [weak controller] in
                    controller?.previewEntry(entry)
                }
            }
            guard !actions.isEmpty else { return }
            let presentation = controller.beginRowMenu()
            // popUpContextMenu returns after cancellation or the selected action has finished.
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            actions = []
            controller.endRowMenu(presentation)
        }
        @objc private func performAction(_ sender: NSMenuItem) {
            guard sender.tag >= 0 && sender.tag < actions.count else { return }
            actions[sender.tag]()
        }
    }
}
