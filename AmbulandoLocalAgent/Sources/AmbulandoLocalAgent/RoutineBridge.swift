import Foundation
import Darwin
import CryptoKit

/// An explicit one-run request from the signed Mac client. No caller-specified
/// URLs beyond the enrolled origin, signing templates, or installation secrets.
public struct RoutineLaunch: Codable, Sendable {
    let scope: RoutineAuthority
    let creator, reviewer, source: String
    let edition, inputs: Data
    let trigger: String
    let sourceSubject: String?
    let sourceVersion: String?
    let slot: Date?
    public var children: [RoutineLaunch] = []

    public init(origin: String, service: String, workspace: String, app: String, channel: String,
                owner: String, executor: String, point: String, fingerprint: String, routine: String,
                binding: String, decision: String, version: String, grant: String, digest: String,
                creator: String, reviewer: String, edition: Data, inputs: Data, source: String,
                trigger: String = "manual", subject: String? = nil, sourceVersion: String? = nil, slot: Date? = nil) {
        self.scope = RoutineAuthority(origin: origin, service: service, workspace: workspace, app: app,
            channel: channel, owner: owner, executor: executor, installation: point, suite: InstallationChallenge.suite,
            fingerprint: fingerprint, routine: routine, binding: binding, decision: decision,
            edition: version, grant: grant, snapshot: digest)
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
                  node.scope.installation == scope.installation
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

    func validate() throws -> RoutinePlan {
        let plan = try RoutinePlan(edition: edition, scope: scope)
        try review.verify(plan, expected: scope, localDevice: scope.binding)
        guard isLowercaseUUID(source), inputs.count <= 16384,
              plan.order.allSatisfy({ $0.action != nil || $0.permissions.isEmpty }),
              Set(plan.order.filter { $0.functionSource == nil && $0.action == nil }.map(\.provider)).count <= 1,
              ["manual", "schedule", "api", "nstack_event"].contains(trigger),
              (trigger == "schedule") == (slot != nil), slot == nil || plan.draft.schedule != nil
        else { throw RoutineError.unsupportedAuthority }
        return plan
    }
}

struct RoutineFrame: Codable {
    var request: RoutineLaunch?
    var intent: [String: String]?
    var timestamp: Int64?
    var nonce: String?
    var signature: Data?
    var output: Data?
}

struct RoutinePipe: InstallationProver, Sendable {
    let fd: Int32
    func write(_ frame: RoutineFrame) throws {
        let data = try JSONEncoder().encode(frame)
        guard data.count <= 524288 else { throw RoutineError.invalidMapping }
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

    func read() throws -> RoutineFrame {
        func receive(_ count: Int) throws -> Data {
            var bytes = Data(count: count)
            guard bytes.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, count, MSG_WAITALL) }) == count
            else { throw RoutineError.writeUnconfirmed }
            return bytes
        }
        let count = Int(try receive(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (1...524288).contains(count) else { throw RoutineError.invalidDefinition }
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
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.agent-host" else { return }
        let app = host.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let peer = app.appendingPathComponent("Contents/XPCServices/studio.otherstuff.ambulando.mac.routines.xpc")
        let listener = try AgentKeyChannel.socketAt(hostRoot, server: true, name: "routine.sock")
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        DispatchQueue.global(qos: .utility).async {
            defer { close(listener) }
            let slots = DispatchSemaphore(value: 8)
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; return }
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                guard slots.wait(timeout: .now()) == .success else { close(fd); continue }
                DispatchQueue.global(qos: .utility).async {
                    let pipe = RoutinePipe(fd: fd)
                    do {
                        try AgentKeyChannel.authenticate(fd, expected: peer)
                        guard let request = try pipe.read().request else { throw RoutineError.invalidDefinition }
                        Task {
                            defer { close(fd); slots.signal() }
                            let output = try? await self.executeRoutine(request, pipe: pipe)
                            try? pipe.write(.init(output: output))
                        }
                    } catch { close(fd); slots.signal() }
                }
            }
        }
    }

    private func prepareRoutine(_ request: RoutineLaunch, pipe: RoutinePipe) async throws -> (ManualRoutine, RoutineLedger) {
        let scope = request.scope
        let plan = try request.validate()
        let matches = engines.values.filter { $0.identity.npub == scope.executor }
        guard matches.count == 1, let engine = matches.first else { throw RoutineError.unsupportedAuthority }
        let bindings = try engine.db.listBindings().filter {
            $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
            $0.appNpub == scope.app && $0.agentNpub == scope.executor && $0.trustedAuthors.contains(scope.owner)
        }
        guard bindings.count == 1, let binding = bindings.first else { throw RoutineError.unsupportedAuthority }
        let current: @Sendable () throws -> Bool = {
            var descriptor = pollfd(fd: pipe.fd, events: Int16(POLLHUP | POLLERR), revents: 0)
            guard poll(&descriptor, 1, 0) == 0, try engine.db.desiredState() == .enabled else { return false }
            return try engine.db.listBindings().contains {
                $0.id == binding.id && $0.enabled && $0.origin == binding.origin && $0.workspaceId == binding.workspaceId &&
                $0.agentNpub == binding.agentNpub && $0.appNpub == binding.appNpub && $0.trustedAuthors == binding.trustedAuthors
            }
        }
        guard try current() else { throw RoutineError.unsupportedAuthority }
        let actor = try await engine.nstackClient.routineActor(binding, scope: scope)
        let ledger = await engine.nstackClient.ledger(scope, executorID: actor, binding: binding, current: current) {
            consent, head, inline in
            guard try current(), consent.scope == scope else { throw RoutineError.unsupportedAuthority }
            return try engine.identity.authorizeRoutine(consent, head: head, inline: inline, installation: pipe,
                currentConsent: { try current() ? consent : nil }, currentHead: { try current() ? head : .revoked })
        }
        var children = [String: (engine: ManualRoutine, edition: Data)]()
        for child in request.children {
            let (runner, _) = try await prepareRoutine(child, pipe: pipe)
            children[child.scope.routine] = (runner, child.edition)
        }
        let actions = ScopedRoutineActions(client: engine.nstackClient, binding: binding, ledger: ledger,
                                           children: children, current: current)
        let provider = plan.order.first(where: { $0.functionSource == nil && $0.action == nil })?.provider
        let driver = LedgerRoutineDriver(ledger: ledger, authority: {
            guard try current() else { throw RoutineError.unsupportedAuthority }
            // Pending revalidates the current grant, immutable decision,
            // reviewer membership, binding and executor inside one transaction.
            guard try await ledger.read(.pending)["pending"] is [RoutineObject], try current()
            else { throw RoutineError.unsupportedAuthority }
            return request.review
        }, actions: actions, provider: provider, agent: { prompt, data in
            guard try current() else { throw RoutineError.unsupportedAuthority }
            if provider == "apple_on_device" { return try await restrictedRoutineAgent(prompt, data) }
            return try await engine.routineAgent(prompt, inputs: data, binding: binding)
        })
        let runner = ManualRoutine(pool: capacity, driver: driver, scope: scope, localDevice: scope.binding)
        return (runner, ledger)
    }

    private func executeRoutine(_ request: RoutineLaunch, pipe: RoutinePipe) async throws -> Data {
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
