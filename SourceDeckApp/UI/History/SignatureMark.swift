import SourceDeckCore
import SwiftUI

/// What a commit's signature says: each state has a shape of its own, so
/// that colour isn't all there is to tell them apart.
struct SignatureMark: View {
    let state: CommitSignature.State

    var body: some View {
        icon
            .foregroundStyle(Self.color(state))
            .help(Self.text(state))
            .accessibilityLabel(Self.text(state))
    }

    @ViewBuilder
    private var icon: some View {
        switch state {
        case .unread, .uncheckable: Image(systemName: "seal")
        case .verified: Image(systemName: "checkmark.seal")
        case .signedBy: Image(systemName: "checkmark.seal.fill")
        case .bad: Image(systemName: "xmark.seal")
        case .expired: Image(systemName: "clock.badge.exclamationmark")
        // Seals the system has no symbol for.
        case .unknownKey: seal("?")
        case .notAccepted: seal("!")
        }
    }

    private func seal(_ mark: String) -> some View {
        Image(systemName: "seal").overlay { Text(verbatim: mark).font(.system(size: 7.5, weight: .heavy)) }
    }

    static func color(_ state: CommitSignature.State) -> Color {
        switch state {
        case .verified: Theme.green
        case .signedBy, .expired: Theme.amber
        case .bad, .notAccepted: Theme.red
        case .unread, .unknownKey, .uncheckable: Theme.mutedText
        }
    }

    static func text(_ state: CommitSignature.State) -> Text {
        switch state {
        case .unread: Text("Signed, being checked")
        case .verified: Text("Verified")
        case .signedBy(let signer): Text("Signed by \(signer)")
        case .unknownKey: Text("Unknown key")
        case .bad: Text("Bad signature")
        case .expired: Text("Key expired")
        case .notAccepted: Text("Key not accepted")
        case .uncheckable: Text("Signed, can’t be checked on this Mac")
        }
    }
}

/// The same in words, or the mark alone where they don't fit.
struct SignatureChip: View {
    let state: CommitSignature.State

    var body: some View {
        ViewThatFits(in: .horizontal) {
            chip(showsText: true)
            chip(showsText: false)
        }
        .help(SignatureMark.text(state))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SignatureMark.text(state))
    }

    private func chip(showsText: Bool) -> some View {
        HStack(spacing: 4) {
            SignatureMark(state: state)
            if showsText { SignatureMark.text(state) }
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(SignatureMark.color(state))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(SignatureMark.color(state).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }
}
