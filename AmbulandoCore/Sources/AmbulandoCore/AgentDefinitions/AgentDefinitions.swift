import Foundation

/// Ambulando Agents remote configuration over App Data storage 7 (sol `docs/design/agents-remote-config.md`).
/// A port of the shared reference rules (`src/app-data/agents-contract.js`, vectors in `agents-channel/vectors.json`).
/// Rows are parsed with closed schemas. Purpose, personality, AGENTS.md, memory, files, keys and credentials never
/// appear in these payloads. The engine limits who can read or write; these rules decide what is shown and applied.
public enum AgentDefinitions {
    public static let editionSchema = "ambulando.agent-edition.v1"
    public static let statusSchema = "ambulando.agent-status.v1"
    public static let machineSchema = "ambulando.agent-machine.v1"
    public static let templateRef = "ambulando-agent"
    public static let templateVersion = "1"
    /// Template version recorded when an existing agent is adopted without one.
    public static let legacyTemplateVersion = "legacy"
    /// NStack's machine record: up to 256 identifiers of at most 128 characters.
    public static let maxModelIds = 256
    static let maxRevision = Int64(Int32.max)

    static func isModelId(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/@+\-]{0,127}/) != nil
    }

    static func lowerUUID(_ value: CoreJSON?) -> String? {
        guard let text = value?.text, UUID(uuidString: text)?.uuidString.lowercased() == text else { return nil }
        return text
    }

    /// Actor and row ids are compared case-insensitively, as the engine stores UUIDs.
    static func actorId(_ value: CoreJSON?) -> String? {
        guard let text = value?.text, let id = UUID(uuidString: text) else { return nil }
        return id.uuidString.lowercased()
    }

    static func closed(_ value: CoreJSON?, _ keys: Set<String>) -> [String: CoreJSON]? {
        guard let fields = value?.fields, Set(fields.keys) == keys else { return nil }
        return fields
    }

    static func live(_ row: CoreJSON) -> Bool { row["deleted_at"] == nil || row["deleted_at"] == .null }

    static func validName(_ name: String) -> Bool {
        (1...80).contains(name.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func revision(_ value: CoreJSON?, minimum: Int64 = 1) -> Int64? {
        guard let n = value?.number, (minimum...maxRevision).contains(n) else { return nil }
        return n
    }
}

public enum AgentHarness: String, CaseIterable, Sendable, Codable {
    case pi
    case claudeCode = "claude_code"
    case codex
    case opencode
    case antigravity
}

public enum AgentInternetMode: String, CaseIterable, Sendable, Codable {
    case off
    case hours24 = "24h"
    case days7 = "7d"
    case always

    /// `off < 24h < 7d < always`.
    var rank: Int { Self.allCases.firstIndex(of: self)! }
}

public struct AgentFolder: Sendable, Equatable, Hashable, Codable {
    public enum Mode: String, Sendable, Codable { case readOnly = "read_only", readWrite = "read_write" }
    public let path: String
    public let mode: Mode

    public init(path: String, mode: Mode) throws {
        guard path.hasPrefix("/"), (1...1024).contains(path.utf8.count), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw FreshCoreError("agent_folder_invalid")
        }
        self.path = "/" + path.split(separator: "/").joined(separator: "/")
        self.mode = mode
    }
}

/// The only remotely configurable state of an agent.
public struct AgentPortableSettings: Sendable, Equatable {
    public var name: String
    public var harness: AgentHarness
    /// Empty: the harness CLI default, usable only where the machine reports the bare harness.
    public var modelId: String
    public var instructors: [String]
    public var internet: AgentInternetMode
    public var folders: [AgentFolder]

    public init(name: String, harness: AgentHarness, modelId: String, instructors: [String],
                internet: AgentInternetMode, folders: [AgentFolder]) throws {
        guard AgentDefinitions.validName(name), modelId.isEmpty || AgentDefinitions.isModelId(modelId),
              instructors.count <= 50, Set(instructors).count == instructors.count,
              instructors.allSatisfy({ NostrKeys.isValidNpub($0) && $0 == $0.lowercased() }),
              folders.count <= 50, Set(folders.map(\.path)).count == folders.count else {
            throw FreshCoreError("agent_settings_invalid")
        }
        self.name = name
        self.harness = harness
        self.modelId = modelId
        self.instructors = instructors
        self.internet = internet
        self.folders = folders
    }

