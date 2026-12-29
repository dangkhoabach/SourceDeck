import SourceDeckCore
import SwiftUI

/// "main", "main (no commits yet)" or "Detached HEAD at 1a2b3c4".
struct BranchLabel: View {
    let head: BranchHead

    var body: some View { Text(verbatim: head.label) }
}

extension BranchHead {
    var label: String {
        guard let branch else {
            return String(localized: "Detached HEAD at \(String(oid?.prefix(7) ?? ""))", bundle: AppLocale.bundle)
        }
        return isUnborn ? String(localized: "\(branch) (no commits yet)", bundle: AppLocale.bundle) : branch
    }

    /// "main · 1 to push · 2 to pull", under the window's title.
    var summary: String {
        var parts = [label]
        if upstream == nil, !isUnborn, !isDetached { parts.append(String(localized: "not published", bundle: AppLocale.bundle)) }
        if ahead > 0 { parts.append(String(localized: "\(ahead) to push", bundle: AppLocale.bundle)) }
        if behind > 0 { parts.append(String(localized: "\(behind) to pull", bundle: AppLocale.bundle)) }
        return parts.joined(separator: " · ")
    }
}

/// "Fetched 5 minutes ago", or "Not fetched yet": how fresh the counts to
/// pull and push are. Only for a branch with an upstream.
struct FetchDate: View {
    let head: BranchHead
    let date: Date?

    var body: some View {
        if head.upstream != nil {
            if let date {
                Text("Fetched \(Text(date, format: .relative(presentation: .named)))")
            } else {
                Text("Not fetched yet")
            }
        }
    }
}

/// A merge, rebase or other operation git left half done, in a word.
enum StateBadge {
    static func text(_ state: RepositoryState) -> LocalizedStringKey? {
        switch state {
        case .normal: nil
        case .merging: "Merging"
        case .rebasing: "Rebasing"
        case .applying: "Applying patches"
        case .cherryPicking: "Cherry-picking"
        case .reverting: "Reverting"
        case .bisecting: "Bisecting"
        }
    }
}

/// The plain-language hint above git's own message, with a way to the log.
struct GitErrorBanner: View {
    let error: Error
    /// Offered when git stopped for an account the user can type in.
    var signIn: (() -> Void)?
    var showLog: (() -> Void)?
    var dismiss: (() -> Void)?

    /// Without the lines gpg writes for programs, which the log still has:
    /// they would take up all the room there is.
    private var output: String {
        GitErrorText.output(of: error).split(separator: "\n").filter { !$0.hasPrefix("[GNUPG:] ") }.joined(separator: "\n")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(Theme.red)
            VStack(alignment: .leading, spacing: 4) {
                Text(GitErrorText.hint(for: error)).fontWeight(.medium)
                Text(output)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if let signIn, (error as? GitCommandError)?.needsSignIn == true { Button("Sign In…", action: signIn) }
            if let showLog { Button("Show Log", action: showLog) }
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
        }
        .padding(10)
        .background(Theme.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Reveal in Finder, the installed terminals, editors and git clients, and
/// the repository on GitHub — for menus and context menus.
struct OpenInMenuItems: View {
    let model: RepositoryModel

    var body: some View {
        Button("Show in Finder") { ExternalApp.revealInFinder(model.record.url) }
        ForEach(ExternalApp.installed) { app in
            Button {
                app.open(model.record.url)
            } label: {
                Label { Text("Open in \(app.name)") } icon: { Image(nsImage: app.icon) }
            }
        }
        if let url = model.gitHubURL {
            Link("Open on GitHub", destination: url)
        }
    }
}
