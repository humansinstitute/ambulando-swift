import CryptoKit
import Foundation

struct RoutineResult: Sendable, Equatable {
    let result: String
    var data: Data = Data("null".utf8)
    var files: [String] = []
    var dir: String?
    var stepDataRef: RoutineStepDataRef? = nil
    var repairAttempted: Bool = false

    func fields() throws -> RoutineObject {
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RoutineError.emptyReply }
        guard files.allSatisfy(isLowercaseUUID), dir.map(isLowercaseUUID) ?? true,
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
            [creator, grant, authority.decision, authority.binding].allSatisfy(isLowercaseUUID),
            authority.decision != version,
            grant == version || (isLowercaseUUID(reviewer) && creator != reviewer && reviewer == grantee), Set(plan.permissions).isSubset(of: supported)
        else { throw RoutineError.unsupportedAuthority }
    }
}

struct RoutineStepFailure: Error, LocalizedError, Sendable, Equatable {
    let step: String
    let code: String
    let message: String
    let fatalAuthority: Bool
    var partial: String? = nil
    var partialData: Data? = nil
    var stepDataRef: RoutineStepDataRef? = nil
    var validationErrors: [RoutineStepValidationError]? = nil
    var repairAttempted: Bool = false

    var errorDescription: String? { "\(step): \(message)" }

    static func classify(_ error: Error, step: String) -> Self {
        if error is CancellationError {
            return .init(step: step, code: "cancelled", message: "Cancelled before step completed.", fatalAuthority: true)
        }
        if let existing = error as? RoutineStepFailure {
            return Self(step: step, code: existing.code, message: existing.message,
                        fatalAuthority: existing.fatalAuthority, partial: existing.partial,
                        partialData: existing.partialData, stepDataRef: existing.stepDataRef,
                        validationErrors: existing.validationErrors, repairAttempted: existing.repairAttempted)
        }
        if let routine = error as? RoutineError {
            let fatal: Bool = switch routine {
            case .unsupportedAuthority, .writeUnconfirmed, .staleVersion: true
            case .storageUnavailable, .bindingUnavailable, .hostDisabled, .workerUnavailable, .modelUnavailable,
                 .invalidDefinition, .invalidDependency, .invalidMapping, .profileUnavailable, .invalidResult,
                 .emptyReply, .incompleteReply, .malformedReply: false
            }
            return .init(step: step, code: routine.rawValue,
                         message: SecretRedactor.redact(routine.localizedDescription), fatalAuthority: fatal)
        }
        if error is ScheduleRecovery {
            return .init(step: step, code: "schedule_recovery",
                         message: "Schedule occurrence already handled or fenced.", fatalAuthority: true)
        }
        let safe = SecretRedactor.redact(error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = safe.isEmpty ? "Step execution failed." : String(safe.prefix(1000))
        return .init(step: step, code: "step_failed", message: bounded, fatalAuthority: false)
    }
}

/// Every adapter must verify installation-bound authority. Never fall back to chat.
protocol ManualRoutineDriver: Sendable {
    func review() async throws -> RoutineReview
    // Atomically enforce current assignment, decision, run limit and occurrence
    // uniqueness. For schedules advance the durable cursor in this same operation.
    func begin(_ scope: RoutineAuthority, occurrence: String, inputs: Data, scheduledAt: Date?) async throws
    func claim(_ consent: RoutineConsent, step: String) async throws -> RoutineAuthority.Head
    func restrictedAgent(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, prompt: String, inputs: Data, permissions: [String]) async throws -> RoutineResult
    func runAgentStep(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: RoutineDraft.Step,
                      agent: String, inputs: Data, upstreamSteps: [String]) async throws -> RoutineResult
    func activeStart() async -> RoutineAuthority.Head?
    // Commit only against the same current startEvent. No automatic replay.
    func complete(
        _ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
        result: RoutineResult, finalOutputs: Data?) async throws
    func fail(
        _ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
        failure: RoutineStepFailure) async throws
    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async
}

extension ManualRoutineDriver {
    func runAgentStep(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: RoutineDraft.Step,
                      agent: String, inputs: Data, upstreamSteps: [String]) async throws -> RoutineResult {
        try await restrictedAgent(scope: scope, startEvent: startEvent, prompt: step.prompt,
                                  inputs: inputs, permissions: step.permissions)
    }

    func activeStart() async -> RoutineAuthority.Head? { nil }

