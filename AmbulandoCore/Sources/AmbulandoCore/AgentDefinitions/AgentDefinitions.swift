import Foundation

/// Ambulando Agents remote configuration (App Data `agent_editions`, `agent_delegations`, `agent_status`).
/// Rows are parsed with closed schemas; authority is decided here and enforced by the target machine's owner session.
/// Purpose, personality, AGENTS.md, memory, files, keys and credentials never appear in these payloads.
public enum AgentDefinitions {
    public static let editionSchema = "ambulando.agent-edition.v1"
    public static let statusSchema = "ambulando.agent-status.v1"
    public static let templateRef = "ambulando-agent"
    public static let templateVersion = "1"
    public static let maxModelIds = 64

    static func isModelId(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/@+\-]{0,127}/) != nil
    }

    static func lowerUUID(_ value: CoreJSON?) -> String? {
        guard let text = value?.text, UUID(uuidString: text)?.uuidString.lowercased() == text else { return nil }
        return text
    }

    static func closed(_ value: CoreJSON?, _ keys: Set<String>) -> [String: CoreJSON]? {
        guard let fields = value?.fields, Set(fields.keys) == keys else { return nil }
        return fields
    }

    static func validName(_ name: String) -> Bool {
        (1...80).contains(name.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

public enum AgentHarness: String, CaseIterable, Sendable, Codable {
    case pi
    case claudeCode = "claude_code"
    case codex
    case opencode
    case antigravity

    /// A CLI harness that only supports its own default model is offered as this single ID.
    public var defaultModelId: String? { self == .pi ? nil : rawValue + ":default" }
}

public enum AgentInternetMode: String, CaseIterable, Sendable, Codable {
    case off
    case hours24 = "24h"
    case days7 = "7d"
    case always

    var rank: Int {
        switch self {
        case .off: 0
        case .hours24: 1
        case .days7: 2
        case .always: 3
        }
    }
}

public struct AgentFolder: Sendable, Equatable, Hashable, Codable {
    public enum Mode: String, Sendable, Codable { case readOnly = "read_only", readWrite = "read_write" }
    public let path: String
    public let mode: Mode

    public init(path: String, mode: Mode) throws {
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw FreshCoreError("agent_folder_invalid")
        }
        self.path = "/" + path.split(separator: "/").joined(separator: "/")
        self.mode = mode
    }

    /// True when this grant already allows `other`: same or parent folder, and at least the requested mode.
    public func covers(_ other: AgentFolder) -> Bool {
        let parent = path == "/" ? "/" : path + "/"
        guard other.path == path || other.path.hasPrefix(parent) else { return false }
        return mode == .readWrite || other.mode == .readOnly
    }
}

/// Settings carried by an edition: the only remotely configurable state.
public struct AgentPortableSettings: Sendable, Equatable {
    public var name: String
    public var harness: AgentHarness
    public var modelId: String
    public var instructors: [String]
    public var internet: AgentInternetMode
    public var folders: [AgentFolder]

    public init(name: String, harness: AgentHarness, modelId: String, instructors: [String],
                internet: AgentInternetMode, folders: [AgentFolder]) throws {
        guard AgentDefinitions.validName(name), AgentDefinitions.isModelId(modelId),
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

    /// Filesystem, internet or instructor widening relative to `current`. Only the owner may widen.
    public func widens(from current: AgentPortableSettings?) -> [String] {
        let baseInternet = current?.internet ?? .off
        let baseFolders = current?.folders ?? []
        let baseInstructors = Set(current?.instructors ?? [])
        var reasons: [String] = []
        if internet.rank > baseInternet.rank { reasons.append("internet") }
        if folders.contains(where: { folder in !baseFolders.contains { $0.covers(folder) } }) { reasons.append("folders") }
        if instructors.contains(where: { !baseInstructors.contains($0) }) { reasons.append("instructors") }
        return reasons
    }
}

public struct AgentEdition: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case create, edit, backup, promote }

    public let id: String
    public let agentId: String
    public let revisionNo: Int64
    public let kind: Kind
    public let baseEditionId: String?
    public let homeWorkspaceId: String
    public let machineBindingId: String
    public let settings: AgentPortableSettings
    public let templateRef: String
    public let templateVersion: String
    public let creatorActorId: String
    public let channelId: String?
    public let createdAt: String?

    public init(id: String, agentId: String, revisionNo: Int64, kind: Kind, baseEditionId: String?,
                homeWorkspaceId: String, machineBindingId: String, settings: AgentPortableSettings,
                templateRef: String = AgentDefinitions.templateRef, templateVersion: String = AgentDefinitions.templateVersion,
                creatorActorId: String, channelId: String? = nil, createdAt: String? = nil) throws {
        guard [id, agentId, homeWorkspaceId, machineBindingId, creatorActorId].allSatisfy({ AgentDefinitions.lowerUUID(.string($0)) != nil }),
              baseEditionId.map({ AgentDefinitions.lowerUUID(.string($0)) != nil }) ?? true,
              (1...Int64(Int32.max)).contains(revisionNo),
              kind == .create ? revisionNo == 1 && baseEditionId == nil : kind == .edit ? baseEditionId != nil : true,
              !templateRef.isEmpty, templateRef.count <= 64, (1...32).contains(templateVersion.count) else {
            throw FreshCoreError("agent_edition_invalid")
        }
        self.id = id
        self.agentId = agentId
        self.revisionNo = revisionNo
        self.kind = kind
        self.baseEditionId = baseEditionId
        self.homeWorkspaceId = homeWorkspaceId
        self.machineBindingId = machineBindingId
        self.settings = settings
        self.templateRef = templateRef
        self.templateVersion = templateVersion
        self.creatorActorId = creatorActorId
        self.channelId = channelId
        self.createdAt = createdAt
    }

    static let payloadKeys: Set<String> = ["schema", "agent_id", "revision_no", "kind", "base_edition_id", "home_workspace_id",
                                           "machine_binding_id", "name", "harness", "model_id", "instructors", "internet",
                                           "folders", "template"]

    /// Parses one `agent_editions` row (columns `id`, `payload`; identity and revision live in the payload).
    /// Tombstoned or malformed rows are rejected rather than repaired.
    public init(row: CoreJSON) throws {
        guard row["deleted_at"] == nil || row["deleted_at"] == .null,
              let id = AgentDefinitions.lowerUUID(row["id"]),
              let creator = AgentDefinitions.lowerUUID(row["created_by_actor_id"]),
              let p = AgentDefinitions.closed(row["payload"], Self.payloadKeys),
              p["schema"]?.text == AgentDefinitions.editionSchema,
              let agent = AgentDefinitions.lowerUUID(p["agent_id"]), let revision = p["revision_no"]?.number,
              let kind = p["kind"]?.text.flatMap(Kind.init(rawValue:)),
              let home = AgentDefinitions.lowerUUID(p["home_workspace_id"]),
              let machine = AgentDefinitions.lowerUUID(p["machine_binding_id"]),
              let name = p["name"]?.text, let harness = p["harness"]?.text.flatMap(AgentHarness.init(rawValue:)),
              let model = p["model_id"]?.text, let instructorValues = p["instructors"]?.values,
              let internet = p["internet"]?.text.flatMap(AgentInternetMode.init(rawValue:)),
              let folderValues = p["folders"]?.values,
              let template = AgentDefinitions.closed(p["template"], ["ref", "version"]),
              let ref = template["ref"]?.text, let version = template["version"]?.text else {
            throw FreshCoreError("agent_edition_invalid")
        }
        // The wire has no nulls: an empty string means no base edition.
        let base: String?
        switch p["base_edition_id"]?.text {
        case ""?: base = nil
        case let text?: guard let parsed = AgentDefinitions.lowerUUID(.string(text)) else { throw FreshCoreError("agent_edition_invalid") }; base = parsed
        case nil: throw FreshCoreError("agent_edition_invalid")
        }
        let instructors = try instructorValues.map { value -> String in
            guard let text = value.text else { throw FreshCoreError("agent_edition_invalid") }
            return text
        }
        let folders = try folderValues.map { value -> AgentFolder in
            guard let f = AgentDefinitions.closed(value, ["path", "mode"]), let path = f["path"]?.text,
                  let mode = f["mode"]?.text.flatMap(AgentFolder.Mode.init(rawValue:)) else { throw FreshCoreError("agent_edition_invalid") }
            return try AgentFolder(path: path, mode: mode)
        }
        let settings = try AgentPortableSettings(name: name, harness: harness, modelId: model, instructors: instructors,
                                                 internet: internet, folders: folders)
        try self.init(id: id, agentId: agent, revisionNo: revision, kind: kind, baseEditionId: base, homeWorkspaceId: home,
                      machineBindingId: machine, settings: settings, templateRef: ref, templateVersion: version,
                      creatorActorId: creator, channelId: AgentDefinitions.lowerUUID(row["container_id"]),
                      createdAt: row["created_at"]?.text)
    }

    /// The closed payload written with a new edition.
    public var payload: CoreJSON {
        .object([
            "schema": .string(AgentDefinitions.editionSchema), "agent_id": .string(agentId), "revision_no": .integer(revisionNo),
            "kind": .string(kind.rawValue), "base_edition_id": .string(baseEditionId ?? ""),
            "home_workspace_id": .string(homeWorkspaceId), "machine_binding_id": .string(machineBindingId),
            "name": .string(settings.name), "harness": .string(settings.harness.rawValue), "model_id": .string(settings.modelId),
            "instructors": .array(settings.instructors.map(CoreJSON.string)), "internet": .string(settings.internet.rawValue),
            "folders": .array(settings.folders.map { .object(["path": .string($0.path), "mode": .string($0.mode.rawValue)]) }),
            "template": .object(["ref": .string(templateRef), "version": .string(templateVersion)]),
        ])
    }

    /// Insert fields for `agent_editions`.
    public var rowFields: CoreJSON { .object(["id": .string(id), "payload": payload]) }
}

