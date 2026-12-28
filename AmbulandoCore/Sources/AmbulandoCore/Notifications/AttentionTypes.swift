import Foundation
import CoreFoundation

/// Shared actor/workspace preference. Keep the original JSON so newer clients' fields survive a toggle.
public struct AttentionTypes: Sendable, Equatable {
    public static let key = "ambulando.attention-types"
    public static let kinds = ["chat", "document", "task", "file", "other"]
    public let value: String?
    private let disabled: Set<String>
    private let compatible: Bool
    public init(_ value: String? = nil) {
        self.value = value
        let object = Self.decode(value)
        self.disabled = Set(object?["disabled"] as? [String] ?? [])
        self.compatible = value == nil || object != nil
    }
    private static func decode(_ value: String?) -> [String: Any]? {
        guard let value, let data = value.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = o["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              o["disabled"] is [String] else { return nil }
        return o
    }
    public var editable: Bool { compatible }
    public func allows(_ kind: String) -> Bool {
        guard Self.kinds.contains(kind) else { return true }
        return !disabled.contains(kind)
    }
    public func setting(_ kind: String, on: Bool) throws -> AttentionTypes {
        guard editable, Self.kinds.contains(kind) else { throw AttentionPreferenceError.incompatible }
        var o = Self.decode(value) ?? ["version": 1, "disabled": [String]()]
        var disabled = (o["disabled"] as? [String] ?? []).filter { $0 != kind }
        if !on { disabled.append(kind) }
        o["disabled"] = disabled
        return AttentionTypes(String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
    }
    public func allows(_ state: ViewStateRecord) -> Bool {
        allows(state.resourceType == .thread ? "chat" : state.resourceType.rawValue)
    }
    /// Historical notification target spellings share the same attention family across clients.
    public static func targetKind(_ kind: String) -> String {
        switch kind {
        case "thread", "message", "channel", "dm", "chat": "chat"
        case "doc", "doc_comment", "document", "document_comment": "document"
        case "task", "task_comment": "task"
        case "file", "file_comment": "file"
        default: "other"
        }
    }
    public func allows(_ item: NotificationItem) -> Bool {
        let kind: String = switch item.target {
        case .thread, .channel: "chat"
        case .task: "task"
        case .doc: "document"
        case .file: "file"
        case .generic(let kind): Self.targetKind(kind)
        default: "other"
        }
        return allows(kind)
    }
    public func deck(_ items: [DeckActivity.Item]) -> [DeckActivity.Item] {
        items.filter { !$0.isUnread || allows($0.kind.rawValue) }
    }
}

public enum AttentionPreferenceError: LocalizedError {
    case incompatible, changedElsewhere, pending
    public var errorDescription: String? {
        switch self {
        case .incompatible: "This saved preference uses an unsupported format. All types remain visible; update Ambulando to change it."
        case .changedElsewhere: "This choice changed on another device. The latest choice is shown; review it and choose again."
        case .pending: "The previous save is not confirmed. Retry it before changing another switch."
        }
    }
}

public struct AttentionPreferenceState: Codable, Sendable, Equatable {
    public struct Mutation: Codable, Sendable, Equatable {
        public let value: String
        public let expectedRowVersion: Int
        public let id: String
    }
    public var value: String? = nil
    public var rowVersion = 0
    public var loaded = false
    struct BindingIntent: Codable, Sendable, Equatable {
        let value: String
        let version: Int
    }
    var bindingIntent: BindingIntent?
    public var awaitingInboxUpdate: Bool { bindingIntent != nil }
    public var pending: Mutation? = nil
    public var error: String? = nil
    public init() {}
    public var types: AttentionTypes { AttentionTypes(value) }
    public static func cacheKey(_ boundary: WorkspaceBoundary) -> String { "attention-types.v1:" + boundary.id }
    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

extension TowerAPI {
    func attentionPreference(workspaceId: String, appNpub: String, key: String = AttentionTypes.key, mutation: AttentionPreferenceState.Mutation? = nil) async throws -> AttentionPreferenceState {
        guard lowerUUID(workspaceId) != nil else { throw TowerError.unsafePath }
        let path = "/api/v4/flightdeck-pg/workspaces/\(workspaceId.lowercased())/me/preferences/\(key)"
        let body = try mutation.map { try rawJSON(["value": $0.value, "expected_row_version": $0.expectedRowVersion, "mutation_id": $0.id]) }
        let (status, data) = try await client.exchange(method: mutation == nil ? "GET" : "PUT", path: path, appNpub: appNpub, jsonBody: body)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else { throw TowerError.http(status: status, code: o["code"] as? String ?? o["error"] as? String, stage: "attention types") }
        if let identity = o["identity"] as? [String: Any], let w = identity["workspace_id"] as? String, w.lowercased() != workspaceId.lowercased() { throw TowerError.malformed("attention preference workspace") }
        var state = AttentionPreferenceState()
        if let row = o["preference"] as? [String: Any] {
            guard let value = row["value"] as? String, let version = flexibleInt(row["row_version"]), version > 0,
                  row["preference_key"] as? String == key,
                  (row["workspace_id"] as? String)?.lowercased() == workspaceId.lowercased() else { throw TowerError.malformed("attention preference") }
            state.value = value; state.rowVersion = version
        } else if !(o["preference"] is NSNull) { throw TowerError.malformed("attention preference") }
        state.loaded = true
        return state
    }
}

extension StoreReader {
    public func attentionPreference(_ boundary: WorkspaceBoundary) throws -> AttentionPreferenceState {
        guard let text = try state(AttentionPreferenceState.cacheKey(boundary)) else { return AttentionPreferenceState() }
        return (try? JSONDecoder().decode(AttentionPreferenceState.self, from: Data(text.utf8))) ?? AttentionPreferenceState()
    }
    /// Partition stores normally contain exactly one actor/app. Ambiguous legacy stores fail open, never borrow another account's choice.
    public func attentionTypes(workspaceId: String, connectionId: String? = nil) throws -> AttentionTypes {
        var boundaries: [WorkspaceBoundary] = []
        for c in try connections() where connectionId == nil || c.id == connectionId {
            for w in try workspaces(connectionId: c.id) where w.id == workspaceId { boundaries.append(try WorkspaceBoundary(connection: c, workspace: w)) }
        }
        guard boundaries.count == 1, let boundary = boundaries.first else { return AttentionTypes() }
        return try attentionPreference(boundary).types
    }
}

extension WorkspaceSync {
    public static func attentionTypesKey(_ workspaceId: String) -> String { "attention-types:\(workspaceId)" }
    public func refreshAttentionTypes(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, force: Bool = false) async {
        let sync = self
        await engine.enqueue(Self.attentionTypesKey(workspace.id), priority: .visible, force: force, retries: SyncBackoff.readRetries) {
            do { try await sync.synchronizeAttentionTypes(connection, workspace) }
            catch TowerError.http(let status, _, _) where status == 404 || status == 501 {
                // Older Towers keep their cached/default projection. Settings retains the explicit local error;
                // an optional unsupported preference must not turn healthy inbox synchronization into an error.
            }
        }
    }
    public func setAttentionType(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, kind: String, on: Bool) async throws {
        let sync = self
        try await engine.perform(Self.attentionTypesKey(workspace.id)) {
            let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
            try await sync.attentionAccess.perform(boundary.id) {
                try await sync.identity.requireSigner(npub: connection.signerNpub)
                var state = try await sync.store.reader.attentionPreference(boundary)
                guard state.pending == nil else { throw AttentionPreferenceError.pending }
                if !state.loaded { try await sync.synchronizeAttentionTypesUnlocked(connection, workspace); state = try await sync.store.reader.attentionPreference(boundary) }
                let value = try state.types.setting(kind, on: on).value!
                state.pending = .init(value: value, expectedRowVersion: state.rowVersion, id: UUID().uuidString.lowercased())
                try await sync.store.writer.setAttentionPreference(boundary, state)
                try await sync.synchronizeAttentionTypesUnlocked(connection, workspace)
            }
        }
    }
    /// Retry uncertain writes byte-for-byte before reading; CAS conflicts never silently rebase a stale choice.
    func synchronizeAttentionTypes(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let sync = self
        try await attentionAccess.perform(key) { try await sync.synchronizeAttentionTypesUnlocked(connection, workspace) }
    }

    private func synchronizeAttentionTypesUnlocked(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws {
        try await identity.requireReader(npub: connection.signerNpub)
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        var state = try await store.reader.attentionPreference(boundary)
        let api = api(origin: try TowerOrigin(connection.origin))
        do {
            if let pending = state.pending {
                try await identity.requireSigner(npub: connection.signerNpub)
                do { state = try await api.attentionPreference(workspaceId: workspace.id, appNpub: workspace.appNpub, mutation: pending) }
                catch TowerError.http(let status, let code, _) where status == 409 && ["preference_conflict", "mutation_id_reused"].contains(code ?? "") {
                    state = try await api.attentionPreference(workspaceId: workspace.id, appNpub: workspace.appNpub)
                    state.error = AttentionPreferenceError.changedElsewhere.localizedDescription
                    try await store.writer.setAttentionPreference(boundary, state)
                    throw AttentionPreferenceError.changedElsewhere
                }
            }
            // An idempotent acknowledgement may be older than a subsequent write on another device.
            let latest = try await api.attentionPreference(workspaceId: workspace.id, appNpub: workspace.appNpub)
            state = latest
            try await store.writer.setAttentionPreference(boundary, state)
        } catch {
            state.error = error.localizedDescription
            try await store.writer.setAttentionPreference(boundary, state)
            throw error
        }
    }
}


extension StoreWriter {
    /// Compare the complete decoded state, including pending/error/loaded/version transitions.
    @discardableResult
    public func setAttentionPreference(_ boundary: WorkspaceBoundary, _ state: AttentionPreferenceState) async throws -> Bool {
        let key = AttentionPreferenceState.cacheKey(boundary)
        let query = try db.prepare("SELECT value FROM app_state WHERE key = ?")
        try query.bind([.text(key)])
        if try query.step(), let text = query.text(0),
           let old = try? JSONDecoder().decode(AttentionPreferenceState.self, from: Data(text.utf8)), old == state { return false }
        try db.prepare("INSERT INTO app_state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value")
            .run([.text(key), .text(try state.encoded())])
        await emit([ChangeKey(.appState), ChangeKey(.attentionPreferences, boundary.workspaceId)])
        return true
    }
}

/// Serializes event reads with the entire durable mutation sequence without nesting SyncEngine slots.
actor AttentionPreferenceAccess {
    private var tails: [String: (UUID, Task<Void, Error>)] = [:]
    func perform(_ key: String, work: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tails[key]?.1
        let id = UUID()
        let task = Task {
            _ = try? await previous?.value
            try Task.checkCancellation()
            try await work()
        }
        tails[key] = (id, task)
        defer { if tails[key]?.0 == id { tails[key] = nil } }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: { task.cancel() }
    }
}

extension WorkspaceSync {
    // The Settings model and sender may have separate WorkspaceSync instances for the same store.
    private static let chiefAccess = AttentionPreferenceAccess()
    static let personalChiefKey = "ambulando.chief-of-staff.v1"

    public func cachedChief(_ b: WorkspaceBoundary) async throws -> AttentionPreferenceState {
        guard let text = try await store.reader.state(Self.personalChiefKey + ":" + b.id) else { return .init() }
        return try JSONDecoder().decode(AttentionPreferenceState.self, from: Data(text.utf8))
    }

    public func personalChief(_ b: WorkspaceBoundary, choice: String? = nil, expected: Int? = nil, readOnly: Bool = false, settingsInbox: PersonalInboxSender? = nil) async throws -> AttentionPreferenceState {
        guard boundary == nil || boundary == b else { throw CancellationError() }
        let slot = Self.personalChiefKey + ":" + b.id
        if let settingsInbox, settingsInbox.boundary != b || readOnly { throw CancellationError() }
        try await Self.chiefAccess.perform(slot) { [self] in
            try await identity.requireSigner(npub: b.signerNpub)
            let api = api(origin: try TowerOrigin(b.origin))
            var local = try await cachedChief(b)
            if readOnly && (choice != nil || local.pending != nil) { throw AttentionPreferenceError.pending }
            if let choice, let expected {
                guard local.loaded, local.rowVersion == expected, local.pending == nil else { throw AttentionPreferenceError.changedElsewhere }
                local.pending = .init(value: choice, expectedRowVersion: expected, id: UUID().uuidString.lowercased())
                try await store.writer.setState(slot, local.encoded())
            }
            var conflict = false
            if let pending = local.pending {
                do {
                    let saved = try await api.attentionPreference(workspaceId: b.workspaceId, appNpub: b.appNpub,
                                                                  key: Self.personalChiefKey, mutation: pending)
                    guard saved.value == pending.value, saved.rowVersion > pending.expectedRowVersion else {
                        throw AttentionPreferenceError.changedElsewhere
                    }
                    // Replace the durable PUT with its exact receipt before another network operation.
                    local = saved
                    local.bindingIntent = .init(value: pending.value, version: saved.rowVersion)
                    try await identity.requireReader(npub: b.signerNpub)
                    try await store.writer.setState(slot, local.encoded())
                } catch TowerError.http(409, _, _) { conflict = true }
            }
            var latest = try await api.attentionPreference(workspaceId: b.workspaceId, appNpub: b.appNpub, key: Self.personalChiefKey)
            try await identity.requireReader(npub: b.signerNpub)
            if let intent = local.bindingIntent, !conflict {
                // Missing or older reads cannot authorize a write or prove supersession.
                if latest.rowVersion < intent.version { throw AttentionPreferenceError.pending }
                if latest.rowVersion == intent.version && latest.value == intent.value {
                    latest.bindingIntent = intent
                } else {
                    conflict = true
                }
            }
            try await store.writer.setState(slot, latest.encoded())
            if conflict { throw AttentionPreferenceError.changedElsewhere }
            if latest.bindingIntent != nil, let settingsInbox {
                try await settingsInbox.applyChoice(latest)
                latest.bindingIntent = nil
                try await store.writer.setState(slot, latest.encoded())
            }
        }
        return try await cachedChief(b)
    }

    // Outbox verification must never replay a pending Settings mutation.
    func readChief(_ b: WorkspaceBoundary) async throws -> AttentionPreferenceState {
        guard boundary == nil || boundary == b else { throw CancellationError() }
        try await identity.requireSigner(npub: b.signerNpub)
        guard try await cachedChief(b).pending == nil else { throw AttentionPreferenceError.pending }
        let live = try await api(origin: TowerOrigin(b.origin)).attentionPreference(
            workspaceId: b.workspaceId, appNpub: b.appNpub, key: Self.personalChiefKey)
        try await identity.requireReader(npub: b.signerNpub)
        return live
    }

    public func resolvedChief(_ b: WorkspaceBoundary, state: AttentionPreferenceState, binding: PersonalInboxBinding? = nil) async throws -> PersonalInboxChiefOfStaff {
        guard state.loaded, state.pending == nil, state.rowVersion > 0, state.value != nil else { return .none }
        guard let value = state.value, !value.isEmpty else {
            return .init(npub: nil, displayName: nil, runtimeKind: nil, reconcile: true)
        }
        let agents = try await store.reader.members(workspaceId: b.workspaceId).filter { $0.kind == "agent" && $0.npub == value }
        guard agents.count == 1, let agent = agents.first else { return .none }
        return .init(npub: value, displayName: agent.label, runtimeKind: binding?.assignedCosNpub == value ? binding?.runtimeKind : nil, reconcile: true)
    }
}
