import RoutineStorage
  import Foundation

  public struct RoutinePreflightError: LocalizedError, Sendable {
    public enum Check: Sendable { case binding, assignment }
    public let check: Check
    public let status: Int
    var deviceAdvice: String? = nil

    public var errorDescription: String? {
      let name = check == .binding ? "the assigned device" : "the current assignment"
      let advice: String
      switch status {
      case 401: advice = "Check your sign-in."
      case 404: advice = check == .binding ? (deviceAdvice ?? "Ask a manager to verify enrolment in Devices and channel read access for your account and the device’s groups.") : "Check channel access and the current version."
      case 403 where check == .binding:
        advice = "Check channel access for your account and the assigned device in Devices."
      case 403: advice = "Check your access to the Routine’s channel."
      case 500...599: advice = "Check service availability."
      default: advice = "Refresh Routines and review the assignment."
      }
      return "Run did not start. Could not verify \(name) (HTTP \(status)). \(advice)"
    }
  }

  enum RoutineAssignment {
    static func identity(assigning: Bool, head: CoreJSON?, version: String) throws -> (decision: String, grant: String) {
      if assigning { return (UUID().uuidString.lowercased(), version) }
      guard let intent = head?["intent"], ["assign", "complete", "claim", "renew"].contains(intent["action"]?.text ?? ""),
        intent["version_id"]?.text == version,
        let decision = intent["decision_id"]?.text, UUID(uuidString: decision)?.uuidString.lowercased() == decision,
        let grant = intent["grant_id"]?.text, UUID(uuidString: grant)?.uuidString.lowercased() == grant,
        decision != version else { throw FreshCoreError("assignment_unavailable") }
      return (decision, grant)
    }

    static func cancellation(_ head: CoreJSON, channel: String, routine: String) throws -> CoreJSON? {
      if head == .null { return nil }
      guard let id = head["id"]?.text, UUID(uuidString: id)?.uuidString.lowercased() == id,
        let action = head["intent"]?["action"]?.text,
        ["assign", "claim", "renew", "complete", "cancel"].contains(action)
      else { throw FreshCoreError("invalid_head") }
      if action == "cancel" { return nil }
      return .object(["intent": .object(["action": .string("cancel"), "channel_id": .string(channel),
        "subject_id": .string(routine), "previous_id": .string(id)])])
    }

    static func predecessor(_ head: CoreJSON, expected: String?, decision: String) throws -> CoreJSON {
      if head == .null && expected == nil { return .null }
      guard let expected, UUID(uuidString: expected)?.uuidString.lowercased() == expected,
        head["id"]?.text == expected, let intent = head["intent"], let action = intent["action"]?.text,
        ["assign", "complete", "claim", "renew", "cancel"].contains(action),
        intent["decision_id"]?.text != decision else { throw FreshCoreError("assignment_changed") }
      return .string(expected)
    }
  }

  // Write before sending. Only the request digest and random ID survive a lost reply.
  private actor ManualRunSources {
    static let shared = ManualRunSources()

    func reserve(_ file: URL) throws -> String {
      if FileManager.default.fileExists(atPath: file.path) {
        let source = try String(contentsOf: file, encoding: .utf8)
        guard UUID(uuidString: source) != nil else { throw FreshCoreError("invalid_pending_source") }
        return source
      }
      let source = UUID().uuidString.lowercased()
      try Data(source.utf8).write(to: file, options: .atomic)
      return source
    }

    func confirmed(_ file: URL, source: String) throws {
      guard try String(contentsOf: file, encoding: .utf8) == source else { return }
      try FileManager.default.removeItem(at: file)
    }
  }

  public struct RoutineProposal: Equatable, Sendable {
    public let payload: CoreJSON
    public let digest: String
    public let channel: String
    public let version: String
    public let isCurrent: Bool
    let scope: String
  }

  public struct RoutineLibrary: Sendable {
    public typealias Validator =
      @Sendable (Data, String, String, String, String, String) throws -> Void
    static let names = [
      "routines", "routine_versions", "routine_steps", "routine_triggers",
      "routine_editions", "routine_assignments",
      "routine_decisions", "routine_runs", "step_results", "artifact_refs", "devices",
    ]
    public let rows: [String: [CoreJSON]]
    public let proposals: [String: RoutineProposal]
    public let definitions: [String: RoutineDefinition]
    public let runs: [CoreJSON]

    static func stepAgents(from payload: CoreJSON) -> (primary: String, all: [String])? {
      guard let steps = payload["steps"]?.values, !steps.isEmpty else { return nil }
      var primary: String?
      var all = Set<String>()
      for step in steps {
        guard let raw = step["config_json"]?.text,
          let config = try? CoreJSON.parse(Data(raw.utf8))
        else { return nil }
        let kind = step["kind"]?.text ?? ""
        if let agent = config["agent"]?.text, !agent.isEmpty {
          guard NostrKeys.isValidNpub(agent) else { return nil }
          if primary == nil { primary = agent }
          all.insert(agent)
        } else if kind == "agent" {
          return nil
        }
      }
      guard let first = primary else { return nil }
      return (first, all.sorted())
    }

    init(
      scope: String, workspace: String, tables: [String: [CoreJSON]],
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
          let agents = Self.stepAgents(from: p),
          (try? validate(bytes, routine, version, channel, agents.primary, digest)) != nil
        else { continue }
        let current =
          parents[routine]?["state"]?.text != "archived" && header["state"]?.text == "proposed"
          && related("routine_versions").allSatisfy {
            $0["routine_id"]?.text != routine || $0["id"]?.text == version
              || ($0["version_no"]?.number ?? .max) < number
          }
        checked[version] = RoutineProposal(
          payload: p, digest: digest, channel: channel, version: version,
          isCurrent: current, scope: scope)
      }
      proposals = checked
      var parsed = [String: RoutineDefinition]()
      for (versionId, proposal) in checked {
        if let def = try? RoutineDefinition.fromEditionPayload(proposal.payload, channelId: proposal.channel) {
          parsed[versionId] = def
        }
      }
      for version in live["routine_versions", default: []] {
        guard let versionId = version["id"]?.text, parsed[versionId] == nil,
          let channel = version["container_id"]?.text,
          let routineId = version["routine_id"]?.text,
          let parent = parents[routineId], parent["container_id"]?.text == channel
        else { continue }
        let versionSteps = live["routine_steps", default: []].filter {
          $0["version_id"]?.text == versionId && $0["container_id"]?.text == channel
        }
        let versionTriggers = live["routine_triggers", default: []].filter {
          $0["version_id"]?.text == versionId && $0["container_id"]?.text == channel
        }
        if !versionSteps.isEmpty,
          let def = try? RoutineDefinition.fromDraftRows(
            routine: parent, version: version, steps: versionSteps, triggers: versionTriggers)
        {
          parsed[versionId] = def
        }
      }
      definitions = parsed
    }
  }

  public struct WorkspaceRoutineDevice: Identifiable, Sendable, Equatable {
    public let id, name, fingerprint, npub: String
    public let groups: Set<String>
    public let revoked: Bool
    /// The installation's latest machine-signed usable model identifiers and their server time; nil until it reports
    /// (only a host that accepts storage 6 and 7 does) and for revoked machines.
    public let modelIds: [String]?
    public let modelsReportedAt: String?

    init(_ row: CoreJSON) throws {
      guard let id = row["binding_id"]?.text, UUID(uuidString: id)?.uuidString.lowercased() == id,
        row["executor_id"]?.text == id, row["device_suite"]?.text == "nostr-v1",
        let name = row["name"]?.text, !name.isEmpty, let key = row["public_key"]?.text,
        let npub = row["signer_npub"]?.text, NostrKeys.publicKeyHex(npub: npub) == key,
        let bytes = Data(hex: key), let digest = row["verified_fingerprint"]?.text,
        SHA256Hex.of(bytes) == digest, case let .bool(revoked) = row["revoked"],
        let values = row["group_ids"]?.values, values.allSatisfy({
          guard let value = $0.text else { return false }
          return UUID(uuidString: value)?.uuidString.lowercased() == value
        }) else { throw FreshCoreError("invalid_device") }
      self.id = id
      self.name = name
      self.npub = npub
      self.fingerprint = digest
      self.revoked = revoked
      groups = Set(values.compactMap(\.text))
      let ids = row["model_ids"]?.values?.compactMap(\.text)
      modelIds = ids?.count == row["model_ids"]?.values?.count ? ids : nil
      modelsReportedAt = modelIds == nil ? nil : row["models_reported_at"]?.text.flatMap { $0.isEmpty ? nil : $0 }
    }
  }

  public enum RoutineDeviceCommand: Sendable {
    case list
    case enroll(name: String, fingerprint: String)
    case membership(device: String, group: String, add: Bool)
    case revoke(device: String)
  }

  extension TypedInboxRuntime {
    public func routineDevices(_ command: RoutineDeviceCommand,
      proof: (@Sendable (String) async throws -> Data)? = nil) async throws -> [WorkspaceRoutineDevice] {
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        func send(_ intent: [String: CoreJSON], signed: Data? = nil) async throws -> CoreJSON {
          let body = try signed ?? CoreJSON.object(["intent": .object(intent)]).canonicalData()
          let response = try await routinePost(body, devices: true)
          guard response.status == 200 else { throw FreshCoreError("device_request_denied") }
          return try CoreJSON.parse(response.body)
        }
        switch command {
        case .list: break
        case let .enroll(name, fingerprint):
          guard let proof, let nonce = try await send(["action": .string("challenge")])["nonce"]?.text,
            nonce.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw FreshCoreError("invalid_challenge") }
          let body = try await proof(nonce)
          let request = try CoreJSON.parse(body)
          guard let key = request["intent"]?["public_key"]?.text, let bytes = Data(hex: key),
            bytes.count == 32, SHA256Hex.of(bytes) == fingerprint, request["proof"]?["pubkey"]?.text == key,
            request["intent"] == .object(["action": .string("enroll"), "name": .string(name),
              "verified_fingerprint": .string(fingerprint), "device_suite": .string("nostr-v1"),
              "public_key": .string(key), "nonce": .string(nonce)])
          else { throw FreshCoreError("invalid_enrollment") }
          _ = try await send([:], signed: body)
        case let .membership(device, group, add):
          guard UUID(uuidString: device) != nil, UUID(uuidString: group) != nil else { throw TowerError.unsafePath }
          _ = try await send(["action": .string(add ? "add_group" : "remove_group"),
            "binding_id": .string(device), "group_id": .string(group)])
        case let .revoke(device):
          guard UUID(uuidString: device) != nil else { throw TowerError.unsafePath }
          _ = try await send(["action": .string("revoke"), "binding_id": .string(device)])
        }
        guard let rows = try await send(["action": .string("list")])["devices"]?.values
        else { throw FreshCoreError("device_list_unavailable") }
        let result = try rows.map(WorkspaceRoutineDevice.init)
        guard Set(result.map(\.id)).count == result.count else { throw FreshCoreError("invalid_device") }
        let confirmed: Bool
        switch command {
        case .list: confirmed = true
        case let .enroll(name, fingerprint):
          confirmed = result.contains { !$0.revoked && $0.fingerprint == fingerprint && $0.name == name }
        case let .membership(device, group, add):
          confirmed = result.contains { !$0.revoked && $0.id == device && $0.groups.contains(group) == add }
        case let .revoke(device):
          confirmed = result.contains { $0.id == device && $0.revoked && $0.groups.isEmpty }
        }
        guard confirmed else { throw FreshCoreError("device_change_unconfirmed") }
        return result
      }
    }

    private func verifyRoutines(_ tables: TypedInboxTables, requireData: Bool = false) async throws {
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
        caps.verifiesRoutineProfile(profile, required: RoutineLibrary.names),
        !requireData || StepChunks.compatibleDigests.contains(caps["storage_manifest_sha256"]?.text ?? "")
      else { throw FreshCoreError("routine_profile_unavailable") }
    }

    private enum RoutinePostEndpoint {
      case execution, admission, devices
    }

    // Keep ordinary clients and the general URL allowlist closed. Only the
    // Mac custodian, history and durable step-data read commands below can select these POSTs.
    private func routinePost(_ body: Data, history: Bool = false, devices: Bool = false) async throws -> (status: Int, body: Data) {
      let endpoint: RoutinePostEndpoint = devices ? .devices : history ? .admission : .execution
      return try await routinePost(body, endpoint: endpoint)
    }

    private func routinePost(_ body: Data, endpoint: RoutinePostEndpoint) async throws -> (status: Int, body: Data) {
      let base = "/api/v5/workspaces/\(boundary.workspaceId)/apps/\(boundary.appNpub)"
      let origin = try TowerOrigin(boundary.origin)
      let maxBody = endpoint == .admission ? 20000 : 8192
      guard TowerOrigin.typedManifestBaseIsValid(base), origin.url.scheme == "https",
        body.count <= maxBody, let fields = try CoreJSON.parse(body).fields else { throw TowerError.unsafePath }
      let intent: CoreJSON? = (endpoint == .admission) ? CoreJSON.object(fields) : fields["intent"]
      guard let action = intent?["action"]?.text else { throw TowerError.unsafePath }
      switch endpoint {
      case .devices:
        guard ["challenge", "list", "enroll", "add_group", "remove_group", "revoke"].contains(action)
        else { throw TowerError.unsafePath }
      case .admission:
        guard action == "pending" || UUID(uuidString: intent?["channel_id"]?.text ?? "") != nil,
          ["history", "pending", "admit"].contains(action)
        else { throw TowerError.unsafePath }
      case .execution:
        guard UUID(uuidString: intent?["channel_id"]?.text ?? "") != nil,
          ["binding", "inspect", "enroll", "assign", "cancel"].contains(action)
        else { throw TowerError.unsafePath }
      }
      let suffix: String
      switch endpoint {
      case .devices: suffix = "/execution/devices"
      case .admission: suffix = "/execution/admission"
      case .execution: suffix = "/execution"
      }
      let url = origin.url.appendingPathComponent(String(base.dropFirst()) + suffix)
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("6", forHTTPHeaderField: AppDataTransport.profileHeader)
      // Identical membership operations can occur in the same second. Each
      // human action must have a distinct audit event, even after a retry.
      let tags = NIP98.tags(url: url, method: "POST", body: body) + [["nonce", UUID().uuidString.lowercased()]]
      let event = try await signer.sign(NostrEventTemplate(kind: NIP98.kind, tags: tags, content: ""))
      request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(),
                       forHTTPHeaderField: "Authorization")
      try Task.checkCancellation()
      let (bytes, response) = try await transport.send(request)
      guard response.url == url else { throw TowerError.unsafePath }
      return (response.statusCode, bytes)
    }

    private func savedSteps(_ tables: TypedInboxTables, channel: String, subject: String,
                            occurrence: String, step: String?, includeData: Bool) async throws -> [RoutineStepDataRecord] {
      try await verifyRoutines(tables, requireData: true)
      var filters = [("container_id", channel), ("occurrence_id", occurrence)]
      if let step { filters.append(("step_key", step)) }
      var query: [String: CoreJSON] = ["limit": .integer(32), "where": .array(filters.map {
        .object(["column": .string($0.0), "op": .string("eq"), "value": .string($0.1)])
      })]
      var rows = [StepChunks.Row]()
      for _ in 0..<100 {
        let response = try await tables.client.exchange(method: "POST", path: tables.base + "/tables/routine_step_data/query",
          appNpub: nil, jsonBody: try CoreJSON.object(query).canonicalData(), appDataManifestVersion: "8")
        guard response.status == 200, let result = try JSONSerialization.jsonObject(with: response.body) as? StepChunks.Row,
              let page = result["rows"] as? [StepChunks.Row] else {
          throw FreshCoreError(response.status == 404 ? "step_data_not_found" : "step_data_unavailable", status: response.status)
        }
        rows += page
        if result["has_more"] as? Bool != true {
          return try StepChunks.decode(rows, channel: channel, subject: subject, occurrence: occurrence, step: step).map {
            RoutineStepDataRecord(stepKey: $0.step, attemptId: $0.attempt, revision: Int64($0.revision),
              data: includeData ? try CoreJSON.parse($0.bytes, limit: 524288) : nil,
              dataSHA256: SHA256Hex.of($0.bytes), sizeBytes: Int64($0.bytes.count))
          }
        }
        guard let cursor = result["after"] as? String, !cursor.isEmpty else { throw FreshCoreError("malformed_cursor") }
        query["after"] = .string(cursor)
      }
      throw FreshCoreError("too_many_pages")
    }

    public func routineStepDataRead(
      channel: String,
      subjectId: String,
      occurrenceId: String,
      stepKey: String,
      reference: RoutineStepDataRef,
      includeHistory: Bool = false
    ) async throws -> RoutineStepDataReadResult {
      guard UUID(uuidString: channel) != nil,
        UUID(uuidString: subjectId) != nil,
        UUID(uuidString: occurrenceId) != nil,
        !stepKey.isEmpty,
        UUID(uuidString: reference.attemptId) != nil, reference.storedInNStack
      else { throw FreshCoreError("routine_scope_mismatch") }
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        let records = try await savedSteps(tables, channel: channel, subject: subjectId, occurrence: occurrenceId,
          step: stepKey, includeData: true)
        guard let latest = records.last else { throw FreshCoreError("step_data_not_found", status: 404) }
        try Self.verifySavedSteps(records, reference: reference, history: includeHistory)
        return .init(current: latest, history: includeHistory ? records : [], rawJSON: latest.data?.prettyPrinted() ?? "")
      }
    }

    static func verifySavedSteps(_ records: [RoutineStepDataRecord], reference: RoutineStepDataRef, history: Bool) throws {
      guard let latest = records.last, latest.attemptId == reference.attemptId,
            latest.revision == reference.revision, latest.dataSHA256 == reference.dataSHA256
      else { throw FreshCoreError("step_data_mismatch") }
      if history && records.count > 1 {
        let lines = records.map { "\($0.attemptId):\($0.revision):\($0.dataSHA256 ?? "")" }
        guard SHA256Hex.of(Data(lines.joined(separator: "\n").utf8)) == reference.historySHA256
        else { throw FreshCoreError("step_data_mismatch") }
      }
    }

    public func routineStepDataList(
      channel: String,
      subjectId: String,
      occurrenceId: String,
      references: [String: RoutineStepDataRef], includeData: Bool = false
    ) async throws -> [RoutineStepDataRecord] {
      guard UUID(uuidString: channel) != nil,
        UUID(uuidString: subjectId) != nil,
        UUID(uuidString: occurrenceId) != nil
      else { throw FreshCoreError("routine_scope_mismatch") }
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        let records = try await savedSteps(tables, channel: channel, subject: subjectId, occurrence: occurrenceId,
          step: nil, includeData: includeData)
        let groups = Dictionary(grouping: records, by: \.stepKey)
        return try references.keys.sorted().compactMap { key in
          guard let ref = references[key], let group = groups[key] else { throw FreshCoreError("step_data_mismatch") }
          try Self.verifySavedSteps(group, reference: ref, history: false)
          return group.last
        }
      }
    }

    public func enrollRoutineMachine(channel: String, agent: String, fingerprint: String,
      proof: @escaping @Sendable (String) async throws -> Data) async throws -> String {
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let members = try await TowerAPI(client: client).members(
          workspaceId: boundary.workspaceId, appNpub: boundary.appNpub)
        let agents = members.filter { $0.workspaceId == boundary.workspaceId && $0.npub == agent && $0.kind == "agent" }
        guard agent != boundary.signerNpub, agents.count == 1, let actor = agents.first?.actorId,
          members.contains(where: { $0.workspaceId == boundary.workspaceId && $0.kind == "human" && $0.npub == boundary.signerNpub })
        else { throw FreshCoreError("routine_scope_mismatch") }
        let body = try await proof(actor)
        guard let fields = try CoreJSON.parse(body)["intent"], fields["action"]?.text == "enroll",
          ["nostr-v1", "p256-sha256-v2"].contains(fields["device_suite"]?.text ?? ""), fields["channel_id"]?.text == channel,
          fields["executor_id"]?.text == actor, fields["verified_fingerprint"]?.text == fingerprint
        else { throw FreshCoreError("routine_scope_mismatch") }
        try Task.checkCancellation()
        let response = try await routinePost(body)
        guard response.status == 200, let id = try CoreJSON.parse(response.body)["id"]?.text,
          UUID(uuidString: id) != nil else { throw FreshCoreError("enrollment_unconfirmed") }
        let query = CoreJSON.object(["intent": .object([
          "action": .string("binding"), "channel_id": .string(channel), "binding_id": .string(id)
        ])])
        let check = try await routinePost(query.canonicalData())
        let saved = try CoreJSON.parse(check.body)
        guard check.status == 200, saved["binding_id"]?.text == id,
          fields.fields?.allSatisfy({ saved[$0.key] == $0.value }) == true
        else { throw FreshCoreError("enrollment_unconfirmed") }
        return id
      }
    }

    // A fresh start can insert an edition or reuse its existing signed copy.
    // Never replace a newer declaration or create a server execution assignment.
    private func publishLocalDeclaration(_ proposal: RoutineProposal, routine: String, client: TowerClient, manual: Bool = false) async throws {
      let name = "routine_declarations"
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 10, allowed: [name])
      let response = try await client.exchange(method: "GET", path: tables.base + "/capabilities",
        appNpub: nil, jsonBody: nil, appDataManifestVersion: "10")
      guard response.status == 200, let caps = try? CoreJSON.parse(response.body),
        let storage = RoutinesSchema.storages.first(where: { $0.version >= 10 && $0.sha256 == caps["storage_manifest_sha256"]?.text }),
        caps.verifiesTypedProfile(.init(version: 10, sha256: LocalRoutineStorage.digest,
          base: RemoteReview.storage, manifest: .null), storage: storage, required: [name, "routine_history"]),
        caps["features"]?.values?.contains(.string("atomic_batch")) == true,
        var payload = proposal.payload.fields, payload["owner_proof"] == nil
      else { throw FreshCoreError("routine_profile_unavailable") }
      var key = routine
      var existing = try await tables.read(name, key)
      if manual, let text = existing?["payload"]?.text,
        try CoreJSON.parse(Data(text.utf8))["version_id"]?.text != proposal.version {
        key = proposal.version
        existing = try await tables.read(name, key)
      }
      if let row = existing {
        guard row["workspace_id"]?.text == boundary.workspaceId, row["container_id"]?.text == proposal.channel,
          row["id"]?.text == key, row["deleted_at"] == .null,
          let text = row["payload"]?.text, var saved = try CoreJSON.parse(Data(text.utf8)).fields,
          saved.removeValue(forKey: "owner_proof") != nil, saved == payload
        else { throw FreshCoreError("edition_changed") }
        return // Host verifies the owner's signature on independent readback.
      }
      let content = try CoreJSON.object(["app_npub": .string(boundary.appNpub),
        "channel_id": .string(proposal.channel), "definition_sha256": .string(proposal.digest),
        "type": .string("ambulando.routine.v1"), "workspace_id": .string(boundary.workspaceId)]).canonicalData()
      let proof = try await signer.sign(NostrEventTemplate(kind: 27187, tags: [], content: String(decoding: content, as: UTF8.self)))
      payload["owner_proof"] = try CoreJSON.parse(JSONEncoder().encode(proof))
      let text = String(decoding: try CoreJSON.object(payload).canonicalData(), as: UTF8.self)
      guard try CoreJSON.string(text).canonicalData().count <= 65536 else { throw FreshCoreError("routine_too_large") }
      let insert = TypedRowOp(name, key, "insert", "0", .object(["payload": .string(text)]), container: proposal.channel)
      guard case .committed = try await tables.batch(mutationId: UUID().uuidString.lowercased(), [insert])
      else { throw FreshCoreError("routine_write_unconfirmed") }
    }

    /// Publishes (or verifies existing) owner-signed `routine_declarations` edition row for a
    /// `nostr-v1` workspace device so headless `AmbulandoAgentHost` can verify remote starts.
    public func publishRoutineEditionDeclaration(_ proposal: RoutineProposal) async throws {
      guard proposal.scope == boundary.id, proposal.isCurrent,
        let routine = proposal.payload["routine_id"]?.text,
        let device = proposal.payload["assigned_device_id"]?.text
      else { throw FreshCoreError("edition_changed") }
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      try await client.withTypedScope {
        try await verifyRoutines(tables)
        let members = try await TowerAPI(client: client).members(
          workspaceId: boundary.workspaceId, appNpub: boundary.appNpub)
        guard members.contains(where: {
          $0.workspaceId == boundary.workspaceId && $0.kind == "human" && $0.npub == boundary.signerNpub
        }) else { throw FreshCoreError("routine_scope_mismatch") }
        let query = try CoreJSON.object(["intent": .object([
          "action": .string("binding"), "channel_id": .string(proposal.channel), "binding_id": .string(device)
        ])]).canonicalData()
        let response = try await routinePost(query)
        guard response.status == 200 else { throw await bindingFailure(id: device, status: response.status) }
        let binding = try CoreJSON.parse(response.body)
        guard binding["action"]?.text == "enroll", binding["binding_id"]?.text == device,
          binding["channel_id"]?.text == proposal.channel,
          binding["executor_id"]?.text == device, binding["device_suite"]?.text == "nostr-v1"
        else { throw FreshCoreError("binding_mismatch") }
        try await publishLocalDeclaration(proposal, routine: routine, client: client, manual: true)
      }
    }

    public func routineExecution(_ proposal: RoutineProposal, assigning: Bool, queuedManual: Bool = false, ownerManual: Bool = false,
      recoverUnassigned: Bool = false, freshSchedule: Bool = false, previewAssignment: Bool = false, replacing previous: String? = nil,
      prepareLocal: (@Sendable (CoreJSON) async throws -> Void)? = nil,
      validate: @escaping RoutineLibrary.Validator) async throws -> CoreJSON {
      let library = try await routineLibrary(validate: validate)
      let p = proposal.payload
      guard library.proposals[proposal.version] == proposal, proposal.isCurrent,
        let routine = p["routine_id"]?.text, let device = p["assigned_device_id"]?.text,
        let parent = library.rows["routines"]?.first(where: { $0["id"]?.text == routine }),
        let stepAgents = RoutineLibrary.stepAgents(from: p),
        let creator = library.rows["routine_versions"]?.first(where: {
          $0["id"]?.text == proposal.version
        })?["created_by_actor_id"]?.text
      else { throw FreshCoreError("edition_changed") }
      switch parent["state"]?.text {
      case "active": break
      case "paused":
        guard queuedManual, !ownerManual, !assigning, !freshSchedule, !recoverUnassigned, !previewAssignment
        else { throw FreshCoreError("routine_paused") }
      default: throw FreshCoreError("edition_changed")
      }
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        func exchange(_ fields: [String: CoreJSON]) async throws -> CoreJSON {
          let response = try await routinePost(CoreJSON.object(["intent": .object(fields)]).canonicalData())
          guard response.status == 200 else {
            // Only read-only launch checks can guarantee that dispatch has not occurred.
            if fields["action"]?.text != "assign" {
              switch fields["action"]?.text {
              case "binding": throw await bindingFailure(id: device, status: response.status)
              case "inspect": throw RoutinePreflightError(check: .assignment, status: response.status)
              default: break
              }
            }
            throw FreshCoreError("routine_ledger_unavailable", status: response.status)
          }
          return try CoreJSON.parse(response.body)
        }
        let members = try await TowerAPI(client: client).members(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub)
        let binding = try await exchange(["action": .string("binding"), "channel_id": .string(proposal.channel),
          "binding_id": .string(device)])
        let workspaceDevice = binding["executor_id"]?.text == device
        let agent = stepAgents.primary
        let allAgentsAuthorized: Bool
        if workspaceDevice {
          allAgentsAuthorized = binding["device_suite"]?.text == "nostr-v1" && stepAgents.all.allSatisfy { npub in
            members.contains(where: { $0.workspaceId == boundary.workspaceId && $0.kind == "agent" && $0.npub == npub })
          }
        } else {
          allAgentsAuthorized = stepAgents.all.count == 1 && members.contains(where: {
            $0.workspaceId == boundary.workspaceId && $0.kind == "agent"
              && $0.npub == agent && $0.actorId == binding["executor_id"]?.text
          })
        }
        guard binding["action"]?.text == "enroll", binding["binding_id"]?.text == device,
          binding["channel_id"]?.text == proposal.channel, ["nostr-v1", "p256-sha256-v2"].contains(binding["device_suite"]?.text ?? ""),
          allAgentsAuthorized
        else { throw FreshCoreError("binding_mismatch") }
        if freshSchedule {
          guard !assigning, !previewAssignment, previous == nil, !recoverUnassigned,
            let prepareLocal, binding["device_suite"]?.text == "nostr-v1",
            members.contains(where: { $0.workspaceId == boundary.workspaceId && $0.kind == "human"
              && $0.actorId == creator && $0.npub == boundary.signerNpub })
          else { throw FreshCoreError("assignment_review_required") }
          try await prepareLocal(binding)
          try await publishLocalDeclaration(proposal, routine: routine, client: client)
          return .object(["creator": .string(creator), "decision": .string(UUID().uuidString.lowercased()),
            "grant": .string(proposal.version), "agent": .string(agent), "binding": binding,
            "workspace_device": .bool(workspaceDevice)])
        }
        let inspect: [String: CoreJSON] = ["action": .string("inspect"), "subject_id": .string(routine),
                                        "channel_id": .string(proposal.channel)]
        var head = try await exchange(inspect)["head"]
        guard let inspected = head else { throw FreshCoreError("invalid_head") }
        if ownerManual, workspaceDevice, inspected == .null {
          guard !assigning, !previewAssignment, previous == nil, !recoverUnassigned,
            members.contains(where: { $0.workspaceId == boundary.workspaceId && $0.kind == "human"
              && $0.actorId == creator && $0.npub == boundary.signerNpub })
          else { throw FreshCoreError("assignment_review_required") }
          if queuedManual {
            // Only the sender publishes. The host reads and verifies the signed declaration independently.
            guard prepareLocal == nil else { throw FreshCoreError("invalid_head") }
          } else {
            guard let prepareLocal else { throw FreshCoreError("binding_mismatch") }
            try await prepareLocal(binding)
            try await publishLocalDeclaration(proposal, routine: routine, client: client, manual: true)
          }
          return .object(["creator": .string(creator), "decision": .string(routine),
            "grant": .string(proposal.version), "agent": .string(agent), "binding": binding,
            "workspace_device": .bool(true), "owner_manual": .bool(true)])
        }
        if recoverUnassigned {
          // Only the author can recover a never-assigned schedule. A prior decision may
          // indicate an intentional local stop, cancellation or handoff to another Mac.
          guard inspected == .null, prepareLocal != nil, !assigning, !previewAssignment,
            members.contains(where: { $0.workspaceId == boundary.workspaceId && $0.kind == "human"
              && $0.actorId == creator && $0.npub == boundary.signerNpub })
          else { throw FreshCoreError("assignment_review_required") }
        }
        if previewAssignment, assigning { return inspected }
        // Advance only the same Routine on the same device, using the inspected CAS head.
        if let prepareLocal {
          guard !assigning, !previewAssignment, previous == nil else { throw FreshCoreError("invalid_head") }
          try await prepareLocal(binding)
          switch inspected["intent"]?["action"]?.text {
          case "cancel": throw FreshCoreError("assignment_cancelled")
          default: break
          }
        }
        let prior = inspected["intent"]
        let old = prior?["version_id"]?.text.flatMap { library.proposals[$0] }
        let advance = prepareLocal != nil && proposal.isCurrent &&
          ["assign", "claim", "renew", "complete"].contains(prior?["action"]?.text ?? "") &&
          prior?["version_id"]?.text != proposal.version && prior?["binding_id"]?.text == device &&
          prior?["subject_id"]?.text == routine && prior?["channel_id"]?.text == proposal.channel &&
          prior?["family"]?.text == "routine_decisions" && prior?["grant_id"] == prior?["version_id"] &&
          old?.channel == proposal.channel && old?.payload["routine_id"]?.text == routine &&
          old?.payload["assigned_device_id"]?.text == device && old?.digest == prior?["payload_sha256"]?.text &&
          (old?.payload["version_no"]?.number ?? .max) < (proposal.payload["version_no"]?.number ?? 0)
        let shouldAssign = assigning || advance || (prepareLocal != nil && inspected == .null)
        let identity = try RoutineAssignment.identity(assigning: shouldAssign, head: head, version: proposal.version)
        let decisionID = identity.decision
        let grant = identity.grant
        let pins: [String: CoreJSON] = [
          "binding_id": .string(device), "channel_id": .string(proposal.channel), "subject_id": .string(routine),
          "subject_field": .string("routine_id"), "family": .string("routine_decisions"), "decision_id": .string(decisionID),
          "version_id": .string(proposal.version), "grant_id": .string(grant), "payload_sha256": .string(proposal.digest)
        ]
        if shouldAssign {
          guard let headValue = head else { throw FreshCoreError("assignment_unavailable") }
          let predecessor = try RoutineAssignment.predecessor(headValue, expected: advance ? inspected["id"]?.text : previous, decision: decisionID)
          var assign = pins
          assign["action"] = .string("assign")
          assign["previous_id"] = predecessor
          try Task.checkCancellation()
          let event: CoreJSON
          do { event = try await exchange(assign) }
          catch let error as FreshCoreError where error.status != nil {
            throw error
          }
          catch { throw FreshCoreError("assignment_unconfirmed") }
          do { head = try await exchange(inspect)["head"] }
          catch { throw FreshCoreError("assignment_unconfirmed") }
          guard let eventID = event["id"]?.text, UUID(uuidString: eventID) != nil, event["id"] == head?["id"] else { throw FreshCoreError("assignment_unconfirmed") }
        }
        guard let intent = head?["intent"], ["assign","complete","claim","renew"].contains(intent["action"]?.text ?? ""),
          pins.allSatisfy({ intent[$0.key] == $0.value }) else {
          throw FreshCoreError(shouldAssign ? "assignment_unconfirmed" : "assignment_unavailable")
        }
        // Old assignments retain their original grant and revocation checks.
        var result: [String: CoreJSON] = ["creator": .string(creator), "decision": .string(decisionID),
          "grant": .string(grant), "agent": .string(agent), "binding": binding, "workspace_device": .bool(workspaceDevice)]
        if grant != proposal.version {
          guard let decision = library.rows["routine_decisions"]?.first(where: {
            $0["id"]?.text == decisionID && $0["container_id"]?.text == proposal.channel &&
            $0["grant_id"]?.text == grant && $0["version_id"]?.text == proposal.version &&
            $0["payload_sha256"]?.text == proposal.digest
          }), let reviewer = decision["created_by_actor_id"]?.text, creator != reviewer,
          library.rows["routine_assignments"]?.contains(where: {
            $0["id"]?.text == grant && $0["container_id"]?.text == proposal.channel && $0["grantee_id"]?.text == reviewer
          }) == true, members.contains(where: {
            $0.workspaceId == boundary.workspaceId && $0.kind == "human" && $0.actorId == reviewer
          }) else { throw FreshCoreError("legacy_assignment_unavailable") }
          result["reviewer"] = .string(reviewer)
        }
        return .object(result)
      }
    }

    // A one-shot declaration is distinct from the edition record. History never triggers execution.
    private func withDeclarations<T: Sendable>(_ body: @Sendable (TypedInboxTables) async throws -> T) async throws -> T {
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 10, allowed: ["routine_declarations"])
      return try await client.withTypedScope { try await body(tables) }
    }

    private func verifyStartEvent(_ event: NostrEvent, row: CoreJSON, fingerprint: String? = nil,
                                  allowAnyStarter: Bool) -> (request: CoreJSON, initiatorNpub: String)? {
      guard event.kind == 27187, event.tags.isEmpty,
        let initiator = NostrKeys.npub(publicKeyHex: event.pubkey),
        allowAnyStarter || initiator == boundary.signerNpub,
        let request = try? CoreJSON.parse(Data(event.content.utf8)),
        let type = request["type"]?.text,
        (allowAnyStarter ? type == "ambulando.routine.start.v2" : type == "ambulando.routine.manual.v1"),
        request["origin"]?.text == boundary.origin,
        request["workspace_id"] == row["workspace_id"],
        request["app_npub"]?.text == boundary.appNpub,
        request["channel_id"] == row["container_id"],
        fingerprint == nil || request["fingerprint"]?.text == fingerprint,
        request["occurrence_id"] == row["id"],
        SignatureVerifier.verify(event)
      else { return nil }
      return (request, initiator)
    }

    private func legacyReceiptContent(_ request: CoreJSON, state: String, answer: CoreJSON?) throws -> String {
      "ambulando.manual.v1/" + state + "/" + SHA256Hex.of(try CoreJSON.array([request, answer ?? .null]).canonicalData())
    }

    private static func v2ReceiptContent(startEventId: String, state: String, sealedAnswers: CoreJSON?, errorSummary: String?) throws -> String {
      let digest = SHA256Hex.of(try CoreJSON.array([
        .string(startEventId),
        .string(state),
        sealedAnswers ?? .null,
        errorSummary.map(CoreJSON.string) ?? .null,
      ]).canonicalData())
      return "ambulando.start.v2/\(state)/\(digest)"
    }

    private struct VerifiedStartHistory {
      let request: CoreJSON
      let state: String
      let initiatorNpub: String
      let legacyAnswerBox: String?
      let v2AnswerBox: String?
      let hostPubkeyHex: String?
      let errorSummary: String?
    }

    private func verifiedManual(_ row: CoreJSON, fingerprint: String? = nil) -> VerifiedStartHistory? {
      guard row["workspace_id"]?.text == boundary.workspaceId, row["deleted_at"] == .null,
        let text = row["payload"]?.text, let raw = try? CoreJSON.parse(Data(text.utf8))
      else { return nil }

      // v2 immutable-starter envelope (written by AmbulandoAgentHost on claim/complete/fail/reject)
      if raw["type"]?.text == "ambulando.routine.start.envelope.v1",
        let startObj = raw["start_event"],
        let startEvent = try? JSONDecoder().decode(NostrEvent.self, from: startObj.canonicalData()),
        let verified = verifyStartEvent(startEvent, row: row, fingerprint: fingerprint, allowAnyStarter: true) {
        let outcome = raw["outcome"]?.text
        let sealedAnswers = raw["sealed_answers"]
        let errorSummary = raw["error_summary"]?.text
        guard let state = outcome,
          ["claimed", "completed", "failed", "unconfirmed"].contains(state) || ManualRejection(rawValue: state) != nil,
          let proof = raw["host_receipt"],
          let receipt = try? JSONDecoder().decode(NostrEvent.self, from: proof.canonicalData()),
          receipt.kind == 27236, receipt.tags.isEmpty,
          let hostBytes = Data(hex: receipt.pubkey), hostBytes.count == 32,
          SHA256Hex.of(hostBytes) == verified.request["fingerprint"]?.text,
          receipt.content == (try? Self.v2ReceiptContent(
            startEventId: startEvent.id, state: state, sealedAnswers: sealedAnswers, errorSummary: errorSummary
          )),
          SignatureVerifier.verify(receipt)
        else {
          return VerifiedStartHistory(request: verified.request, state: "unconfirmed",
            initiatorNpub: verified.initiatorNpub, legacyAnswerBox: nil, v2AnswerBox: nil,
            hostPubkeyHex: nil, errorSummary: nil)
        }
        let myBox = sealedAnswers?[boundary.signerNpub]?.text
        return VerifiedStartHistory(request: verified.request, state: state,
          initiatorNpub: verified.initiatorNpub, legacyAnswerBox: nil, v2AnswerBox: myBox,
          hostPubkeyHex: receipt.pubkey, errorSummary: errorSummary)
      }

      // Raw kind 27187 start event (either v2 queued insert or legacy manual.v1 flat row)
      guard let event = try? JSONDecoder().decode(NostrEvent.self, from: Data(text.utf8)) else { return nil }
      if let verified = verifyStartEvent(event, row: row, fingerprint: fingerprint, allowAnyStarter: true) {
        let fresh = Self.rowVersionString(row) == "1"
        return VerifiedStartHistory(request: verified.request, state: fresh ? "queued" : "unconfirmed",
          initiatorNpub: verified.initiatorNpub, legacyAnswerBox: nil, v2AnswerBox: nil,
          hostPubkeyHex: nil, errorSummary: nil)
      }

      // Read-only backwards compatibility for pre-migration flat manual.v1 history rows
      guard let legacy = verifyStartEvent(event, row: row, fingerprint: fingerprint, allowAnyStarter: false),
        var fields = legacy.request.fields else { return nil }
      let proof = fields.removeValue(forKey: "host_receipt")
      let outcome = fields.removeValue(forKey: "outcome")
      let legacyAnswer = fields.removeValue(forKey: "answer")
      let answer = fields.removeValue(forKey: "sealed_answer")
      let request = CoreJSON.object(fields)
      guard let proof, let state = outcome?.text,
        ["claimed", "completed", "unconfirmed"].contains(state) || ManualRejection(rawValue: state) != nil,
        let receipt = try? JSONDecoder().decode(NostrEvent.self, from: proof.canonicalData()),
        receipt.kind == 27236, receipt.tags.isEmpty, let bytes = Data(hex: receipt.pubkey), bytes.count == 32,
        SHA256Hex.of(bytes) == request["fingerprint"]?.text,
        receipt.content == (try? legacyReceiptContent(request, state: state, answer: answer)),
        SignatureVerifier.verify(receipt)
      else {
        let fresh = proof == nil && outcome == nil && legacyAnswer == nil && answer == nil
          && (request["inputs"] == nil || Self.rowVersionString(row) == "1")
        return VerifiedStartHistory(request: request, state: fresh ? "queued" : "unconfirmed",
          initiatorNpub: legacy.initiatorNpub, legacyAnswerBox: nil, v2AnswerBox: nil,
          hostPubkeyHex: nil, errorSummary: nil)
      }
      return VerifiedStartHistory(request: request, state: state, initiatorNpub: legacy.initiatorNpub,
        legacyAnswerBox: answer?.text, v2AnswerBox: nil, hostPubkeyHex: receipt.pubkey, errorSummary: nil)
    }

    public func manualRunHistory() async throws -> [CoreJSON] {
      let decoded: [(record: CoreJSON, legacyBox: String?, v2Box: String?, hostPubkey: String?)] = try await withDeclarations { tables in
        let rows = try await tables.filteredRows("routine_declarations") { row -> CoreJSON? in row }
        return rows.compactMap { row in
          guard let item = self.verifiedManual(row), let revision = Self.rowVersionString(row),
            let occurrence = item.request["occurrence_id"], let version = item.request["version_id"],
            let subject = item.request["subject_id"], let channel = item.request["channel_id"]
          else { return nil }
          var obj: [String: CoreJSON] = [
            "id": occurrence, "version_id": version, "routine_id": subject, "container_id": channel,
            "state": .string(item.state), "row_version": .string(revision), "owner_manual": .bool(true),
            "initiator_npub": .string(item.initiatorNpub),
            "awaiting_result": .bool(item.state == "queued" || item.state == "claimed"),
            "can_rerun": .bool(item.state == "completed" || item.state == "failed" || ManualRejection(rawValue: item.state) != nil),
            "queued_at": row["created_at"] ?? .null,
          ]
          if let errorSummary = item.errorSummary { obj["error_summary"] = .string(errorSummary) }
          return (.object(obj), item.legacyAnswerBox, item.v2AnswerBox, item.hostPubkeyHex)
        }
      }
      var records: [CoreJSON] = []
      records.reserveCapacity(decoded.count)
      for entry in decoded {
        var fields = entry.record.fields ?? [:]
        if let v2Box = entry.v2Box, let peer = entry.hostPubkey,
          let plain = try? await openManual(v2Box, peerPublicKeyHex: peer) {
          fields["answer"] = .string(String(decoding: plain, as: UTF8.self))
        } else if let legacyBox = entry.legacyBox, let plain = try? await openManual(legacyBox) {
          fields["answer"] = .string(String(decoding: plain, as: UTF8.self))
        }
        records.append(.object(fields))
      }
      return records
    }

    public enum ManualRejection: String, Sendable {
      case changed = "rejected_changed"
      case paused = "rejected_paused"
      case invalid = "rejected_invalid"

      public var explanation: String {
        switch self {
        case .changed: return "The Routine version, assignment or channel changed."
        case .paused: return "The Routine was paused."
        case .invalid: return "The signed run settings were invalid."
        }
      }
    }

    private func manualIdentity() throws -> IdentityService {
      guard let identity = (signer as? BoundarySigner)?.inner as? IdentityService else {
        throw FreshCoreError("identity_changed")
      }
      return identity
    }

    private func sealManual(_ data: Data, peerPublicKeyHex: String) async throws -> String {
      let selfKey = try await signer.publicKeyHex()
      return try await manualIdentity().nip44(.encrypt(peer: peerPublicKeyHex, plaintext: String(decoding: data, as: UTF8.self)),
        expectedPublicKey: selfKey)
    }

    private func openManual(_ box: String, peerPublicKeyHex: String? = nil) async throws -> Data {
      let selfKey = try await signer.publicKeyHex()
      let peer = peerPublicKeyHex ?? selfKey
      let plain = try await manualIdentity().nip44(.decrypt(peer: peer, payload: box), expectedPublicKey: selfKey)
      return Data(plain.utf8)
    }

    public func declareManualRun(_ proposal: RoutineProposal, fingerprint: String, machinePublicKey: String,
                                 scopeID: String, inputs: Data, post: Bool,
                                 replyTo: (channelId: String, threadId: String)? = nil) async throws {
      guard proposal.scope == boundary.id, proposal.isCurrent, inputs.count <= 16384,
        UUID(uuidString: scopeID)?.uuidString.lowercased() == scopeID,
        let machineBytes = Data(hex: machinePublicKey), machineBytes.count == 32,
        machineBytes.map({ String(format: "%02x", $0) }).joined() == machinePublicKey,
        SHA256Hex.of(machineBytes) == fingerprint,
        let routine = proposal.payload["routine_id"], let device = proposal.payload["assigned_device_id"]
      else { throw FreshCoreError("edition_changed") }
      if let replyTo {
        guard replyTo.channelId == proposal.channel,
          UUID(uuidString: replyTo.threadId)?.uuidString.lowercased() == replyTo.threadId
        else { throw FreshCoreError("invalid_reply_to") }
      }
      let plain = try CoreJSON.parse(inputs).canonicalData()
      var fields: [String: CoreJSON] = [
        "type": .string("ambulando.routine.start.v2"),
        "origin": .string(boundary.origin),
        "workspace_id": .string(boundary.workspaceId),
        "app_npub": .string(boundary.appNpub),
        "channel_id": .string(proposal.channel),
        "subject_id": routine,
        "version_id": .string(proposal.version),
        "digest": .string(proposal.digest),
        "binding_id": device,
        "fingerprint": .string(fingerprint),
        "scope_id": .string(scopeID),
        "inputs": try CoreJSON.parse(plain),
        "post_to_chat": .bool(post),
      ]
      if let replyTo {
        fields["reply_to"] = .object([
          "channel_id": .string(replyTo.channelId),
          "thread_id": .string(replyTo.threadId),
        ])
      }
      let key = try CoreJSON.array([.string(boundary.id), .object(fields)]).canonicalData()
      let file = URL(fileURLWithPath: installation.store.path).deletingLastPathComponent()
        .appendingPathComponent("manual-run-" + SHA256Hex.of(key))
      let source = try await ManualRunSources.shared.reserve(file)
      fields["occurrence_id"] = .string(source)
      fields.removeValue(forKey: "inputs")
      fields["sealed_inputs"] = .string(try await sealManual(plain, peerPublicKeyHex: machinePublicKey))
      let request = CoreJSON.object(fields)
      try await withDeclarations { tables in
        if let row = try await tables.read("routine_declarations", source) {
          guard let saved = self.verifiedManual(row, fingerprint: fingerprint)?.request,
            saved.fields?.filter({ $0.key != "sealed_inputs" }) == request.fields?.filter({ $0.key != "sealed_inputs" }),
            let savedBox = saved["sealed_inputs"]?.text,
            try await self.openManual(savedBox, peerPublicKeyHex: machinePublicKey) == plain
          else { throw FreshCoreError("manual_request_unconfirmed") }
          return
        }
        let content = String(decoding: try request.canonicalData(), as: UTF8.self)
        let event = try await self.signer.sign(NostrEventTemplate(kind: 27187, tags: [], content: content))
        let text = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        guard try CoreJSON.string(text).canonicalData().count <= 65536 else { throw FreshCoreError("routine_too_large") }
        let op = TypedRowOp("routine_declarations", source, "insert", "0",
          .object(["payload": .string(text)]), container: proposal.channel)
        guard case .committed = try await tables.batch(mutationId: source, [op])
        else { throw FreshCoreError("manual_request_unconfirmed") }
      }
      try await ManualRunSources.shared.confirmed(file, source: source)
    }

    public func requestManualRun(_ proposal: RoutineProposal, decision: String, inputs: Data, post: Bool) async throws {
      guard proposal.scope == boundary.id, proposal.isCurrent, inputs.count <= 16384,
        let routine = proposal.payload["routine_id"]
      else { throw FreshCoreError("edition_changed") }
      var fields: [String: CoreJSON] = ["action": .string("admit"), "channel_id": .string(proposal.channel),
        "subject_id": routine, "version_id": .string(proposal.version), "trigger_key": .string("manual"),
        "inputs": try CoreJSON.parse(inputs), "post_to_chat": .bool(post)]
      // A lost acknowledgement belongs only to the assignment that admitted the run.
      let key = try CoreJSON.array([
        .string(boundary.id), .string(proposal.digest), .string(decision), .object(fields)
      ]).canonicalData()
      let file = URL(fileURLWithPath: installation.store.path).deletingLastPathComponent()
        .appendingPathComponent("manual-run-" + SHA256Hex.of(key))
      let source = try await ManualRunSources.shared.reserve(file)
      fields["source_id"] = .string(source)
      let response = try await routinePost(CoreJSON.object(fields).canonicalData(), history: true)
      guard response.status == 200, UUID(uuidString: try CoreJSON.parse(response.body)["occurrence_id"]?.text ?? "") != nil
      else { throw FreshCoreError("manual_request_unconfirmed", status: response.status) }
      try await ManualRunSources.shared.confirmed(file, source: source)
    }

    public func routineHistory(channel: String, cursor: String? = nil) async throws -> CoreJSON {
      guard UUID(uuidString: channel) != nil, cursor.map({ UUID(uuidString: $0) != nil }) ?? true
      else { throw FreshCoreError("routine_scope_mismatch") }
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        var request: [String: CoreJSON] = [
          "action": .string("history"), "channel_id": .string(channel), "limit": .integer(10)
        ]
        request["cursor"] = cursor.map(CoreJSON.string)
        let response = try await routinePost(CoreJSON.object(request).canonicalData(), history: true)
        guard response.status == 200 else { throw FreshCoreError("routine_history_unavailable") }
        let page = try CoreJSON.parse(response.body)
        guard let items = page["items"]?.values, items.count <= 10 else { throw FreshCoreError("invalid_history") }
        for item in items {
          guard let admission = item["admission"], admission["workspace_id"]?.text == boundary.workspaceId,
            admission["channel_id"]?.text == channel, admission["app_npub"]?.text == boundary.appNpub,
            UUID(uuidString: admission["occurrence_id"]?.text ?? "") != nil
          else { throw FreshCoreError("routine_scope_mismatch") }
          if let result = item["result"], result != .null {
            guard let intent = item["intent"], intent["action"]?.text == "complete",
              UUID(uuidString: item["completion"]?.text ?? "") != nil,
              ["channel_id","subject_id","version_id","decision_id","occurrence_id"].allSatisfy({
                intent[$0]?.text != nil && intent[$0] == admission[$0]
              }), try SHA256Hex.of(result.canonicalData()) == intent["result_sha256"]?.text
            else { throw FreshCoreError("invalid_history") }
          }
        }
        return page
      }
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
        var records = [String: [CoreJSON]]()
        for name in RoutineLibrary.names {
          try Task.checkCancellation()
          records[name] = try await tables.rows(name)
        }
        return try RoutineLibrary(scope: boundary.id, workspace: workspace, tables: records, validate: validate)
      }
    }

    private static func rowVersionString(_ row: CoreJSON) -> String? {
      if let text = row["row_version"]?.text, !text.isEmpty { return text }
      if let num = row["row_version"]?.number { return String(num) }
      return nil
    }

    public func saveRoutine(
      _ definition: RoutineDefinition,
      propose: Bool,
      initialState: String? = nil,
      validate: @escaping RoutineLibrary.Validator
    ) async throws -> RoutineSaveReceipt {
      let issues = definition.validate().filter { $0.severity == .error }
      guard issues.isEmpty else { throw FreshCoreError("routine_validation_failed") }
      let client = TowerClient(
        origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let workspace = boundary.workspaceId
      let tables = TypedInboxTables(
        client: client, workspaceId: workspace, appNpub: boundary.appNpub,
        profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let members = try await TowerAPI(client: client).members(
          workspaceId: workspace, appNpub: boundary.appNpub)
        guard members.contains(where: {
          $0.workspaceId == workspace && $0.kind == "human" && $0.npub == boundary.signerNpub
        }) else { throw FreshCoreError("routine_scope_mismatch") }
        let validAgents = Set(members.filter { $0.workspaceId == workspace && $0.kind == "agent" }.map(\.npub))
        let memberIssues = definition.validate(allowedAgents: validAgents).filter { $0.severity == .error }
        guard memberIssues.isEmpty else { throw FreshCoreError("routine_agent_unavailable") }

        let deviceListBody = try CoreJSON.object(["intent": .object(["action": .string("list")])]).canonicalData()
        if let deviceResp = try? await routinePost(deviceListBody, devices: true),
          deviceResp.status == 200,
          let rows = try? CoreJSON.parse(deviceResp.body)["devices"]?.values
        {
          let parsedDevices = try rows.map(WorkspaceRoutineDevice.init)
          if let matched = parsedDevices.first(where: { $0.id == definition.assignedDeviceId }), matched.revoked {
            throw FreshCoreError("device_revoked")
          }
        }

        if let pin = definition.manualTriggerConfig["scope_id"] {
          guard let scope = pin.text, definition.manualTriggerConfig["channel_id"] == .string(definition.channelId),
            try await TowerAPI(client: client).channels(workspaceId: workspace, scopeId: scope, appNpub: boundary.appNpub)
              .contains(where: { $0.id == definition.channelId && $0.scopeId == scope && $0.workspaceId == workspace })
          else { throw FreshCoreError("routine_scope_mismatch") }
        }
        var existingRowVersion: String?
        if let baseVersionId = definition.baseVersionId {
          guard let routineId = definition.routineId,
            let priorVersion = try await tables.read("routine_versions", baseVersionId),
            priorVersion["workspace_id"]?.text == workspace,
            priorVersion["container_id"]?.text == definition.originalChannelId,
            priorVersion["deleted_at"] == .null,
            priorVersion["id"]?.text == baseVersionId,
            priorVersion["routine_id"]?.text == routineId,
            priorVersion["version_no"]?.number == Int64(definition.baseVersionNo),
            ["draft", "proposed"].contains(priorVersion["state"]?.text ?? "")
          else { throw FreshCoreError("stale_routine_version") }
          guard let parentRow = try await tables.read("routines", routineId),
            parentRow["workspace_id"]?.text == workspace,
            parentRow["container_id"]?.text == definition.originalChannelId,
            parentRow["deleted_at"] == .null,
            ["active", "paused"].contains(parentRow["state"]?.text ?? ""),
            let rv = Self.rowVersionString(parentRow)
          else { throw FreshCoreError("stale_routine_version") }
          guard try await tables.rows("routine_versions").allSatisfy({
            $0["routine_id"]?.text != routineId || $0["id"]?.text == baseVersionId ||
              ($0["version_no"]?.number ?? .max) < Int64(definition.baseVersionNo)
          }) else { throw FreshCoreError("stale_routine_version") }
          existingRowVersion = rv
        }

        let compiled = try definition.compile(
          propose: propose, existingRoutineRowVersion: existingRowVersion, initialState: initialState)
        if propose {
          let bytes = try compiled.payload.canonicalData()
          try validate(
            bytes, compiled.routineId, compiled.versionId, definition.channelId,
            compiled.primaryAgent, compiled.definitionSHA256)
        }
        try Task.checkCancellation()
        // Only the atomic server mutation may decide whether the old head permits a move.
        // Never send cancellation as a side effect of saving.
        let writeResult = try await tables.batch(mutationId: compiled.versionId, compiled.ops)
        switch writeResult {
        case .committed(let rows, _):
          guard rows.count == compiled.ops.count else { throw FreshCoreError("routine_write_unconfirmed") }
          for (saved, op) in zip(rows, compiled.ops) {
            guard saved.table == op.table,
              saved.row["workspace_id"]?.text == workspace,
              saved.row["container_id"]?.text == definition.channelId,
              saved.row["id"]?.text == op.key,
              saved.row["deleted_at"] == .null,
              op.data.fields?.allSatisfy({ saved.row[$0.key] == $0.value }) == true
            else { throw FreshCoreError("routine_write_unconfirmed") }
          }
          let ref = Mention(type: .routine, npub: compiled.routineId, label: definition.name).token
          return RoutineSaveReceipt(
            routineId: compiled.routineId,
            versionId: compiled.versionId,
            versionNo: compiled.versionNo,
            state: propose ? "proposed" : "draft",
            digest: compiled.definitionSHA256,
            reference: ref
          )
        case .conflict(let code, _):
          throw FreshCoreError(code ?? "routine_conflict")
        case .failed(let status, let code):
          throw FreshCoreError(code ?? "routine_save_failed", status: status)
        }
      }
    }

    public func assignmentDevice(_ proposal: RoutineProposal) async throws -> CoreJSON {
      guard proposal.scope == boundary.id, proposal.isCurrent, let id = proposal.payload["assigned_device_id"]?.text
      else { throw FreshCoreError("edition_changed") }
      return try await verifyRoutineDevice(id: id, channel: proposal.channel)
    }

    // Only the binding endpoint can authorize a device for this channel.
    // The device directory can explain a denial but can never override it.
    private func bindingFailure(id: String, status: Int) async -> RoutinePreflightError {
      var failure = RoutinePreflightError(check: .binding, status: status)
      guard status == 404, !Task.isCancelled,
        let body = try? CoreJSON.object(["intent": .object(["action": .string("list")])]).canonicalData(),
        let response = try? await routinePost(body, devices: true), response.status == 200,
        let rows = try? CoreJSON.parse(response.body)["devices"]?.values,
        let devices = try? rows.map(WorkspaceRoutineDevice.init),
        Set(devices.map(\.id)).count == devices.count else { return failure }
      guard let device = devices.first(where: { $0.id == id }) else {
        failure.deviceAdvice = "This binding is absent from the workspace device list. Check the channel or select an enrolled Mac in Edit Routine."
        return failure
      }
      if device.revoked {
        failure.deviceAdvice = "The selected device was revoked. Select an active Mac in Edit Routine."
      } else {
        failure.deviceAdvice = "The device is enrolled. Check your channel read access. Ask a manager to verify in Devices that a group grants this Mac read and write access to this channel."
      }
      return failure
    }

    public func verifyRoutineDevice(id: String, channel: String) async throws -> CoreJSON {
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let body = try CoreJSON.object(["intent": .object(["action": .string("binding"),
          "binding_id": .string(id), "channel_id": .string(channel)])]).canonicalData()
        let response = try await routinePost(body)
        guard response.status == 200 else { throw await bindingFailure(id: id, status: response.status) }
        let binding = try CoreJSON.parse(response.body)
        guard binding["binding_id"]?.text == id, binding["action"]?.text == "enroll",
          binding["channel_id"]?.text == channel,
          ["nostr-v1", "p256-sha256-v2"].contains(binding["device_suite"]?.text ?? "")
        else { throw FreshCoreError("binding_mismatch") }
        return binding
      }
    }

    /// Informational only. Every launch independently rechecks all authority.
    public func assignmentSummary(_ proposal: RoutineProposal) async throws -> String {
      guard proposal.scope == boundary.id, proposal.isCurrent,
            let routine = proposal.payload["routine_id"]?.text else { throw FreshCoreError("edition_changed") }
      let head = try await inspectAssignment(routine: routine, channel: proposal.channel)
      if head == .null { return "Unassigned · Test Run will request assignment" }
      switch head["intent"]?["action"]?.text {
      case "cancel": return "Cancelled · Review assignment to restore"
      case "assign", "complete", "claim", "renew":
        guard let intent = head["intent"], intent["subject_id"]?.text == routine,
          intent["channel_id"]?.text == proposal.channel, intent["version_id"]?.text == proposal.version,
          intent["binding_id"] == proposal.payload["assigned_device_id"],
          intent["payload_sha256"]?.text == proposal.digest else {
          return "Different assignment · Review before replacing"
        }
        return "Assigned · Access checked at launch"
      default: throw FreshCoreError("invalid_head")
      }
    }

    private func inspectAssignment(routine: String, channel: String) async throws -> CoreJSON {
      let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let tables = TypedInboxTables(client: client, workspaceId: boundary.workspaceId,
        appNpub: boundary.appNpub, profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        let inspect = try CoreJSON.object(["intent": .object(["action": .string("inspect"),
          "subject_id": .string(routine), "channel_id": .string(channel)])]).canonicalData()
        let response = try await routinePost(inspect)
        guard response.status == 200 else { throw RoutinePreflightError(check: .assignment, status: response.status) }
        guard let head = try CoreJSON.parse(response.body)["head"] else { throw FreshCoreError("invalid_head") }
        return head
      }
    }

    public func assignmentForMove(_ definition: RoutineDefinition) async throws -> CoreJSON {
      guard definition.movesChannel, let routine = definition.routineId else {
        throw FreshCoreError("stale_routine_version")
      }
      let channel = definition.originalChannelId
      let head = try await inspectAssignment(routine: routine, channel: channel)
      guard let intent = head["intent"], intent["subject_id"]?.text == routine,
          intent["channel_id"]?.text == channel,
          UUID(uuidString: intent["version_id"]?.text ?? "") != nil,
          ["assign", "complete", "claim", "renew"].contains(intent["action"]?.text ?? ""),
          try RoutineAssignment.cancellation(head, channel: channel, routine: routine) != nil
        else { throw FreshCoreError("move_assignment_unavailable") }
      return head
    }

    public func cancelForMove(_ definition: RoutineDefinition, expected: CoreJSON) async throws {
      let head = try await assignmentForMove(definition)
      guard let routine = definition.routineId, head["id"] == expected["id"], head["intent"] == expected["intent"],
        let cancel = try RoutineAssignment.cancellation(head, channel: definition.originalChannelId, routine: routine),
        try await routinePost(cancel.canonicalData()).status == 200
      else { throw FreshCoreError("move_cancel_unconfirmed") }
    }

    public func setRoutineState(routineId: String, channel: String, active: Bool) async throws -> String {
      try await transition(routineId: routineId, channel: channel, targetState: active ? "active" : "paused")
    }

    public func deleteRoutine(_ displayed: CoreJSON) async throws {
      guard displayed["workspace_id"]?.text == boundary.workspaceId,
        let id = displayed["id"]?.text, let channel = displayed["container_id"]?.text,
        let revision = Self.rowVersionString(displayed),
        ["active", "paused"].contains(displayed["state"]?.text ?? "")
      else { throw FreshCoreError("routine_unavailable") }
      // Archive only the confirmed revision. Claimed runs still need their assignment to finish.
      _ = try await transition(routineId: id, channel: channel, targetState: "archived", expected: revision)
    }

    private func transition(routineId: String, channel: String, targetState: String, expected: String? = nil) async throws -> String {
      guard UUID(uuidString: routineId)?.uuidString.lowercased() == routineId,
        UUID(uuidString: channel)?.uuidString.lowercased() == channel
      else { throw FreshCoreError("routine_scope_mismatch") }
      let client = TowerClient(
        origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
      let workspace = boundary.workspaceId
      let tables = TypedInboxTables(
        client: client, workspaceId: workspace, appNpub: boundary.appNpub,
        profileVersion: 6, allowed: RoutineLibrary.names)
      return try await client.withTypedScope {
        try await verifyRoutines(tables)
        guard let current = try await tables.read("routines", routineId),
          current["id"]?.text == routineId, current["workspace_id"]?.text == workspace,
          current["container_id"]?.text == channel,
          current["deleted_at"] == .null,
          let rowVersion = Self.rowVersionString(current)
        else { throw FreshCoreError("routine_unavailable") }
        if current["state"]?.text == targetState { return targetState }
        guard expected == nil || expected == rowVersion, ["active", "paused"].contains(current["state"]?.text ?? "") else {
          throw FreshCoreError("routine_unavailable")
        }
        let op = TypedRowOp("routines", routineId, "update", rowVersion, .object(["state": .string(targetState)]))
        try Task.checkCancellation()
        let mutation = UUID().uuidString.lowercased()
        let result = try await expected == nil
          ? tables.write(op, mutationId: mutation)
          : tables.batch(mutationId: mutation, [op])
        guard case .committed = result,
          let saved = try await tables.read("routines", routineId),
          saved["id"]?.text == routineId, saved["workspace_id"]?.text == workspace,
          saved["container_id"]?.text == channel,
          saved["deleted_at"] == .null,
          saved["state"]?.text == targetState
        else { throw FreshCoreError("routine_state_unconfirmed") }
        return targetState
      }
    }
  }

