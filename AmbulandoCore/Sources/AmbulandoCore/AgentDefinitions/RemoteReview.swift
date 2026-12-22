import Foundation
import RoutineStorage

public struct RemoteReview: Sendable, Identifiable {
    static let table = "agent_remote_events"
    static let digest = RemoteAgentStorage.digest
    static let storage = TypedInboxInstallBase(version: 9, sha256: digest)
    public enum Action: String, Sendable {
        case propose, approve, reject, requestChanges = "request_changes", revoke, claim, provisioned, failed
        var next: [Self] {
            switch self {
            case .propose: [.approve, .reject, .requestChanges]
            case .requestChanges: [.propose]
            case .approve: [.claim, .revoke]
            case .claim: [.provisioned, .failed]
            default: []
            }
        }
    }

    public let id, agent, proposer, target, instructions, workingFolder, reason: String
    public let revision: Int64
    public let action: Action
    public let settings: AgentPortableSettings
    /// An explicit default is only meaningful for a CLI that advertises its bare harness.
    public var hostSettings: AgentPortableSettings {
        var result = settings
        if [.codex, .claudeCode].contains(result.harness), result.modelId == "default" { result.modelId = "" }
        return result
    }
    let owner: String
    private(set) var approvalID: String? = nil
    public private(set) var claimID: String? = nil

    static func read(_ rows: [CoreJSON], owner: String) throws -> [Self] {
        let invalid = FreshCoreError("invalid_remote_history")
        let groups = try Dictionary(grouping: rows) { row in
            guard let agent = AgentDefinitions.lowerUUID(row["agent_id"]) else { throw invalid }
            return agent
        }
        return try groups.keys.sorted().map { agent in
            var links = [String: CoreJSON]()
            for row in groups[agent] ?? [] {
                guard let previous = row["previous_id"]?.text, links.updateValue(row, forKey: previous) == nil else { throw invalid }
            }
            var head = "", revision: Int64 = 0, proposer = "", reason = ""
            var action: Action?, spec: CoreJSON?
            var approvalID, claimID: String?
            var seen = Set<String>()
            while let row = links.removeValue(forKey: head) {
                let meta = try AgentRowMeta(row)
                guard seen.insert(meta.id).inserted, meta.ownerId == owner,
                      let next = Action(rawValue: row["action"]?.text ?? ""),
                      (action?.next ?? [.propose]).contains(next),
                      let message = row["reason"]?.text else { throw invalid }
                if next == .propose {
                    guard meta.creatorActorId != owner else { throw invalid }
                    revision += 1
                    proposer = meta.creatorActorId
                    spec = row["spec"]
                } else {
                    guard meta.creatorActorId == owner, row["spec"] == .null else { throw invalid }
                }
                guard row["revision_no"]?.number == revision else { throw invalid }
                if next == .approve { approvalID = meta.id }
                if next == .claim { claimID = meta.id }
                action = next
                head = meta.id
                reason = message
            }
            guard links.isEmpty, let action, let spec, spec.fields?.count == 9,
                  let target = AgentDefinitions.lowerUUID(spec["machine_binding_id"]),
                  let name = spec["name"]?.text, let model = spec["model_id"]?.text, !model.isEmpty,
                  let harness = AgentHarness(rawValue: spec["harness"]?.text ?? ""),
                  let internet = AgentInternetMode(rawValue: spec["internet"]?.text ?? ""),
                  let instructions = spec["instructions"]?.text, !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  instructions.unicodeScalars.count <= 8192, let working = spec["working_folder"]?.text,
                  let folders = spec["folders"]?.values, let instructors = spec["instructors"]?.values else { throw invalid }
            let settings = try AgentPortableSettings(name: name, harness: harness, modelId: model,
                instructors: instructors.map { guard let key = $0.text else { throw invalid }; return key },
                internet: internet, folders: folders.map {
                    guard $0.fields?.count == 2, let path = $0["path"]?.text,
                          let mode = AgentFolder.Mode(rawValue: $0["mode"]?.text ?? "") else { throw invalid }
                    let folder = try AgentFolder(path: path, mode: mode)
                    guard folder.path == path else { throw invalid }
                    return folder
                })
            guard settings.folders.contains(where: { $0.path == working }) else { throw invalid }
            return Self(id: head, agent: agent, proposer: proposer, target: target, instructions: instructions,
                        workingFolder: working, reason: reason, revision: revision, action: action, settings: settings, owner: owner, approvalID: approvalID, claimID: claimID)
        }
    }

    func operation(_ next: Action, reason: String, key: String) throws -> TypedRowOp {
        guard action.next.contains(next), next != .propose, reason.unicodeScalars.count <= 500,
              ![Action.requestChanges, .failed].contains(next) || !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw FreshCoreError("invalid_remote_decision") }
        return TypedRowOp(Self.table, key, "insert", "0", .object([
            "agent_id": .string(agent), "owner_id": .string(owner), "previous_id": .string(id),
            "revision_no": .integer(revision), "action": .string(next.rawValue), "reason": .string(reason), "spec": .null
        ]))
    }
}

public struct RemoteReviewStore: Sendable {
    let client: TowerClient
    let workspace, owner: String
    let tables: TypedInboxTables

