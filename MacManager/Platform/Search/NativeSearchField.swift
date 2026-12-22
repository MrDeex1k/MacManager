import AppKit
import SwiftUI

/// Keeps borderless single-line search text vertically centered whether or not the field editor is attached.
final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        var titleRect = super.titleRect(forBounds: rect)
        let textHeight = ceil(cellSize(forBounds: rect).height)
        titleRect.origin.y = rect.origin.y + floor((rect.size.height - textHeight) * 0.5)
        titleRect.size.height = textHeight
        return titleRect
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        let base = super.drawingRect(forBounds: rect)
        let textHeight = ceil(cellSize(forBounds: rect).height)
        var centered = base
        centered.origin.y = rect.origin.y + floor((rect.size.height - textHeight) * 0.5)
        centered.size.height = min(rect.size.height, textHeight)
        return centered
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: titleRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: titleRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
}

/// Shared text/IME synchronization. Panel coordinators own focus and keyboard routing.
struct NativeSearchField: NSViewRepresentable {
    enum Style { case launcher, island }
    let text: String
    let placeholder: String
    let identifier: String
    let style: Style
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }
    /// Creates a single accessible text field without an exterior focus ring in custom panels.
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        if style == .launcher {
            let cell = VerticallyCenteredTextFieldCell(textCell: "")
            cell.isEditable = true
            cell.isSelectable = true
            cell.isScrollable = true
            cell.usesSingleLineMode = true
            cell.lineBreakMode = .byTruncatingTail
            field.cell = cell
        }
        field.delegate = context.coordinator
        field.isEditable = true; field.isSelectable = true
        field.usesSingleLineMode = true
        field.focusRingType = .none
        field.identifier = .init(identifier)
        field.setAccessibilityIdentifier(identifier)
        // Export the editable control once; the legacy cell otherwise leaves
        // a second, inconsistent AX parent chain while the field editor is active.
        field.setAccessibilityElement(true)
        field.setAccessibilityRole(.textField)
        field.cell?.setAccessibilityElement(false)
        if style == .launcher {
            field.isBezeled = false; field.drawsBackground = false
            field.font = .systemFont(ofSize: 23); field.textColor = .labelColor
            field.cell?.isScrollable = true
        } else {
            field.bezelStyle = .roundedBezel
            field.cell?.isScrollable = true
        }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.onChange = onChange
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
        }
    }
    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var onChange: (String) -> Void
        init(onChange: @escaping (String) -> Void) { self.onChange = onChange }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            onChange(field.stringValue)
        }
    }
}
