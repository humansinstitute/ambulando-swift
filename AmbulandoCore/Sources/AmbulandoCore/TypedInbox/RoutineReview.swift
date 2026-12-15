#if os(macOS)
  import Foundation

  public struct RoutineProposal: Equatable, Sendable {
    public let payload: CoreJSON
    public let digest: String
    public let channel: String
    public let version: String
    public let decision: String?
    let scope: String
    let grant: String?
    public var canApprove: Bool { grant != nil && decision == nil }

    func operation(id: String) throws -> TypedRowOp {
      guard let grant, decision == nil else { throw FreshCoreError("review_denied") }
      return TypedRowOp(
        "routine_decisions", id, "insert", "0",
        .object([
          "grant_id": .string(grant), "version_id": .string(version),
          "payload_sha256": .string(digest),
        ]), container: channel)
    }
  }

  public struct RoutineLibrary: Sendable {
    public typealias Validator =
      @Sendable (Data, String, String, String, String, String) throws -> Void
    static let names = [
      "routines", "routine_versions", "routine_editions", "routine_assignments",
      "routine_decisions", "routine_runs", "step_results", "artifact_refs", "devices",
    ]
    public let rows: [String: [CoreJSON]]
    public let proposals: [String: RoutineProposal]
    public let runs: [CoreJSON]

    init(
      scope: String, workspace: String, tables: [String: [CoreJSON]], reviewer: String?,
      validate: Validator
    ) throws {
      var live = [String: [CoreJSON]]()
      for (name, records) in tables {
        var ids = Set<String>()
        for row in records {
          guard row["workspace_id"]?.text == workspace, row["deleted_at"] == .null,
            let id = row["id"]?.text, UUID(uuidString: id) != nil, ids.insert(id).inserted,
            name == "devices" || UUID(uuidString: row["container_id"]?.text ?? "") != nil
          else { throw FreshCoreError("routine_scope_mismatch") }
        }
        live[name] = records
      }
      rows = live
      let parents = Dictionary(
        uniqueKeysWithValues: live["routines", default: []].map { ($0["id"]!.text!, $0) })
      runs = live["routine_runs", default: []].filter {
        parents[$0["routine_id"]?.text ?? ""]?["container_id"] == $0["container_id"]
      }.sorted { ($0["queued_at"]?.text ?? "") > ($1["queued_at"]?.text ?? "") }
      var checked = [String: RoutineProposal]()
      for edition in live["routine_editions", default: []] {
        let version = edition["id"]!.text!
        let channel = edition["container_id"]!.text!
        func related(_ table: String) -> [CoreJSON] {
          live[table, default: []].filter { $0["container_id"]?.text == channel }
        }
        guard let p = edition["payload"], let routine = p["routine_id"]?.text,
          parents[routine]?["container_id"]?.text == channel,
          let author = edition["created_by_actor_id"]?.text, UUID(uuidString: author) != nil,
          let header = related("routine_versions").first(where: { $0["id"]?.text == version }),
          header["routine_id"] == p["routine_id"], header["created_by_actor_id"]?.text == author,
          ["version_no", "summary", "assigned_device_id", "inputs_json", "outputs_json"].allSatisfy(
            { header[$0] == p[$0] }),
          let number = p["version_no"]?.number, let bytes = try? p.canonicalData(),
          let digest = header["definition_sha256"]?.text, SHA256Hex.of(bytes) == digest,
          let config = p["steps"]?.values?.first?["config_json"]?.text,
          let agent = (try? CoreJSON.parse(Data(config.utf8)))?["agent"]?.text,
          (try? validate(bytes, routine, version, channel, agent, digest)) != nil
        else { continue }
        let current =
          header["state"]?.text == "proposed"
          && related("routine_versions").allSatisfy {
            $0["routine_id"]?.text != routine || $0["id"]?.text == version
              || ($0["version_no"]?.number ?? .max) < number
          }
        let grants = related("routine_assignments").filter { $0["grantee_id"]?.text == reviewer }
        let grant =
          current && reviewer != nil && reviewer != author && grants.count == 1
          ? grants[0]["id"]?.text : nil
        let decisions = related("routine_decisions").filter { $0["version_id"]?.text == version }
        guard decisions.allSatisfy({ $0["payload_sha256"]?.text == digest }) else { continue }
        checked[version] = RoutineProposal(
          payload: p, digest: digest, channel: channel, version: version,
          decision: decisions.first?["id"]?.text, scope: scope, grant: grant)
      }
      proposals = checked
    }
  }

  extension TypedInboxRuntime {
    private func verifyRoutines(_ tables: TypedInboxTables) async throws {
      let client = tables.client
      let workspace = boundary.workspaceId
      let state = try await client.exchange(
        method: "GET", path: "/api/v4/flightdeck-pg/workspaces/\(workspace)/encryption/state",
        appNpub: boundary.appNpub, jsonBody: nil)
      guard state.status == 200, let info = try? CoreJSON.parse(state.body),
        info["workspace_id"]?.text == workspace, info["mode"]?.text == "standard",
        let profile = RoutinesSchema.profile
      else { throw FreshCoreError("standard_workspace_required") }
      let response = try await client.exchange(
        method: "GET", path: tables.base + "/capabilities", appNpub: nil, jsonBody: nil,
        appDataManifestVersion: "6")
      guard response.status == 200, let caps = try? CoreJSON.parse(response.body),
        caps["features"]?.values?.contains(.string("channel_approval_v1")) == true,
        caps.verifiesTypedProfile(
          profile, storage: RoutinesSchema.storage, required: RoutineLibrary.names)
      else { throw FreshCoreError("routine_profile_unavailable") }
    }

    public func routineFile(_ file: CoreJSON) async throws -> Data {
      guard file["workspace_id"]?.text == boundary.workspaceId, file["kind"]?.text == "file",
        file["state"]?.text == "stored", let id = file["id"]?.text, UUID(uuidString: id) != nil,
        let object = file["object_id"]?.text, UUID(uuidString: object) != nil,
        let size = PersonalInboxProtocol.flexibleInt64(file["size_bytes"]),
        (0...8_388_608).contains(size),
        let digest = file["sha256_hex"]?.text
      else { throw FreshCoreError("file_unavailable") }
      let client = TowerClient(
        origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(
        client: client, workspaceId: boundary.workspaceId, appNpub: boundary.appNpub,
        profileVersion: 6, allowed: ["artifact_refs"])
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let response = try await client.exchange(
          method: "GET", path: tables.base + "/tables/artifact_refs/rows/\(id)/objects/\(object)",
          appNpub: nil, jsonBody: nil, appDataManifestVersion: "6")
        guard response.status == 200, response.body.count == size,
          SHA256Hex.of(response.body) == digest
        else { throw FreshCoreError("file_unavailable") }
        return response.body
      }
    }

    public func routineLibrary(
      approving reviewed: RoutineProposal? = nil,
      validate: @escaping RoutineLibrary.Validator
    ) async throws -> RoutineLibrary {
      let client = TowerClient(
        origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let workspace = boundary.workspaceId
      let tables = TypedInboxTables(
        client: client, workspaceId: workspace, appNpub: boundary.appNpub,
        profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let members = try? await TowerAPI(client: client).members(
          workspaceId: workspace, appNpub: boundary.appNpub)
        let me = members?.filter {
          $0.workspaceId == workspace && $0.npub == boundary.signerNpub && $0.kind == "human"
        }
        var records = [String: [CoreJSON]]()
        for name in RoutineLibrary.names
        where reviewed == nil
          || !["devices", "artifact_refs", "routine_runs", "step_results"].contains(name)
        {
          try Task.checkCancellation()
          records[name] = try await tables.rows(name)
        }
        if reviewed != nil {
          try await verifyRoutines(tables)
          records["routine_versions"] = try await tables.rows("routine_versions")
        }
        let library = try RoutineLibrary(
          scope: boundary.id, workspace: workspace, tables: records,
          reviewer: me?.count == 1 ? me?.first?.actorId : nil, validate: validate)
        if let reviewed {
          guard library.proposals[reviewed.version] == reviewed else {
            throw FreshCoreError("review_changed")
          }
          let id = UUID().uuidString.lowercased()
          let op = try reviewed.operation(id: id)
          try Task.checkCancellation()
          guard
            case .committed = try await tables.write(op, mutationId: UUID().uuidString.lowercased()),
            let row = try await tables.read("routine_decisions", id), row["id"]?.text == id,
            row["workspace_id"]?.text == workspace, row["container_id"]?.text == reviewed.channel,
            row["created_by_actor_id"]?.text == me?.first?.actorId, row["deleted_at"] == .null,
            op.data.fields?.allSatisfy({ row[$0.key] == $0.value }) == true
          else { throw FreshCoreError("decision_unconfirmed") }
        }
        return library
      }
    }
  }
#endif