public struct AgentStatus: Sendable, Equatable {
    public enum State: String, Sendable { case awaitingLocalApproval = "awaiting_local_approval", provisioned, applied, blocked, rejected }

    public let agentId: String
    public let machineBindingId: String
    public let requestedEditionId: String
    public let requestedRevisionNo: Int64
    public let appliedEditionId: String?
    public let appliedRevisionNo: Int64?
    public let state: State
    public let reason: String
    public let agentNpub: String?
    public var creatorActorId: String?
    public var createdAt: String?

    public init(agentId: String, machineBindingId: String, requestedEditionId: String, requestedRevisionNo: Int64,
                appliedEditionId: String?, appliedRevisionNo: Int64?, state: State, reason: String, agentNpub: String?) throws {
        guard [agentId, machineBindingId, requestedEditionId].allSatisfy({ AgentDefinitions.lowerUUID(.string($0)) != nil }),
              (appliedEditionId == nil) == (appliedRevisionNo == nil),
              appliedEditionId.map({ AgentDefinitions.lowerUUID(.string($0)) != nil }) ?? true,
              requestedRevisionNo > 0, (appliedRevisionNo ?? 1) > 0, reason.count <= 500,
              agentNpub.map(NostrKeys.isValidNpub) ?? true else { throw FreshCoreError("agent_status_invalid") }
        self.agentId = agentId
        self.machineBindingId = machineBindingId
        self.requestedEditionId = requestedEditionId
        self.requestedRevisionNo = requestedRevisionNo
        self.appliedEditionId = appliedEditionId
        self.appliedRevisionNo = appliedRevisionNo
        self.state = state
        self.reason = reason
        self.agentNpub = agentNpub
    }

