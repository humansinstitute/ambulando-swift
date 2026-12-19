import Foundation

protocol LedgerAdmission: ManualRoutineDriver {
    func start(sourceID: String, inputs: Data, scheduledAt: Date?) async throws -> String
}

/// The executor can only inspect its pinned ledger or request admission.
/// Assignment, enrolment and device proofs never use this signing path.
enum LedgerQuery: Sendable {
    case inspect, binding, pending, read(String), deliver(String)
    case admit(trigger: String, source: String, inputs: Data, post: Bool? = nil)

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

    func inspect(_ response: RoutineObject, includeExpired: Bool = false) throws -> Head {
        guard let head = response["head"] as? RoutineObject, let id = head["id"] as? String,
              isLowercaseUUID(id), let intent = head["intent"] as? RoutineObject
        else { throw RoutineError.unsupportedAuthority }
        try checkPins(intent)
        switch intent["action"] as? String {
        case "assign", "complete": return .ready(previous: id)
        case "claim", "renew":
            guard let raw = head["expires_at"] as? String, let expiry = InstructionVerifier.parseISO8601(raw),
                  includeExpired || expiry > Date(), let occurrence = intent["occurrence_id"] as? String,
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

    func head(includeExpired: Bool = false) async throws -> RoutineAuthority.Head {
        try scope.checkBinding(await read(.binding), executorID: executorID)
        return try scope.inspect(await read(.inspect), includeExpired: includeExpired)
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
        guard case .ready = try await head() else { throw RoutineError.unsupportedAuthority }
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
                if receipt["claim_id"] is String { throw ScheduleRecovery.fenced }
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

/// One instance per run. Intermediate steps stay private until the single
/// signed completion commits their outputs (or terminal step failure) together.
actor LedgerRoutineDriver: LedgerAdmission, TriggerAdmission, RoutineActionDriver {
    typealias StepAgentHandler = @Sendable (RoutineDraft.Step, String, Data, String, String?) async throws -> RoutineResult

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
                  partial: String? = nil) throws {
        guard let answers, let text = result?.result ?? partial else { return }
        guard occurrence == self.occurrence else { throw RoutineError.unsupportedAuthority }
        try answers.save(.init(step: step, partial: result == nil, text: text, data: result?.data),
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

    deinit {
        renewalLoop?.cancel()
        renewing?.cancel()
    }

    var stagesCompletion: Bool { delivery != nil && answers != nil && store != nil }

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
        // A read spanning a renewal can see either head. Only compare
        // a stable snapshot, still requiring an exact event match.
        if let renewing { await renewing.value }
        let before = lease
        var head = try await ledger.head()
        if let renewing { await renewing.value }
        if lease != before { head = try await ledger.head() }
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
        if let sourceID { try journal?.update(sourceID, "running", occurrence: occurrence) }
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
                // Bound retry pressure when a renewal is refused or unavailable.
                if delay == 0 { try? await Task.sleep(for: .seconds(2)) }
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
                guard try await authority().authority == ledger.scope,
                      case .leased(let prior, _, _) = currentLease else { return }
                let consent = RoutineConsent(scope: ledger.scope, operation: .renew, occurrence: occurrence)
                let event = try? await ledger.transition(consent, currentLease, nil)
                try Task.checkCancellation()
                try ledger.scope.checkBinding(await ledger.read(.binding), executorID: ledger.executorID)
                let snapshot = try await ledger.read(.inspect)
                let refreshed = try ledger.scope.inspect(snapshot)
                guard case let .leased(previous, id, newExpires) = refreshed, id == occurrence,
                      newExpires > expires, previous != prior else { return }
                if let event {
                    guard let reply = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
                          reply["id"] as? String == previous else { return }
                } else {
                    // A lost acknowledgement is safe only for a verified direct successor.
                    guard let head = snapshot["head"] as? RoutineObject,
                          let intent = head["intent"] as? RoutineObject,
                          intent["action"] as? String == "renew", intent["previous_id"] as? String == prior
                    else { return }
                }
                self.acceptRenewedLease(refreshed, expected: currentLease)
            } catch {
                // Leave lease untouched; subsequent verify/checkLease fails closed if expired.
            }
        }
        renewing = task
        await task.value
        renewing = nil
    }

    private func acceptRenewedLease(_ refreshed: RoutineAuthority.Head, expected: RoutineAuthority.Head) {
        guard lease == expected else { return }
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
            return try await stepAgent(step, agent, inputs, occurrence, delivery?.scopeID)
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
        guard let liveLease = self.lease, case let .leased(previous, active, _) = liveLease, active == occurrence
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
            fields["outputs"] = RoutineObject()
            fields["outputs_omitted"] = true
            inline = Data(try routineJSON(fields).utf8)
        }
        if inline.count > 65536 {
            guard answers != nil else { throw RoutineError.writeUnconfirmed }
            let notice = "Full step output saved on the execution Mac. Open Recent Runs there."
            if fields["local_output"] == nil { fields["local_output"] = notice }
            var steps = fields["steps"] as? RoutineObject ?? [:]
            // Keep smaller results and the actual chat post whenever possible.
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
        guard try await ledger.head() == liveLease else { throw RoutineError.unsupportedAuthority }
        let consent = RoutineConsent(scope: scope, operation: .complete(resultSHA256: digest), occurrence: occurrence)
        if delivery?.enabled == true {
            guard let store else { throw RoutineError.writeUnconfirmed }
            try await DeliveryOutbox.shared.enqueue(item, store: store)
        }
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
        do {
            try await commitTerminalResult(fields, scope: scope, occurrence: occurrence)
        } catch {
            guard answers != nil, delivery != nil else { throw error }
            let failure = RoutineLaunchFailure(message: "Execution finished · Answer saved on this Mac · Sync unconfirmed. " + RoutineLaunchFailure.describe(error))
            if let sourceID { try journal?.update(sourceID, "pendingSync", error: failure) }
            throw failure
        }
    }

    func fail(_ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
              failure: RoutineStepFailure) async throws {
        guard !ended, scope == ledger.scope, let occurrence, sameOccurrence(lease)
        else { throw RoutineError.unsupportedAuthority }
        ended = true
        func buildFailurePayload() throws -> RoutineObject {
            var stepMap = RoutineObject()
            for (key, value) in outputs {
                stepMap[key] = try stepRecord(for: key, result: value)
            }
            var failedEntry: RoutineObject = [
                "state": "failed",
                "error": failure.message,
                "error_code": failure.code,
            ]
            failedEntry.merge(try trace(step)) { _, value in value }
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
        var payload = try buildFailurePayload()
        if failure.partial != nil, answers != nil {
            payload["local_output"] = "Partial answer saved on the execution Mac. Open Recent Runs there."
        }
        try await commitTerminalResult(payload, scope: scope, occurrence: occurrence)
    }

    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async {
        ended = true
        await stopHeartbeat()
    }
}
