import CryptoKit
import Foundation

struct RoutineResult: Sendable, Equatable {
    let result: String
    var data: Data = Data("null".utf8)
    var files: [String] = []
    var dir: String?

    func fields() throws -> RoutineObject {
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            result.utf16.count <= 32768, data.count <= 32768,
            files.allSatisfy(isLowercaseUUID), dir.map(isLowercaseUUID) ?? true,
            let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        else { throw RoutineError.invalidResult }
        return ["result": result, "data": value, "files": files, "dir": dir as Any? ?? NSNull()]
    }
}

/// The trusted adapter must return only live, same-scope records and a
/// verified installation binding. A channel writer's job rows cannot do this.
struct RoutineReview: Sendable {
    let authority: RoutineAuthority
    let device, creator, reviewer, grantee: String
    let version, grant, digest: String
    let supported: Set<String>

    func verify(_ plan: RoutinePlan, expected: RoutineAuthority, localDevice: String) throws {
        guard plan.proposed, authority == expected, authority.executor == plan.agent,
            authority.owner != authority.executor,
            NostrKeys.isValidNpub(authority.owner), NostrKeys.isValidNpub(authority.app),
            NostrKeys.isValidNpub(authority.service), isLowercaseUUID(authority.workspace),
            let url = URL(string: authority.origin), url.scheme == "https",
            try AgentSigningPolicy.normalizedOrigin(url) == authority.origin,
            let point = Data(hexString: authority.installation), SHA256Hex.of(point) == authority.fingerprint,
            (authority.suite == InstallationChallenge.suite && (try? P256.Signing.PublicKey(x963Representation: point)) != nil)
                || (authority.suite == RoutineMachine.suite && point.count == 32 && point.hexString == authority.installation),
            authority.channel == plan.channel,
            authority.routine == plan.routine, authority.edition == plan.version,
            version == plan.version, grant == authority.grant, digest == authority.snapshot,
            try plan.digest() == digest, device == localDevice, device == plan.draft.device,
            [creator, reviewer, grant, authority.decision, authority.binding].allSatisfy(isLowercaseUUID),
            creator != reviewer, reviewer == grantee, Set(plan.permissions).isSubset(of: supported)
        else { throw RoutineError.unsupportedAuthority }
    }
}

/// Every adapter must verify installation-bound authority. Never fall back to chat.
protocol ManualRoutineDriver: Sendable {
    func review() async throws -> RoutineReview
    // Atomically enforce current assignment, decision, run limit and occurrence
    // uniqueness. For schedules advance the durable cursor in this same operation.
    func begin(_ scope: RoutineAuthority, occurrence: String, inputs: Data, scheduledAt: Date?) async throws
    func claim(_ consent: RoutineConsent, step: String) async throws -> RoutineAuthority.Head
    func restrictedAgent(scope: RoutineAuthority, lease: RoutineAuthority.Head, prompt: String, inputs: Data, permissions: [String]) async throws -> RoutineResult
    // Commit only against the same current lease. No automatic replay.
    func complete(
        _ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
        result: RoutineResult, finalOutputs: Data?) async throws
    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async
}

struct ManualRoutine: Sendable {
    let pool: AgentCapacityPool
    let driver: any ManualRoutineDriver
    let scope: RoutineAuthority
    let localDevice: String
    var fx = FxWorker()