    /// Same effect on the machine: order of folders and instructors doesn't change what the agent may do or who instructs it.
    public func sameEffect(_ other: AgentPortableSettings) -> Bool {
        name == other.name && harness == other.harness && modelId == other.modelId && internet == other.internet
            && Set(instructors) == Set(other.instructors) && Set(folders) == Set(other.folders)
    }

    /// `expandsAccess`: a new folder, `read_only → read_write`, a more permissive internet mode or a new instructor.
    /// Removal and narrowing are not expansions. Paths compare exactly.
    public func expandsAccess(from applied: AgentPortableSettings) -> Bool {
        if internet.rank > applied.internet.rank { return true }
        let current = Dictionary(applied.folders.map { ($0.path, $0.mode) }, uniquingKeysWith: { a, _ in a })
        if folders.contains(where: { current[$0.path] == nil || (current[$0.path] == .readOnly && $0.mode == .readWrite) }) { return true }
        let known = Set(applied.instructors)
        return instructors.contains { !known.contains($0) }
    }
}

/// Fields every storage 7 row carries from the engine (server-recorded, never from the payload).
public struct AgentRowMeta: Sendable, Equatable {
    public let id: String
    public let ownerId: String
    public let creatorActorId: String
    public let createdAt: String

    init(_ row: CoreJSON, owner: Bool = true) throws {
        guard AgentDefinitions.live(row), let id = AgentDefinitions.lowerUUID(row["id"]),
              let creator = AgentDefinitions.actorId(row["created_by_actor_id"]),
              let created = row["created_at"]?.text, !created.isEmpty else { throw FreshCoreError("agent_row_invalid") }
        let ownerId = owner ? AgentDefinitions.actorId(row["owner_id"]) : creator
        guard let ownerId else { throw FreshCoreError("agent_row_invalid") }
        self.id = id
        self.ownerId = ownerId
        creatorActorId = creator
        self.createdAt = created
    }

    public init(id: String, ownerId: String, creatorActorId: String, createdAt: String) {
        self.id = id
        self.ownerId = ownerId.lowercased()
        self.creatorActorId = creatorActorId.lowercased()
        self.createdAt = createdAt
    }
}

