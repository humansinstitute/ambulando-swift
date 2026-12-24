import Foundation
import Darwin
import CryptoKit

/// An explicit one-run request from the signed Mac client. No caller-specified
/// URLs beyond the enrolled origin, signing templates, or installation secrets.
public struct RoutineLaunch: Codable, Sendable {
    let scope: RoutineAuthority
    let creator, reviewer: String
    var source: String
    let edition, inputs: Data
    var trigger: String
    let sourceSubject: String?
    let sourceVersion: String?
    var slot: Date?
    public var scopeID: String?
    public var postToChat: Bool?
    public var requestedOccurrence: String?
    public var outputStepID: String?
    public var children: [RoutineLaunch] = []

    public init(origin: String, service: String, workspace: String, app: String, channel: String,
                owner: String, executor: String, point: String, fingerprint: String, routine: String,
                binding: String, decision: String, version: String, grant: String, digest: String,
                creator: String, reviewer: String, edition: Data, inputs: Data, source: String,
                trigger: String = "manual", subject: String? = nil, sourceVersion: String? = nil, slot: Date? = nil,
                workspaceDevice: Bool = false) {
        self.scope = RoutineAuthority(origin: origin, service: service, workspace: workspace, app: app,
            channel: channel, owner: owner, executor: executor, installation: point, suite: point.count == 64 ? RoutineMachine.suite : InstallationChallenge.suite,
            fingerprint: fingerprint, routine: routine, binding: binding, decision: decision,
            edition: version, grant: grant, snapshot: digest, workspaceDevice: workspaceDevice ? true : nil)
        self.creator = creator
        self.reviewer = reviewer
        self.edition = edition
        self.inputs = inputs
        self.source = source
        self.trigger = trigger
        self.sourceSubject = subject
        self.sourceVersion = sourceVersion
        self.slot = slot
    }

    var review: RoutineReview {
        RoutineReview(authority: scope, device: scope.binding, creator: creator, reviewer: reviewer,
            grantee: reviewer, version: scope.edition, grant: scope.grant, digest: scope.snapshot,
            supported: ["document.read","html_artefact.read","file_data.read","napplet.read","routine.invoke"])
    }

    func graph() throws -> [String: RoutineAuthority] {
        var verified = [String: RoutineAuthority]()
        func visit(_ node: RoutineLaunch, depth: Int) throws {
            let plan = try node.validate()
            let steps = plan.order.compactMap(\.action).filter { $0.kind == .trigger_routine }
            guard depth < 8, verified.count < 16, verified[node.scope.routine] == nil,
                  steps.count == node.children.count,
                  node.scope.origin == scope.origin, node.scope.service == scope.service,
                  node.scope.workspace == scope.workspace, node.scope.app == scope.app,
                  node.scope.channel == scope.channel, node.scope.executor == scope.executor,
                  node.scope.binding == scope.binding, node.scope.owner == scope.owner,
                  node.scope.workspaceDevice == scope.workspaceDevice, node.scope.installation == scope.installation
            else { throw RoutineError.invalidDependency }
            verified[node.scope.routine] = node.scope
            for (step, child) in zip(steps, node.children) {
                guard step.target == child.scope.routine, step.edition == child.scope.edition,
                      step.digest == child.scope.snapshot,
                      try child.validate().number == step.revision,
                      try child.validate().draft.triggers?.contains(where: {
                          $0.kind == .routine && $0.source == node.scope.routine
                      }) == true else { throw RoutineError.invalidDependency }
                try visit(child, depth: depth + 1)
            }
        }
        try visit(self, depth: 0)
        return verified
    }

    static func requireActive(_ state: String, queuedManual: Bool = false) throws {
        guard state == "active" || (state == "paused" && queuedManual) else { throw ScheduleRecovery.paused }
    }

    func validate() throws -> RoutinePlan {
        let plan = try RoutinePlan(edition: edition, scope: scope)
        try review.verify(plan, expected: scope, localDevice: scope.binding)
        guard isLowercaseUUID(source), inputs.count <= 16384,
              plan.order.allSatisfy({ $0.functionSource == nil || $0.permissions.isEmpty }),
              ["manual", "schedule", "api", "nstack_event"].contains(trigger),
              (trigger == "schedule") == (slot != nil), slot == nil || plan.draft.schedule != nil
        else { throw RoutineError.unsupportedAuthority }
        return plan
    }
}