    static let payloadKeys: Set<String> = ["schema", "agent_id", "machine_binding_id", "requested_edition_id", "requested_revision_no",
                                           "applied_edition_id", "applied_revision_no", "state", "reason", "agent_npub"]

    public init(row: CoreJSON) throws {
        guard row["deleted_at"] == nil || row["deleted_at"] == .null,
              let agent = AgentDefinitions.lowerUUID(row["agent_id"]),
              let creator = AgentDefinitions.lowerUUID(row["created_by_actor_id"]),
              let p = AgentDefinitions.closed(row["payload"], Self.payloadKeys), p["schema"]?.text == AgentDefinitions.statusSchema,
              p["agent_id"]?.text == agent, let machine = AgentDefinitions.lowerUUID(p["machine_binding_id"]),
              let requested = AgentDefinitions.lowerUUID(p["requested_edition_id"]),
              let requestedNo = p["requested_revision_no"]?.number,
              let state = p["state"]?.text.flatMap(State.init(rawValue:)), let reason = p["reason"]?.text else {
            throw FreshCoreError("agent_status_invalid")
        }
        // The wire has no nulls: "" and 0 mean not applied yet, "" means no agent identity yet.
        func optional<T>(_ key: String, empty: CoreJSON, _ parse: (CoreJSON) -> T?) throws -> T? {
            guard let value = p[key] else { throw FreshCoreError("agent_status_invalid") }
            if value == empty { return nil }
            guard let parsed = parse(value) else { throw FreshCoreError("agent_status_invalid") }
            return parsed
        }
        try self.init(agentId: agent, machineBindingId: machine, requestedEditionId: requested, requestedRevisionNo: requestedNo,
                      appliedEditionId: optional("applied_edition_id", empty: .string("")) { AgentDefinitions.lowerUUID($0) },
                      appliedRevisionNo: optional("applied_revision_no", empty: .integer(0)) { $0.number },
                      state: state, reason: reason, agentNpub: optional("agent_npub", empty: .string("")) { $0.text })
        creatorActorId = creator
        createdAt = row["created_at"]?.text
    }

