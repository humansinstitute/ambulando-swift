import Foundation

/// What the owner session on this machine remembers across restarts: local Approve/Decline answers for creation and
/// promotion, and the trigger-consent assignments it already acted on. Keys are scoped by the caller (account, workspace).
public protocol AgentOwnerLedger: Sendable {
    func decision(_ key: String) -> Bool?
    func setDecision(_ key: String, approve: Bool)
    func acted(_ key: String) -> Bool
    func markActed(_ key: String)
}

/// In-memory ledger (tests and previews).
public final class AgentMemoryLedger: AgentOwnerLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var decisions: [String: Bool] = [:]
    private var actedKeys: Set<String> = []
    public init() {}
    public func decision(_ key: String) -> Bool? { lock.withLock { decisions[key] } }
    public func setDecision(_ key: String, approve: Bool) { lock.withLock { decisions[key] = approve } }
    public func acted(_ key: String) -> Bool { lock.withLock { actedKeys.contains(key) } }
    public func markActed(_ key: String) { _ = lock.withLock { actedKeys.insert(key) } }
}

/// A `UserDefaults` ledger. The suite is injected so tests never touch the app's own defaults.
public final class AgentDefaultsLedger: AgentOwnerLedger, @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    static let decisionsKey = "agents.definitions.decisions", actedKey = "agents.consents.acted"

    public init(_ defaults: UserDefaults) { self.defaults = defaults }

    public func decision(_ key: String) -> Bool? {
        lock.withLock { (defaults.dictionary(forKey: Self.decisionsKey) as? [String: Bool])?[key] }
    }

    public func setDecision(_ key: String, approve: Bool) {
        lock.withLock {
            var all = (defaults.dictionary(forKey: Self.decisionsKey) as? [String: Bool]) ?? [:]
            all[key] = approve
            defaults.set(all, forKey: Self.decisionsKey)
        }
    }

    public func acted(_ key: String) -> Bool { lock.withLock { (defaults.stringArray(forKey: Self.actedKey) ?? []).contains(key) } }

    public func markActed(_ key: String) {
        lock.withLock {
            var all = Set(defaults.stringArray(forKey: Self.actedKey) ?? [])
            all.insert(key)
            defaults.set(all.sorted(), forKey: Self.actedKey)
        }
    }
}

/// Local creation and promotion decisions through the ledger: an answer, once given, holds for that exact edition after
/// a restart. Unanswered editions are offered to the owner through `ask`.
public struct AgentLedgerApproval: AgentLocalApproval {
    let ledger: any AgentOwnerLedger
    let scope: String
    let ask: @Sendable (AgentEdition, AgentPortableSettings?) async -> Void

    public init(ledger: any AgentOwnerLedger, scope: String, ask: @escaping @Sendable (AgentEdition, AgentPortableSettings?) async -> Void) {
        self.ledger = ledger
        self.scope = scope
        self.ask = ask
    }

    public static func key(scope: String, editionId: String) -> String { scope + "|" + editionId.lowercased() }

    public func decision(for edition: AgentEdition, current: AgentPortableSettings?) async -> Bool? {
        if let decided = ledger.decision(Self.key(scope: scope, editionId: edition.id)) { return decided }
        await ask(edition, current)
        return nil
    }
}

/// Phase 3 (machine rule 5) on the assigned host. A candidate is one current execution assignment of this machine, read
/// by the caller through the existing execution checks; `enable` is the same schedule enable as the local one.
public struct AgentConsentCandidate: Sendable {
    public let assignment: RoutineTriggerConsent.Assignment
    public let enabled: @Sendable () async throws -> Bool
    public let enable: @Sendable () async throws -> Void

    public init(assignment: RoutineTriggerConsent.Assignment, enabled: @escaping @Sendable () async throws -> Bool,
                enable: @escaping @Sendable () async throws -> Void) {
        self.assignment = assignment
        self.enabled = enabled
        self.enable = enable
    }
}

public enum AgentOwnerConsents {
    public enum Outcome: Equatable, Sendable { case enabled, alreadyEnabled, alreadyActed, noConsent, failed }

    public static func key(scope: String, decisionId: String) -> String { scope + "|" + decisionId.lowercased() }

    /// Acts at most once per assignment (decision): a verified consent by the owner, or by a live delegate who is a current
    /// member and did not write the edition, enables the approved schedule instead of the local enable. Stopping it locally
    /// afterwards is never undone by the same consent. A failure leaves it pending for the next pass; nothing is relayed,
    /// assigned or signed here.
    public static func apply(_ consents: [RoutineTriggerConsent], candidates: [AgentConsentCandidate], ownerActorId: String,
                             grants: [AgentGrant], members: Set<String>?, ledger: any AgentOwnerLedger,
                             scope: String) async -> [String: Outcome] {
        var outcomes: [String: Outcome] = [:]
        for candidate in candidates {
            let decision = candidate.assignment.pins.decisionId
            let marker = key(scope: scope, decisionId: decision)
            if ledger.acted(marker) { outcomes[decision] = .alreadyActed; continue }
            guard let members, RoutineTriggerConsent.enabling(consents, assignment: candidate.assignment, ownerActorId: ownerActorId,
                                                              grants: grants, members: members) != nil
            else { outcomes[decision] = .noConsent; continue }
            do {
                if try await candidate.enabled() {
                    outcomes[decision] = .alreadyEnabled
                } else {
                    try await candidate.enable()
                    outcomes[decision] = .enabled
                }
                ledger.markActed(marker)
            } catch {
                outcomes[decision] = .failed
            }
        }
        return outcomes
    }
}