struct RoutineFrame: Codable {
    var deleteAnswerBoundary: [String]?
    var deleteAnswerOccurrence: String?
    var retryBoundary: [String]?
    var retryOccurrence: String?
    var manualReceipt: String?
    var ownerManual: RoutineLaunch?
    var freshSchedule: RoutineLaunch?
    var scheduleKey: String?
    var enable: Bool?
    var fingerprintOnly: Bool?
    var enrolledOnly: Bool?
    var missingKey: Bool?
    var revokedFingerprint: String?
    var workspaceEnrollment: WorkspaceDeviceEnrollment?
    var modelReport: WorkspaceModelReport?
    var enrollment: RoutineEnrollment?
    var request: RoutineLaunch?
    var intent: [String: String]?
    var timestamp: Int64?
    var nonce: String?
    var signature: Data?
    var failure: String?
    var output: Data?
}

struct RoutinePipe: InstallationProver, Sendable {
    let fd: Int32
    // Only authenticated manual executions can outlast the bootstrap timeout.
    // Cancellation still shuts down the descriptor and wakes recv.
    func awaitManualRun() throws {
        var timeout = timeval()
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw AgentKeyChannel.Failure.unavailable }
    }

    func write(_ frame: RoutineFrame) throws {
        let data = try JSONEncoder().encode(frame)
        guard data.count <= UInt32.max, frame.output != nil || data.count <= 524288 else { throw RoutineError.invalidMapping }
        var size = UInt32(data.count).bigEndian
        let bytes = withUnsafeBytes(of: &size) { Data($0) } + data
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < bytes.count {
                let n = send(fd, buffer.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                guard n > 0 else { throw RoutineError.writeUnconfirmed }
                offset += n
            }
        }
    }

    func read(reply: Bool = false) throws -> RoutineFrame {
        func receive(_ count: Int) throws -> Data {
            var bytes = Data(count: count)
            guard bytes.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, count, MSG_WAITALL) }) == count
            else { throw RoutineError.writeUnconfirmed }
            return bytes
        }
        let count = Int(try receive(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard count > 0, reply || count <= 524288 else { throw RoutineError.invalidDefinition }
        return try JSONDecoder().decode(RoutineFrame.self, from: receive(count))
    }

    func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void) throws -> Data {
        try recheck()
        try write(.init(intent: challenge.intent, timestamp: challenge.timestamp, nonce: challenge.nonce))
        guard let signature = try read().signature else { throw RoutineError.unsupportedAuthority }
        try recheck()
        return signature
    }
}