/// One complete settings snapshot (`agent_editions`, schema `ambulando.agent-edition.v1`).
public struct AgentEdition: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable { case create, adopt, edit, backup, promote }

    public let meta: AgentRowMeta
    public var id: String { meta.id }
    public let agentId: String
    public let revisionNo: Int64
    public let kind: Kind
    /// Empty: no base (revision 1 roots, or a promote taking the machine's applied settings).
    public let baseEditionId: String
    public let homeWorkspaceId: String
    public let machineBindingId: String
    public let settings: AgentPortableSettings
    public let templateRef: String
    public let templateVersion: String

    public init(meta: AgentRowMeta, agentId: String, revisionNo: Int64, kind: Kind, baseEditionId: String,
                homeWorkspaceId: String, machineBindingId: String, settings: AgentPortableSettings,
                templateVersion: String = AgentDefinitions.templateVersion) throws {
        guard [meta.id, agentId, homeWorkspaceId, machineBindingId].allSatisfy({ AgentDefinitions.lowerUUID(.string($0)) != nil }),
              baseEditionId.isEmpty || AgentDefinitions.lowerUUID(.string(baseEditionId)) != nil,
              (1...AgentDefinitions.maxRevision).contains(revisionNo), (1...32).contains(templateVersion.count) else {
            throw FreshCoreError("agent_edition_invalid")
        }
        self.meta = meta
        self.agentId = agentId
        self.revisionNo = revisionNo
        self.kind = kind
        self.baseEditionId = baseEditionId
        self.homeWorkspaceId = homeWorkspaceId
        self.machineBindingId = machineBindingId
        self.settings = settings
        templateRef = AgentDefinitions.templateRef
        self.templateVersion = templateVersion
    }

    static let payloadKeys: Set<String> = ["schema", "agent_id", "revision_no", "kind", "base_edition_id", "home_workspace_id",
                                           "machine_binding_id", "name", "harness", "model_id", "instructors", "internet",
                                           "folders", "template"]

    /// Parses one row `{id, owner_id, agent_id, created_by_actor_id, created_at, payload}`. The payload's `agent_id` must
    /// equal the column. Tombstoned or malformed rows are rejected, never repaired.
    public init(row: CoreJSON) throws {
        let invalid = FreshCoreError("agent_edition_invalid")
        let meta = try AgentRowMeta(row)
        guard let p = AgentDefinitions.closed(row["payload"], Self.payloadKeys),
              p["schema"]?.text == AgentDefinitions.editionSchema,
              let agent = AgentDefinitions.lowerUUID(p["agent_id"]), AgentDefinitions.actorId(row["agent_id"]) == agent,
              let revision = AgentDefinitions.revision(p["revision_no"]),
              let kind = p["kind"]?.text.flatMap(Kind.init(rawValue:)), let base = p["base_edition_id"]?.text,
              let home = AgentDefinitions.lowerUUID(p["home_workspace_id"]),
              let machine = AgentDefinitions.lowerUUID(p["machine_binding_id"]),
              let name = p["name"]?.text, let harness = p["harness"]?.text.flatMap(AgentHarness.init(rawValue:)),
              let model = p["model_id"]?.text, let instructorValues = p["instructors"]?.values,
              let internet = p["internet"]?.text.flatMap(AgentInternetMode.init(rawValue:)),
              let folderValues = p["folders"]?.values,
              let template = AgentDefinitions.closed(p["template"], ["ref", "version"]),
              template["ref"]?.text == AgentDefinitions.templateRef, let version = template["version"]?.text else { throw invalid }
        let instructors = try instructorValues.map { value -> String in
            guard let text = value.text else { throw invalid }
            return text
        }
        let folders = try folderValues.map { value -> AgentFolder in
            guard let f = AgentDefinitions.closed(value, ["path", "mode"]), let path = f["path"]?.text,
                  let mode = f["mode"]?.text.flatMap(AgentFolder.Mode.init(rawValue:)) else { throw invalid }
            return try AgentFolder(path: path, mode: mode)
        }
        let settings = try AgentPortableSettings(name: name, harness: harness, modelId: model, instructors: instructors,
                                                 internet: internet, folders: folders)
        try self.init(meta: meta, agentId: agent, revisionNo: revision, kind: kind, baseEditionId: base, homeWorkspaceId: home,
                      machineBindingId: machine, settings: settings, templateVersion: version)
    }

    public var payload: CoreJSON {
        .object([
            "schema": .string(AgentDefinitions.editionSchema), "agent_id": .string(agentId), "revision_no": .integer(revisionNo),
            "kind": .string(kind.rawValue), "base_edition_id": .string(baseEditionId),
            "home_workspace_id": .string(homeWorkspaceId), "machine_binding_id": .string(machineBindingId),
            "name": .string(settings.name), "harness": .string(settings.harness.rawValue), "model_id": .string(settings.modelId),
            "instructors": .array(settings.instructors.map(CoreJSON.string)), "internet": .string(settings.internet.rawValue),
            "folders": .array(settings.folders.map { .object(["path": .string($0.path), "mode": .string($0.mode.rawValue)]) }),
            "template": .object(["ref": .string(templateRef), "version": .string(templateVersion)]),
        ])
    }

    /// Insert fields for `agent_editions`; the engine records author and time.
    public var rowFields: CoreJSON {
        .object(["id": .string(id), "owner_id": .string(meta.ownerId), "agent_id": .string(agentId), "payload": payload])
    }
}

/// Requested versus applied, written only by the owner session on the machine (`agent_status`).
public struct AgentStatus: Sendable, Equatable {
    public enum State: String, Sendable { case awaitingLocalApproval = "awaiting_local_approval", provisioned, applied, blocked, rejected }

    public var meta: AgentRowMeta?
    public let agentId: String
    public let machineBindingId: String
    public let requestedEditionId: String
    public let requestedRevisionNo: Int64
    /// Empty and 0: nothing applied yet.
    public let appliedEditionId: String
    public let appliedRevisionNo: Int64
    public let state: State
    public let reason: String
    /// Empty: no agent identity yet.
    public let agentNpub: String

