import AppKit
import SwiftUI

/// The lines of one conflict typed by hand, starting from the choice made or
/// from both sides.
struct ConflictEditor: View {
    @Bindable var conflict: ConflictModel

    var body: some View {
        let lines = conflict.editing?.text.count { $0 == "\n" } ?? 0
        VStack(alignment: .leading, spacing: 8) {
            CodeEditor(text: Binding(get: { conflict.editing?.text ?? "" }, set: { conflict.editing?.text = $0 })) { conflict.editing = nil }
                .frame(height: min(max(CGFloat(lines + 2) * 17 + 12, 80), 360))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.6)))
                .accessibilityLabel(Text("Lines for this conflict"))
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { conflict.editing = nil }.glassButton()
                Button("Use These Lines") { conflict.finishEditing() }.glassButton()
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .font(.system(size: 12, weight: .medium))
            .buttonBorderShape(.capsule)
        }
        .padding(12)
        .background(Theme.green.opacity(0.06), in: Rectangle())
    }
}

/// Plain code, without what the system does to prose: `TextEditor` follows
/// the Mac's settings for curly quotes, dashes and corrections, which would
/// change the code typed.
private struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    let cancel: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        guard let view = scrollView.documentView as? NSTextView else { return scrollView }
        view.delegate = context.coordinator
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.string = text
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scrollView.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, cancel: cancel) }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        private let cancel: () -> Void

        init(text: Binding<String>, cancel: @escaping () -> Void) {
            self.text = text
            self.cancel = cancel
        }

        /// Escape is for the editor first, not for the view around it.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            cancel()
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}