/// ManualRoutine requires exactly the declared keys. A condition names a step
/// input, so follow its binding before choosing a Boolean control.
public struct RoutineTestInputs: Sendable {
  public let names: [String]
  public let flags: Set<String>

  public init(payload: CoreJSON) throws {
    guard let raw = payload["inputs_json"]?.text,
          let keys = try CoreJSON.parse(Data(raw.utf8)).values,
          keys.allSatisfy({ $0.text != nil }), Set(keys.compactMap(\.text)).count == keys.count
    else { throw FreshCoreError("invalid_input_schema") }
    names = keys.compactMap(\.text)
    var conditions = Set<String>()
    for step in payload["steps"]?.values ?? [] {
      guard let config = step["config_json"]?.text else { continue }
      let fields = try CoreJSON.parse(Data(config.utf8))
      if let key = fields["action"]?["whenTrue"]?.text,
         let path = fields["inputs"]?[key]?.text, path.hasPrefix("input.") {
        conditions.insert(String(path.dropFirst(6)))
      }
    }
    flags = conditions
  }

  public func encode(_ values: [String: String]) throws -> Data {
    guard Set(values.keys).isSubset(of: names) else { throw FreshCoreError("unknown_input") }
    var result = [String: CoreJSON]()
    for name in names {
      let value = values[name] ?? ""
      if flags.contains(name) {
        // RoutineAction.checkCondition requires a true Boolean, with no skip branch.
        guard value == "true" else { throw FreshCoreError("Confirm " + name + " to allow this step.") }
        result[name] = .bool(true)
      } else {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw FreshCoreError("Enter a value for " + name + ".")
        }
        result[name] = .string(value)
      }
    }
    let data = try CoreJSON.object(result).canonicalData()
    guard data.count <= 16384 else { throw FreshCoreError("Shorten the inputs to fit 16 KB.") }
    return data
  }
}