    func fail(_ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
              failure: RoutineStepFailure) async throws {
        if case let .started(_, occurrence) = startEvent {
            await interrupted(scope, occurrence: occurrence, step: step)
        }
    }
}

private struct RoutineStepWrappedError: Error {
    let step: String
    let startEvent: RoutineAuthority.Head?
    let underlying: Error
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
                return ledger.supportsPerStepAgent || (step.permissions.isEmpty && step.provider == ledger.provider)
            }) else { throw RoutineError.unsupportedAuthority }
        }
        var results = [String: RoutineResult]()
        func mapped(_ mapping: [String: String], using completed: [String: RoutineResult]) throws -> Data {
            let fields: RoutineObject = try mapping.mapValues { path in
                let parts = path.components(separatedBy: ".")
                guard parts.count == 2 else { throw RoutineError.invalidMapping }
                let source = try parts[0] == "input" ? values : completed[parts[0]]?.fields()
                guard let value = source?[parts[1]] else { throw RoutineError.invalidMapping }
                return value
            }
            let data = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
            return data
        }
        @Sendable func verify() async throws {
            try Task.checkCancellation()
            try await driver.review().verify(plan, expected: scope, localDevice: localDevice)
        }
        @Sendable func checkStart(_ fallback: RoutineAuthority.Head, occurrence: String) async throws -> RoutineAuthority.Head {
            let live = await driver.activeStart() ?? fallback
            guard case .started(let previous, let active) = live,
                isLowercaseUUID(previous), active == occurrence
            else { throw RoutineError.unsupportedAuthority }
            return live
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

        var remaining = plan.order
        var inFlight = Set<String>()
        var latestStart: RoutineAuthority.Head?
        let ancestors = invocation?.ancestors ?? []

        do {
            return try await withThrowingTaskGroup(of: (String, RoutineResult, RoutineAuthority.Head).self) { group in
                func enqueueReady() throws {
                    let ready = remaining.filter { step in
                        !inFlight.contains(step.key) && step.dependencies.allSatisfy { results[$0] != nil }
                    }
                    for step in ready {
                        inFlight.insert(step.key)
                        let arguments: Data
                        do {
                            arguments = try mapped(step.inputs, using: results)
                        } catch {
                            throw RoutineStepWrappedError(step: step.key, startEvent: latestStart, underlying: error)
                        }
                        let items: [Data]?
                        if case .string(let path) = step.extraConfig?["for_each"] {
                            do { items = try Self.items(path, results: results) }
                            catch { throw RoutineStepWrappedError(step: step.key, startEvent: latestStart, underlying: error) }
                        } else { items = nil }
                        let stepAgent = plan.effectiveAgent(for: step)
                        group.addTask {
                            var claimedStart: RoutineAuthority.Head?
                            do {
                                let ticket = AgentCapacityPool.Ticket(
                                    lane: [
                                        scope.origin, scope.workspace, scope.app,
                                        stepAgent, scope.channel, scope.routine, occurrence, step.key,
                                    ], interactive: false,
                                    created: Date().timeIntervalSince1970)
                                let waiting = step.action?.kind == .trigger_routine || items != nil
                                if !waiting { try pool.submitRoutine(ticket, function: step.functionSource != nil) }
                                defer { if !waiting { pool.finish(ticket) } }
                                var permits = ticket.signal.stream.makeAsyncIterator()
                                if !waiting { guard await permits.next() != nil else { throw CancellationError() } }
                                try await verify()
                                let startEvent = try await driver.claim(
                                    .init(scope: scope, operation: .claim, occurrence: occurrence), step: step.key)
                                claimedStart = startEvent
                                try await verify()
                                let active = try await checkStart(startEvent, occurrence: occurrence)
                                claimedStart = active
                                await (driver as? LedgerRoutineDriver)?.executing(step.key, inputs: arguments)
                                let result: RoutineResult
                                if let items {
                                    result = try await Self.parallel(items, step: step.key) { index, item in
                                        let child = AgentCapacityPool.Ticket(lane: ticket.lane + [String(index)],
                                            interactive: false, created: Date().timeIntervalSince1970)
                                        try pool.submitRoutine(child)
                                        defer { pool.finish(child) }
                                        var permits = child.signal.stream.makeAsyncIterator()
                                        guard await permits.next() != nil else { throw CancellationError() }
                                        try await verify()
                                        let live = try await checkStart(active, occurrence: occurrence)
                                        var worker = step
                                        let value = String(decoding: item, as: UTF8.self)
                                        worker.prompt = step.prompt.contains("{{item}}")
                                            ? step.prompt.replacingOccurrences(of: "{{item}}", with: value)
                                            : step.prompt + "\nList item (JSON): " + value
                                        // Each session receives its item directly. Opening shared step-data
                                        // attempts under the same ledger step would race sibling sessions.
                                        return try await driver.runAgentStep(scope: scope, startEvent: live,
                                            step: worker, agent: stepAgent, inputs: arguments, upstreamSteps: [])
                                    }
                                } else if let action = step.action {
                                    result = try await perform(action, step: step.key, inputs: arguments, startEvent: active,
                                                               ancestors: ancestors, occurrence: occurrence)
                                } else if let source = step.functionSource {
                                    result = try await fx.execute(source, inputs: arguments, driver: driver,
                                        scope: scope, startEvent: active, step: step.key) {
                                        try await verify()
                                        _ = try await checkStart(active, occurrence: occurrence)
                                    }
                                } else {
                                    let producers = Set(plan.order.filter { $0.expectedData != nil }.map(\.key))
                                    let upstream = plan.transitiveDependencies(of: step.key).filter { producers.contains($0) }
                                    result = try await driver.runAgentStep(scope: scope, startEvent: active,
                                        step: step, agent: stepAgent, inputs: arguments, upstreamSteps: upstream)
                                }
                                await (driver as? LedgerRoutineDriver)?.finished(step.key)
                                _ = try result.fields()
                                try await (driver as? LedgerRoutineDriver)?.preserve(step.key, occurrence: occurrence, result: result)
                                let refreshed = await driver.activeStart() ?? active
                                return (step.key, result, refreshed)
                            } catch {
                                await (driver as? LedgerRoutineDriver)?.finished(step.key)
                                if let stepFailure = error as? RoutineStepFailure,
                                   stepFailure.partial != nil || stepFailure.partialData != nil {
                                    do {
                                        try await (driver as? LedgerRoutineDriver)?.preserve(
                                            step.key, occurrence: occurrence,
                                            partial: stepFailure.partial, partialData: stepFailure.partialData)
                                    } catch {
                                        throw RoutineStepWrappedError(step: step.key, startEvent: claimedStart, underlying: error)
                                    }
                                }
                                throw RoutineStepWrappedError(step: step.key, startEvent: claimedStart, underlying: error)
                            }
                        }
                    }
                }

                try enqueueReady()
                while !inFlight.isEmpty {
                    do {
                        guard let (stepKey, result, stepStart) = try await group.next() else { break }
                        inFlight.remove(stepKey)
                        remaining.removeAll { $0.key == stepKey }
                        results[stepKey] = result
                        latestStart = stepStart
                        do {
                            let final = try results.count == plan.order.count ? mapped(plan.draft.outputs, using: results) : nil
                            // Stage a finished answer before any fallible network checks.
                            // The ledger rechecks authority and the live startEvent before signing.
                            if let final, let ledger = driver as? LedgerRoutineDriver, await ledger.stagesCompletion {
                                try await ledger.complete(scope, startEvent: stepStart, step: stepKey, result: result, finalOutputs: final)
                                return final
                            }
                            try await verify()
                            let live = try await checkStart(stepStart, occurrence: occurrence)
                            latestStart = live
                            try await driver.complete(scope, startEvent: live, step: stepKey, result: result, finalOutputs: final)
                            if let final { return final }
                            try enqueueReady()
                        } catch {
                            throw RoutineStepWrappedError(step: stepKey, startEvent: latestStart, underlying: error)
                        }
                    } catch {
                        group.cancelAll()
                        while (try? await group.next()) != nil {}
                        throw error
                    }
                }
                throw RoutineError.invalidDefinition
            }
        } catch let wrapped as RoutineStepWrappedError {
            let failure = RoutineStepFailure.classify(wrapped.underlying, step: wrapped.step)
            let candidateStart = await driver.activeStart() ?? wrapped.startEvent ?? latestStart
            if !failure.fatalAuthority, let candidateStart {
                do {
                    try await verify()
                    let live = try await checkStart(candidateStart, occurrence: occurrence)
                    try await driver.fail(scope, startEvent: live, step: wrapped.step, failure: failure)
                } catch {
                    await driver.interrupted(scope, occurrence: occurrence, step: wrapped.step)
                }
            } else {
                await driver.interrupted(scope, occurrence: occurrence, step: wrapped.step)
            }
            throw wrapped.underlying
        }
    }
}

