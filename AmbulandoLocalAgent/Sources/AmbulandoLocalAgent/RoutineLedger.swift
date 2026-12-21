import Foundation

protocol LedgerAdmission: ManualRoutineDriver {
    func start(sourceID: String, inputs: Data, scheduledAt: Date?) async throws -> String
}

/// The executor can only inspect its pinned ledger or request admission.
/// Assignment, enrolment and device proofs never use this signing path.
enum LedgerQuery: Sendable {
    case inspect, binding, pending, read(String), deliver(String)
    case admit(trigger: String, source: String, inputs: Data, post: Bool? = nil)
    case stepData(Data)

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
        case .deliver(let id):
            guard isLowercaseUUID(id) else { throw RoutineError.invalidDefinition }
            url.appendPathComponent("admission")
            fields["action"] = "deliver"
            fields["occurrence_id"] = id
        case let .admit(trigger, source, inputs, post):
            if let post { fields["post_to_chat"] = post }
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
        case .stepData(let payload):
            guard let extra = try JSONSerialization.jsonObject(with: payload) as? RoutineObject else {
                throw RoutineError.invalidDefinition
            }
            url.appendPathComponent("step-data")
            for (k, v) in extra { fields[k] = v }
            fields["channel_id"] = scope.channel
            fields["subject_id"] = scope.routine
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
            guard let occurrence = intent["occurrence_id"] as? String,
                  isLowercaseUUID(occurrence) else { throw RoutineError.unsupportedAuthority }
            return .started(previous: id, occurrence: occurrence)
        default: throw RoutineError.unsupportedAuthority
        }
    }
}

enum ScheduleRecovery: Error { case completed, alreadyStarted, fenced, paused }

struct RoutineLedger: Sendable {
    let scope: RoutineAuthority
    let executorID: String
    let query: @Sendable (LedgerQuery) async throws -> Data
    let transition: @Sendable (RoutineConsent, RoutineAuthority.Head, Data?) async throws -> Data

    var requestedOccurrence: String?
    var validateReplay: (@Sendable () async throws -> Void)?

    // Only a positive change of assignment retires a saved result. Transport
    // failures and incomplete responses leave the encrypted envelope queued.
    func superseded() async throws -> Bool {
        guard let head = try await read(.inspect)["head"] as? RoutineObject,
              let id = head["id"] as? String, isLowercaseUUID(id),
              let intent = head["intent"] as? RoutineObject,
              intent["subject_id"] as? String == scope.routine,
              intent["channel_id"] as? String == scope.channel
        else { throw RoutineError.writeUnconfirmed }
        if intent["action"] as? String == "cancel" { return true }
        guard let action = intent["action"] as? String, ["assign","claim","renew","complete"].contains(action),
              let decision = intent["decision_id"] as? String, isLowercaseUUID(decision),
              let version = intent["version_id"] as? String, isLowercaseUUID(version),
              let binding = intent["binding_id"] as? String, isLowercaseUUID(binding)
        else { throw RoutineError.writeUnconfirmed }
        return decision != scope.decision || version != scope.edition || binding != scope.binding
    }

    func read(_ action: LedgerQuery) async throws -> RoutineObject {
        guard let value = try JSONSerialization.jsonObject(with: await query(action)) as? RoutineObject
        else { throw RoutineError.writeUnconfirmed }
        return value
    }

    func head() async throws -> RoutineAuthority.Head {
        try scope.checkBinding(await read(.binding), executorID: executorID)
        return try scope.inspect(await read(.inspect))
    }

