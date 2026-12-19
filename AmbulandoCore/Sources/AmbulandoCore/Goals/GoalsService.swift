import Foundation

/// A goal file that exists but cannot be shown (newer app version, damaged content). It is never rewritten.
public struct UnreadableGoal: Sendable, Equatable, Identifiable {
    public let fileId: String
    public let name: String
    public let reason: String
    public var id: String { fileId }
}

public struct GoalsSnapshot: Sendable, Equatable {
    public var space: GoalsSpaceState
    public var goals: [GoalDocument]
    public var unreadable: [UnreadableGoal]
    /// Discovery completed only for the readable portions; never an empty-success substitute for an outage.
    public var warnings: [String] = []
}

/// Goals for one workspace as one identity. Generic server authority selects SQL or retained legacy storage.
/// Writes require the unlocked connection signer. Verified snapshots restore only through that identity.
public struct GoalsService: Sendable {
    public let api: TowerAPI
    public let workspaceId: String
    public let appNpub: String
    public let viewer: String
    let identity: IdentityService
    var cache: LocalContentSnapshot?
    var workspaceOwner: String?
    private let mutations = GoalsMutationGate()

    init(api: TowerAPI, workspaceId: String, appNpub: String, viewer: String, identity: IdentityService) {
        self.api = api; self.workspaceId = workspaceId; self.appNpub = appNpub; self.viewer = viewer; self.identity = identity
    }

    /// Focus order (`GoalFocus`), shared with Android and the agent tool.
    public static func order(_ a: GoalDocument, _ b: GoalDocument) -> Bool { GoalFocus.precedes(a, b) }

    private func requireSigner() async throws {
        do { try await identity.requireSigner(npub: viewer) } catch { throw BoardEditError.locked }
    }

    public func cacheRevision() async -> String? { try? await cache?.epoch() }

    public func load() async throws -> GoalsSnapshot {
        let epoch = try await cache?.epoch()
        let space = try await api.goalsSpace(workspaceId: workspaceId, appNpub: appNpub, viewer: viewer)
        guard case .ready(let channel, _) = space else { let snapshot = GoalsSnapshot(space: space, goals: [], unreadable: []); await remember(snapshot, epoch: epoch); return snapshot }
        if let (repository, current) = try await relational(channelId: channel.id) {
            let snapshot = GoalsSnapshot(space: space, goals: try current.documents(workspaceId: workspaceId, channelId: repository.channelId, owner: viewer).sorted(by: Self.order), unreadable: [])
            if let epoch, try await cache?.epoch() != epoch { throw CancellationError() }
            await remember(snapshot, epoch: epoch, storage: .relational); return snapshot
        }
        var goals: [GoalDocument] = [], unreadable: [UnreadableGoal] = []
        for file in try await api.goalFiles(workspaceId: workspaceId, appNpub: appNpub, channelId: channel.id) {
            do { goals.append(try await api.readGoal(workspaceId: workspaceId, appNpub: appNpub, file: file)) }
            catch let e as GoalError { unreadable.append(UnreadableGoal(fileId: file.id, name: file.displayName, reason: e.localizedDescription)) }
            catch TowerError.http(let status, _, _) where status == 404 || status == 403 { continue }
        }
        let snapshot = GoalsSnapshot(space: space, goals: goals.sorted(by: Self.order), unreadable: unreadable)
        if let epoch, try await cache?.epoch() != epoch { throw CancellationError() }
        if (try await cache?.read("goals-authority:" + channel.id)) != nil { throw CancellationError() }
        await remember(snapshot, epoch: epoch)
        return snapshot
    }

    public func read(_ fileId: String) async throws -> GoalDocument {
        do {
            let epoch = try await cache?.epoch()
            let document = try await resolveReference(fileId)
            if let epoch, try await cache?.epoch() != epoch { throw CancellationError() }
            await remember(document, epoch: epoch)
            return document
        } catch {
            if CachedContentFailure.invalidates(error), let cache { try? await cache.store.writer.invalidateLocalContent(workspace: workspaceId, record: fileId) }
            throw error
        }
    }