    func run(edition: Data, occurrence: String, inputs: Data, scheduledAt: Date? = nil,
             invocation: RoutineInvocation? = nil) async throws -> Data {
        let plan = try RoutinePlan(edition: edition, scope: scope)
        guard isLowercaseUUID(occurrence), inputs.count <= 16384,
            let values = try JSONSerialization.jsonObject(with: inputs) as? RoutineObject,
            Set(values.keys) == Set(plan.draft.inputs)
        else { throw RoutineError.invalidMapping }
        if let invocation {
            guard scheduledAt == nil, inputs == invocation.inputs,
                  try invocation.occurrence(plan: plan, expected: scope, machine: localDevice) == occurrence,
                  let adapter = driver as? any TriggerAdmission
            else { throw RoutineError.unsupportedAuthority }
            try await adapter.verify(invocation)
        }
        if let ledger = driver as? LedgerRoutineDriver {
            guard plan.order.allSatisfy({ step in
                if step.functionSource != nil || step.action != nil { return true }
                return step.permissions.isEmpty && step.provider == ledger.provider
            }) else { throw RoutineError.unsupportedAuthority }
        }
        var results = [String: RoutineResult]()
        func mapped(_ mapping: [String: String]) throws -> Data {
            let fields: RoutineObject = try mapping.mapValues { path in
                let parts = path.components(separatedBy: ".")
                guard parts.count == 2 else { throw RoutineError.invalidMapping }
                let source = try parts[0] == "input" ? values : results[parts[0]]?.fields()
                guard let value = source?[parts[1]] else { throw RoutineError.invalidMapping }
                return value
            }
            let data = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
            guard data.count <= 65536 else { throw RoutineError.invalidMapping }
            return data
        }
        func verify() async throws {
            try Task.checkCancellation()
            try await driver.review().verify(plan, expected: scope, localDevice: localDevice)
        }
        try await verify()
        let key = [scope.origin, scope.service, scope.workspace, scope.app, scope.channel, scope.routine]
        try pool.reserveRun(key, maximum: plan.draft.schedule?.runs ?? 1)
        defer { pool.releaseRun(key) }
        let sourceID = occurrence
        let occurrence: String
        if let invocation, let adapter = driver as? any TriggerAdmission {
            occurrence = try await adapter.admit(invocation, occurrence: sourceID)
        } else if let adapter = driver as? any LedgerAdmission {
            occurrence = try await adapter.start(sourceID: sourceID, inputs: inputs, scheduledAt: scheduledAt)
        } else {
            occurrence = sourceID
            try await driver.begin(scope, occurrence: occurrence, inputs: inputs, scheduledAt: scheduledAt)
        }
        guard isLowercaseUUID(occurrence) else { throw RoutineError.unsupportedAuthority }
        for step in plan.order {
            do {
                let arguments = try mapped(step.inputs)
                let ticket = AgentCapacityPool.Ticket(
                    lane: [
                        scope.origin, scope.workspace, scope.app,
                        scope.executor, scope.channel, scope.routine, occurrence,
                    ], interactive: false,
                    created: Date().timeIntervalSince1970)
                let waiting = step.action?.kind == .trigger_routine
                if !waiting { try pool.submitRoutine(ticket, function: step.functionSource != nil) }
                defer { if !waiting { pool.finish(ticket) } }
                var permits = ticket.signal.stream.makeAsyncIterator()
                if !waiting { guard await permits.next() != nil else { throw CancellationError() } }
                try await verify()
                let lease = try await driver.claim(
                    .init(scope: scope, operation: .claim, occurrence: occurrence), step: step.key)
                func checkLease() throws {
                    guard case .leased(let previous, let active, let expires) = lease,
                        isLowercaseUUID(previous), active == occurrence,
                        expires > Int64(Date().timeIntervalSince1970)
                    else { throw RoutineError.unsupportedAuthority }
                }
                try await verify()
                try checkLease()
                let result: RoutineResult
                if let action = step.action {
                    result = try await perform(action, step: step.key, inputs: arguments, lease: lease,
                                               ancestors: invocation?.ancestors ?? [], occurrence: occurrence)
                } else if let source = step.functionSource {
                    result = try await fx.execute(source, inputs: arguments, driver: driver,
                        scope: scope, lease: lease, step: step.key) {
                        try await verify()
                        try checkLease()
                    }
                } else {
                    result = try await driver.restrictedAgent(scope: scope, lease: lease,
                        prompt: step.prompt, inputs: arguments, permissions: step.permissions)
                }
                _ = try result.fields()
                results[step.key] = result
                let final = try results.count == plan.order.count ? mapped(plan.draft.outputs) : nil
                try await verify()
                try checkLease()
                try await driver.complete(scope, lease: lease, step: step.key, result: result, finalOutputs: final)
                if let final { return final }
            } catch {
                await driver.interrupted(scope, occurrence: occurrence, step: step.key)
                throw error
            }
        }
        throw RoutineError.invalidDefinition
    }
}
