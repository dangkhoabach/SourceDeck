import SourceDeckCore
import SwiftUI

/// GitHub's Languages bar: one coloured slice per language, as wide as its
/// share. Hovering a slice shows its name and share.
struct LanguageBar: View {
    let slices: [LanguageSlice]
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width - CGFloat(slices.count - 1) * Self.gap
            HStack(spacing: Self.gap) {
                ForEach(slices) { slice in
                    Rectangle()
                        .fill(slice.swiftColor)
                        .frame(width: max(0, width * slice.fraction))
                        .help(slice.summary)
                }
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Languages"))
        .accessibilityValue(slices.map(\.summary).joined(separator: ", "))
    }

    private static let gap: CGFloat = 2
}

/// "● TypeScript 68.4%  ● C# 22.1%  ● Other 1.7%": as many as fit, the
/// largest first.
struct LanguageLegend: View {
    let slices: [LanguageSlice]

    var body: some View {
        if !slices.isEmpty {
            ViewThatFits(in: .horizontal) {
                ForEach((1...slices.count).reversed(), id: \.self) { count in
                    HStack(spacing: 12) {
                        ForEach(slices.prefix(count)) { item($0) }
                    }
                }
            }
        }
    }

    private func item(_ slice: LanguageSlice) -> some View {
        HStack(spacing: 4) {
            Circle().fill(slice.swiftColor).frame(width: 8, height: 8)
            Text(verbatim: slice.displayName).fontWeight(.semibold)
            Text(verbatim: slice.percent).foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}

/// The bar and its legend on one line, above a repository's tabs, with the
/// upstream and how fresh what is known of it is.
struct RepositoryInfoLine: View {
    let model: RepositoryModel

    var body: some View {
        HStack(spacing: 12) {
            if let languages = model.languages, !languages.isEmpty {
                let slices = LanguageSlice.slices(of: languages)
                LanguageBar(slices: slices, height: 6).frame(width: 140)
                LanguageLegend(slices: slices)
            } else if model.isReadingLanguages {
                SkeletonBlock(width: 140, height: 6).skeleton()
            }
            Spacer(minLength: 0)
            if let head = model.status?.head, let upstream = head.upstream {
                HStack(spacing: 5) {
                    Image(systemName: "cloud")
                    Text(verbatim: upstream)
                    Text(verbatim: "·")
                    FetchDate(head: head, date: model.lastFetch)
                }
                .foregroundStyle(Theme.mutedText)
                .lineLimit(1)
                .layoutPriority(1)
            }
        }
        .font(.system(size: 11.5))
        .frame(height: 16)
    }
}

extension LanguageSlice {
    var displayName: String { name ?? String(localized: "Other", bundle: AppLocale.bundle) }

    /// "68.4%", in the app's language.
    var percent: String {
        fraction.formatted(.percent.precision(.fractionLength(1)).locale(AppLocale.current.locale))
    }

    var summary: String { "\(displayName) \(percent)" }

    /// GitHub's colour; grey for "Other" and the few languages without one.
    var swiftColor: Color {
        guard let color, color.count == 7, color.hasPrefix("#"), let value = Int(color.dropFirst(), radix: 16) else {
            return .gray
        }
        return Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