    // Another occurrence can start or finish while this one runs. Verify
    // current assignment pins first, then resolve this run's own start.
    func startForRun(_ occurrence: String) async throws -> RoutineAuthority.Head {
        let latest = try await head()
        if case .started(_, let active) = latest, active == occurrence { return latest }
        let receipt = try await read(.read(occurrence))
        guard let row = receipt["admission"] as? RoutineObject,
              row["workspace_id"] as? String == scope.workspace,
              row["app_npub"] as? String == scope.app,
              row["channel_id"] as? String == scope.channel,
              row["subject_id"] as? String == scope.routine,
              row["version_id"] as? String == scope.edition,
              row["decision_id"] as? String == scope.decision,
              row["occurrence_id"] as? String == occurrence,
              receipt["completion"] == nil || receipt["completion"] is NSNull,
              let id = receipt["start_id"] as? String, isLowercaseUUID(id)
        else { return .cancelled }
        return .started(previous: id, occurrence: occurrence)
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

    func admit(trigger: String, source: String, inputs: Data, post: Bool? = nil) async throws -> (id: String, scopeID: String?) {
        _ = try await head()
        if let requestedOccurrence {
            guard trigger == "manual", requestedOccurrence == source,
                  let rows = try await read(.pending)["pending"] as? [RoutineObject],
                  let row = rows.first(where: { $0["occurrence_id"] as? String == requestedOccurrence }),
                  let original = row["source_id"] as? String, isLowercaseUUID(original),
                  let post, row["post_to_chat"] as? Bool == post,
                  try validate(row, trigger: trigger, source: original, inputs: inputs) == requestedOccurrence
            else { throw RoutineError.unsupportedAuthority }
            return (requestedOccurrence, row["scope_id"] as? String)
        }
        if trigger != "api" {
            let reply = try await read(.admit(trigger: trigger, source: source, inputs: inputs, post: post))
            guard let id = reply["occurrence_id"] as? String,
                  isLowercaseUUID(id) else { throw RoutineError.writeUnconfirmed }
            let receipt = try await read(.read(id))
            guard let row = receipt["admission"] as? RoutineObject,
                  try validate(row, trigger: trigger, source: source, inputs: inputs) == id
            else { throw RoutineError.writeUnconfirmed }
            if let post, row["post_to_chat"] as? Bool != post { throw RoutineError.unsupportedAuthority }
            if trigger != "schedule", receipt["completion"] is String || receipt["claim_id"] is String {
                throw RoutineLaunchFailure(message: "This run already exists. Check Recent Runs.")
            }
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
                if receipt["claim_id"] is String { throw ScheduleRecovery.alreadyStarted }
            }
            return (id, row["scope_id"] as? String)
        }
        // An executor cannot substitute its own identity for the API caller.
        guard let rows = try await read(.pending)["pending"] as? [RoutineObject],
              let row = rows.first(where: { $0["source_id"] as? String == source && $0["kind"] as? String == "api" })
        else { throw RoutineError.unsupportedAuthority }
        return (try validate(row, trigger: trigger, source: source, inputs: inputs), row["scope_id"] as? String)
    }
}

extension RoutineLedger: RoutineStepDataClient {
    func openAttempt(occurrence: String, stepKey: String, agentNpub: String,
                     upstreamSteps: [String], repairOnly: Bool) async throws -> RoutineStepDataAttempt {
        let reqObj: RoutineObject = [
            "action": "open_attempt",
            "occurrence_id": occurrence,
            "step_key": stepKey,
            "agent_npub": agentNpub,
            "upstream_steps": upstreamSteps,
            "repair_only": repairOnly,
        ]
        let reply = try await read(.stepData(Data(try routineJSON(reqObj).utf8)))
        guard let attemptID = reply["attempt_id"] as? String, isLowercaseUUID(attemptID),
              let attemptNo = reply["attempt_no"] as? Int, attemptNo >= 1,
              let state = reply["state"] as? String,
              let curRev = reply["current_revision"] as? Int, curRev >= 0
        else { throw RoutineError.writeUnconfirmed }
        return RoutineStepDataAttempt(
            attemptID: attemptID,
            attemptNo: attemptNo,
            stepKey: stepKey,
            agentNpub: agentNpub,
            upstreamSteps: upstreamSteps,
            state: state,
            repairOnly: repairOnly,
            currentRevision: curRev
        )
    }

    func closeAttempt(occurrence: String, stepKey: String, attemptID: String, state: String) async throws {
        let reqObj: RoutineObject = [
            "action": "close_attempt",
            "occurrence_id": occurrence,
            "step_key": stepKey,
            "attempt_id": attemptID,
            "state": state,
        ]
        _ = try await read(.stepData(Data(try routineJSON(reqObj).utf8)))
    }