    public init(agentId: String, machineBindingId: String, requested: AgentEdition, applied: AgentEdition?,
                state: State, reason: String = "", agentNpub: String = "") {
        meta = nil
        self.agentId = agentId
        self.machineBindingId = machineBindingId
        requestedEditionId = requested.id
        requestedRevisionNo = requested.revisionNo
        appliedEditionId = applied?.id ?? ""
        appliedRevisionNo = applied?.revisionNo ?? 0
        self.state = state
        self.reason = String(reason.prefix(500))
        self.agentNpub = agentNpub
    }

    static let payloadKeys: Set<String> = ["schema", "agent_id", "machine_binding_id", "requested_edition_id", "requested_revision_no",
                                           "applied_edition_id", "applied_revision_no", "state", "reason", "agent_npub"]

    public init(row: CoreJSON) throws {
        let invalid = FreshCoreError("agent_status_invalid")
        let meta = try AgentRowMeta(row)
        guard let p = AgentDefinitions.closed(row["payload"], Self.payloadKeys), p["schema"]?.text == AgentDefinitions.statusSchema,
              let agent = AgentDefinitions.lowerUUID(p["agent_id"]), AgentDefinitions.actorId(row["agent_id"]) == agent,
              let binding = AgentDefinitions.lowerUUID(p["machine_binding_id"]),
              let requested = AgentDefinitions.lowerUUID(p["requested_edition_id"]),
              let requestedNo = AgentDefinitions.revision(p["requested_revision_no"]),
              let applied = p["applied_edition_id"]?.text, let appliedNo = AgentDefinitions.revision(p["applied_revision_no"], minimum: 0),
              applied.isEmpty ? appliedNo == 0 : (AgentDefinitions.lowerUUID(.string(applied)) != nil && appliedNo > 0),
              let state = p["state"]?.text.flatMap(State.init(rawValue:)), let reason = p["reason"]?.text, reason.count <= 500,
              let npub = p["agent_npub"]?.text, npub.isEmpty || NostrKeys.isValidNpub(npub) else { throw invalid }
        self.meta = meta
        agentId = agent
        machineBindingId = binding
        requestedEditionId = requested
        requestedRevisionNo = requestedNo
        appliedEditionId = applied
        appliedRevisionNo = appliedNo
        self.state = state
        self.reason = reason
        agentNpub = npub
    }

    public var payload: CoreJSON {
        .object(["schema": .string(AgentDefinitions.statusSchema), "agent_id": .string(agentId),
                 "machine_binding_id": .string(machineBindingId), "requested_edition_id": .string(requestedEditionId),
                 "requested_revision_no": .integer(requestedRevisionNo), "applied_edition_id": .string(appliedEditionId),
                 "applied_revision_no": .integer(appliedRevisionNo), "state": .string(state.rawValue),
                 "reason": .string(reason), "agent_npub": .string(agentNpub)])
    }

    public func rowFields(id: String, ownerId: String) -> CoreJSON {
        .object(["id": .string(id), "owner_id": .string(ownerId), "agent_id": .string(agentId), "payload": payload])
    }

    /// Same visible outcome: a status is rewritten only when this changes.
    public func sameOutcome(_ other: AgentStatus) -> Bool {
        agentId == other.agentId && machineBindingId == other.machineBindingId && requestedEditionId == other.requestedEditionId
            && appliedEditionId == other.appliedEditionId && state == other.state && reason == other.reason && agentNpub == other.agentNpub
    }
}

/// An explicit delegation (`agent_grants`), visible only to its grantor.
public struct AgentGrant: Sendable, Equatable {
    public let meta: AgentRowMeta
    public let granteeId: String
    public let canRead: Bool
    public let canWrite: Bool

    public init(row: CoreJSON) throws {
        meta = try AgentRowMeta(row, owner: false)
        guard let grantee = AgentDefinitions.actorId(row["grantee_id"]), let read = row["can_read"]?.flag,
              let write = row["can_write"]?.flag else { throw FreshCoreError("agent_grant_invalid") }
        granteeId = grantee
        canRead = read
        canWrite = write
    }

    public init(meta: AgentRowMeta, granteeId: String, canRead: Bool, canWrite: Bool) {
        self.meta = meta
        self.granteeId = granteeId.lowercased()
        self.canRead = canRead
        self.canWrite = canWrite
    }
}