extension LocalAgentRegistry {
    public func listenForRoutines() throws {
        let host = Bundle.main.bundleURL
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.agent-host" else { throw AgentKeyChannel.Failure.unavailable }
        let app = host.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let peer = app.appendingPathComponent("Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc")
        let listener = try AgentKeyChannel.socketAt(hostRoot, server: true, name: "routine.sock")
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        DispatchQueue.global(qos: .utility).async {
            defer { close(listener) }
            let slots = DispatchSemaphore(value: 8)
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    fputs("AmbulandoAgentHost: Routine listener stopped. Reopen Ambulando and enable Agents.\n", stderr)
                    return
                }
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                guard slots.wait(timeout: .now()) == .success else { close(fd); continue }
                DispatchQueue.global(qos: .utility).async {
                    let pipe = RoutinePipe(fd: fd)
                    do {
                        let desktop = (try? AgentKeyChannel.authenticate(fd, expected: app)) != nil
                        if !desktop { try AgentKeyChannel.authenticate(fd, expected: peer) }
                        let frame = try pipe.read()
                        Task {
                            defer { close(fd); slots.signal() }
                            do {
                                let output = try await self.handleRoutine(frame, desktop: desktop, pipe: pipe)
                                try pipe.write(.init(output: output))
                            } catch {
                                try? pipe.write(.init(failure: RoutineLaunchFailure.describe(error)))
                            }
                        }
                    } catch { close(fd); slots.signal() }
                }
            }
        }
    }

    private func handleRoutine(_ frame: RoutineFrame, desktop: Bool, pipe: RoutinePipe) async throws -> Data {
        if desktop {
            if let boundary = frame.deleteAnswerBoundary {
                guard boundary.count == 8, let occurrence = frame.deleteAnswerOccurrence, isLowercaseUUID(occurrence)
                else { throw RoutineError.writeUnconfirmed }
                let journal = try AttemptJournal(root: AttemptJournal.root(), boundary: boundary)
                try await DeliveryOutbox.shared.deleteAnswers(occurrence, journal: journal, store: secretStore)
                return Data([1])
            }
            if let boundary = frame.retryBoundary, let occurrence = frame.retryOccurrence {
                let items = try await DeliveryOutbox.shared.pending(secretStore).filter {
                    let s = $0.scope
                    return $0.occurrence == occurrence &&
                        [s.origin, s.service, s.workspace, s.app, s.owner, s.channel, s.routine, s.edition] == boundary
                }
                guard items.count == 1, let item = items.first else {
                    throw RoutineLaunchFailure(message: "No matching queued result. Refresh Recent Runs.")
                }
                try await retryDelivery(item)
                return Data([1])
            }
            if let content = frame.manualReceipt {
                return try RoutineMachine(store: secretStore).manualReceipt(content)
            }
            if let launch = frame.ownerManual {
                let machine = try RoutineMachine(store: secretStore)
                guard launch.trigger == "manual", launch.scope.workspaceDevice == true,
                      launch.scope.fingerprint == machine.fingerprint,
                      launch.scope.installation == machine.publicKey,
                      launch.scope.grant == launch.scope.edition,
                      launch.scope.decision == launch.scope.routine else { throw RoutineError.unsupportedAuthority }
                let journal = try AttemptJournal(root: hostRoot, scope: launch.scope)
                return try await journal.perform(launch.source, retryPending: false) {
                    try await journal.runOnHost(launch.source) {
                        try await self.executeLocalRoutine(launch, previousVersion: 0) { !Task.isCancelled }
                    }
                }
            }
            if let launch = frame.freshSchedule {
                try await startDesktopSchedule(launch)
                return Data([5])
            }
            if let key = frame.scheduleKey, frame.enable != true {
                return try updateSchedule(key: key, enable: frame.enable, request: nil)
            }
            if frame.enrolledOnly == true {
                return Data(try (RoutineMachine.enrolledFingerprint(in: secretStore) ?? "").utf8)
            }
            if frame.missingKey == true {
                return Data(try (RoutineMachine.missingFingerprint(in: secretStore) ?? "").utf8)
            }
            if let revoked = frame.revokedFingerprint {
                return Data(try RoutineMachine.replaceMissing(in: secretStore, revoked: revoked).fingerprint.utf8)
            }
            if let report = frame.modelReport { return try await reportModels(report) }
            let machine = try RoutineMachine(store: secretStore)
            if frame.fingerprintOnly == true { return Data(machine.fingerprint.utf8) }
            if let request = frame.workspaceEnrollment { return try machine.enrollWorkspace(request) }
            if let enrollment = frame.enrollment { return try machine.enroll(enrollment) }
            guard let scope = frame.request?.scope, scope.suite == RoutineMachine.suite,
                  scope.installation == machine.publicKey, scope.fingerprint == machine.fingerprint
            else { throw RoutineError.unsupportedAuthority }
            if let key = frame.scheduleKey {
                return try updateSchedule(key: key, enable: true, request: frame.request)
            }
        } else {
            guard frame.request?.scope.suite == InstallationChallenge.suite else { throw RoutineError.unsupportedAuthority }
        }
        guard let request = frame.request else { throw RoutineError.invalidDefinition }
        // Claim every desktop source on the host, including watched events.
        // No desktop write to the host directory is needed or permitted.
        let journal = try AttemptJournal(root: hostRoot, scope: request.scope)
        return try await journal.perform(request.source, retryPending: request.requestedOccurrence != nil) {
            try await journal.runOnHost(request.source) {
                try await self.executeRoutine(request, pipe: pipe)
            }
        }
    }

    private func prepareRoutine(_ request: RoutineLaunch, pipe: RoutinePipe?) async throws -> (ManualRoutine, RoutineLedger) {
        let scope = request.scope
        let plan = try request.validate()
        let delivery = try RoutineDelivery(request, plan: plan)
        let (engine, binding, device, current, ledger) = try await connectLedger(scope, pipe: pipe)
        var target = ledger
        if let occurrence = request.requestedOccurrence {
            guard scope.workspaceDevice == true, request.trigger == "manual", occurrence == request.source
            else { throw RoutineError.unsupportedAuthority }
            target.requestedOccurrence = occurrence
        }
        return try await buildRunner(request, pipe: pipe, plan: plan, delivery: delivery, engine: engine,
                                     binding: binding, device: device, current: current, ledger: target)
    }

    private func connectLedger(_ scope: RoutineAuthority, pipe: RoutinePipe?, deliveryOnly: Bool = false) async throws ->
        (LocalAgentHostEngine, WorkspaceEnrollmentBinding, RoutineMachine?, @Sendable () throws -> Bool, RoutineLedger) {
        guard try !HostSchedule.fenced(scope, store: secretStore) else { throw ScheduleRecovery.fenced }
        let matches = engines.values.filter { $0.identity.npub == scope.executor }
        guard matches.count == 1, let engine = matches.first else { throw RoutineError.unsupportedAuthority }
        let bindings = try engine.db.listBindings().filter {
            $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
            $0.appNpub == scope.app && $0.agentNpub == scope.executor && $0.trustedAuthors.contains(scope.owner)
        }
        guard bindings.count == 1, let binding = bindings.first else { throw RoutineError.unsupportedAuthority }
        let current: @Sendable () throws -> Bool = {
            if let pipe {
                var descriptor = pollfd(fd: pipe.fd, events: Int16(POLLHUP | POLLERR), revents: 0)
                guard poll(&descriptor, 1, 0) == 0 else { return false }
            }
            guard !Task.isCancelled, try engine.db.desiredState() == .enabled else { return false }
            return try engine.db.listBindings().contains {
                $0.id == binding.id && $0.enabled && $0.origin == binding.origin && $0.workspaceId == binding.workspaceId &&
                $0.agentNpub == binding.agentNpub && $0.appNpub == binding.appNpub && $0.trustedAuthors == binding.trustedAuthors
            }
        }
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let prover: (any InstallationProver & Sendable)?
        if scope.suite == RoutineMachine.suite {
            let machine = try RoutineMachine(store: secretStore)
            guard machine.publicKey == scope.installation else { throw RoutineError.unsupportedAuthority }
            prover = machine
        } else if deliveryOnly && scope.suite == InstallationChallenge.suite { prover = nil }
        else if let pipe { prover = pipe }
        else { throw RoutineError.unsupportedAuthority }
        let device = scope.workspaceDevice == true ? prover as? RoutineMachine : nil
        let actor: String
        if scope.workspaceDevice == true {
            guard let device else { throw RoutineError.unsupportedAuthority }
            try await engine.nstackClient.discoverDevice(device, scope: scope, current: current)
            actor = scope.binding
        } else {
            actor = try await engine.nstackClient.routineActor(binding, scope: scope)
        }
        var ledger = await engine.nstackClient.ledger(scope, executorID: actor, binding: binding, device: device, current: current) {
            consent, head, inline in
            guard !deliveryOnly, let prover, try current(), consent.scope == scope else { throw RoutineError.unsupportedAuthority }
            if let device {
                return try RoutineAuthentication(scope: scope, head: head).authorize(
                    consent.operation, occurrence: consent.occurrence, requested: scope, inline: inline,
                    installation: device, executor: { _ in throw RoutineError.unsupportedAuthority },
                    consent: { try current() ? consent : nil }, currentHead: { try current() ? head : .revoked })
            }
            return try engine.identity.authorizeRoutine(consent, head: head, inline: inline, installation: prover,
                currentConsent: { try current() ? consent : nil }, currentHead: { try current() ? head : .revoked })
        }
        ledger.publishChat = { [weak self] chat in
            guard let self else { throw RoutineError.unsupportedAuthority }
            return try await self.publishRoutineChat(chat, scope: scope, current: current)
        }
        return (engine, binding, device, current, ledger)
    }

    private func publishRoutineChat(_ chat: RoutineChat, scope: RoutineAuthority,
                                    current: @escaping @Sendable () throws -> Bool) async throws -> String {
        let matches = engines.values.filter { $0.identity.npub == chat.author }
        guard matches.count == 1, let author = matches.first else { throw RoutineError.unsupportedAuthority }
        @Sendable func activeBindings() throws -> [WorkspaceEnrollmentBinding] {
            guard try current(), try author.db.desiredState() == .enabled else { return [] }
            return try author.db.listBindings().filter {
                $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
                $0.appNpub == scope.app && $0.agentNpub == chat.author && $0.trustedAuthors.contains(scope.owner)
            }
        }
        let bindings = try activeBindings()
        guard bindings.count == 1, let binding = bindings.first else { throw RoutineError.unsupportedAuthority }
        return try await author.nstackClient.postRoutineChat(chat, binding: binding) {
            try activeBindings().map(\.id) == [binding.id]
        }
    }

    private func retryDelivery(_ item: PendingDelivery) async throws {
        let scope = item.scope
        // Legacy installations need a live desktop signer to complete. They
        // may still recover delivery from a verified server receipt.
        let canComplete = item.inline != nil && scope.suite == RoutineMachine.suite
        let (engine, binding, device, current, ledger) = try await connectLedger(
            scope, pipe: nil, deliveryOnly: !canComplete)
        var recovery = ledger
        recovery.validateReplay = {
            let state = try await engine.nstackClient.routineRecordState(scope, binding: binding, device: device, current: current)
            // An archived Routine may still owe a completion for an existing claim.
            // confirm() verifies the exact started occurrence before replaying completion.
            if state != "archived" { try RoutineLaunch.requireActive(state) }
            guard try await ledger.read(.pending)["pending"] is [RoutineObject], try current()
            else { throw RoutineError.unsupportedAuthority }
        }
        let answers = try RoutineAnswers(root: hostRoot, scope: scope)
        try await DeliveryOutbox.shared.flush(item, ledger: recovery, store: secretStore,
                                             answers: item.post == nil ? nil : answers, canComplete: canComplete)
    }

    // Check one installed schedule per recovery pass, even if its next slot is months away.
    // Never infer deletion from an unavailable device, binding or row.
    private func reconcileSchedule(after last: String) async -> String {
        guard let entries = try? HostSchedule.load(secretStore),
              let key = entries.keys.filter({ $0 > last }).min() ?? entries.keys.min(),
              let entry = entries[key], (try? entry.key) == key else { return "" }
        let scope = entry.request.scope
        do {
            let (engine, binding, device, current, _) = try await connectLedger(scope, pipe: nil, deliveryOnly: true)
            let state = try await engine.nstackClient.routineRecordState(scope, binding: binding, device: device, current: current)
            if try current() { try retireSchedule(key: key, scope: scope, state: state) }
        } catch { /* Keep the schedule for revalidation. */ }
        return key
    }

    func retryDeliveries() async {
        var last = ""
        while !Task.isCancelled {
            if let items = try? await DeliveryOutbox.shared.pending(secretStore) {
                for item in items {
                    guard !Task.isCancelled else { return }
                    do {
                        try await retryDelivery(item)
                    } catch { continue }
                }
            }
            last = await reconcileSchedule(after: last)
            try? await Task.sleep(for: .seconds(60))
        }
    }

    private func buildRunner(_ request: RoutineLaunch, pipe: RoutinePipe?, plan: RoutinePlan,
                             delivery: RoutineDelivery, engine: LocalAgentHostEngine, binding: WorkspaceEnrollmentBinding,
                             device: RoutineMachine?, current: @escaping @Sendable () throws -> Bool,
                             ledger: RoutineLedger) async throws -> (ManualRoutine, RoutineLedger) {
        let scope = request.scope
        do {
            // Only a validated manual request can run while schedules are paused.
            // The ledger checks the exact occurrence and inputs before starting.
            let state = try await engine.nstackClient.routineRecordState(scope, binding: binding, device: device, current: current)
            if state == "archived", request.trigger == "schedule" {
                let key = try HostSchedule(request: request, cursor: Date()).key
                try retireSchedule(key: key, scope: scope, state: state)
            }
            try RoutineLaunch.requireActive(state, queuedManual: ledger.requestedOccurrence != nil)
        }
        let stepStore = RoutineDataStore(client: engine.nstackClient, binding: binding, scope: scope, current: current) { run in
            guard case .started(_, let occurrence) = try await ledger.startForRun(run), occurrence == run
            else { throw RoutineError.unsupportedAuthority }
        }
        var children = [String: (engine: ManualRoutine, edition: Data)]()
        for child in request.children {
            let (runner, _) = try await prepareRoutine(child, pipe: pipe)
            children[child.scope.routine] = (runner, child.edition)
        }
        let actions = ScopedRoutineActions(client: engine.nstackClient, binding: binding, ledger: ledger,
                                           children: children, current: current, device: device)
        // Each Agent step runs on the local agent named by its config_json.agent, under that
        // agent's own enabled binding for the same workspace/app and trusted owner. A step
        // whose agent is absent, duplicated or unbound fails closed before the run starts.
        var stepEngines = [String: (engine: LocalAgentHostEngine, binding: WorkspaceEnrollmentBinding)]()
        for step in plan.order where step.functionSource == nil && step.action == nil {
            let agentNpub = plan.effectiveAgent(for: step)
            if stepEngines[agentNpub] != nil { continue }
            if agentNpub == scope.executor { stepEngines[agentNpub] = (engine, binding); continue }
            let candidates = engines.values.filter { $0.identity.npub == agentNpub }
            guard candidates.count == 1, let stepEngine = candidates.first else {
                throw RoutineStepFailure(step: step.key, code: "agent_resolution",
                    message: "Expected one local agent for this step. Found \(candidates.count).", fatalAuthority: true)
            }
            let stepBindings = try stepEngine.db.listBindings().filter {
                $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
                $0.appNpub == scope.app && $0.agentNpub == agentNpub && $0.trustedAuthors.contains(scope.owner)
            }
            guard stepBindings.count == 1, let stepBinding = stepBindings.first,
                  try stepEngine.db.desiredState() == .enabled
            else {
                throw RoutineStepFailure(step: step.key, code: "agent_binding",
                    message: "This step needs an enabled host and one trusted agent binding in this workspace.", fatalAuthority: true)
            }
            stepEngines[agentNpub] = (stepEngine, stepBinding)
        }
        let journal = try pipe != nil && request.trigger == "manual" ? AttemptJournal(root: hostRoot, scope: scope) : nil
        let routedEngines = stepEngines
        let driver = LedgerRoutineDriver(ledger: ledger, authority: {
            guard try current() else { throw RoutineError.unsupportedAuthority }
            // Pending revalidates the assignment pins, binding and executor inside one transaction.
            guard try await ledger.read(.pending)["pending"] is [RoutineObject], try current()
            else { throw RoutineError.unsupportedAuthority }
            return request.review
        }, actions: actions, stepAgent: { step, agentNpub, data, occurrence, admittedScope, upstreamSteps in
            guard try current() else { throw RoutineError.unsupportedAuthority }
            if step.provider == "apple_on_device" {
                let prompt = try step.expectedData?.responsePrompt(step.prompt) ?? step.prompt
                let reply = try await restrictedRoutineAgent(prompt, data)
                return try step.expectedData?.checked(reply, step: step.key) ?? reply
            }
            guard step.provider == nil, let routed = routedEngines[agentNpub] else { throw RoutineError.unsupportedAuthority }
            return try await routed.engine.routineAgent(step.prompt, inputs: data, binding: routed.binding,
                                                        routineScope: scope, routineCurrent: current, scopeID: admittedScope ?? delivery.scopeID,
                                                        stepKey: step.key, occurrence: occurrence,
                                                        upstreamSteps: upstreamSteps, expectedData: step.expectedData,
                                                        stepDataClient: step.expectedData == nil && upstreamSteps.isEmpty ? nil : stepStore,
                                                        journal: journal, source: request.source)
        })
        try await driver.configure(delivery: delivery, store: secretStore, journal: journal,
                                   answers: RoutineAnswers(root: hostRoot, scope: scope))
        let runner = ManualRoutine(pool: capacity, driver: driver, scope: scope, localDevice: scope.binding)
        return (runner, ledger)
    }

    func executeRoutine(_ request: RoutineLaunch, pipe: RoutinePipe?) async throws -> Data {
        try Task.checkCancellation()
        activeRoutineCount += 1
        defer { activeRoutineCount -= 1 }
        _ = try request.graph()
        let (runner, ledger) = try await prepareRoutine(request, pipe: pipe)
        let scope = request.scope
        let plan = try request.validate()
        if request.trigger == "api" {
            guard let actorID = request.sourceSubject,
                  let rows = try await ledger.read(.pending)["pending"] as? [RoutineObject]
            else { throw RoutineError.unsupportedAuthority }
            guard let row = rows.first(where: { $0["kind"] as? String == "api" && $0["actor_id"] as? String == actorID }),
                  let event = row["source_id"] as? String, let values = row["inputs"] as? RoutineObject
            else { return Data("{}".utf8) }
            return try await runner.invoke(.init(kind: .api, source: actorID, event: event, version: nil,
                scope: scope, device: scope.binding, inputs: Data(routineJSON(values).utf8), ancestors: []),
                edition: request.edition)
        }
        if let slot = request.slot {
            if pipe == nil {
                let head = try await ledger.read(.inspect)["head"] as? RoutineObject
                let intent = head?["intent"] as? RoutineObject
                if let action = intent?["action"] as? String, action == "cancel" {
                    throw ScheduleRecovery.fenced
                }
            }
            guard try RoutineWake.source(origin: scope.origin, service: scope.service, workspace: scope.workspace,
                app: scope.app, channel: scope.channel, routine: scope.routine, version: scope.edition, slot: slot) == request.source,
                let schedule = plan.draft.schedule, try schedule.due(after: slot.addingTimeInterval(-1), now: slot) == slot,
                slot <= Date() else { throw RoutineError.unsupportedAuthority }
        }
        if let kind = RoutineTrigger.Kind(rawValue: request.trigger), let source = request.sourceSubject {
            return try await runner.invoke(.init(kind: kind, source: source, event: request.source,
                version: request.sourceVersion, scope: scope, device: scope.binding,
                inputs: request.inputs, ancestors: []), edition: request.edition)
        }
        guard request.trigger == "manual" || request.trigger == "schedule" else { throw RoutineError.unsupportedAuthority }
        return try await runner.run(edition: request.edition, occurrence: request.source,
                                    inputs: request.inputs, scheduledAt: request.slot)
    }
}