    func readStepData(occurrence: String, stepKey: String) async throws -> RoutineStepDataRecord {
        let reqObj: RoutineObject = [
            "action": "read",
            "occurrence_id": occurrence,
            "step_key": stepKey,
        ]
        let reply = try await read(.stepData(Data(try routineJSON(reqObj).utf8)))
        guard let found = reply["found"] as? Bool else { throw RoutineError.writeUnconfirmed }
        let revision = reply["revision"] as? Int ?? 0
        if !found {
            return RoutineStepDataRecord(
                found: false,
                revision: 0,
                attemptID: reply["attempt_id"] as? String,
                attemptNo: reply["attempt_no"] as? Int,
                attemptState: reply["attempt_state"] as? String,
                writerNpub: nil,
                data: Data("null".utf8),
                dataSHA256: nil,
                sizeBytes: 0,
                recordedAt: nil
            )
        }
        guard let canonical = reply["data_canonical"] as? String,
              let expectedHash = reply["data_sha256"] as? String,
              let attemptID = reply["attempt_id"] as? String, isLowercaseUUID(attemptID),
              let attemptNo = reply["attempt_no"] as? Int, attemptNo >= 1
        else { throw RoutineError.writeUnconfirmed }
        let bytes = Data(canonical.utf8)
        guard SHA256Hex.of(bytes) == expectedHash,
              (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) != nil else { throw RoutineError.writeUnconfirmed }
        return RoutineStepDataRecord(
            found: true,
            revision: revision,
            attemptID: attemptID,
            attemptNo: attemptNo,
            attemptState: reply["attempt_state"] as? String,
            writerNpub: reply["writer_npub"] as? String,
            data: bytes,
            dataSHA256: expectedHash,
            sizeBytes: reply["size_bytes"] as? Int ?? bytes.count,
            recordedAt: reply["recorded_at"] as? String
        )
    }
}

