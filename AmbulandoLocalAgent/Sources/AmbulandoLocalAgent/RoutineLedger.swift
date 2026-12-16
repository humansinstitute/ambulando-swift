import Foundation

protocol LedgerAdmission: ManualRoutineDriver {
    func start(sourceID: String, inputs: Data, scheduledAt: Date?) async throws -> String
}

/// The executor can only inspect its pinned ledger or request admission.
/// Assignment, enrolment and device proofs never use this signing path.
enum LedgerQuery: Sendable {
    case inspect, binding, pending, read(String)
    case admit(trigger: String, source: String, inputs: Data)

    func request(_ scope: RoutineAuthority) throws -> (URL, Data) {
        guard let origin = URL(string: scope.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == scope.origin,
              [scope.workspace, scope.channel, scope.routine, scope.binding, scope.edition].allSatisfy(isLowercaseUUID),
              NostrKeys.isValidNpub(scope.app)
        else { throw RoutineError.unsupportedAuthority }
        var url = origin.appendingPathComponent("api/v5/workspaces/\(scope.workspace)/apps/\(scope.app)/execution")
        var fields: RoutineObject = ["channel_id": scope.channel, "subject_id": scope.routine]
        switch self {
        case .inspect:
            fields["action"] = "inspect"
            fields = ["intent": fields]
        case .binding:
            fields = ["intent": ["action": "binding", "channel_id": scope.channel, "binding_id": scope.binding]]
        case .pending:
            url.appendPathComponent("admission")
            fields["action"] = "pending"
        case .read(let id):
            guard isLowercaseUUID(id) else { throw RoutineError.invalidDefinition }
            url.appendPathComponent("admission")
            fields["action"] = "read"
            fields["occurrence_id"] = id
        case let .admit(trigger, source, inputs):
            guard ["manual","schedule","nstack_event","routine"].contains(trigger),
                  isLowercaseUUID(source), inputs.count <= 16384,
                  let object = try JSONSerialization.jsonObject(with: inputs) as? RoutineObject
            else { throw RoutineError.invalidDefinition }
            url.appendPathComponent("admission")
            fields["action"] = "admit"
            fields["trigger_key"] = trigger
            fields["source_id"] = source
            fields["version_id"] = scope.edition
            fields["inputs"] = object
        }
        return (url, Data(try routineJSON(fields).utf8))
    }
}

extension RoutineAuthority {
    func checkBinding(_ response: RoutineObject, executorID: String) throws {
        guard isLowercaseUUID(executorID), response["executor_id"] as? String == executorID,
              response["channel_id"] as? String == channel, response["action"] as? String == "enroll",
              response["binding_id"] as? String == binding, response["public_key"] as? String == installation,
              [InstallationChallenge.suite, RoutineMachine.suite].contains(suite), response["device_suite"] as? String == suite,
              response["verified_fingerprint"] as? String == fingerprint
        else { throw RoutineError.unsupportedAuthority }
    }

    func checkPins(_ intent: RoutineObject) throws {
        let pins = ["channel_id": channel, "subject_id": routine, "subject_field": "routine_id",
                    "binding_id": binding, "family": "routine_decisions", "decision_id": decision,
                    "version_id": edition, "grant_id": grant, "payload_sha256": snapshot]
        guard pins.allSatisfy({ intent[$0.key] as? String == $0.value })
        else { throw RoutineError.unsupportedAuthority }
    }

    func inspect(_ response: RoutineObject) throws -> Head {
        guard let head = response["head"] as? RoutineObject, let id = head["id"] as? String,
              isLowercaseUUID(id), let intent = head["intent"] as? RoutineObject
        else { throw RoutineError.unsupportedAuthority }
        try checkPins(intent)
        switch intent["action"] as? String {
        case "assign", "complete": return .ready(previous: id)
        case "claim", "renew":
            guard let raw = head["expires_at"] as? String, let expiry = InstructionVerifier.parseISO8601(raw),
                  expiry > Date(), let occurrence = intent["occurrence_id"] as? String,
                  isLowercaseUUID(occurrence) else { throw RoutineError.unsupportedAuthority }
            return .leased(previous: id, occurrence: occurrence, expires: Int64(expiry.timeIntervalSince1970))
        default: throw RoutineError.unsupportedAuthority
        }
    }
}

enum ScheduleRecovery: Error { case completed, fenced, paused }

struct RoutineLedger: Sendable {
    let scope: RoutineAuthority
    let executorID: String
    let query: @Sendable (LedgerQuery) async throws -> Data
    let transition: @Sendable (RoutineConsent, RoutineAuthority.Head, Data?) async throws -> Data

