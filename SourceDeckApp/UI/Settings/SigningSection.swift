import SourceDeckCore
import SwiftUI

/// Settings › Signing: what holds for every repository. How one repository
/// signs is behind the seal next to its Commit button.
struct SigningSection: View {
    let list: RepositoryList
    @AppStorage(AppSettings.showsSignaturesKey) private var showsSignatures = true
    @State private var status: SigningStatus?
    @State private var key: SigningKey?
    @State private var showsTrustedKeys = false

    var body: some View {
        Section("Signing") {
            Toggle(isOn: $showsSignatures) {
                Text("Show signatures in History")
                Text("Commits that carry a signature get a mark; checked in the background.")
            }
            LabeledContent {
                if status?.allowedSignersFile == nil {
                    Button("Manage…") { showsTrustedKeys = true }
                }
            } label: {
                Text("Trusted keys")
                if let file = status?.allowedSignersFile {
                    Text("From \(file), as git is set up.")
                } else {
                    switch TrustedKeys.production.signers.entries.count {
                    case 0: Text("None yet. A signature by a key that isn’t here shows as unknown.")
                    case 1: Text("1 key")
                    case let count: Text("\(count) keys")
                    }
                }
            }
            LabeledContent {
                if let key, status?.signsCommits == false {
                    Button("Copy Commands") {
                        CommitMenuItems.copy(SigningChange.globalCommands(SigningSetup(key: key.setting, signsTags: true)))
                    }
                    .help("Signs with \(key.name)")
                }
            } label: {
                Text("All repositories")
                if status?.signsCommits == true {
                    Text("Signed, as ~/.gitconfig says. One repository can be set apart in its Commit Signing.")
                } else {
                    Text("Not signed. SourceDeck never writes to ~/.gitconfig; these commands turn it on in Terminal.")
                }
            }
        }
        .task { await load() }
        .sheet(isPresented: $showsTrustedKeys) { TrustedKeysSheet(keys: .production).sheetStyle() }
    }

    private func load() async {
        key = await GitRepository.signingKeys(git: list.git).first
        status = try? await GitRepository(root: FileManager.default.homeDirectoryForCurrentUser, git: list.git).globalSigningStatus()
    }
}

/// Whose keys are trusted; one that shouldn't be any more is taken out.
/// Keys come in from a commit in History or from Commit Signing.
private struct TrustedKeysSheet: View {
    let keys: TrustedKeys
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trusted Keys").font(.headline)
                Text("A commit one of these keys signed shows as Verified when it is by the same address. Trust a key from a commit in History, and your own in Commit Signing.")
                    .foregroundStyle(Theme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            List(keys.signers.entries) { entry in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(entry.principals) · \(entry.type)").lineLimit(1).truncationMode(.middle)
                        Text(verbatim: entry.fingerprint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.mutedText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    Button("Remove", systemImage: "minus.circle") { keys.remove(entry) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Don’t trust this key any more")
                }
                .padding(.vertical, 3)
            }
            .listStyle(.bordered)
            .overlay {
                if keys.signers.entries.isEmpty { Text("No trusted keys").foregroundStyle(Theme.mutedText) }
            }
            if let error = keys.error { Text(verbatim: error.localizedDescription).foregroundStyle(Theme.red) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).defaultButtonTint()
            }
        }
        .padding(20)
        .frame(width: 440, height: 360)
    }
}