    public var payload: CoreJSON {
        .object([
            "schema": .string(AgentDefinitions.statusSchema), "agent_id": .string(agentId), "machine_binding_id": .string(machineBindingId),
            "requested_edition_id": .string(requestedEditionId), "requested_revision_no": .integer(requestedRevisionNo),
            "applied_edition_id": .string(appliedEditionId ?? ""), "applied_revision_no": .integer(appliedRevisionNo ?? 0),
            "state": .string(state.rawValue), "reason": .string(reason), "agent_npub": .string(agentNpub ?? ""),
        ])
    }

    public func rowFields(id: String) -> CoreJSON {
        .object(["id": .string(id), "agent_id": .string(agentId), "payload": payload])
    }

    /// Same reported outcome, ignoring row identity and time; an unchanged outcome is not rewritten.
    public func sameOutcome(_ other: AgentStatus) -> Bool {
        agentId == other.agentId && machineBindingId == other.machineBindingId && requestedEditionId == other.requestedEditionId
            && appliedEditionId == other.appliedEditionId && state == other.state && reason == other.reason && agentNpub == other.agentNpub
    }
}

/// A live Chief of Staff delegation: an `agent_delegations` row created by the workspace owner for another member.
public struct AgentDelegation: Sendable, Equatable {
    public let id: String
    public let granteeActorId: String
    public let creatorActorId: String

    public init(row: CoreJSON) throws {
        guard row["deleted_at"] == nil || row["deleted_at"] == .null, let id = AgentDefinitions.lowerUUID(row["id"]),
              let grantee = AgentDefinitions.lowerUUID(row["grantee_id"]),
              let creator = AgentDefinitions.lowerUUID(row["created_by_actor_id"]) else { throw FreshCoreError("agent_delegation_invalid") }
        self.id = id
        granteeActorId = grantee
        creatorActorId = creator
    }
}

/// What one workspace channel says about one agent, after authority filtering.
public struct AgentDefinitionView: Sendable, Equatable, Identifiable {
    public enum Authority: Sendable, Equatable { case owner, delegate }

    public var id: String { agentId }
    public let agentId: String
    /// The authorised revision-1 `create`, or the owner's `promote` that made this workspace home. Edits attach to it.
    /// Nil when no authorised editor created or promoted the agent here.
    public let anchor: AgentEdition?
    /// Highest authorised `create`/`edit`/`promote` addressed to this workspace as home.
    public let requested: AgentEdition?
    public let requestedAuthority: Authority?
    /// Latest authorised passive backup held here for an agent whose home is elsewhere.
    public let backup: AgentEdition?
    /// Newest status written by the workspace owner. Status from anyone else is never shown.
    public let status: AgentStatus?
    /// Editions present but ignored (unauthorised creator, wrong kind or unauthorised promotion).
    public let ignored: [AgentEdition]