/// The owner's offer of one enrolled machine for delegated drafting (`agent_machines`, mutable).
public struct AgentMachineOffer: Sendable, Equatable {
    public var meta: AgentRowMeta?
    public let bindingId: String
    public let label: String
    public let offered: Bool
    public let modelIds: [String]
    public let modelsReportedAt: String

    public init(bindingId: String, label: String, offered: Bool, modelIds: [String], modelsReportedAt: String) throws {
        guard AgentDefinitions.lowerUUID(.string(bindingId)) != nil, AgentDefinitions.validName(label),
              modelIds.count <= AgentDefinitions.maxModelIds, Set(modelIds).count == modelIds.count,
              modelIds.allSatisfy(AgentDefinitions.isModelId), modelsReportedAt.count <= 40 else {
            throw FreshCoreError("agent_machine_invalid")
        }
        meta = nil
        self.bindingId = bindingId
        self.label = label
        self.offered = offered
        self.modelIds = modelIds
        self.modelsReportedAt = modelsReportedAt
    }

    public init(row: CoreJSON) throws {
        let meta = try AgentRowMeta(row)
        guard let p = AgentDefinitions.closed(row["payload"], ["schema", "binding_id", "label", "offered", "model_ids", "models_reported_at"]),
              p["schema"]?.text == AgentDefinitions.machineSchema, let binding = AgentDefinitions.lowerUUID(p["binding_id"]),
              AgentDefinitions.actorId(row["binding_id"]) == binding, let label = p["label"]?.text, let offered = p["offered"]?.flag,
              let ids = p["model_ids"]?.values?.compactMap(\.text), ids.count == p["model_ids"]?.values?.count,
              let at = p["models_reported_at"]?.text else { throw FreshCoreError("agent_machine_invalid") }
        try self.init(bindingId: binding, label: label, offered: offered, modelIds: ids, modelsReportedAt: at)
        self.meta = meta
    }

    public var payload: CoreJSON {
        .object(["schema": .string(AgentDefinitions.machineSchema), "binding_id": .string(bindingId), "label": .string(label),
                 "offered": .bool(offered), "model_ids": .array(modelIds.map(CoreJSON.string)),
                 "models_reported_at": .string(modelsReportedAt)])
    }

    public func samePayload(_ other: AgentMachineOffer) -> Bool {
        bindingId == other.bindingId && label == other.label && offered == other.offered && modelIds == other.modelIds
    }
}

// MARK: - Reference rules (agents-contract.js)

public enum AgentAuthority: Sendable, Equatable { case owner, delegate }

public struct AgentRequested: Sendable, Equatable {
    /// An authorised child that lost to `winnerId` on the same base (a stale sibling): surfaced as superseded, never
    /// applied or retried blindly.
    public struct Conflict: Sendable, Equatable, Hashable {
        public let id: String
        public let baseEditionId: String
        public let winnerId: String
    }

    public let edition: AgentEdition?
    public let root: AgentEdition?
    /// The last edition of the valid chain (may be a backup with no root), the base of the next save.
    public let head: AgentEdition?
    /// The last edition on the path that was applied or written by the owner: the reference for "no widening".
    public let baseline: AgentEdition?
    public let path: [String]
    public let rejected: [String]
    public let conflicts: [Conflict]
    public let ignored: [String]

    /// `nextEdition`: the valid chain head + 1, or no base and 1. Ignored, rejected and conflicting rows never count.
    public var next: (baseEditionId: String, revisionNo: Int64) {
        head.map { ($0.id, $0.revisionNo + 1) } ?? ("", 1)
    }
}

extension AgentDefinitions {
    /// Actor ids explicitly delegated by the workspace owner: live grants created by the owner with read and write.
    /// `members` (the current workspace member actor ids) is required: a grantee who is not a current member is never a
    /// delegate, and without a member set nobody is (fail closed).
    public static func ownerDelegates(_ grants: [AgentGrant], ownerActorId: String, members: Set<String>?) -> Set<String> {
        guard let members else { return [] }
        let owner = ownerActorId.lowercased()
        let current = Set(members.map { $0.lowercased() })
        return Set(grants.filter { g in g.meta.creatorActorId == owner && g.canRead && g.canWrite
            && current.contains(g.granteeId) }.map(\.granteeId))
    }

