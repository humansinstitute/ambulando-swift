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

enum ScheduleRecovery: Error { case completed, fenced }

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
/// signed completion commits their outputs together.
actor LedgerRoutineDriver: LedgerAdmission, TriggerAdmission, RoutineActionDriver {
    let ledger: RoutineLedger
    let authority: @Sendable () async throws -> RoutineReview
    let provider: String?
    let agent: @Sendable (String, Data) async throws -> RoutineResult
    let actions: (any RoutineActionDriver)?
    private var occurrence: String?
    private var lease: RoutineAuthority.Head?
    private var outputs: [String: RoutineResult] = [:]
    private var started = false
    private var ended = false

    init(ledger: RoutineLedger, authority: @escaping @Sendable () async throws -> RoutineReview,
         actions: (any RoutineActionDriver)? = nil,
         provider: String?, agent: @escaping @Sendable (String, Data) async throws -> RoutineResult) {
        self.ledger = ledger
        self.authority = authority
        self.actions = actions
        self.provider = provider
        self.agent = agent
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
        let head = try await ledger.head()
        guard case .ready = head else { throw RoutineError.unsupportedAuthority }
        let event = try await ledger.transition(consent, head, nil)
        let active = try await ledger.head()
        guard case let .leased(previous, id, _) = active, id == occurrence,
              let reply = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
              reply["id"] as? String == previous else { throw RoutineError.writeUnconfirmed }
        lease = active
        return active
    }

    func restrictedAgent(scope: RoutineAuthority, lease: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) async throws -> RoutineResult {
        guard permissions.isEmpty, scope == ledger.scope, self.lease == lease, !ended
        else { throw RoutineError.unsupportedAuthority }
        return try await agent(prompt, inputs)
    }

    func read(_ action: RoutineAction, scope: RoutineAuthority, lease: RoutineAuthority.Head,
              inputs: Data) async throws -> (target: String, revision: Int, result: RoutineResult) {
        guard let actions, scope == ledger.scope, self.lease == lease, !ended else { throw RoutineError.unsupportedAuthority }
        return try await actions.read(action, scope: scope, lease: lease, inputs: inputs)
    }

    func child(_ action: RoutineAction, scope: RoutineAuthority, lease: RoutineAuthority.Head,
               step: String) async throws -> (engine: ManualRoutine, edition: Data) {
        guard let actions, scope == ledger.scope, self.lease == lease, !ended else { throw RoutineError.unsupportedAuthority }
        return try await actions.child(action, scope: scope, lease: lease, step: step)
    }

    func complete(_ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
                  result: RoutineResult, finalOutputs: Data?) async throws {
        guard !ended, scope == ledger.scope, let occurrence, self.lease == lease, outputs[step] == nil
        else { throw RoutineError.unsupportedAuthority }
        outputs[step] = result
        guard let finalOutputs else { return }
        ended = true
        let fields: RoutineObject = ["outputs": try JSONSerialization.jsonObject(with: finalOutputs),
                                     "steps": try outputs.mapValues { try $0.fields() }]
        let inline = Data(try routineJSON(fields).utf8)
        guard inline.count <= 65536, try await ledger.head() == lease else { throw RoutineError.invalidResult }
        let digest = SHA256Hex.of(inline)
        let consent = RoutineConsent(scope: scope, operation: .complete(resultSHA256: digest), occurrence: occurrence)
        // A dropped reply may still mean success. Reconcile once, never resend.
        do { _ = try await ledger.transition(consent, lease, inline) }
        catch { try Task.checkCancellation() }
        let receipt = try await ledger.read(.read(occurrence))
        guard let event = receipt["completion"] as? String, isLowercaseUUID(event),
              let intent = receipt["intent"] as? RoutineObject, intent["action"] as? String == "complete",
              intent["occurrence_id"] as? String == occurrence, intent["result_sha256"] as? String == digest,
              let stored = receipt["result"] as? RoutineObject, Data(try routineJSON(stored).utf8) == inline
        else { throw RoutineError.writeUnconfirmed }
        try scope.checkPins(intent)
    }

    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) { ended = true }
}