    public var nextRevisionNo: Int64 { (([anchor, requested, backup].compactMap { $0?.revisionNo } + ignored.map(\.revisionNo)).max() ?? 0) + 1 }
    public var pending: Bool { requested.map { $0.id != status?.appliedEditionId } ?? false }
}

extension AgentDefinitions {
    /// Resolves editions, delegations and status rows read from one channel of `workspaceId`.
    /// Authorised = created by `ownerActorId`, or by a grantee of a live delegation the owner created in the same channel.
    /// Promotion is owner-only. Unauthorised rows can occupy revision numbers but never become requested, and status
    /// rows not created by the owner are discarded, so neither can be squatted or spoofed into effect.
    public static func resolve(editions: [AgentEdition], delegations: [AgentDelegation], statuses: [AgentStatus],
                               ownerActorId: String, workspaceId: String) -> [AgentDefinitionView] {
        let delegates = Set(delegations.filter { $0.creatorActorId == ownerActorId && $0.granteeActorId != ownerActorId }
            .map(\.granteeActorId))
        func authority(_ e: AgentEdition) -> AgentDefinitionView.Authority? {
            if e.creatorActorId == ownerActorId { return .owner }
            if e.kind != .promote, delegates.contains(e.creatorActorId) { return .delegate }
            return nil
        }
        let ownStatus = statuses.filter { $0.creatorActorId == ownerActorId }
        return Dictionary(grouping: editions, by: \.agentId).keys.sorted().map { agent in
            // Revision numbers are not unique on the server. Order by number, then creation, then ID; the first authorised
            // edition at a number wins and later duplicates are ignored, so a racing or squatting row cannot replace it.
            let rows = editions.filter { $0.agentId == agent }.sorted {
                ($0.revisionNo, $0.createdAt ?? "", $0.id) < ($1.revisionNo, $1.createdAt ?? "", $1.id)
            }
            var ignored: [AgentEdition] = []
            var taken = Set<Int64>()
            var anchor: AgentEdition?
            var requested: AgentEdition?
            var requestedAuthority: AgentDefinitionView.Authority?
            var backup: AgentEdition?
            for edition in rows {
                guard let who = authority(edition), taken.insert(edition.revisionNo).inserted else { ignored.append(edition); continue }
                switch edition.kind {
                case .create where edition.homeWorkspaceId == workspaceId && anchor == nil,
                     .promote where edition.homeWorkspaceId == workspaceId:
                    if anchor == nil || edition.kind == .promote { anchor = edition }
                    requested = edition
                    requestedAuthority = who
                case .edit where anchor != nil && edition.homeWorkspaceId == workspaceId:
                    requested = edition
                    requestedAuthority = who
                case .backup where edition.homeWorkspaceId != workspaceId:
                    backup = edition
                default:
                    ignored.append(edition)
                }
            }
            let status = ownStatus.filter { $0.agentId == agent }
                .max { ($0.createdAt ?? "", $0.requestedRevisionNo) < ($1.createdAt ?? "", $1.requestedRevisionNo) }
            return AgentDefinitionView(agentId: agent, anchor: anchor, requested: requested, requestedAuthority: requestedAuthority,
                                       backup: backup, status: status, ignored: ignored)
        }
    }
}

/// The local state of an agent as known to the target machine's owner session.
public struct AgentLocalState: Sendable, Equatable {
    /// Workspace the machine currently treats as this agent's home.
    public let homeWorkspaceId: String
    /// Settings currently in effect locally, expressed portably.
    public let current: AgentPortableSettings
    /// Edition last applied by this machine (from its own status), if any.
    public let appliedEditionId: String?
    public let appliedRevisionNo: Int64?
    public let agentNpub: String

    public init(homeWorkspaceId: String, current: AgentPortableSettings, appliedEditionId: String?, appliedRevisionNo: Int64?, agentNpub: String) {
        self.homeWorkspaceId = homeWorkspaceId
        self.current = current
        self.appliedEditionId = appliedEditionId
        self.appliedRevisionNo = appliedRevisionNo
        self.agentNpub = agentNpub
    }
}

