import AppKit
import SwiftUI

extension View {
    func inletTextField(isInvalid: Bool = false) -> some View {
        modifier(InletTextFieldModifier(isInvalid: isInvalid))
    }
}

private struct InletTextFieldModifier: ViewModifier {
    let isInvalid: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.roundedBorder)
            .overlay {
                if isInvalid {
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.medium)
                        .strokeBorder(Color.red, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

private protocol TrailingInsetCell: AnyObject {
    var trailingInset: CGFloat { get set }
}

private final class InsetTextFieldCell: NSTextFieldCell, TrailingInsetCell {
    var trailingInset: CGFloat = 0

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var result = super.drawingRect(forBounds: rect)
        result.size.width = max(0, result.size.width - trailingInset)
        return result
    }
}

private final class InsetSecureTextFieldCell: NSSecureTextFieldCell, TrailingInsetCell {
    var trailingInset: CGFloat = 0

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var result = super.drawingRect(forBounds: rect)
        result.size.width = max(0, result.size.width - trailingInset)
        return result
    }
}

private final class InsetTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { InsetTextFieldCell.self }
        set {}
    }
}

private final class InsetSecureTextField: NSSecureTextField {
    override class var cellClass: AnyClass? {
        get { InsetSecureTextFieldCell.self }
        set {}
    }
}

@MainActor
final class NativeTextFieldFocusBridge {
    weak var currentField: NSTextField?
    private var pendingSelection: NSRange?

    func captureFocusIfEditing() {
        if let editor = currentField?.currentEditor() {
            pendingSelection = editor.selectedRange
        } else {
            pendingSelection = nil
        }
    }

    func consumePendingSelection() -> NSRange? {
        defer { pendingSelection = nil }
        return pendingSelection
    }
}

struct NativeInsetTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var isSecure: Bool = false
    var trailingInset: CGFloat = 0
    var accessibilityLabel: String? = nil
    var focusBridge: NativeTextFieldFocusBridge? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field: NSTextField = isSecure ? InsetSecureTextField() : InsetTextField()
        // In AppKit, setting `isBordered = true` disables `isBezeled` and draws a flat square border.
        field.isBordered = false
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.drawsBackground = true
        field.isEditable = true
        field.isSelectable = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.placeholderString = placeholder
        field.stringValue = text
        field.setAccessibilityLabel(accessibilityLabel)
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let cell = field.cell as? TrailingInsetCell {
            cell.trailingInset = trailingInset
        }
        focusBridge?.currentField = field
        if let selection = focusBridge?.consumePendingSelection() {
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    let length = (field.stringValue as NSString).length
                    let location = min(selection.location, length)
                    let clampedLength = min(selection.length, length - location)
                    editor.selectedRange = NSRange(location: location, length: clampedLength)
                }
            }
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        focusBridge?.currentField = nsView
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.accessibilityLabel() != accessibilityLabel {
            nsView.setAccessibilityLabel(accessibilityLabel)
        }
        nsView.isEnabled = context.environment.isEnabled
        if let cell = nsView.cell,
           let insetCell = cell as? TrailingInsetCell,
           insetCell.trailingInset != trailingInset {
            insetCell.trailingInset = trailingInset
            if let editor = nsView.currentEditor() {
                let editingRect = cell.drawingRect(forBounds: nsView.bounds)
                if let clipView = editor.superview as? NSClipView {
                    clipView.frame.size.width = max(0, editingRect.maxX - clipView.frame.origin.x)
                    editor.minSize = NSSize(width: clipView.bounds.width, height: editor.minSize.height)
                    if editor.frame.width < clipView.bounds.width {
                        editor.frame.size.width = clipView.bounds.width
                    }
                    editor.scrollRangeToVisible(editor.selectedRange)
                }
            }
            nsView.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        return CGSize(
            width: proposal.width ?? intrinsic.width,
            height: intrinsic.height
        )
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeInsetTextField

        init(_ parent: NativeInsetTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
    }
}

struct InputActionButtonStyle: ButtonStyle {
    var prominent = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, DesignSystem.Spacing.medium)
            .frame(height: DesignSystem.Input.actionHeight)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .glassEffect(.regular.tint(prominent ? .accentColor : nil).interactive(), in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}
