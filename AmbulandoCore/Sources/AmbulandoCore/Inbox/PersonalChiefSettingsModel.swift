import Observation

/// Passive surfaces can observe a pending choice, but only Settings can resume it.
@MainActor @Observable
public final class PersonalChiefSettingsModel {
    private let sync: WorkspaceSync
    private let boundary: WorkspaceBoundary
    private let inbox: () -> PersonalInboxSender?
    private let isCurrent: () -> Bool

    public init(sync: WorkspaceSync, boundary: WorkspaceBoundary, inbox: @escaping () -> PersonalInboxSender?,
                isCurrent: @escaping () -> Bool) {
        self.sync = sync
        self.boundary = boundary
        self.inbox = inbox
        self.isCurrent = isCurrent
    }

    public private(set) var personal = PersonalInboxChiefOfStaff.none
    public private(set) var preference = AttentionPreferenceState()
    public private(set) var personalError: String?
    public private(set) var updatingPersonal = false

    public func reset() { personal = .none }

    public func refresh() async { await update(choice: nil, explicit: false) }
    public func save(_ choice: String) async { await update(choice: choice, explicit: true) }
    public func retry() async { await update(choice: nil, explicit: true) }

    private func update(choice: String?, explicit: Bool) async {
        guard isCurrent(), !updatingPersonal else { return }
        updatingPersonal = true
        defer { updatingPersonal = false }
        personalError = nil
        let expected = preference.rowVersion
        if choice != nil { personal = .none }
        do {
            let state = try await sync.personalChief(boundary, choice: choice, expected: expected, readOnly: !explicit,
                                                     settingsInbox: explicit ? inbox() : nil)
            if state.awaitingInboxUpdate { throw AttentionPreferenceError.pending }
            let resolved = try await sync.resolvedChief(boundary, state: state)
            guard isCurrent() else { return }
            preference = state
            personal = resolved
            if state.value != nil && !resolved.reconcile { personalError = "Agent unavailable. Choose another agent or remove the selection." }
        } catch {
            guard isCurrent() else { return }
            personal = .none
            personalError = error.localizedDescription
            preference = (try? await sync.cachedChief(boundary)) ?? .init()
        }
    }
}
