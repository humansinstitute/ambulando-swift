#if DEBUG
  import AppKit
  import SwiftUI
  import AmbulandoCore
  import AmbulandoLocalAgent

  enum MacRoutineFixture {
    static let enabled =
      Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test"
      && ProcessInfo.processInfo.arguments.contains("-AmbulandoMacRoutineCheck")
    static let deviceState = MacRegressionMemory<String>()
    static let key = String(repeating: "0a", count: 32)
    static let fingerprint = AmbulandoCore.SHA256Hex.of(Data(repeating: 10, count: 32))
    static let challenge = String(repeating: "f", count: 64)
    static let decision = MacRegressionMemory<CoreJSON>()
    static let scenario = MacRegressionMemory<String>()
    static func id(_ n: Int) -> String { "32200000-0000-4000-8000-00000000000\(n)" }

    static func response(_ request: URLRequest, viewer: String) throws -> (Data, HTTPURLResponse)? {
      guard let url = request.url else { return nil }
      let workspace = FixtureTower.studio
      let path = url.path
      guard path.contains("/workspaces/\(workspace)/") else { return nil }
      typealias Row = [String: Any]
      func answer(_ value: Row, _ status: Int = 200) throws -> (Data, HTTPURLResponse) {
        (
          try JSONSerialization.data(withJSONObject: value),
          HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
      }
      let mode = scenario.load()
      if path.hasSuffix("/encryption/state") {
        return try answer([
          "workspace_id": workspace, "mode": mode == "encrypted" ? "e1" : "standard",
        ])
      }
      if path.hasSuffix("/members") && !path.contains("/channels/") {
        return try answer([
          "members": [
            [
              "actor": [
                "actor_id": id(1), "kind": mode == "agent" ? "agent" : "human", "npub": viewer,
              ]
            ],
            ["actor": ["actor_id": id(2), "kind": "agent", "npub": FixtureTower.rick]],
          ], "next_cursor": NSNull(),
        ])
      }
      guard path.hasPrefix("/api/v5/"),
        request.value(forHTTPHeaderField: "x-nstack-app-data-manifest-version") == "6"
      else { return nil }
      let digest = "687eda7ca74f4dc323fb5510400b199b7c4d39afc58ce043bd33050fa91e724c"
      let names = [
        "routines", "routine_versions", "routine_editions", "routine_assignments",
        "routine_decisions", "routine_runs", "step_results", "artifact_refs", "devices",
      ]
      if path.hasSuffix("/execution/devices") {
        guard mode != "denied", request.httpMethod == "POST",
              let auth = request.value(forHTTPHeaderField: "Authorization"),
              let data = Data(base64Encoded: String(auth.dropFirst(6))),
              let tags = try CoreJSON.parse(data)["tags"]?.values,
              tags.contains(where: { $0.values?.first?.text == "nonce" }),
              let bytes = request.httpBody,
              tags.contains(.array([.string("payload"), .string(AmbulandoCore.SHA256Hex.of(bytes))])),
              let intent = try CoreJSON.parse(bytes)["intent"] else { return try answer([:], 403) }
        switch intent["action"]?.text {
        case "challenge": return try answer(["nonce": challenge])
        case "enroll":
          guard intent["nonce"]?.text == challenge, intent["channel_id"] == nil,
                intent["public_key"]?.text == key else { return try answer([:], 403) }
          deviceState.save("enrolled")
        case "add_group", "remove_group":
          guard intent["binding_id"]?.text == id(8), intent["group_id"]?.text == id(9)
          else { return try answer([:], 403) }
          deviceState.save(intent["action"]?.text)
        case "revoke": deviceState.save("revoked")
        case "list": break
        default: return try answer([:], 400)
        }
        guard let state = deviceState.load() else { return try answer(["devices": []]) }
        let device: Row = ["binding_id": id(8), "executor_id": id(8), "name": "Desk",
          "public_key": key, "device_suite": "nostr-v1", "verified_fingerprint": fingerprint,
          "signer_npub": AmbulandoCore.NostrKeys.npub(publicKeyHex: key)!,
          "group_ids": state == "add_group" ? [id(9)] : [], "revoked": state == "revoked"]
        return try answer(["devices": [device]])
      }
      if path.hasSuffix("/capabilities") {
        let tables: [Row] = names.map {
          ["name": $0, "binding": ["state": "active", "verified": true] as Row]
        }
        return try answer([
          "contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
          "manifest_version": "6", "manifest_sha256": digest, "storage_manifest_version": "6",
          "storage_manifest_sha256": digest,
          "read_profile": [
            "version": "6", "verified": true, "selection": "x-nstack-app-data-manifest-version",
          ] as Row,
          "features": ["channel_approval_v1", "atomic_batch"], "tables": tables,
        ])
      }
      if path.hasSuffix("/tables/artifact_refs/rows/" + id(0) + "/objects/" + id(9)),
        request.httpMethod == "GET"
      {
        return (
          Data("sample".utf8),
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
      }
      if path.contains("/tables/routine_decisions/rows/") {
        if request.httpMethod == "POST", let body = request.httpBody {
          let op = try CoreJSON.parse(body)
          guard op["container_id"]?.text == FixtureTower.generalChannel,
            op["expected_row_version"]?.text == "0",
            var fields = op["data"]?.fields, fields.count == 3,
            fields["grant_id"]?.text == id(6), fields["version_id"]?.text == id(4),
            request.value(forHTTPHeaderField: "Authorization") != nil
          else { return try answer([:], 403) }
          fields["id"] = .string(url.lastPathComponent)
          fields["container_id"] = op["container_id"]
          fields["workspace_id"] = .string(workspace)
          fields["created_by_actor_id"] = .string(id(1))
          fields["deleted_at"] = .null
          decision.save(.object(fields))
          return try answer(["status": "committed"])
        }
        if request.httpMethod == "GET", let saved = decision.load() {
          return try answer(["row": try JSONSerialization.jsonObject(with: saved.canonicalData())])
        }
        throw URLError(.unsupportedURL)
      }
      guard path.hasSuffix("/query") else { throw URLError(.unsupportedURL) }
      let name = url.deletingLastPathComponent().lastPathComponent
      if mode == "denied" { return try answer(["code": "unavailable"], 403) }
      func row(_ n: Int, _ fields: Row) -> Row {
        fields.merging([
          "id": id(n), "workspace_id": workspace, "container_id": FixtureTower.generalChannel,
          "created_by_actor_id": id(2), "deleted_at": NSNull(),
        ]) { first, _ in first }
      }
      let config =
        "{\"agent\":\"\(FixtureTower.rick)\",\"inputs\":{},\"prompt\":\"Pick three priorities.\"}"
      let step: Row = [
        "step_key": "choose", "title": "Review open tasks", "kind": "agent", "depends_on": [],
        "permissions": ["tasks.read"], "config_json": config, "function_source": "",
      ]
      let header: Row = [
        "routine_id": id(3), "version_no": 1, "summary": "Choose three priorities.",
        "assigned_device_id": id(5),
        "inputs_json": "[]", "outputs_json": "{\"summary\":\"choose.result\"}",
      ]
      var payload = header
      payload["name"] = "Morning priorities"
      payload["version_id"] = id(4)
      payload["permissions"] = ["tasks.read"]
      payload["max_concurrent_runs"] = 1
      payload["missed_schedule"] = "catch_up_once"
      payload["steps"] = [step]
      payload["triggers"] = [["trigger_key": "manual", "kind": "manual", "config_json": "{}"]]
      let hash = try AmbulandoCore.SHA256Hex.of(
        CoreJSON.parse(JSONSerialization.data(withJSONObject: payload)).canonicalData())
      if mode == "tampered" { payload["permissions"] = [] }
      var version = row(4, header)
      version["state"] = "proposed"
      version["definition_sha256"] = hash
      let run: Row = [
        "routine_id": id(3), "version_id": id(4), "device_id": id(5), "approval_id": id(9),
        "trigger_kind": "manual",
        "queued_at": "2026-12-01T08:00:00Z", "state": "complete",
        "summary": "Three priorities selected.",
      ]
      let records: [String: [Row]] = [
        "routines": [row(3, ["name": "Morning priorities"])],
        "routine_versions": mode == "stale"
          ? [version, row(8, ["routine_id": id(3), "version_no": 2, "state": "draft"])] : [version],
        "routine_editions": [row(4, ["payload": payload])],
        "routine_assignments": mode == "missing"
          ? []
          : [
            row(
              6,
              [
                "grantee_id": id(1),
                "container_id": mode == "foreign" ? id(7) : FixtureTower.generalChannel,
              ])
          ],
        "devices": [row(5, ["name": "Sample Mac", "status": "online"])],
        "routine_runs": [row(7, run)],
        "artifact_refs": [
          row(
            0,
            [
              "run_id": id(7), "producer_job_id": id(6), "producer_fence": "1", "state": "stored",
              "kind": "file", "object_id": id(9), "rel_path": "summary.txt", "size_bytes": "6",
              "sha256_hex": AmbulandoCore.SHA256Hex.of("sample"),
            ])
        ],
        "step_results": [
          row(
            8,
            [
              "run_id": id(7), "step_key": "choose", "result": "Review launch tasks first.",
              "state": "succeeded", "job_id": id(6), "fence": "1", "attempt": 1,
              "data_json": "{\"count\":3}",
            ])
        ],
      ]
      return try answer(["rows": mode == "empty" ? [] : records[name] ?? [], "has_more": false])
    }
  }

  extension MacThreadRegression {
    static func routineCheck(_ window: NSWindow, model: AppModel) async throws {
      typealias F = MacRoutineFixture
      guard F.enabled, model.fixture != nil,
        let runtime = model.personalInboxTarget(workspaceId: FixtureTower.studio)?.typed
      else { throw Failure(description: "Isolated typed fixture required") }
      func load(_ scenario: String, approving: RoutineProposal? = nil) async throws
        -> RoutineLibrary
      {
        F.scenario.save(scenario)
        return try await runtime.routineLibrary(approving: approving) {
          try RoutineEditionReview.validate(
            $0, routine: $1, version: $2, channel: $3, agent: $4, digest: $5)
        }
      }
      for mode in ["encrypted", "denied"] {
        do { _ = try await load(mode) } catch { continue }
        throw Failure(description: "Read accepted \(mode)")
      }
      for mode in ["encrypted", "denied"] {
        F.scenario.save(mode)
        do { _ = try await runtime.routineDevices(.list) } catch { continue }
        throw Failure(description: "Device list accepted \(mode)")
      }
      F.scenario.save("ready")
      let enrolled = try await runtime.routineDevices(.enroll(name: "Desk", fingerprint: F.fingerprint)) { nonce in
        try CoreJSON.object(["intent": .object(["name": .string("Desk"), "action": .string("enroll"),
          "nonce": .string(nonce), "public_key": .string(F.key), "device_suite": .string("nostr-v1"),
          "verified_fingerprint": .string(F.fingerprint)]), "proof": .object(["pubkey": .string(F.key)])]).canonicalData()
      }
      try require(enrolled.first?.id == F.id(8), "workspace enrolment readback")
      for add in [true, false] {
        let rows = try await runtime.routineDevices(.membership(device: F.id(8), group: F.id(9), add: add))
        try require(rows.first?.groups.contains(F.id(9)) == add, "device group readback")
      }
      let revoked = try await runtime.routineDevices(.revoke(device: F.id(8)))
      try require(revoked.first?.revoked == true, "device revocation")
      let empty = try await load("empty")
      try require(empty.runs.isEmpty && empty.proposals.isEmpty, "empty library")
      for mode in ["agent", "stale", "foreign", "missing", "tampered"] {
        let item = try await load(mode).proposals[F.id(4)]
        try require(
          item?.canApprove != true && (mode != "tampered" || item == nil), "blocked \(mode)")
      }
      let ready = try await load("ready")
      try require(ready.proposals[F.id(4)]?.canApprove == true, "valid human grant")
      guard let proposal = ready.proposals[F.id(4)] else {
        throw Failure(description: "missing edition")
      }
      for mode in ["stale", "tampered", "missing", "agent"] {
        do { _ = try await load(mode, approving: proposal) } catch { continue }
        throw Failure(description: "accepted changed proposal or grant")
      }
      try require(F.decision.load() == nil, "no stale write")
      _ = try await load("ready", approving: proposal)
      try require(
        F.decision.load()?["payload_sha256"]?.text == proposal.digest, "exact protected decision")
      guard let file = ready.rows["artifact_refs"]?.first else {
        throw Failure(description: "missing reference")
      }
      let bytes = try await runtime.routineFile(file)
      try require(bytes == Data("sample".utf8), "private file read")
      model.sidebarOpen = true
      model.showWorkspaceHome()
      await settle()
      try press(window, "sidebar.loops")
      try await waitFor(window, "routine.item." + F.id(3), "Routines list")
      try require(model.loopsSelected, "original loops route")
      try press(window, "routines.devices")
      try await waitFor(window, "routine.device." + F.id(8), "revoked workspace device")
      try snapshot(window, model: model, name: "devices")
      for tab in ["all", "schedule", "functions", "overview"] {
        try press(window, "routines." + tab)
        await settle()
      }
      try await waitFor(window, "routine.item." + F.id(3), "overview after tab changes")
      try snapshot(window, model: model, name: "routines")
      try press(window, "routine.item." + F.id(3))
      try await waitFor(window, "routine.run." + F.id(7), "individual history")
      try snapshot(window, model: model, name: "review")
      try press(window, "routines.recent")
      await settle()
      try press(window, "routine.run." + F.id(7))
      try await waitFor(window, "routine.result", "step result")
      try snapshot(window, model: model, name: "result")
      guard let connection = model.connection else {
        throw Failure(description: "missing connection")
      }
      let target = ChatTarget(
        connectionId: connection.id, workspaceId: FixtureTower.studio,
        channelId: FixtureTower.generalChannel)
      let draft = MacRegressionMemory<String>()
      let sheet = NSWindow(
        contentViewController: NSHostingController(
          rootView:
            MacRoutines(chat: target) { draft.save($0) }.environment(model).frame(
              width: 720, height: 760)))
      sheet.makeKeyAndOrderFront(nil)
      defer { sheet.orderOut(nil) }
      try await waitFor(sheet, "routine.item." + F.id(3), "chat review")
      try press(sheet, "routine.item." + F.id(3))
      try await waitFor(sheet, "routine.approve." + F.id(4), "chat approval")
      try snapshot(sheet, model: model, name: "chat")
      try press(sheet, "routine.change." + F.id(4))
      await settle()
      try require(draft.load()?.contains(F.id(4)) == true, "exact change request draft")
      print("PASS Routines scoped reads, permission checks, history and results")
    }
  }
#endif