    private func verify() async throws {
        let state = try await client.exchange(method: "GET", path: "/api/v4/flightdeck-pg/workspaces/\(workspace)/encryption/state", appNpub: nil, jsonBody: nil)
        guard state.status == 200, let info = try? CoreJSON.parse(state.body), info["workspace_id"]?.text == workspace,
              info["mode"]?.text == "standard" else { throw FreshCoreError("standard_workspace_required") }
        let response = try await client.exchange(method: "GET", path: tables.base + "/capabilities", appNpub: nil,
                                                 jsonBody: nil, appDataManifestVersion: "9")
        guard response.status == 200, let caps = try? CoreJSON.parse(response.body),
              caps["app_slug"]?.text == "ambulando", caps["contract"]?.text == "app-data-v5",
              caps["manifest_version"]?.text == "9", caps["storage_manifest_version"]?.text == "9",
              caps["read_profile"]?["version"]?.text == "9",
              caps["storage_manifest_sha256"]?.text == RemoteReview.digest,
              caps["manifest_sha256"]?.text == RemoteReview.digest,
              caps["read_profile"]?["verified"]?.flag == true, caps["ready"]?.flag == true,
              caps["tables"]?.values?.contains(where: { $0["name"]?.text == RemoteReview.table &&
                $0["binding"]?["verified"]?.flag == true && $0["binding"]?["state"]?.text == "active" }) == true
        else { throw FreshCoreError("remote_review_unavailable") }
    }

    public func read() async throws -> [RemoteReview] {
        try await client.withTypedScope {
            try await verify()
            let rows = try await tables.rows(RemoteReview.table)
            guard rows.allSatisfy({ $0["workspace_id"]?.text == workspace }) else {
                throw FreshCoreError("remote_workspace_mismatch")
            }
            return try RemoteReview.read(rows, owner: owner)
        }
    }

    public func send(_ review: RemoteReview, _ action: RemoteReview.Action, reason: String = "",
                     key: String = UUID().uuidString.lowercased()) async throws {
        try await client.withTypedScope {
            try await verify()
            guard owner == review.owner,
                  case .committed = try await tables.write(review.operation(action, reason: reason, key: key), mutationId: key)
            else { throw FreshCoreError("remote_review_refresh_required") }
        }
    }
}

extension TypedInboxRuntime {
    public func remoteReviews(owner: String) throws -> RemoteReviewStore {
        let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
        return RemoteReviewStore(client: client, workspace: boundary.workspaceId, owner: owner,
            tables: TypedInboxTables(client: client, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub,
                                     profileVersion: 9, allowed: [RemoteReview.table]))
    }
}

/// The journal contains only event identifiers and sanitized terminal outcomes. A missing journal
/// never authorizes adoption of another device's claim, even under the same owner account.
public actor RemoteClaimJournal {
    public static let shared = RemoteClaimJournal()
    let directory: URL
    private var active = Set<URL>()

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Ambulando/RemoteClaims")) {
        self.directory = directory
    }

    struct Entry: Codable {
        let approval, claim, completion: String
        var result: String?
        var failed = false
        var recoveredIdentity: String?
    }

    private func location(_ scope: String, _ binding: String, _ agent: String) -> URL {
        directory.appendingPathComponent(SHA256Hex.of(Data([scope, binding, agent].joined(separator: "|").utf8)))
    }

    public func recoveredEvents(_ reviews: [RemoteReview], scope: String) -> Set<String> {
        Set(reviews.compactMap { review in
            guard review.action == .failed, review.reason == "host_policy",
                  let data = try? Data(contentsOf: location(scope, review.target, review.agent)),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data),
                  entry.completion == review.id, entry.approval == review.approvalID,
                  entry.claim == review.claimID, entry.recoveredIdentity != nil else { return nil }
            return review.id
        })
    }

    public func resume(_ review: RemoteReview, scope: String, binding: String, repair: Bool = false,
                       send: @Sendable (RemoteReview, RemoteReview.Action, String, String) async throws -> Void,
                       current: @Sendable () async throws -> RemoteReview?,
                       provision: @Sendable (RemoteReview) async throws -> String) async throws {
        guard review.target == binding, [.approve, .claim].contains(review.action) || (repair && review.action == .failed) else { return }
        let file = location(scope, binding, review.agent)
        guard active.insert(file).inserted else { return }
        defer { active.remove(file) }
        var entry: Entry
        if FileManager.default.fileExists(atPath: file.path) {
            entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
        } else {
            guard review.action == .approve else { return }
            entry = Entry(approval: review.id, claim: UUID().uuidString.lowercased(), completion: UUID().uuidString.lowercased())
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(entry).write(to: file, options: .withoutOverwriting)
        }
        // A terminal event is immutable. Repair only this host’s original installation,
        // retaining the original claim and recording recovery separately from the wire outcome.
        if review.action == .failed {
            guard entry.failed, entry.result == "host_policy", entry.recoveredIdentity == nil,
                  review.id == entry.completion, let head = try await current(),
                  head.id == entry.completion, head.action == .failed, head.reason == entry.result,
                  head.approvalID == entry.approval, head.claimID == entry.claim,
                  head.target == binding, head.agent == review.agent, head.owner == review.owner else { return }
            entry.recoveredIdentity = try await provision(head)
            try JSONEncoder().encode(entry).write(to: file, options: .atomic)
            return
        }
        if review.action == .approve {
            guard review.id == entry.approval else { return }
            try await send(review, .claim, "", entry.claim)
        }
        guard let head = try await current(), head.action == .claim, head.id == entry.claim,
              head.target == binding, head.agent == review.agent, head.owner == review.owner else { return }
        if entry.result == nil {
            do { entry.result = try await provision(head) }
            catch let failure as AgentApplyFailure {
                entry.failed = true
                entry.result = failure.reason == "host_policy" ? "host_policy" : "settings_refused"
            }
            try JSONEncoder().encode(entry).write(to: file, options: .atomic)
        }
        if let result = entry.result {
            try await send(head, entry.failed ? .failed : .provisioned, result, entry.completion)
        }
    }
}