    /// Instructors, roles and channel grants never qualify.
    public static func authorAuthority(_ author: String, ownerActorId: String, delegates: Set<String>) -> AgentAuthority? {
        let author = author.lowercased()
        if author == ownerActorId.lowercased() { return .owner }
        return delegates.contains(author) ? .delegate : nil
    }

    public static func inOwnerScope(_ meta: AgentRowMeta, ownerActorId: String) -> Bool { meta.ownerId == ownerActorId.lowercased() }

    static let roots: Set<AgentEdition.Kind> = [.create, .adopt, .promote]
    static let ownerOnly: Set<AgentEdition.Kind> = [.adopt, .promote]

    /// `requestedEdition`: the head of the owner-scoped chain of one agent, anchored on the applied edition. Nothing is
    /// reserved: a revision is its base's + 1 (1 without a base) and other numbers are ignored. At each step the best
    /// eligible child wins: the applied path, then a root over a backup, then owner over delegate, then earliest server
    /// time and id. Pending children by authors not authorised now are rejected.
    ///
    /// `reportedEditionId` is only for a caller that can't read peer grants (a delegate's device): non-nil, it also trusts
    /// the path to the requested edition the owner session reported in its status (ranked after the applied path), and
    /// leaves edits by authors it can't place unjudged (`ignored`, never `rejected`). The baseline still comes only from
    /// the applied path and owner-written editions, so an unapplied peer widening never becomes the reference. The owner
    /// session and the host pass nil and judge every author themselves.
    public static func requestedEdition(_ editions: [AgentEdition], ownerActorId: String, agentId: String,
                                        authority: (AgentEdition) -> AgentAuthority?, appliedEditionId: String = "",
                                        reportedEditionId: String? = nil) -> AgentRequested {
        let scoped = editions.filter { inOwnerScope($0.meta, ownerActorId: ownerActorId) && $0.agentId == agentId }
        let byId = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func ancestors(_ id: String) -> Set<String> {
            var out = Set<String>()
            var cursor = byId[id]
            while let a = cursor, !out.contains(a.id) { out.insert(a.id); cursor = byId[a.baseEditionId] }
            return out
        }
        let trusted = ancestors(appliedEditionId)
        let reported = reportedEditionId.map(ancestors) ?? []
        let blind = reportedEditionId != nil
        func allowed(_ e: AgentEdition) -> Bool {
            if trusted.contains(e.id) || reported.contains(e.id) { return true }
            switch authority(e) {
            case .owner?: return true
            case .delegate?: return !ownerOnly.contains(e.kind)
            case nil: return false
            }
        }
        func follows(_ head: AgentEdition?, _ root: AgentEdition?, _ e: AgentEdition) -> Bool {
            guard e.revisionNo == (head.map { $0.revisionNo + 1 } ?? 1) else { return false }
            guard let head else { return roots.contains(e.kind) || e.kind == .backup }
            if head.kind == .backup { return e.kind == .backup || e.kind == .promote }
            guard let root else { return false }
            return e.kind == .edit && e.machineBindingId == root.machineBindingId && e.homeWorkspaceId == root.homeWorkspaceId
        }
        func rank(_ e: AgentEdition) -> [Int] {
            [trusted.contains(e.id) ? 0 : reported.contains(e.id) ? 1 : 2, e.kind == .backup ? 1 : 0, authority(e) == .owner ? 0 : 1]
        }
        func better(_ a: AgentEdition, _ b: AgentEdition) -> Bool {
            let (x, y) = (rank(a), rank(b))
            if x != y { return x.lexicographicallyPrecedes(y) }
            return a.meta.createdAt != b.meta.createdAt ? a.meta.createdAt < b.meta.createdAt : a.id < b.id
        }
        var rejected: [String] = [], path: [AgentEdition] = [], conflicts: [AgentRequested.Conflict] = []
        var head: AgentEdition?, root: AgentEdition?
        while true {
            let children = scoped.filter { e in e.baseEditionId == (head?.id ?? "") && !path.contains(where: { $0.id == e.id }) && follows(head, root, e) }
            for e in children where !allowed(e) && !(blind && authority(e) == nil) && !rejected.contains(e.id) { rejected.append(e.id) }
            let eligible = children.filter(allowed).sorted(by: better)
            guard let next = eligible.first else { break }
            conflicts += eligible.dropFirst().map { .init(id: $0.id, baseEditionId: $0.baseEditionId, winnerId: next.id) }
            path.append(next)
            head = next
            if roots.contains(next.kind) { root = next }
        }
        let edition = root == nil ? nil : path.last
        let rootIndex = root.flatMap { r in path.firstIndex { $0.id == r.id } }
        let baseline = rootIndex.flatMap { start in
            path[start...].last { trusted.contains($0.id) || authority($0) == .owner }
        }
        let onPath = Set(path.map(\.id)), lost = Set(conflicts.map(\.id))
        return AgentRequested(edition: edition, root: root, head: path.last, baseline: baseline, path: path.map(\.id),
                              rejected: rejected, conflicts: conflicts,
                              ignored: scoped.filter { !onPath.contains($0.id) && !rejected.contains($0.id) && !lost.contains($0.id) }.map(\.id))
    }