    func read(_ action: LedgerQuery) async throws -> RoutineObject {
        guard let value = try JSONSerialization.jsonObject(with: await query(action)) as? RoutineObject
        else { throw RoutineError.writeUnconfirmed }
        return value
    }

    func head() async throws -> RoutineAuthority.Head {
        try scope.checkBinding(await read(.binding), executorID: executorID)
        return try scope.inspect(await read(.inspect))
    }

    func validate(_ row: RoutineObject, trigger: String, source: String, inputs: Data) throws -> String {
        guard row["workspace_id"] as? String == scope.workspace, row["channel_id"] as? String == scope.channel,
              row["app_npub"] as? String == scope.app, row["subject_id"] as? String == scope.routine,
              row["version_id"] as? String == scope.edition, row["decision_id"] as? String == scope.decision,
              row["kind"] as? String == trigger, row["trigger_key"] as? String == trigger,
              row["source_id"] as? String == source, let id = row["occurrence_id"] as? String, isLowercaseUUID(id),
              let value = row["inputs"] as? RoutineObject,
              try routineJSON(value) == routineJSON(JSONSerialization.jsonObject(with: inputs))
        else { throw RoutineError.unsupportedAuthority }
        return id
    }

    func admit(trigger: String, source: String, inputs: Data) async throws -> String {
        guard case .ready = try await head() else { throw RoutineError.unsupportedAuthority }
        if trigger != "api" {
            let reply = try await read(.admit(trigger: trigger, source: source, inputs: inputs))
            guard let id = reply["occurrence_id"] as? String,
                  isLowercaseUUID(id) else { throw RoutineError.writeUnconfirmed }
            let receipt = try await read(.read(id))
            guard let row = receipt["admission"] as? RoutineObject,
                  try validate(row, trigger: trigger, source: source, inputs: inputs) == id
            else { throw RoutineError.writeUnconfirmed }
            if trigger == "schedule" {
                if let event = receipt["completion"] as? String {
                    guard isLowercaseUUID(event), let intent = receipt["intent"] as? RoutineObject,
                          intent["action"] as? String == "complete", intent["occurrence_id"] as? String == id,
                          let result = receipt["result"] as? RoutineObject,
                          SHA256Hex.of(Data(try routineJSON(result).utf8)) == intent["result_sha256"] as? String
                    else { throw ScheduleRecovery.fenced }
                    try scope.checkPins(intent)
                    throw ScheduleRecovery.completed
                }
                if receipt["claim_id"] is String { throw ScheduleRecovery.fenced }
            }
            return id
        }
        // An executor cannot substitute its own identity for the API caller.
        guard let rows = try await read(.pending)["pending"] as? [RoutineObject],
              let row = rows.first(where: { $0["source_id"] as? String == source && $0["kind"] as? String == "api" })
        else { throw RoutineError.unsupportedAuthority }
        return try validate(row, trigger: trigger, source: source, inputs: inputs)
    }
}

/// One instance per run. Intermediate steps stay private until the single
/// signed completion commits their outputs (or terminal step failure) together.
actor LedgerRoutineDriver: LedgerAdmission, TriggerAdmission, RoutineActionDriver {
    typealias StepAgentHandler = @Sendable (RoutineDraft.Step, String, Data, String) async throws -> RoutineResult

    let ledger: RoutineLedger
    let authority: @Sendable () async throws -> RoutineReview
    let provider: String?
    let supportsPerStepAgent: Bool
    private let legacyAgent: (@Sendable (String, Data) async throws -> RoutineResult)?
    private let stepAgent: StepAgentHandler?
    let actions: (any RoutineActionDriver)?
    private var occurrence: String?
    private var lease: RoutineAuthority.Head?
    private var claiming: Task<RoutineAuthority.Head, Error>?
    private var renewing: Task<Void, Never>?
    private var renewalLoop: Task<Void, Never>?
    private var outputs: [String: RoutineResult] = [:]
    private var stepAgents: [String: String] = [:]
    private var started = false
    private var ended = false

    init(ledger: RoutineLedger, authority: @escaping @Sendable () async throws -> RoutineReview,
         actions: (any RoutineActionDriver)? = nil,
         provider: String?, agent: @escaping @Sendable (String, Data) async throws -> RoutineResult) {
        self.ledger = ledger
        self.authority = authority
        self.actions = actions
        self.provider = provider
        self.supportsPerStepAgent = false
        self.legacyAgent = agent
        self.stepAgent = nil
    }

    init(ledger: RoutineLedger, authority: @escaping @Sendable () async throws -> RoutineReview,
         actions: (any RoutineActionDriver)? = nil,
         stepAgent: @escaping StepAgentHandler) {
        self.ledger = ledger
        self.authority = authority
        self.actions = actions
        self.provider = nil
        self.supportsPerStepAgent = true
        self.legacyAgent = nil
        self.stepAgent = stepAgent
    }

    deinit {
        renewalLoop?.cancel()
        renewing?.cancel()
    }

    func activeLease() -> RoutineAuthority.Head? { lease }

    private func sameOccurrence(_ candidate: RoutineAuthority.Head) -> Bool {
        guard case let .leased(_, active, _) = lease,
              case let .leased(_, requested, _) = candidate,
              let occurrence, active == occurrence, requested == occurrence
        else { return false }
        return true
    }

    func review() async throws -> RoutineReview {
        guard !ended else { throw RoutineError.unsupportedAuthority }
        let review = try await authority()
        guard review.authority == ledger.scope else { throw RoutineError.unsupportedAuthority }
        let head = try await ledger.head()
        if let lease {
            guard head == lease else { throw RoutineError.unsupportedAuthority }
        } else if case .ready = head {} else { throw RoutineError.unsupportedAuthority }
        return review
    }

    func begin(_ scope: RoutineAuthority, occurrence: String, inputs: Data, scheduledAt: Date?) throws {
        throw RoutineError.unsupportedAuthority
    }

    func start(sourceID: String, inputs: Data, scheduledAt: Date?) async throws -> String {
        try await reserve(scheduledAt == nil ? "manual" : "schedule", sourceID, inputs)
    }

    private func reserve(_ kind: String, _ source: String, _ inputs: Data) async throws -> String {
        guard !started, !ended else { throw RoutineError.unsupportedAuthority }
        started = true
        let id = try await ledger.admit(trigger: kind, source: source, inputs: inputs)
        occurrence = id
        return id
    }

    func verify(_ invocation: RoutineInvocation) async throws {
        guard invocation.scope == ledger.scope else { throw RoutineError.unsupportedAuthority }
        if invocation.kind == .api {
            guard let rows = try await ledger.read(.pending)["pending"] as? [RoutineObject],
                  rows.contains(where: { $0["source_id"] as? String == invocation.event &&
                      $0["actor_id"] as? String == invocation.source && $0["kind"] as? String == "api" })
            else { throw RoutineError.unsupportedAuthority }
        }
    }

    func admit(_ invocation: RoutineInvocation, occurrence: String) async throws -> String {
        try await verify(invocation)
        return try await reserve(invocation.kind.rawValue, invocation.event, invocation.inputs)
    }

    func claim(_ consent: RoutineConsent, step: String) async throws -> RoutineAuthority.Head {
        guard consent.scope == ledger.scope, consent.occurrence == occurrence,
              consent.operation == .claim, !ended else { throw RoutineError.unsupportedAuthority }
        if let lease { return lease }
        if let pending = claiming { return try await pending.value }
        let task = Task<RoutineAuthority.Head, Error> {
            let head = try await ledger.head()
            guard case .ready = head else { throw RoutineError.unsupportedAuthority }
            let event = try await ledger.transition(consent, head, nil)
            let active = try await ledger.head()
            guard case let .leased(previous, id, _) = active, id == occurrence,
                  let reply = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
                  reply["id"] as? String == previous else { throw RoutineError.writeUnconfirmed }
            return active
        }
        claiming = task
        defer { claiming = nil }
        let active = try await task.value
        lease = active
        startLeaseHeartbeat()
        return active
    }

    private func startLeaseHeartbeat() {
        guard renewalLoop == nil else { return }
        renewalLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = await self.nextRenewalDelay()
                guard let delay else { return }
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                await self.renewIfNeeded()
            }
        }
    }

    private func nextRenewalDelay() -> Int64? {
        guard !ended, case let .leased(_, _, expires) = lease else { return nil }
        let remaining = expires - Int64(Date().timeIntervalSince1970)
        guard remaining > 0 else { return nil }
        return remaining > 45 ? min(remaining - 45, 10) : 0
    }

    private func renewIfNeeded() async {
        guard !ended, renewing == nil, let occurrence, case let .leased(_, active, expires) = lease,
              active == occurrence else { return }
        let remaining = expires - Int64(Date().timeIntervalSince1970)
        guard remaining > 0, remaining <= 45 else { return }
        let currentLease = lease!
        let task = Task<Void, Never> { [ledger, authority] in
            do {
                _ = try await authority()
                let consent = RoutineConsent(scope: ledger.scope, operation: .renew, occurrence: occurrence)
                let event = try await ledger.transition(consent, currentLease, nil)
                let refreshed = try await ledger.head()
                if case let .leased(previous, id, newExpires) = refreshed, id == occurrence,
                   newExpires > expires,
                   let reply = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
                   reply["id"] as? String == previous {
                    self.acceptRenewedLease(refreshed, expected: currentLease)
                }
            } catch {
                // Leave lease untouched; subsequent verify/checkLease fails closed if expired.
            }
        }
        renewing = task
        await task.value
        renewing = nil
    }

    private func acceptRenewedLease(_ refreshed: RoutineAuthority.Head, expected: RoutineAuthority.Head) {
        guard !ended, lease == expected else { return }
        lease = refreshed
    }

    func restrictedAgent(scope: RoutineAuthority, lease: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) async throws -> RoutineResult {
        guard permissions.isEmpty, scope == ledger.scope, sameOccurrence(lease), !ended,
              let legacyAgent
        else { throw RoutineError.unsupportedAuthority }
        return try await legacyAgent(prompt, inputs)
    }

    func runAgentStep(scope: RoutineAuthority, lease: RoutineAuthority.Head, step: RoutineDraft.Step,
                      agent: String, inputs: Data) async throws -> RoutineResult {
        guard step.permissions.isEmpty, scope == ledger.scope, sameOccurrence(lease), !ended,
              let occurrence
        else { throw RoutineError.unsupportedAuthority }
        stepAgents[step.key] = agent
        if let stepAgent {
            return try await stepAgent(step, agent, inputs, occurrence)
        }
        guard let legacyAgent else { throw RoutineError.unsupportedAuthority }
        return try await legacyAgent(step.prompt, inputs)
    }

    func read(_ action: RoutineAction, scope: RoutineAuthority, lease: RoutineAuthority.Head,
              inputs: Data) async throws -> (target: String, revision: Int, result: RoutineResult) {
        guard let actions, scope == ledger.scope, sameOccurrence(lease), !ended,
              let live = self.lease else { throw RoutineError.unsupportedAuthority }
        return try await actions.read(action, scope: scope, lease: live, inputs: inputs)
    }

    func child(_ action: RoutineAction, scope: RoutineAuthority, lease: RoutineAuthority.Head,
               step: String) async throws -> (engine: ManualRoutine, edition: Data) {
        guard let actions, scope == ledger.scope, sameOccurrence(lease), !ended,
              let live = self.lease else { throw RoutineError.unsupportedAuthority }
        return try await actions.child(action, scope: scope, lease: live, step: step)
    }

    private func stopHeartbeat() async {
        renewalLoop?.cancel()
        renewalLoop = nil
        if let pending = renewing {
            await pending.value
            renewing = nil
        }
    }

    private func commitTerminalResult(_ fields: RoutineObject, scope: RoutineAuthority,
                                      occurrence: String) async throws {
        await stopHeartbeat()
        guard let liveLease = self.lease, case let .leased(_, active, _) = liveLease, active == occurrence
        else { throw RoutineError.unsupportedAuthority }
        let inline = Data(try routineJSON(fields).utf8)
        guard inline.count <= 65536, try await ledger.head() == liveLease else { throw RoutineError.invalidResult }
        let digest = SHA256Hex.of(inline)
        let consent = RoutineConsent(scope: scope, operation: .complete(resultSHA256: digest), occurrence: occurrence)
        // A dropped reply may still mean success. Reconcile once, never resend.
        do { _ = try await ledger.transition(consent, liveLease, inline) }
        catch { try Task.checkCancellation() }
        let receipt = try await ledger.read(.read(occurrence))
        guard let event = receipt["completion"] as? String, isLowercaseUUID(event),
              let intent = receipt["intent"] as? RoutineObject, intent["action"] as? String == "complete",
              intent["occurrence_id"] as? String == occurrence, intent["result_sha256"] as? String == digest,
              let stored = receipt["result"] as? RoutineObject, Data(try routineJSON(stored).utf8) == inline
        else { throw RoutineError.writeUnconfirmed }
        try scope.checkPins(intent)
    }

    private func stepRecord(for key: String, result: RoutineResult, compact: Bool = false) throws -> RoutineObject {
        var entry = try result.fields()
        entry["state"] = "succeeded"
        if let agent = stepAgents[key] { entry["agent"] = agent }
        if compact {
            if let text = entry["result"] as? String, text.count > 1024 {
                entry["result"] = String(text.prefix(1020)) + "…"
            }
            entry["data"] = NSNull()
        }
        return entry
    }

    func complete(_ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
                  result: RoutineResult, finalOutputs: Data?) async throws {
        guard !ended, scope == ledger.scope, let occurrence, sameOccurrence(lease), outputs[step] == nil
        else { throw RoutineError.unsupportedAuthority }
        outputs[step] = result
        guard let finalOutputs else { return }
        ended = true
        var stepMap = RoutineObject()
        for (key, value) in outputs {
            stepMap[key] = try stepRecord(for: key, result: value)
        }
        let fields: RoutineObject = [
            "state": "succeeded",
            "outputs": try JSONSerialization.jsonObject(with: finalOutputs),
            "steps": stepMap,
        ]
        try await commitTerminalResult(fields, scope: scope, occurrence: occurrence)
    }

    func fail(_ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
              failure: RoutineStepFailure) async throws {
        guard !ended, scope == ledger.scope, let occurrence, sameOccurrence(lease)
        else { throw RoutineError.unsupportedAuthority }
        ended = true
        func buildFailurePayload(compact: Bool) throws -> RoutineObject {
            var stepMap = RoutineObject()
            for (key, value) in outputs {
                stepMap[key] = try stepRecord(for: key, result: value, compact: compact)
            }
            var failedEntry: RoutineObject = [
                "state": "failed",
                "error": failure.message,
                "error_code": failure.code,
            ]
            if let agent = stepAgents[step] { failedEntry["agent"] = agent }
            stepMap[step] = failedEntry
            return [
                "state": "failed",
                "error": failure.message,
                "error_code": failure.code,
                "failed_step": step,
                "outputs": RoutineObject(),
                "steps": stepMap,
            ]
        }
        var payload = try buildFailurePayload(compact: false)
        if Data(try routineJSON(payload).utf8).count > 65536 {
            payload = try buildFailurePayload(compact: true)
        }
        if Data(try routineJSON(payload).utf8).count > 65536 {
            // Preserve the failed step error even if dozens of prior steps existed.
            payload = [
                "state": "failed",
                "error": String(failure.message.prefix(1000)),
                "error_code": failure.code,
                "failed_step": step,
                "outputs": RoutineObject(),
                "steps": [step: ["state": "failed", "error": String(failure.message.prefix(1000)), "error_code": failure.code] as RoutineObject] as RoutineObject,
            ]
        }
        try await commitTerminalResult(payload, scope: scope, occurrence: occurrence)
    }

    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async {
        ended = true
        await stopHeartbeat()
    }
}
