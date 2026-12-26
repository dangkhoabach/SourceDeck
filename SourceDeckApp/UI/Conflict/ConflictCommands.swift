import SourceDeckCore
import SwiftUI

/// The Conflict menu: every choice has a key, so a merge can be settled
/// without the mouse. Off while no conflict is on screen.
struct ConflictCommands: Commands {
    @MainActor private var workingCopy: WorkingCopyModel? { AppServices.shared.repositories?.selectedModel?.workingCopy }

    var body: some Commands {
        CommandMenu("Conflict") {
            ConflictMenuItems(workingCopy: workingCopy)
        }
    }
}

private struct ConflictMenuItems: View {
    let workingCopy: WorkingCopyModel?

    var body: some View {
        let conflict = workingCopy?.openConflict
        let isText = conflict?.text != nil && conflict?.editing == nil
        Group {
            Button("Next Conflict") { conflict?.move(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button("Previous Conflict") { conflict?.move(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Divider()
            // The columns' order: the other side is on the left.
            Button("Use the Left Side") { choose(conflict) { $0.sides.other == .ours ? .ours : .theirs } }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Use the Right Side") { choose(conflict) { $0.sides.mine == .ours ? .ours : .theirs } }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Use Both") { choose(conflict) { $0.sides.other == .ours ? .oursThenTheirs : .theirsThenOurs } }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Button("Combine Both Changes") { choose(conflict) { _ in .combined } }
                .keyboardShortcut("k", modifiers: [.command, .option])
            Button("Edit…") { if let conflict { conflict.edit(conflict.current) } }
                .keyboardShortcut("e", modifiers: [.command, .option])
        }
        .disabled(!isText)
        Divider()
        Button("Save and Stage") { if let conflict { Task { await conflict.save() } } }
            .keyboardShortcut("s")
            .disabled(conflict?.isSettled != true)
        Button(workingCopy?.isConflictExpanded == true ? "Show the File List" : "Use the Whole Window") { workingCopy?.isConflictExpanded.toggle() }
            .keyboardShortcut(.return, modifiers: [.command, .option])
            .disabled(conflict == nil)
    }

    private func choose(_ conflict: ConflictModel?, _ choice: (ConflictModel) -> ConflictChoice) {
        if let conflict { conflict.chooseCurrent(choice(conflict)) }
    }
}