/// One instance per run. Intermediate steps stay private until the single
/// signed completion commits their outputs (or terminal step failure) together.
actor LedgerRoutineDriver: LedgerAdmission, TriggerAdmission, RoutineActionDriver {
    typealias StepAgentHandler = @Sendable (RoutineDraft.Step, String, Data, String, String?, [String]) async throws -> RoutineResult
    typealias LegacyStepAgentHandler = @Sendable (RoutineDraft.Step, String, Data, String, String?) async throws -> RoutineResult

    let ledger: RoutineLedger
    let authority: @Sendable () async throws -> RoutineReview
    let provider: String?
    let supportsPerStepAgent: Bool
    private let legacyAgent: (@Sendable (String, Data) async throws -> RoutineResult)?
    private let stepAgent: StepAgentHandler?
    let actions: (any RoutineActionDriver)?
    private var occurrence: String?
    private var startEvent: RoutineAuthority.Head?
    private var claiming: Task<RoutineAuthority.Head, Error>?
    private var outputs: [String: RoutineResult] = [:]
    private var stepAgents: [String: String] = [:]
    private var delivery: RoutineDelivery?
    private var store: LocalAgentSecretStore?
    private var journal: AttemptJournal?
    private var sourceID: String?
    private var timings = [String: (inputs: Data, start: Date, finish: Date?)]()

    private var answers: RoutineAnswers?

    func configure(delivery: RoutineDelivery?, store: LocalAgentSecretStore, journal: AttemptJournal?,
                   answers: RoutineAnswers? = nil) {
        self.answers = answers ?? journal.map { RoutineAnswers(directory: $0.directory) }
        self.delivery = delivery
        self.store = store
        self.journal = journal
    }

    func executing(_ step: String, inputs: Data) {
        timings[step] = (inputs, Date(), nil)
    }

    func preserve(_ step: String, occurrence: String, result: RoutineResult? = nil,
                  partial: String? = nil, partialData: Data? = nil) throws {
        guard let answers else { return }
        let text = result?.result ?? partial ?? (partialData != nil ? "" : nil)
        guard let text else { return }
        guard occurrence == self.occurrence else { throw RoutineError.unsupportedAuthority }
        try answers.save(.init(step: step, partial: result == nil, text: text, data: result?.data ?? partialData),
                         occurrence: occurrence)
    }

    func finished(_ step: String) { timings[step]?.finish = Date() }

    private func trace(_ key: String) throws -> RoutineObject {
        guard let timing = timings[key] else { return [:] }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var entry: RoutineObject = ["started_at": formatter.string(from: timing.start),
                                    "finished_at": formatter.string(from: timing.finish ?? Date())]
        entry["inputs"] = try JSONSerialization.jsonObject(with: timing.inputs)
        return entry
    }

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

    init(ledger: RoutineLedger, authority: @escaping @Sendable () async throws -> RoutineReview,
         actions: (any RoutineActionDriver)? = nil,
         stepAgent: @escaping LegacyStepAgentHandler) {
        self.ledger = ledger
        self.authority = authority
        self.actions = actions
        self.provider = nil
        self.supportsPerStepAgent = true
        self.legacyAgent = nil
        self.stepAgent = { step, agent, inputs, occurrence, scopeID, _ in
            try await stepAgent(step, agent, inputs, occurrence, scopeID)
        }
    }

    var stagesCompletion: Bool { delivery != nil && answers != nil && store != nil }

    func activeStart() -> RoutineAuthority.Head? { startEvent }

    private func sameOccurrence(_ candidate: RoutineAuthority.Head) -> Bool {
        guard case let .started(_, active) = startEvent,
              case let .started(_, requested) = candidate,
              let occurrence, active == occurrence, requested == occurrence
        else { return false }
        return true
    }

    func review() async throws -> RoutineReview {
        guard !ended else { throw RoutineError.unsupportedAuthority }
        let review = try await authority()
        guard review.authority == ledger.scope else { throw RoutineError.unsupportedAuthority }
        if let startEvent, let occurrence {
            guard try await ledger.startForRun(occurrence) == startEvent else { throw RoutineError.unsupportedAuthority }
        } else { _ = try await ledger.head() }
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
        sourceID = source
        let direct = kind == "manual" || kind == "schedule"
        if !direct { delivery = nil; journal = nil }
        let (id, scopeID) = try await ledger.admit(trigger: kind, source: source, inputs: inputs, post: delivery?.enabled)
        if delivery != nil {
            guard let scopeID, isLowercaseUUID(scopeID), delivery?.scopeID == nil || delivery?.scopeID == scopeID
            else { throw RoutineError.staleVersion }
            delivery?.scopeID = scopeID
        }
        try journal?.update(source, "starting", occurrence: id)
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
        if let startEvent { return startEvent }
        if let pending = claiming { return try await pending.value }
        let task = Task<RoutineAuthority.Head, Error> {
            let head = try await ledger.head()
            let predecessor: String
            switch head {
            case .ready(let id), .started(let id, _): predecessor = id
            default: throw RoutineError.unsupportedAuthority
            }
            let event = try await ledger.transition(consent, .ready(previous: predecessor), nil)
            let active = try await ledger.startForRun(consent.occurrence)
            guard case let .started(previous, id) = active, id == occurrence,
                  let reply = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
                  reply["id"] as? String == previous else { throw RoutineError.writeUnconfirmed }
            return active
        }
        claiming = task
        defer { claiming = nil }
        let active = try await task.value
        startEvent = active
        if let sourceID { try journal?.update(sourceID, "running", occurrence: occurrence) }
        return active
    }

    func restrictedAgent(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) async throws -> RoutineResult {
        guard permissions.isEmpty, scope == ledger.scope, sameOccurrence(startEvent), !ended,
              let legacyAgent
        else { throw RoutineError.unsupportedAuthority }
        return try await legacyAgent(prompt, inputs)
    }

    func runAgentStep(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: RoutineDraft.Step,
                      agent: String, inputs: Data, upstreamSteps: [String]) async throws -> RoutineResult {
        guard step.permissions.isEmpty, scope == ledger.scope, sameOccurrence(startEvent), !ended,
              let occurrence
        else { throw RoutineError.unsupportedAuthority }
        stepAgents[step.key] = agent
        if let stepAgent {
            return try await stepAgent(step, agent, inputs, occurrence, delivery?.scopeID, upstreamSteps)
        }
        guard let legacyAgent else { throw RoutineError.unsupportedAuthority }
        return try await legacyAgent(step.prompt, inputs)
    }

    func read(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
              inputs: Data) async throws -> (target: String, revision: Int, result: RoutineResult) {
        guard let actions, scope == ledger.scope, sameOccurrence(startEvent), !ended,
              let live = self.startEvent else { throw RoutineError.unsupportedAuthority }
        return try await actions.read(action, scope: scope, startEvent: live, inputs: inputs)
    }

    func child(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
               step: String) async throws -> (engine: ManualRoutine, edition: Data) {
        guard let actions, scope == ledger.scope, sameOccurrence(startEvent), !ended,
              let live = self.startEvent else { throw RoutineError.unsupportedAuthority }
        return try await actions.child(action, scope: scope, startEvent: live, step: step)
    }

    private func commitTerminalResult(_ fields: RoutineObject, scope: RoutineAuthority,
                                      occurrence: String) async throws {
        guard let liveStart = self.startEvent, case let .started(previous, active) = liveStart, active == occurrence
        else { throw RoutineError.unsupportedAuthority }
        var fields = fields
        if let delivery {
            fields["scope_id"] = delivery.scopeID
            fields["output_step_id"] = delivery.output
            fields["post_to_chat"] = delivery.enabled
            if delivery.enabled {
                fields["delivery"] = try delivery.message(result: delivery.output.flatMap { outputs[$0]?.result },
                                                          failed: fields["state"] as? String == "failed")
            }
        }
        var inline = Data(try routineJSON(fields).utf8)
        if inline.count > 65536 {
            // Structured data already persisted durably in NStack (`execution/step-data`)
            // can be omitted from the 64 KiB completion summary without losing it.
            var steps = fields["steps"] as? RoutineObject ?? [:]
            let durableKeys = steps.keys.filter { key in
                guard let entry = steps[key] as? RoutineObject,
                      let ref = entry["step_data"] as? RoutineObject,
                      ref["stored_in_nstack"] as? Bool == true else { return false }
                return entry["data"] != nil
            }
            for key in durableKeys.sorted(by: { (outputs[$0]?.data.count ?? 0) > (outputs[$1]?.data.count ?? 0) }) {
                guard var entry = steps[key] as? RoutineObject else { continue }
                entry["data"] = nil
                entry["data_omitted"] = true
                steps[key] = entry
                fields["steps"] = steps
                inline = Data(try routineJSON(fields).utf8)
                if inline.count <= 65536 { break }
            }
        }
        // Drop duplicated mappings before moving any answer out of the
        // signed envelope. These are transport decisions, never step limits.
        if inline.count > 65536 {
            var steps = fields["steps"] as? RoutineObject ?? [:]
            for key in steps.keys {
                guard var entry = steps[key] as? RoutineObject else { continue }
                if entry.removeValue(forKey: "inputs") != nil { entry["inputs_omitted"] = true }
                steps[key] = entry
            }
            fields["steps"] = steps
            inline = Data(try routineJSON(fields).utf8)
        }
        if inline.count > 65536 {
            fields["outputs"] = RoutineObject()
            fields["outputs_omitted"] = true
            inline = Data(try routineJSON(fields).utf8)
        }
        if inline.count > 65536, let failed = fields["failed_step"] as? String,
           var steps = fields["steps"] as? RoutineObject, var entry = steps[failed] as? RoutineObject {
            if entry.removeValue(forKey: "validation_errors") != nil { entry["validation_errors_truncated"] = true }
            entry["result"] = nil
            entry["details_omitted"] = true
            steps[failed] = entry
            fields["steps"] = steps
            inline = Data(try routineJSON(fields).utf8)
        }
        if inline.count > 65536 {
            guard answers != nil else { throw RoutineError.writeUnconfirmed }
            let notice = "Full step output saved on the execution Mac. Open Recent Runs there."
            if fields["local_output"] == nil { fields["local_output"] = notice }
            var steps = fields["steps"] as? RoutineObject ?? [:]
            // Keep smaller results, durable NStack step_data pointers, and the actual chat post whenever possible.
            let sizes = outputs.mapValues { $0.result.utf8.count + $0.data.count }
            for key in sizes.keys.sorted(by: { sizes[$0]! > sizes[$1]! }) {
                guard var entry = steps[key] as? RoutineObject else { continue }
                entry["result"] = nil
                entry["data"] = nil
                entry["details_omitted"] = true
                steps[key] = entry
                fields["steps"] = steps
                if key == delivery?.output, let delivery, delivery.enabled,
                   fields["state"] as? String == "succeeded", let result = outputs[key]?.result,
                   result.utf8.count > RoutineDelivery.postBytes {
                    fields["delivery"] = try delivery.message(result: notice, failed: false)
                }
                inline = Data(try routineJSON(fields).utf8)
                if inline.count <= 65536 { break }
            }
        }
        guard inline.count <= 65536 else { throw RoutineError.invalidResult }
        let digest = SHA256Hex.of(inline)
        let item = PendingDelivery(scope: scope, occurrence: occurrence, digest: digest)
        if fields["state"] as? String == "succeeded", let store, let answers, let delivery {
            let pending = PendingDelivery(scope: scope, occurrence: occurrence, digest: digest,
                                          inline: inline, previous: previous, post: delivery.enabled)
            try answers.mark(occurrence, .pendingSync)
            try await DeliveryOutbox.shared.enqueue(pending, store: store)
            guard try await authority().authority == scope else { throw RoutineError.unsupportedAuthority }
            try await DeliveryOutbox.shared.flush(pending, ledger: ledger, store: store,
                                                   answers: answers, initial: true)
            return
        }
        _ = try await ledger.head()
        let consent = RoutineConsent(scope: scope, operation: .complete(resultSHA256: digest), occurrence: occurrence)
        if delivery?.enabled == true {
            guard let store else { throw RoutineError.writeUnconfirmed }
            try await DeliveryOutbox.shared.enqueue(item, store: store)
        }
        // A dropped reply may still mean success. Reconcile once, never resend.
        do { _ = try await ledger.transition(consent, liveStart, inline) }
        catch { try Task.checkCancellation() }
        let receipt = try await ledger.read(.read(occurrence))
        guard let event = receipt["completion"] as? String, isLowercaseUUID(event),
              let intent = receipt["intent"] as? RoutineObject, intent["action"] as? String == "complete",
              intent["occurrence_id"] as? String == occurrence, intent["result_sha256"] as? String == digest,
              let stored = receipt["result"] as? RoutineObject, Data(try routineJSON(stored).utf8) == inline
        else { throw RoutineError.writeUnconfirmed }
        try scope.checkPins(intent)
        if delivery?.enabled == true, let store {
            // A delivery error leaves the encrypted outbox intact. Never replay the run.
            try? await DeliveryOutbox.shared.flush(item, ledger: ledger, store: store)
        }
    }

    private func stepRecord(for key: String, result: RoutineResult) throws -> RoutineObject {
        var entry = try result.fields()
        entry.merge(try trace(key)) { _, value in value }
        entry["state"] = "succeeded"
        if let agent = stepAgents[key] { entry["agent"] = agent }
        if let ref = result.stepDataRef { entry["step_data"] = ref.toRoutineObject() }
        if result.repairAttempted { entry["repair_attempted"] = true }
        return entry
    }

    func complete(_ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
                  result: RoutineResult, finalOutputs: Data?) async throws {
        guard !ended, scope == ledger.scope, let occurrence, sameOccurrence(startEvent), outputs[step] == nil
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
        do {
            try await commitTerminalResult(fields, scope: scope, occurrence: occurrence)
        } catch {
            guard answers != nil, delivery != nil else { throw error }
            let failure = RoutineLaunchFailure(message: "Execution finished · Answer saved on this Mac · Sync unconfirmed. " + RoutineLaunchFailure.describe(error))
            if let sourceID { try journal?.update(sourceID, "pendingSync", error: failure) }
            throw failure
        }
    }

    func fail(_ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
              failure: RoutineStepFailure) async throws {
        guard !ended, scope == ledger.scope, let occurrence, sameOccurrence(startEvent)
        else { throw RoutineError.unsupportedAuthority }
        ended = true
        func buildFailurePayload() throws -> RoutineObject {
            var stepMap = RoutineObject()
            for (key, value) in outputs {
                stepMap[key] = try stepRecord(for: key, result: value)
            }
            var failedEntry: RoutineObject = [
                "state": "failed",
                "error": String(decoding: failure.message.utf8.prefix(2000), as: UTF8.self),
                "error_code": failure.code,
            ]
            if let partial = failure.partial, !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                failedEntry["result"] = String(partial.prefix(4000))
            }
            if let ref = failure.stepDataRef {
                failedEntry["step_data"] = ref.toRoutineObject()
            }
            if let errors = failure.validationErrors, !errors.isEmpty {
                failedEntry["validation_errors"] = errors.prefix(25).map { $0.toRoutineObject() }
                failedEntry["validation_error_count"] = errors.count
                if errors.count > 25 { failedEntry["validation_errors_truncated"] = true }
            }
            if failure.repairAttempted {
                failedEntry["repair_attempted"] = true
            }
            failedEntry.merge(try trace(step)) { _, value in value }
            if let agent = stepAgents[step] { failedEntry["agent"] = agent }
            stepMap[step] = failedEntry
            return [
                "state": "failed",
                "error": String(decoding: failure.message.utf8.prefix(2000), as: UTF8.self),
                "error_code": failure.code,
                "failed_step": step,
                "outputs": RoutineObject(),
                "steps": stepMap,
            ]
        }
        var payload = try buildFailurePayload()
        if failure.partial != nil, answers != nil {
            payload["local_output"] = "Partial answer saved on the execution Mac. Open Recent Runs there."
        }
        try await commitTerminalResult(payload, scope: scope, occurrence: occurrence)
    }

    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async {
        ended = true
    }
}