/// What the target machine's owner session does next for one definition.
public enum AgentMachineStep: Sendable, Equatable {
    /// Not addressed to this machine, superseded, or nothing to do.
    case none
    /// A new agent: ask the local owner, then provision, enrol and apply `edition`.
    case awaitLocalApproval(AgentEdition)
    /// Apply `edition` through the existing provider, folder, internet and instructor operations.
    case apply(AgentEdition)
    /// Promote this workspace to home, then apply `edition`.
    case promote(AgentEdition)
    /// Keep the working revision and report `reason`.
    case block(AgentEdition, reason: String)
}

extension AgentDefinitions {
    /// Decides the next step on the machine identified by `machineBindingId`, in workspace `workspaceId`.
    /// - Parameters:
    ///   - local: the existing local agent for this definition, if one is already provisioned.
    ///   - usableModels: the IDs this machine currently reports. An explicit choice outside it is blocked, never substituted.
    ///   - availableHarnesses: harness runners installed now. Nothing is installed to satisfy a request.
    public static func nextStep(_ view: AgentDefinitionView, machineBindingId: String, workspaceId: String,
                                local: AgentLocalState?, usableModels: Set<String>,
                                availableHarnesses: Set<AgentHarness>) -> AgentMachineStep {
        guard let creation = view.anchor, let requested = view.requested,
              creation.machineBindingId == machineBindingId else { return .none }
        if requested.kind == .promote {
            guard let local else { return .block(requested, reason: "agent_not_on_machine") }
            if local.homeWorkspaceId == workspaceId, local.appliedEditionId == requested.id { return .none }
            if let reason = invalid(requested, creation: creation, local: local, authority: view.requestedAuthority,
                                    usableModels: usableModels, availableHarnesses: availableHarnesses) {
                return .block(requested, reason: reason)
            }
            return local.homeWorkspaceId == workspaceId ? .apply(requested) : .promote(requested)
        }
        guard let local else {
            if requested.templateRef != templateRef || requested.templateVersion != templateVersion {
                return .block(requested, reason: "template_unsupported")
            }
            if let reason = invalid(requested, creation: creation, local: nil, authority: view.requestedAuthority,
                                    usableModels: usableModels, availableHarnesses: availableHarnesses) {
                return .block(requested, reason: reason)
            }
            return .awaitLocalApproval(requested)
        }
        guard local.homeWorkspaceId == workspaceId else { return .none }
        if local.appliedEditionId == requested.id { return .none }
        if let applied = local.appliedRevisionNo, applied > requested.revisionNo { return .none }
        if let reason = invalid(requested, creation: creation, local: local, authority: view.requestedAuthority,
                                usableModels: usableModels, availableHarnesses: availableHarnesses) {
            return .block(requested, reason: reason)
        }
        return .apply(requested)
    }

    static func invalid(_ e: AgentEdition, creation: AgentEdition, local: AgentLocalState?, authority: AgentDefinitionView.Authority?,
                        usableModels: Set<String>, availableHarnesses: Set<AgentHarness>) -> String? {
        guard let authority else { return "unauthorised" }
        if e.machineBindingId != creation.machineBindingId { return "binding_changed" }
        let current = local?.current
        let harnessChanged = current?.harness != e.settings.harness
        let modelChanged = harnessChanged || current?.modelId != e.settings.modelId
        if harnessChanged, !availableHarnesses.contains(e.settings.harness) { return "harness_unavailable" }
        if modelChanged {
            if let only = e.settings.harness.defaultModelId, e.settings.modelId != only { return "model_unavailable" }
            if e.settings.harness == .pi, e.settings.modelId.hasSuffix(":default") { return "model_unavailable" }
            if !usableModels.contains(e.settings.modelId) { return "model_unavailable" }
        }
        if authority != .owner, !e.settings.widens(from: current).isEmpty { return "owner_approval_required" }
        return nil
    }

    /// Bounded, deduplicated, sorted model report. Default-only CLI harnesses come first so a long catalogue can't hide them.
    public static func modelReport(installed: [AgentHarness], catalogue: [String]) -> [String] {
        let defaults = Set(installed.compactMap(\.defaultModelId)).sorted()
        let rest = Set(catalogue.filter(isModelId)).subtracting(defaults).filter { !$0.hasSuffix(":default") }.sorted()
        return Array((defaults + rest).prefix(maxModelIds))
    }
}
