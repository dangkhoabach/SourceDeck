import SourceDeckCore
import SwiftUI

/// Left of Commit: whether git signs the commit, and whether it can. Three
/// shapes, so that colour isn't all there is to tell them apart.
struct SigningSeal: View {
    let signing: SigningModel

    var body: some View {
        let (icon, color, label): (String, Color, LocalizedStringKey) = switch signing.mark {
        case .off: ("seal", Theme.mutedText, "Commits here are not signed")
        case .on: ("checkmark.seal", Theme.green, "Commits here are signed")
        case .broken: ("exclamationmark.triangle", Theme.amber, "Signing is on, but it doesn’t work")
        }
        Button {
            signing.isPresented = true
        } label: {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(color).frame(width: 20, height: 20)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(Text("Commit Signing"))
        .accessibilityValue(Text(label))
    }
}

/// How the commits of one repository are signed, whether that works, and
/// turning it on and off. What it writes is on screen before it is written.
struct SigningSheet: View {
    @Bindable var signing: SigningModel
    @Environment(\.dismiss) private var dismiss
    /// Stopped with the sheet: a test may wait two minutes for a touch.
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                Text("Commit Signing").font(.system(size: 16, weight: .bold))
                Text(verbatim: signing.model.record.name).foregroundStyle(Theme.mutedText).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if signing.isWorking { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).glass()
            }
            if let status = signing.status, let keys = signing.keys {
                if status.signsCommits {
                    current(status)
                } else if keys.isEmpty, !signing.hasOwnSetup {
                    noKey
                } else {
                    choice(status, keys)
                }
            } else {
                SkeletonRows(count: 5).frame(height: 190).card()
            }
        }
        .padding(18)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .task { await signing.loadKeys() }
        .onDisappear {
            work?.cancel()
            signing.turningOff = nil
        }
        .presentationBackground(Theme.window)
    }

    // MARK: Signing is on

    @ViewBuilder
    private func current(_ status: SigningStatus) -> some View {
        rows {
            row("Status") { signing.mark == .on ? mark("checkmark.seal", Theme.green, "Commits here are signed") : mark("exclamationmark.triangle", Theme.amber, "Signing is on, but it doesn’t work") }
            row("Method") { method(status.format) }
            row("Key") {
                if let key = signing.currentKey {
                    name(of: key)
                } else if let key = status.key {
                    Text(verbatim: key).monospaced().truncationMode(.middle).textSelection(.enabled)
                } else {
                    Text(status.format == .ssh && !status.hasKeyCommand ? "None" : "Chosen by git")
                }
            }
            row("Set in") { place(status.scope) }
            row("Tags", isLast: true) { Text(status.signsTags ? "Signed too" : "Not signed") }
        }
        if let change = signing.turningOff {
            turningOff(change)
        } else {
            working
        }
    }

    /// What turning it off writes, before it does.
    @ViewBuilder
    private func turningOff(_ change: SigningChange) -> some View {
        note("This writes to the repository’s own .git/config, nothing else:")
        CommandBox(commands: change.commands)
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button("Cancel") { signing.turningOff = nil }.glass()
            Button { start { await signing.turnOff(change) } } label: { PrimaryLabel { Text("Turn Off") } }.primaryButton().buttonBorderShape(.capsule)
        }
        .disabled(signing.isWorking)
    }

    /// Whether it works, and what a host needs besides.
    @ViewBuilder
    private var working: some View {
        result
        HStack(spacing: 8) {
            if signing.canTurnOff {
                Button("Turn Off for This Repository") { signing.askToTurnOff() }.glass()
            }
            Spacer(minLength: 0)
            if signing.mark == .broken {
                Button { start { await signing.test() } } label: { PrimaryLabel { Text("Test Signing") } }.primaryButton().buttonBorderShape(.capsule)
            } else {
                Button("Test Signing") { start { await signing.test() } }.glass()
            }
        }
        .disabled(signing.isWorking)
        if signing.mark == .on, let key = signing.currentKey {
            Rectangle().fill(Theme.line).frame(height: 1)
            note("This Mac checks signatures against your list of trusted keys. A host shows Verified only when the key is added to your account as a signing key and the commit’s e-mail is one of your verified addresses.")
            if signing.ownKeyIsNotTrusted {
                HStack(spacing: 8) {
                    note("Your own key isn’t in that list yet, so History calls it unknown.")
                    Spacer(minLength: 0)
                    Button("Trust My Key") { signing.trustOwnKey() }.glass()
                }
            }
            HStack(spacing: 8) {
                Button("Copy Public Key", systemImage: "square.on.square") { CommitMenuItems.copy(key.publicKey) }.glass()
                if let page = signing.keyPage {
                    Link(destination: page.url) { Label("Open Key Settings on \(page.host)", systemImage: "arrow.up.forward.square") }.glass()
                }
            }
        }
    }

    // MARK: Signing is off

    @ViewBuilder
    private func choice(_ status: SigningStatus, _ keys: [SigningKey]) -> some View {
        rows {
            row("Status") { mark("seal", Theme.mutedText, "Commits here are not signed") }
            row("Method") {
                if signing.hasOwnSetup, !keys.isEmpty {
                    Picker("Method", selection: $signing.usesOwnSetup) {
                        Text(verbatim: "SSH").tag(false)
                        method(status.format).tag(true)
                    }
                    .picker()
                } else {
                    method(signing.usesOwnSetup ? status.format : .ssh)
                }
            }
            row("Key") {
                if signing.usesOwnSetup {
                    if let key = status.key { Text(verbatim: key).monospaced().truncationMode(.middle) } else { Text("Chosen by git") }
                } else if keys.count == 1 {
                    name(of: keys[0])
                } else {
                    Picker("Key", selection: $signing.chosenKey) {
                        ForEach(keys) { name(of: $0).tag(Optional($0.id)) }
                    }
                    .picker()
                }
            }
            row("Set in") {
                Picker("Set in", selection: $signing.isForEveryRepository) {
                    Text("This repository").tag(false)
                    Text("All repositories").tag(true)
                }
                .picker()
            }
            row("Tags", isLast: true) {
                Toggle("Tags", isOn: $signing.signsTags).labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.segment)
            }
        }
        .disabled(signing.isWorking)
        result
        if let commands = signing.commands {
            note(signing.isForEveryRepository ? "SourceDeck never writes to ~/.gitconfig. Run these in Terminal:"
                 : "This writes to the repository’s own .git/config, nothing else:")
            CommandBox(commands: commands)
        }
        HStack(spacing: 8) {
            Button("Test Signing") { start { await signing.test() } }.glass()
            Spacer(minLength: 0)
            if signing.isForEveryRepository {
                Button { CommitMenuItems.copy(signing.commands ?? "") } label: { PrimaryLabel { Text("Copy Commands") } }
                    .primaryButton().buttonBorderShape(.capsule)
            } else {
                Button { start { await signing.turnOn() } } label: { PrimaryLabel { Text("Turn On for This Repository") } }
                    .primaryButton().buttonBorderShape(.capsule)
            }
        }
        .disabled(signing.isWorking || signing.setup == nil)
    }

    @ViewBuilder
    private var noKey: some View {
        rows { row("Status", isLast: true) { mark("seal", Theme.mutedText, "Commits here are not signed") } }
        Text("No SSH key was found in ~/.ssh or in the SSH agent. Make one in Terminal, then come back:")
            .fixedSize(horizontal: false, vertical: true)
        CommandBox(commands: "ssh-keygen -t ed25519 -C \"you@example.com\"\nssh-add --apple-use-keychain ~/.ssh/id_ed25519")
        HStack {
            Spacer()
            Button("Look Again") { start { await signing.loadKeys() } }.keyboardShortcut(.defaultAction).defaultButtonTint()
        }
    }

    // MARK: Parts

    /// The last try, and what to do about it.
    @ViewBuilder
    private var result: some View {
        if let problem = signing.problem {
            let (text, command): (Text, String?) = switch problem {
            case .failed(let failure, let command): (Text(GitErrorText.hint(for: failure)), command)
            case .agentOnlySSHKnows(let command):
                (Text("ssh finds this key through IdentityAgent in ~/.ssh/config, which git doesn’t read when it signs. Add this line to your shell’s profile, then open SourceDeck again:"), command)
            case .other(let output): (Text(verbatim: output), nil)
            case .works: (Text(verbatim: ""), nil)
            }
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.amber)
                text.foregroundStyle(Theme.text).textSelection(.enabled).lineLimit(8).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let command { CommandBox(commands: command) }
        } else if signing.outcome == .works {
            Label { Text("Signing works.").fontWeight(.medium) } icon: { Image(systemName: "checkmark").foregroundStyle(Theme.green) }
        }
    }

    private func start(_ body: @escaping @MainActor () async -> Void) {
        work?.cancel()
        work = Task { await body() }
    }

    private func rows(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) { content() }.card()
    }

    private func row(_ title: LocalizedStringKey, isLast: Bool = false, @ViewBuilder _ value: () -> some View) -> some View {
        // Not `LabeledContent`: outside a form it doesn't fill the width.
        HStack(spacing: 12) {
            Text(title).foregroundStyle(Theme.text)
            Spacer(minLength: 0)
            value().foregroundStyle(Theme.secondaryText)
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(minHeight: 38)
        .overlay(alignment: .bottom) { if !isLast { Rectangle().fill(Theme.line).frame(height: 1) } }
    }

    private func mark(_ icon: String, _ color: Color, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.mutedText).fixedSize(horizontal: false, vertical: true)
    }

    private func method(_ format: SigningStatus.Format) -> Text {
        switch format {
        case .ssh: Text(verbatim: "SSH")
        case .openPGP: Text(verbatim: "GPG")
        case .x509: Text(verbatim: "S/MIME")
        }
    }

    private func place(_ scope: SigningStatus.Scope?) -> Text {
        switch scope {
        case .local: Text("This repository")
        case .worktree: Text("This work tree")
        case .global, .system, .command, nil: Text("All repositories")
        }
    }

    private func name(of key: SigningKey) -> Text {
        Text(verbatim: "\(key.name) · \(key.type) · \(key.shortFingerprint)")
    }
}

extension SigningKey {
    /// Its two ends, enough to tell one's own keys apart.
    var shortFingerprint: String { Self.shortened(fingerprint) }

    static func shortened(_ fingerprint: String) -> String {
        fingerprint.count > 20 ? "\(fingerprint.prefix(11))…\(fingerprint.suffix(4))" : fingerprint
    }
}

/// Lines for Terminal, with a button that copies them.
struct CommandBox: View {
    let commands: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: commands)
                .font(.system(size: 11.5, design: .monospaced))
                .lineSpacing(3)
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy", systemImage: "square.on.square") { CommitMenuItems.copy(commands) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.mutedText)
                .help("Copy")
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .background(Theme.strip, in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension View {
    func glass() -> some View { glassButton().buttonBorderShape(.capsule) }

    /// A menu at the end of a row.
    func picker() -> some View { labelsHidden().pickerStyle(.menu).tint(nil as Color?).fixedSize() }
}