extension ManualRoutine {
    static func items(_ path: String, results: [String: RoutineResult]) throws -> [Data] {
        let parts = path.split(separator: ".", maxSplits: 1)
        guard let key = parts.first, let result = results[String(key)] else { throw RoutineError.invalidMapping }
        let root = try JSONSerialization.jsonObject(with: result.data, options: .fragmentsAllowed)
        let value: Any? = parts.count == 1 ? root : (root as? RoutineObject)?[String(parts[1])]
        guard let array = value as? [Any] else { throw RoutineError.invalidMapping }
        return try array.map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
    }

    static func parallel(_ items: [Data], step: String,
                         execute: @escaping @Sendable (Int, Data) async throws -> RoutineResult) async throws -> RoutineResult {
        try await withThrowingTaskGroup(of: (Int, RoutineResult).self) { group in
            var ordered = Array<RoutineResult?>(repeating: nil, count: items.count)
            var next = 0
            func enqueue() {
                let index = next
                next += 1
                group.addTask {
                    do {
                        let reply = try await execute(index, items[index])
                        _ = try reply.fields()
                        return (index, reply)
                    } catch {
                        let failure = RoutineStepFailure.classify(error, step: step)
                        guard !failure.fatalAuthority else { throw failure }
                        throw RoutineStepFailure(step: step, code: failure.code,
                            message: "Item \(index + 1) of \(items.count): \(failure.message)", fatalAuthority: false)
                    }
                }
            }
            // Limit waiting tasks even when an upstream list is very large.
            while next < min(items.count, 32) { enqueue() }
            while let (index, reply) = try await group.next() {
                ordered[index] = reply
                if next < items.count { enqueue() }
            }
            let replies = ordered.compactMap { $0 }
            let data = try JSONEncoder().encode(replies.map(\.result))
            return RoutineResult(result: String(decoding: data, as: UTF8.self), data: data,
                                 files: replies.flatMap(\.files))
        }
    }
}
