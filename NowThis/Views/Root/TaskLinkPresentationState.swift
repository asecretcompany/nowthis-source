import SwiftUI

/// Tracks presentation blockers without taking ownership of any editor or draft.
@MainActor
@Observable
final class TaskLinkPresentationState {
    private var activeTokens: Set<UUID> = []
    private var composerTokens: Set<UUID> = []
    var hasQuickAddComposer: Bool { !composerTokens.isEmpty }
    var isBlocked: Bool { !activeTokens.isEmpty }

    func setActive(_ active: Bool, token: UUID, isQuickAdd: Bool = false) {
        if isQuickAdd {
            if active { composerTokens.insert(token) }
            else { composerTokens.remove(token) }
        }
        guard active != activeTokens.contains(token) else { return }
        if active { activeTokens.insert(token) }
        else { activeTokens.remove(token) }
    }
}

enum TaskCaptureDisposition: Equatable {
    case wait
    case reuseComposer
    case openComposer

    static func resolve(isReady: Bool, hasComposer: Bool, isBlocked: Bool) -> Self {
        guard isReady else { return .wait }
        if hasComposer { return .reuseComposer }
        return isBlocked ? .wait : .openComposer
    }
}

extension EnvironmentValues {
    @Entry var taskLinkPresentations: TaskLinkPresentationState? = nil
}

private struct TaskLinkPresentationBlocker: ViewModifier {
    let isActive: Bool
    let isQuickAdd: Bool
    @Environment(\.taskLinkPresentations) private var presentations
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { presentations?.setActive(isActive, token: token, isQuickAdd: isQuickAdd) }
            .onChange(of: isActive) { _, active in presentations?.setActive(active, token: token, isQuickAdd: isQuickAdd) }
            .onDisappear { presentations?.setActive(false, token: token, isQuickAdd: isQuickAdd) }
    }
}

extension View {
    func blocksTaskLinks(isActive: Bool = true, isQuickAdd: Bool = false) -> some View {
        modifier(TaskLinkPresentationBlocker(isActive: isActive, isQuickAdd: isQuickAdd))
    }
}
