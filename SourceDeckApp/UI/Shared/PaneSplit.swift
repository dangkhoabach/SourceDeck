import AppKit
import SwiftUI

/// Two panes side by side, or one above the other, with a gap between them
/// to drag (a line, for panes inside one card), in place of `HSplitView` and
/// `VSplitView`. It always fits the space it is given: the sized pane gives
/// way down to its minimum, so it never asks for more than the two minimums,
/// and both panes fill the other direction.
///
/// An `HSplitView` kept its leading pane wide instead, so with the sidebar
/// and the git output open on a 13-inch screen the window's content ran
/// past its edges. A `VSplitView` (an `NSSplitView`) on macOS 26 left its
/// panes at an earlier width inside a wider column: Working Copy showed the
/// file list and the composer short of the divider, with a blank strip.
struct PaneSplit<First: View, Second: View>: View {
    /// Which pane keeps the size the user dragged it to; the other takes
    /// what is left.
    enum Pane { case first, second }

    private let axis: Axis
    private let sizedPane: Pane
    private let size: ClosedRange<CGFloat>
    private let otherMinSize: CGFloat
    /// Between two cards; nil draws a line instead.
    private let gap: CGFloat?
    /// false leaves the whole space to the second pane, which stays the
    /// same view; the first comes back as wide as it was.
    private let showsFirst: Bool
    private let first: First
    private let second: Second
    /// What the user asked for; shown smaller while there's no room for it.
    @State private var length: CGFloat
    @State private var drag: CGFloat = 0

    init(_ axis: Axis = .horizontal, sizedPane: Pane = .first, size: ClosedRange<CGFloat>, idealSize: CGFloat,
         otherMinSize: CGFloat, gap: CGFloat? = 12, showsFirst: Bool = true, @ViewBuilder first: () -> First, @ViewBuilder second: () -> Second) {
        self.axis = axis
        self.sizedPane = sizedPane
        self.size = size
        self.otherMinSize = otherMinSize
        self.gap = gap
        self.showsFirst = showsFirst
        self.first = first()
        self.second = second()
        _length = State(initialValue: idealSize)
    }

    var body: some View {
        GeometryReader { proxy in
            let total = axis == .horizontal ? proxy.size.width : proxy.size.height
            let sized = clamped(length + (sizedPane == .first ? drag : -drag), in: total)
            let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                if showsFirst {
                    pane(first, sized: sizedPane == .first ? sized : nil)
                    Rectangle()
                        .fill(gap == nil ? Theme.line : .clear)
                        .frame(width: axis == .horizontal ? thickness : nil, height: axis == .vertical ? thickness : nil)
                        .overlay { handle(total: total) }
                        .zIndex(1)
                }
                pane(second, sized: sizedPane == .second ? sized : nil)
            }
        }
        .frame(minWidth: axis == .horizontal ? size.lowerBound + thickness + otherMinSize : nil,
               minHeight: axis == .vertical ? size.lowerBound + thickness + otherMinSize : nil)
    }

    /// The sized pane at its length, the other filling the rest; both fill
    /// the cross direction.
    private func pane(_ content: some View, sized: CGFloat?) -> some View {
        content.frame(width: axis == .horizontal ? sized : nil, height: axis == .vertical ? sized : nil)
            .frame(maxWidth: axis == .vertical || sized == nil ? .infinity : nil,
                   maxHeight: axis == .horizontal || sized == nil ? .infinity : nil)
    }

    private var thickness: CGFloat { gap ?? 1 }

    private func clamped(_ value: CGFloat, in total: CGFloat) -> CGFloat {
        let upper = min(size.upperBound, total - thickness - otherMinSize)
        return max(size.lowerBound, min(value, upper))
    }

    /// Wider than the line, so it's easy to grab, as a split view's divider is.
    private func handle(total: CGFloat) -> some View {
        Color.clear
            .frame(width: axis == .horizontal ? max(9, thickness) : nil, height: axis == .vertical ? max(9, thickness) : nil)
            .contentShape(Rectangle())
            .onHover { inside in
                inside ? (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() : NSCursor.pop()
            }
            // Global, as the divider moves under the pointer while dragged.
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag = axis == .horizontal ? $0.translation.width : $0.translation.height }
                .onEnded { value in
                    let moved = axis == .horizontal ? value.translation.width : value.translation.height
                    length = clamped(length + (sizedPane == .first ? moved : -moved), in: total)
                    drag = 0
                })
            .accessibilityElement()
            .accessibilityLabel(Text("Resize"))
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 20 : -20
                length = clamped(clamped(length, in: total) + step, in: total)
            }
    }
}