// Closing the desktop session withdraws consent from in-flight session
// watches. Shutdown wakes a blocked read without racing descriptor reuse.
private final class RoutineConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: Int32?
    private var cancelled = false

    func attach(_ fd: Int32) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            socket = fd
        }
    }
    func cancel() {
        lock.withLock {
            cancelled = true
            if let socket { shutdown(socket, SHUT_RDWR) }
        }
    }
    func finish() { lock.withLock { socket = nil } }
}

public enum AgentRoutineSetup {
    private static func exchange(_ frame: RoutineFrame) async throws -> Data {
        try Task.checkCancellation()
        let connection = RoutineConnection()
        let worker = Task.detached(priority: .utility) {
            guard let home = getpwuid(getuid())?.pointee.pw_dir else { throw RoutineError.unsupportedAuthority }
            let root = URL(fileURLWithPath: String(cString: home))
                .appendingPathComponent("Library/Application Support/AmbulandoLocalAgent")
            let host = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app")
            let fd = try AgentKeyChannel.socketAt(root, server: false, name: "routine.sock")
            defer { connection.finish(); close(fd) }
            try connection.attach(fd)
            try AgentKeyChannel.authenticate(fd, expected: host)
            let pipe = RoutinePipe(fd: fd)
            if frame.ownerManual != nil || (frame.scheduleKey == nil && frame.request?.trigger == "manual") { try pipe.awaitManualRun() }
            try pipe.write(frame)
            let reply = try pipe.read(reply: true)
            if let failure = reply.failure { throw RoutineLaunchFailure(message: failure) }
            guard let output = reply.output else { throw RoutineError.writeUnconfirmed }
            return output
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { connection.cancel() }
    }

    public static func deleteCompletedAnswers(boundary: [String], occurrence: String) async throws {
        guard try await exchange(.init(deleteAnswerBoundary: boundary, deleteAnswerOccurrence: occurrence)) == Data([1])
        else { throw RoutineError.writeUnconfirmed }
    }

    public static func retryDelivery(boundary: [String], occurrence: String) async throws {
        guard try await exchange(.init(retryBoundary: boundary, retryOccurrence: occurrence)) == Data([1])
        else { throw RoutineError.writeUnconfirmed }
    }

    public static func scheduleKey(origin: String, service: String, workspace: String, app: String,
        owner: String, channel: String, edition: String, digest: String) throws -> String {
        try HostSchedule.key(origin: origin, service: service, workspace: workspace, app: app, owner: owner,
            channel: channel, edition: edition, digest: digest)
    }

    public static func schedule(_ key: String, enable: Bool? = nil, request: RoutineLaunch? = nil) async throws -> Bool {
        let result = try await exchange(.init(scheduleKey: key, enable: enable, request: request))
        guard result.count == 1, let state = result.first, state <= 5 else { throw RoutineError.writeUnconfirmed }
        return state != 0
    }

    public static func manualReceipt(_ content: String) async throws -> Data {
        try await exchange(.init(manualReceipt: content))
    }

    public static func executeOwnerManual(_ request: RoutineLaunch) async throws -> Data {
        _ = try request.graph()
        return try await exchange(.init(ownerManual: request))
    }

    public static func startLocalSchedule(_ key: String, request: RoutineLaunch) async throws {
        guard try HostSchedule(request: request, cursor: Date()).key == key,
              try await exchange(.init(freshSchedule: request)) == Data([5])
        else { throw RoutineError.writeUnconfirmed }
    }

    public static func scheduleStatus(_ key: String) async throws -> (enabled: Bool, message: String) {
        let value = try await exchange(.init(scheduleKey: key))
        switch value {
        case Data([5]): return (true, "Local schedule active on this Mac.")
        case Data([0]): return (false, "")
        case Data([1]): return (true, "Scheduled in Agent Host.")
        case Data([2]): return (true, "Waiting for verified access. Check Agents and Recent Runs.")
        case Data([4]): return (true, "Paused in workspace. Resume the Routine to run future schedules.")
        case Data([3]): return (true, "Check the assignment and Recent Runs.")
        default: throw RoutineError.writeUnconfirmed
        }
    }

    public static func ensureMachine() async -> (String, String) {
        guard let value = await fingerprint() else {
            return ("", "Unlock Ambulando and turn on Agents. If the host was updated, reopen Ambulando and retry.")
        }
        return (value, "Installation key ready in the encrypted Agent vault.")
    }

    public static func fingerprint() async -> String? {
        guard let data = try? await exchange(.init(fingerprintOnly: true)), data.count == 64 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func enrolledFingerprint() async -> String? {
        guard let data = try? await exchange(.init(enrolledOnly: true)), data.count == 64 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func missingKeyFingerprint() async -> String? {
        guard let data = try? await exchange(.init(missingKey: true)), data.count == 64 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func replaceMissingKey(revoked: String) async throws -> String {
        let data = try await exchange(.init(revokedFingerprint: revoked))
        guard data.count == 64 else { throw RoutineError.unsupportedAuthority }
        return String(decoding: data, as: UTF8.self)
    }

    public static func workspaceEnrollment(_ request: WorkspaceDeviceEnrollment) async throws -> Data {
        try await exchange(.init(workspaceEnrollment: request))
    }

    /// Reports the machine's usable harness-qualified model IDs for one enrolled workspace binding (signed by the
    /// installation key) and returns NStack's `{binding_id, model_ids, models_reported_at}`.
    public static func reportModels(_ report: WorkspaceModelReport) async throws -> Data {
        try await exchange(.init(modelReport: report))
    }

    public static func enrollment(_ request: RoutineEnrollment) async throws -> Data {
        try await exchange(.init(enrollment: request))
    }

    public static func execute(_ request: RoutineLaunch) async throws -> Data {
        _ = try request.graph()
        do { return try await exchange(.init(request: request)) }
        catch let failure as RoutineLaunchFailure { throw failure }
        catch { throw RoutineReplyLost.pending(request.source) }
    }
}
