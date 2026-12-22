import SourceDeckCore
import SwiftUI

/// Where a repository stands, as dots on a line: grey on the remote (hollow
/// for a commit this Mac doesn't have yet), coral on this Mac, a hollow
/// amber one at the end for what isn't committed, red when it can't be yet.
struct CommitRail: View {
    let status: RepositoryStatus
    /// How fresh the remote's side is, for the tooltip.
    let lastFetch: Date?
    /// In the menu bar panel: smaller, and long runs cut sooner.
    var isCompact = false

    var body: some View {
        let stops = status.rail(limit: isCompact ? 1 : 3)
        HStack(spacing: isCompact ? 2 : 4) {
            ForEach(stops.indices, id: \.self) { index in
                if index > 0 { link(from: stops[index - 1], to: stops[index]) }
                stop(stops[index])
            }
            // The branch has no remote to start from: one dot, on the left.
            if stops.count == 1 { Spacer(minLength: 0) }
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: summary))
        .help(Text(verbatim: summary))
    }

    @ViewBuilder
    private func stop(_ stop: RailStop) -> some View {
        if case .more(let count) = stop {
            Text(verbatim: "+\(count)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.mutedText)
                .fixedSize()
        } else {
            let (color, isHollow): (Color, Bool) = switch stop {
            case .remote, .more: (Theme.mutedText, false)
            case .incoming: (Theme.mutedText, true)
            case .local: (Theme.accent, false)
            case .uncommitted: (Theme.amber, true)
            case .unresolved: (Theme.red, true)
            }
            let size: CGFloat = isCompact ? 9 : 11
            Circle()
                .fill(isHollow ? .clear : color)
                .overlay(Circle().strokeBorder(color, lineWidth: 2))
                .frame(width: size, height: size)
        }
    }

    /// Solid between commits both sides know in the same order, dashed to
    /// what one of them doesn't have yet.
    private func link(from previous: RailStop, to next: RailStop) -> some View {
        let isIncoming = previous == .incoming || next == .incoming
        let color: Color = switch next {
        case .uncommitted: Theme.amber
        case .unresolved: Theme.red
        default: isIncoming || previous == .remote ? Theme.mutedText : Theme.accent
        }
        let isDashed = isIncoming || next == .uncommitted || next == .unresolved
        return Line()
            .stroke(color, style: StrokeStyle(lineWidth: 2, dash: isDashed ? [4, 3] : []))
            .frame(minWidth: isCompact ? 6 : 12, maxWidth: .infinity)
            .frame(height: 2)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }

    private var summary: String {
        let head = status.head
        var parts: [String] = []
        if head.behind > 0 { parts.append(String(localized: "\(head.behind) commits to pull", bundle: AppLocale.bundle)) }
        if head.ahead > 0 { parts.append(String(localized: "\(head.ahead) commits to push", bundle: AppLocale.bundle)) }
        if head.upstream == nil, !head.isUnborn, !head.isDetached { parts.append(String(localized: "not published", bundle: AppLocale.bundle)) }
        if !status.isClean { parts.append(status.changeSummary) }
        var summary = parts.isEmpty ? String(localized: "In sync", bundle: AppLocale.bundle) : parts.joined(separator: ", ")
        if head.upstream != nil {
            summary += "\n" + (lastFetch.map {
                String(localized: "Fetched \($0.formatted(.relative(presentation: .named).locale(AppLocale.current.locale)))", bundle: AppLocale.bundle)
            } ?? String(localized: "Not fetched yet", bundle: AppLocale.bundle))
        }
        return summary
    }
}

/// What the dots of a rail stand for.
struct RailLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            item("on the remote", Theme.mutedText)
            item("on this Mac", Theme.accent)
            item("not committed", Theme.amber, isHollow: true)
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.mutedText)
        .fixedSize()
    }

    private func item(_ title: LocalizedStringKey, _ color: Color, isHollow: Bool = false) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(isHollow ? .clear : color)
                .overlay(Circle().strokeBorder(color, lineWidth: 2))
                .frame(width: 9, height: 9)
            Text(title)
        }
    }
}

extension RepositoryStatus {
    /// "1 conflicted, 2 staged, 3 changed, 1 new".
    var changeSummary: String {
        let conflicts = entries.count(where: \.isConflict)
        var parts: [String] = []
        if conflicts > 0 { parts.append(String(localized: "\(conflicts) conflicted", bundle: AppLocale.bundle)) }
        if stagedCount > 0 { parts.append(String(localized: "\(stagedCount) staged", bundle: AppLocale.bundle)) }
        if unstagedCount > 0 { parts.append(String(localized: "\(unstagedCount) changed", bundle: AppLocale.bundle)) }
        if untrackedCount > 0 { parts.append(String(localized: "\(untrackedCount) new", bundle: AppLocale.bundle)) }
        return parts.joined(separator: ", ")
    }
}