    /// `admission`: nil when the owner session may act (beyond every existing host check), else a status reason.
    public static func admission(_ edition: AgentEdition, authority: AgentAuthority?, offeredBindings: Set<String>,
                                 knownLocalAgent: Bool, baseline: AgentEdition?) -> String? {
        guard let authority else { return "unauthorised" }
        if edition.kind == .backup { return "not_applicable" }
        if ownerOnly.contains(edition.kind) && authority != .owner { return "owner_required" }
        if edition.kind == .adopt && !knownLocalAgent { return "unknown_local_agent" }
        if edition.kind == .create && authority == .delegate && !offeredBindings.contains(edition.machineBindingId) { return "binding_not_offered" }
        if edition.kind == .edit && authority == .delegate
            && (baseline.map { edition.settings.expandsAccess(from: $0.settings) } ?? true) { return "owner_approval_required" }
        return nil
    }

    /// An explicit choice never falls back to the default; an empty `model_id` never picks an explicit model.
    public static func modelUsable(_ modelIds: [String], harness: AgentHarness, modelId: String) -> Bool {
        modelIds.contains(modelId.isEmpty ? harness.rawValue : harness.rawValue + "/" + modelId)
    }

    /// Selector choices: `("", "default")` for a default-only harness, else each reported model of that harness.
    public static func modelChoices(_ modelIds: [String], harness: AgentHarness) -> [(modelId: String, label: String)] {
        let prefix = harness.rawValue + "/"
        return modelIds.compactMap { entry in
            if entry == harness.rawValue { return ("", "default") }
            guard entry.hasPrefix(prefix) else { return nil }
            let id = String(entry.dropFirst(prefix.count))
            return (id, id)
        }
    }

    static func newest(_ a: AgentRowMeta, _ b: AgentRowMeta) -> Bool {
        a.createdAt != b.createdAt ? a.createdAt > b.createdAt : a.id > b.id
    }

    /// Bindings the owner currently offers for delegated drafting (newest owner-written row per binding).
    public static func offeredBindings(_ machines: [AgentMachineOffer], ownerActorId: String) -> Set<String> {
        let owner = ownerActorId.lowercased()
        var latest: [String: AgentMachineOffer] = [:]
        for m in machines.sorted(by: { newest($0.meta!, $1.meta!) }) where m.meta?.ownerId == owner && m.meta?.creatorActorId == owner
            && latest[m.bindingId] == nil { latest[m.bindingId] = m }
        return Set(latest.values.filter(\.offered).map(\.bindingId))
    }

    /// The newest owner-written status of one agent, or nil. Statuses written by anyone else are never shown.
    public static func currentStatus(_ rows: [AgentStatus], ownerActorId: String, agentId: String) -> AgentStatus? {
        let owner = ownerActorId.lowercased()
        return rows.filter { $0.meta?.ownerId == owner && $0.meta?.creatorActorId == owner && $0.agentId == agentId }
            .sorted { newest($0.meta!, $1.meta!) }.first
    }

    /// Whether every non-revoked machine has reported `model_ids` (shared interop vector `activation_ready`). Informational only: it is
    /// never a precondition of approving storage 7, which must work with failed, offline or outdated devices.
    public static func activationReady(_ devices: [(revoked: Bool, modelsReportedAt: String?)]) -> Bool {
        devices.filter { !$0.revoked }.allSatisfy { ($0.modelsReportedAt ?? "").isEmpty == false }
    }
}