    /// Combined read-only discovery across the active workspace. It never replaces the personal Goals cache.
    public func loadWorkspace() async throws -> GoalsSnapshot {
        var epoch = try await cache?.epoch()
        let space = (try? await api.goalsSpace(workspaceId: workspaceId, appNpub: appNpub, viewer: viewer)) ?? .unsafe("Personal Goals setup could not be verified. Open personal Goals to retry.")
        var goals: [GoalDocument] = [], unreadable: [UnreadableGoal] = [], warnings: [String] = []
        var seen = Set<String>(), goalIds = Set<String>()
        var scopeByChannel: [String: String] = [:]
        var completed = 0
        var firstFailure: (any Error)?
        func failed(_ error: any Error, _ stage: String) {
            if firstFailure == nil { firstFailure = error }
            let reason: String
            switch error {
            case TowerError.http(let status, _, _): reason = "HTTP \(status)"
            case is URLError: reason = "connection error"
            case is GoalError, is DecodingError: reason = "invalid goal data"
            default: reason = "read failed"
            }
            warnings.append("\(stage) (\(reason))")
        }
        let scopes: [ScopeRecord]
        do { scopes = try await api.scopes(workspaceId: workspaceId, appNpub: appNpub) }
        catch {
            if CachedContentFailure.invalidates(error), let cache { try? await cache.store.writer.invalidateLocalContent(workspace: workspaceId) }
            throw error
        }
        for scope in scopes where scope.workspaceId == workspaceId && goalRecordAvailable(scope.raw) {
            try Task.checkCancellation()
            let channels: [ChannelRecord]
            do { channels = try await api.channels(workspaceId: workspaceId, scopeId: scope.id, appNpub: appNpub) }
            catch is CancellationError { throw CancellationError() }
            catch TowerError.http(let status, _, _) where status == 403 || status == 404 || status == 410 {
                if let cache { epoch = try await cache.store.writer.invalidateLocalContent(workspace: workspaceId, record: scope.id, expectedEpoch: epoch) }
                continue
            }
            catch { failed(error, "Channels in \(scope.name)"); continue }
            for channel in channels where channel.workspaceId == workspaceId && channel.scopeId == scope.id && seen.insert(channel.id).inserted {
                try Task.checkCancellation()
                let raw = try JSONValue.parse(channel.raw)
                guard goalRecordAvailable(raw) else { continue }
                scopeByChannel[channel.id] = scope.id
                var stage = "Goal storage"
                do {
                    let owner = raw["metadata"]?["goals"]?["owner_npub"]?.stringValue ?? viewer
                    if let (repository, current) = try await relational(channelId: channel.id, owner: owner, invalidateDenied: false) {
                        for goal in try current.documents(workspaceId: workspaceId, channelId: repository.channelId, owner: owner) where goalIds.insert(goal.id).inserted { goals.append(goal) }
                        completed += 1
                    } else {
                        stage = "Goal file list"
                        let files = try await api.goalFiles(workspaceId: workspaceId, appNpub: appNpub, channelId: channel.id).filter { goalRecordAvailable($0.raw) }
                        if files.isEmpty { completed += 1 }
                        for file in files {
                            do {
                                let goal = try await api.readGoal(workspaceId: workspaceId, appNpub: appNpub, file: file)
                                if goalIds.insert(goal.id).inserted { goals.append(goal) }
                                completed += 1
                            }
                            catch is CancellationError { throw CancellationError() }
                            catch let error as GoalError { unreadable.append(UnreadableGoal(fileId: file.id, name: file.displayName, reason: error.localizedDescription)); completed += 1 }
                            catch TowerError.http(let status, _, _) where status == 403 || status == 404 || status == 410 {
                                if let cache { epoch = try await cache.store.writer.invalidateLocalContent(workspace: workspaceId, record: file.id, expectedEpoch: epoch) }
                                completed += 1
                            }
                            catch { failed(error, "Goal file in \(channel.name)") }
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch TowerError.http(let status, _, _) where status == 403 || status == 404 || status == 410 {
                    if let cache { epoch = try await cache.store.writer.invalidateLocalContent(workspace: workspaceId, record: channel.id, expectedEpoch: epoch) }
                }
                catch { failed(error, "\(stage) in \(channel.name)") }
            }
        }
        try Task.checkCancellation()
        // A total outage remains a failure, even if the personal home was readable earlier.
        if completed == 0, let firstFailure { throw firstFailure }
        if let epoch, try await cache?.epoch() != epoch { throw CancellationError() }
        let snapshot = GoalsSnapshot(space: space, goals: goals.sorted(by: Self.order), unreadable: unreadable,
            warnings: warnings.isEmpty ? [] : ["Partial refresh · \(warnings.count) failed. \(warnings[0]). Retry to check again."])
        await rememberWorkspace(snapshot, epoch: epoch, scopeByChannel: scopeByChannel)
        return snapshot
    }

    /// Primary discussion references are independently ACL checked. They need not belong to this viewer's personal home.
    /// A denied read stays 403 so callers may propagate only the already-readable thread's identity reference.
    public func resolveReference(_ id: String) async throws -> GoalDocument {
        let epoch = try await cache?.epoch()
        let document = try await resolveCurrentReference(id)
        if let epoch, try await cache?.epoch() != epoch { throw CancellationError() }
        return document
    }

    private func resolveCurrentReference(_ id: String) async throws -> GoalDocument {
        var resolved: GoalsRelationalRepository?
        if let workspaceOwner {
            do { resolved = try await GoalsRelationalRepository.resolve(api: api, workspaceId: workspaceId, workspaceOwner: workspaceOwner, appNpub: appNpub, id: id) }
            catch TowerError.http(let status, let code, _) where status == 409 && code == "authority_unavailable" {
                // Staged imports may exist before cutover. Verify File identity and server status below before any legacy read.
            }
        }
        if let repository = resolved {
            guard let snapshot = try await repository.snapshot() else { throw GoalsRelationalRows.invalid }
            if let row = snapshot.tables["goals"]?.first(where: { $0["id"] == .string(id) }),
               row["tombstoned_at"]?.stringValue != nil {
                throw TowerError.http(status: 404, code: "goal_retired", stage: "Goal reference")
            }
            guard let document = try snapshot.documents(workspaceId: workspaceId, channelId: repository.channelId, owner: repository.owner).first(where: { $0.id == id }) else {
                throw TowerError.http(status: 404, code: "goal_not_found", stage: "Goal reference")
            }
            return document
        }
        // A missing relational row is not permission to treat retained source bytes as canonical after activation.
        let response = try await api.client.request(path: TowerAPI.base(workspaceId) + "/files/" + TowerAPI.uuid(id), appNpub: appNpub)
        guard let raw = try JSONValue.parse(response)["file"] else { throw GoalsRelationalRows.invalid }
        let file = try FileRecord(raw: raw.serialized())
        guard file.id == id, file.workspaceId == workspaceId, GoalFiles.isGoal(file) else { throw GoalError.invalid("This is not a goal.") }
        guard try await relational(channelId: file.channelId) == nil else {
            throw TowerError.http(status: 404, code: "goal_not_found", stage: "Goal reference")
        }
        return try await api.readGoal(workspaceId: workspaceId, appNpub: appNpub, file: file)
    }

    public func deleteGoal(_ document: GoalDocument) async throws {
        try await mutations.run {
            try await requireSigner()
            guard document.storage == .relational, document.file.workspaceId == workspaceId,
                  let (repository, snapshot) = try await referenceRepository(document.id),
                  repository.channelId == document.file.channelId else {
                throw GoalError.invalid("Delete requires active relational storage.")
            }
            _ = try await repository.saveBatch([document.id: document.goal], before: snapshot, actor: viewer, deleting: document)
        }
    }

    public func saveTree(_ edits: [String: Goal], baseline: [GoalDocument], channelId: String, requireFullBaseline: Bool = false, reviewedChanges: Data? = nil) async throws -> [GoalDocument] {
        try await mutations.run {
            try await requireSigner()
            let epoch = try await cache?.epoch()
            let source: (GoalsRelationalRepository, GoalsRelationalRepository.Snapshot)?
            if let known = baseline.first(where: { $0.file.channelId == channelId && $0.storage == .relational }) {
                source = try await referenceRepository(known.id)
            } else {
                source = try await relational(channelId: channelId)
            }
            guard let (repository, snapshot) = source, repository.channelId == channelId else {
                throw GoalError.invalid("Goal Tree requires active relational storage.")
            }
            let current = try snapshot.documents(workspaceId: workspaceId, channelId: channelId, owner: repository.owner)
            if requireFullBaseline || reviewedChanges != nil {
                guard baseline.count == current.count, baseline.allSatisfy({ row in
                    current.contains { $0.id == row.id && $0.versionId == row.versionId && $0.file.channelId == row.file.channelId }
                }) else { throw GoalError.conflict("The channel changed. Refresh and review the import again.") }
            }
            var batch = edits
            if let reviewedChanges {
                let fresh = try GoalPlanChanges.preview(data: reviewedChanges, baseline: current,
                                                        workspaceId: workspaceId, channelId: channelId)
                guard fresh.canApply, fresh.edits == edits else {
                    throw GoalError.conflict("The plan changed. Review it again before saving.")
                }
                // Unchanged endpoints participate in the same revision checks as linked edits.
                for row in current where fresh.referenced.contains(row.id) && batch[row.id] == nil {
                    batch[row.id] = row.goal
                }
            }
            for (id, goal) in edits {
                let old = baseline.first { $0.id == id }
                let head = current.first { $0.id == id }
                guard old?.versionId == head?.versionId,
                      old == nil || (old?.storage == .relational && old?.file.channelId == channelId && old?.file.workspaceId == workspaceId)
                else { throw GoalError.conflict("Goals changed elsewhere. Reload before saving.") }
                try await verifyAddedReferences(before: head?.goal ?? Goal(name: "", description: ""), after: goal)
            }
            let saved = try await repository.saveBatch(batch, before: snapshot, actor: viewer, importOnly: requireFullBaseline)
            if let reviewedChanges {
                // Native batches guard rows, not concurrent inserts. Confirm the resulting graph independently.
                do {
                    guard let after = try await repository.snapshot() else { throw GoalsRelationalRows.invalid }
                    let rows = try after.documents(workspaceId: workspaceId, channelId: channelId, owner: repository.owner)
                    let check = try GoalPlanChanges.preview(data: reviewedChanges, baseline: rows,
                                                            workspaceId: workspaceId, channelId: channelId)
                    guard !check.canApply, saved.allSatisfy({ result in
                        rows.contains { $0.id == result.id && $0.versionId == result.versionId && $0.goal == batch[result.id] }
                    }) else { throw GoalsRelationalRows.invalid }
                } catch {
                    throw GoalError.conflict("The batch was accepted but verification failed. Refresh and review before trying again.")
                }
            }
            if var local = await cached(), case .ready(let channel, _) = local.space, channel.id == channelId {
                let ids = Set(saved.map(\.id))
                local.goals = (local.goals.filter { !ids.contains($0.id) } + saved).sorted(by: Self.order)
                await remember(local, epoch: epoch, storage: .relational)
            }
            return saved
        }
    }

    public func create(_ goal: Goal, channelId: String) async throws -> GoalDocument {
        try await mutations.run { try await performCreate(goal, channelId: channelId) }
    }

    private func performCreate(_ goal: Goal, channelId: String) async throws -> GoalDocument {
        let epoch = try await cache?.epoch()
        try await requireSigner()
        if let (repository, current) = try await relational(channelId: channelId) {
            try await verifyAddedReferences(before: Goal(name: "", description: ""), after: goal)
            let document = try await repository.save(goal: goal, id: UUID().uuidString.lowercased(), before: current, actor: viewer)
            await remember(document, epoch: epoch); return document
        }
        guard goal.extra[GoalTree.key] == nil else { throw GoalError.invalid("Goal Tree requires active relational storage.") }
        let document = try await api.createGoal(workspaceId: workspaceId, appNpub: appNpub, channelId: channelId, goal: goal)
        await remember(document, epoch: epoch); return document
    }

    public func edit(_ fileId: String, _ edits: [GoalEdit]) async throws -> GoalDocument {
        try await mutations.run { try await performEdit(fileId, edits) }
    }

    private func performEdit(_ fileId: String, _ edits: [GoalEdit]) async throws -> GoalDocument {
        let epoch = try await cache?.epoch()
        try await requireSigner()
        if let (repository, current) = try await referenceRepository(fileId) {
            guard let head = try current.documents(workspaceId: workspaceId, channelId: repository.channelId, owner: repository.owner).first(where: { $0.id == fileId }) else {
                throw TowerError.http(status: 404, code: "goal_not_found", stage: "Goals")
            }
            let next = try GoalEdit.applyAll(edits, to: head.goal)
            if next == head.goal { return head }
            try await verifyAddedReferences(before: head.goal, after: next)
            let document = try await repository.save(goal: next, id: fileId, before: current, actor: viewer)
            await remember(document, epoch: epoch); return document
        }
        let signer = viewer, identity = identity
        var transport = api.goalTransport(workspaceId: workspaceId, appNpub: appNpub, requireSigner: {
            do { try await identity.requireSigner(npub: signer) } catch { throw BoardEditError.locked }
        })
        transport.read = { try await self.resolveReference($0) }
        let document = try await GoalEditor.edit(transport, fileId: fileId, edits: edits)
        await remember(document, epoch: epoch); return document
    }

    /// Saves a focus move write by write; see `GoalEditor.move`.
    public func move(_ writes: [GoalFocus.Write]) async throws -> [GoalDocument] {
        let epoch = try await cache?.epoch()
        try await requireSigner()
        if try await personalRelational() != nil {
            var saved: [GoalDocument] = []
            for write in writes {
                do { saved.append(try await edit(write.id, [write.edit])) }
                catch { throw GoalFocusMoveFailed(saved: saved, total: writes.count, underlying: error) }
            }
            return saved
        }
        let signer = viewer, identity = identity
        let transport = api.goalTransport(workspaceId: workspaceId, appNpub: appNpub, requireSigner: {
            do { try await identity.requireSigner(npub: signer) } catch { throw BoardEditError.locked }
        })
        do {
            let documents = try await GoalEditor.move(transport, writes: writes)
            for document in documents { await remember(document, epoch: epoch) }; return documents
        } catch let failure as GoalFocusMoveFailed {
            for document in failure.saved { await remember(document, epoch: epoch) }
            throw failure
        }
    }

    public func setUp(scopeId: String, agentActorIds: [String]) async throws -> ChannelRecord {
        try await requireSigner()
        return try await api.createGoalsSpace(workspaceId: workspaceId, appNpub: appNpub, viewer: viewer, scopeId: scopeId, agentActorIds: agentActorIds)
    }

    public func setAgentAccess(channelId: String, agent: MemberRecord, enabled: Bool) async throws {
        try await requireSigner()
        try await api.setGoalsAgentAccess(workspaceId: workspaceId, appNpub: appNpub, channelId: channelId, agent: agent, enabled: enabled)
    }
}

extension WorkspaceSync {
    /// Goals for `workspace` as `connection`'s identity.
    public func goals(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) throws -> GoalsService {
        var service = GoalsService(api: api(origin: try TowerOrigin(connection.origin)), workspaceId: workspace.id, appNpub: workspace.appNpub,
                     viewer: connection.signerNpub, identity: identity)
        service.cache = LocalContentSnapshot(store: store, identity: identity, boundary: try WorkspaceBoundary(connection: connection, workspace: workspace))
        service.workspaceOwner = workspace.ownerNpub
        return service
    }
}

extension GoalsService {
    /// A cached authority stamp prevents an outage or a missing namespace from re-enabling the legacy writer.
    private func relational(channelId: String, owner: String? = nil, invalidateDenied: Bool = true) async throws -> (GoalsRelationalRepository, GoalsRelationalRepository.Snapshot)? {
        if api.client.coreServices != nil { return nil } // Explicit fresh profile uses canonical Goal v1 Files.
        let authoritySlot = "goals-authority:" + channelId
        let prior = try await cache?.read(authoritySlot)
        guard let workspaceOwner else {
            guard prior == nil, await cached()?.goals.contains(where: { $0.file.channelId == channelId && $0.storage == .relational }) != true else { throw GoalsRelationalRows.invalid }
            return nil
        }
        var repository = GoalsRelationalRepository(api: api, workspaceId: workspaceId, workspaceOwner: workspaceOwner, appNpub: appNpub, channelId: channelId, owner: owner ?? viewer)
        repository.cache = cache
        repository.requireWriteSigner = { try await self.requireSigner() }
        let snapshot: GoalsRelationalRepository.Snapshot?
        do { snapshot = try await repository.snapshot() }
        catch {
            if case TowerError.http(let status, _, _) = error, status == 403 || status == 410, invalidateDenied, let cache {
                try? await cache.store.writer.invalidateLocalContent(workspace: workspaceId, record: channelId)
            }
            throw error
        }
        guard let current = snapshot else {
            guard prior == nil, await cached()?.goals.contains(where: { $0.file.channelId == channelId && $0.storage == .relational }) != true else {
                throw GoalSaveFailed(message: "Goals storage is unavailable. Saved content is retained; reconnect before changing it.", retryable: true)
            }
            return nil
        }
        if let prior {
            let previous = try JSONValue.parse(prior)
            guard let oldEpoch = previous["epoch"]?.intValue, let newEpoch = current.authority["epoch"]?.intValue,
                  newEpoch >= oldEpoch, newEpoch != oldEpoch || previous["mode"] == current.authority["mode"] else { throw GoalsRelationalRows.invalid }
        }
        // Store the authority separately from display content; cache restoration is never a write grant.
        try await cache?.save(authoritySlot, current.authority.serialized())
        return (repository, current)
    }

    private func personalRelational() async throws -> (GoalsRelationalRepository, GoalsRelationalRepository.Snapshot)? {
        if api.client.coreServices != nil { return nil }
        if workspaceOwner == nil {
            guard await cached()?.goals.contains(where: { $0.storage == .relational }) != true else { throw GoalsRelationalRows.invalid }
            return nil
        }
        let space = try await api.goalsSpace(workspaceId: workspaceId, appNpub: appNpub, viewer: viewer)
        guard case .ready(let channel, _) = space else {
            await remember(GoalsSnapshot(space: space, goals: [], unreadable: []))
            throw GoalError.invalid("Your private Goals channel could not be verified. Reconnect before changing goals.")
        }
        return try await relational(channelId: channel.id)
    }

    private func referenceRepository(_ id: String) async throws -> (GoalsRelationalRepository, GoalsRelationalRepository.Snapshot)? {
        if api.client.coreServices != nil { return nil }
        guard let workspaceOwner, var repository = try await GoalsRelationalRepository.resolve(api: api, workspaceId: workspaceId, workspaceOwner: workspaceOwner, appNpub: appNpub, id: id) else { return nil }
        repository.cache = cache
        repository.requireWriteSigner = { try await self.requireSigner() }
        guard let snapshot = try await repository.snapshot() else { throw GoalsRelationalRows.invalid }
        return (repository, snapshot)
    }

    private func verifyAddedReferences(before: Goal, after: Goal) async throws {
        for ref in after.links + after.pinnedRefs where !(before.links + before.pinnedRefs).contains(where: { $0.key == ref.key }) {
            let path: String, key: String
            switch ref.type {
            case .chat: path = "threads"; key = "thread"
            case .task: path = "tasks"; key = "task"
            case .doc: path = "docs"; key = "doc"
            case .file: path = "files"; key = "file"
            }
            let bytes = try await api.client.request(path: TowerAPI.base(workspaceId) + "/" + path + "/" + TowerAPI.uuid(ref.recordId), appNpub: appNpub)
            guard let row = try JSONValue.parse(bytes)[key], row["id"] == .string(ref.recordId), row["workspace_id"] == .string(workspaceId),
                  row["channel_id"]?.stringValue != nil, ref.channelId == nil || row["channel_id"] == .string(ref.channelId!), goalRecordAvailable(row) else {
                throw GoalError.invalid("This reference is unavailable in this workspace. Nothing was saved.")
            }
        }
    }
}

/// Serializes user saves across suspension points so one durable pending slot cannot be overwritten by another save.
private actor GoalsMutationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func run<T: Sendable>(_ action: @Sendable () async throws -> T) async throws -> T {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        else { busy = true }
        defer {
            if waiters.isEmpty { busy = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await action()
    }
}
