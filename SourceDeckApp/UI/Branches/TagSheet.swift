import SourceDeckCore
import SwiftUI

/// A new tag: its name, its message, and whether git signs it, in a
/// repository that has something to sign with.
struct TagSheet: View {
    let branches: BranchesModel
    let commit: Commit
    let title: Text
    let explanation: Text
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var message = ""
    @State private var signs = false

    private var status: SigningStatus? { branches.model.signing.status }
    private var canSign: Bool { status.map { $0.signsCommits || $0.signsTags || $0.key != nil } ?? false }
    private var needsMessage: Bool { signs && message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            title.font(.headline)
            explanation.font(.callout).foregroundStyle(Theme.mutedText)
            TextField("Name", text: $name)
            TextField("Message", text: $message, prompt: signs ? Text("Message") : Text("Message (optional)"))
            if canSign {
                Toggle("Sign this tag", isOn: $signs).toggleStyle(.checkbox).tint(Theme.segment)
                Text("A signed tag needs a message.")
                    .font(.callout)
                    .foregroundStyle(Theme.amber)
                    // Its place is kept, so ticking the box moves nothing.
                    .opacity(needsMessage ? 1 : 0)
                    .accessibilityHidden(!needsMessage)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    Task { await branches.createTag(name, message: message, signed: signs, at: commit) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .defaultButtonTint()
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || needsMessage)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 340)
        .task {
            await branches.model.signing.refresh()
            signs = canSign && status?.signsTags == true
        }
    }
}
