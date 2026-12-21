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
    static let execution = MacRegressionMemory<String>()
    static func execute(_ source: String, inputs: Data, post: Bool) async throws {
      guard enabled, !post, execution.load() == nil, try CoreJSON.parse(inputs) == .object([:])
      else { throw FreshCoreError("routine_ledger_unavailable", status: 404) }
      try await Task.sleep(for: .milliseconds(300))
      execution.save(source)
    }
    static let scenario = MacRegressionMemory<String>()
    /// Builder saves (atomic batch) and the workspace pause switch, as Tower would store them.
    static let savedBatch = MacRegressionMemory<CoreJSON>()
    static let routineState = MacRegressionMemory<String>()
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
        "routines", "routine_versions", "routine_steps", "routine_triggers", "routine_editions",
        "routine_assignments", "routine_decisions", "routine_runs", "step_results", "artifact_refs", "devices",
      ]
      if path.hasSuffix("/execution/admission") {
        print("Fixture history", mode ?? "", execution.load() != nil)
        if mode == "offlineHistory" { throw URLError(.notConnectedToInternet) }
        if mode == "active" {
          let admission: Row = ["workspace_id": workspace, "channel_id": FixtureTower.generalChannel,
            "app_npub": FixtureTower.appNpub, "subject_id": id(3), "version_id": id(4),
            "decision_id": id(6), "occurrence_id": id(8), "source_id": id(1), "kind": "manual",
            "recorded_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-45))]
          return try answer(["items": [["admission": admission, "claim_id": id(9)]]])
        }
        guard let source = execution.load() else { return try answer(["items": []]) }
        let admission: Row = ["workspace_id": workspace, "channel_id": FixtureTower.generalChannel,
          "app_npub": FixtureTower.appNpub, "subject_id": id(3), "version_id": id(4),
          "decision_id": id(6), "occurrence_id": id(8), "source_id": source, "kind": "manual"]
        let result: Row = ["state": mode == "lateFailure" ? "failed" : "succeeded", "output_step_id": "choose", "steps": ["choose": ["inputs": ["a": "fixture"],
          "started_at": "2026-12-01T08:00:00Z", "finished_at": "2026-12-01T08:00:01Z", "result": "Fixture output",
          "data_omitted": true,
          "step_data": [
            "revision": 2,
            "attempt_id": id(7),
            "attempt_no": 2,
            "data_sha256": String(repeating: "a", count: 64),
            "size_bytes": 73728,
            "stored_in_nstack": true
          ] as Row]]]
        var intent = admission
        intent["action"] = "complete"
        intent["result_sha256"] = try AmbulandoCore.SHA256Hex.of(CoreJSON.parse(JSONSerialization.data(withJSONObject: result)).canonicalData())
        return try answer(["items": [["admission": admission, "intent": intent, "result": result, "completion": id(9)]]])
      }
      if path.hasSuffix("/execution/step-data") {
        guard mode != "denied", request.httpMethod == "POST", let bytes = request.httpBody,
          let body = try? CoreJSON.parse(bytes)
        else { return try answer([:], 403) }
        let stepRecord: Row = [
          "step_key": body["step_key"]?.text ?? "choose",
          "attempt_id": id(7),
          "attempt_no": 2,
          "revision": 2,
          "size_bytes": 73728,
          "data": [
            "ideas": ["Last Train", "Night Bakers"],
            "recommendation": "Last Train",
            "confidence": 85,
            "episode_count": 2,
          ] as Row,
        ]
        if body["action"]?.text == "list" {
          return try answer(["steps": [stepRecord]])
        }
        return try answer(["step_data": stepRecord, "history": [stepRecord]])
      }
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
      if path.hasSuffix("/batch"), request.httpMethod == "POST", let body = request.httpBody {
        let batch = try CoreJSON.parse(body)
        if let ops = batch["ops"]?.values, ops.count == 1, let op = ops.first,
          op["table"]?.text == "routines", op["key"]?.text == id(3), op["kind"]?.text == "update",
          op["data"] == .object(["state": .string("archived")]) {
          guard mode != "denied" else { return try answer(["code": "denied"], 403) }
          guard op["expected_row_version"]?.text == (routineState.load() == nil ? "1" : "2")
          else { return try answer(["code": "conflict"], 409) }
          routineState.save("archived")
          return try answer(["status": "committed"])
        }
        guard let ops = batch["ops"]?.values, !ops.isEmpty,
          ops.allSatisfy({ $0["kind"]?.text == "insert" && $0["container_id"]?.text == FixtureTower.generalChannel
            && $0["expected_row_version"]?.text == "0" && names.contains($0["table"]?.text ?? "") })
        else { return try answer(["code": "invalid_batch"], 422) }
        savedBatch.save(batch)
        let results: [Row] = try ops.map { op in
          var fields = try JSONSerialization.jsonObject(with: op["data"]!.canonicalData()) as? Row ?? [:]
          fields["id"] = op["key"]?.text
          fields["workspace_id"] = workspace
          fields["container_id"] = FixtureTower.generalChannel
          fields["row_version"] = "1"
          fields["created_by_actor_id"] = id(1)
          fields["deleted_at"] = NSNull()
          return ["row": fields]
        }
        return try answer(["status": "committed", "results": results])
      }
      if path.hasSuffix("/tables/routines/rows/" + id(3)) {
        func current() -> Row {
          ["id": id(3), "workspace_id": workspace, "container_id": FixtureTower.generalChannel,
           "name": "Morning priorities", "state": routineState.load() ?? "active",
           "row_version": routineState.load() == nil ? "1" : "2", "created_by_actor_id": id(2), "deleted_at": NSNull()]
        }
        if request.httpMethod == "PATCH", let body = request.httpBody {
          let op = try CoreJSON.parse(body)
          guard let state = op["data"]?["state"]?.text, ["active", "paused"].contains(state),
            op["data"]?.fields?.count == 1, op["expected_row_version"]?.text == current()["row_version"] as? String
          else { return try answer(["code": "conflict"], 409) }
          routineState.save(state)
          return try answer(["row": current()])
        }
        return try answer(["row": current()])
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
        "inputs_json": mode == "namedInputs" ? #"["project_name","review_notes"]"# : "[]", "outputs_json": "{\"summary\":\"choose.result\"}",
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
        "routines": [row(3, ["name": "Morning priorities", "state": routineState.load() ?? "active",
          "row_version": routineState.load() == nil ? "1" : "2"])],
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
      for code in ["other_mac", "local_key_missing", "assignment_cancelled"] {
        try require(MacRoutineExecution.preflightCode(FreshCoreError(code)) == code, "preflight history " + code)
      }
      for status in [404, 409] {
        let error = FreshCoreError("routine_ledger_unavailable", status: status)
        try require(MacRoutineExecution.message(error).contains("HTTP " + String(status)), "assignment HTTP status")
      }
      let failed = try JSONDecoder().decode(RoutineAttempt.self, from: Data(
        #"{"source":"source","occurrenceID":"occurrence","startedAt":0,"updatedAt":1,"state":"failed","error":"Claim denied"}"#.utf8))
      let other = CoreJSON.object(["admission": .object(["source_id": .string("source"), "occurrence_id": .string("id")])])
      try require(!MacRunHistory.matches(other, attempt: failed), "source never overrides another occurrence")
      var provisional = failed
      provisional.occurrenceID = nil
      try require(MacRunHistory.matches(other, attempt: provisional), "provisional source resolves on admission")
      for admission: CoreJSON in [.object(["source_id": .string("source"), "occurrence_id": .string("occurrence")]),
                                  .object(["occurrence_id": .string("occurrence")])] {
        let pending = CoreJSON.object(["admission": admission, "claim_id": .string("start")])
        let reopened = MacRunHistory.parse(pending, attempts: [failed], order: [])
        try require(reopened?.displayState == "Failed" && reopened?.error == "Claim denied", "claim denial survives reopen")
        let completed = CoreJSON.object(["admission": admission, "completion": .string("done"),
                                         "result": .object(["state": .string("succeeded")])])
        try require(MacRunHistory.parse(completed, attempts: [failed], order: [])?.displayState == "Completed",
          "verified completion wins over local failure")
      }
      guard F.enabled, model.fixture != nil,
        let runtime = model.personalInboxTarget(workspaceId: FixtureTower.studio)?.typed
      else { throw Failure(description: "Isolated typed fixture required") }
      func load(_ scenario: String) async throws
        -> RoutineLibrary
      {
        F.scenario.save(scenario)
        return try await runtime.routineLibrary {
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
      for mode in ["agent", "missing", "foreign", "ready", "stale", "tampered"] {
        let item = try await load(mode).proposals[F.id(4)]
        try require((item?.isCurrent == true) == !["stale", "tampered"].contains(mode), "edition eligibility \(mode)")
      }
      let ready = try await load("ready")
      try require(F.decision.load() == nil, "no decision written")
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
      try await waitFor(window, "routine.delete." + F.id(3), "list deletion control")
      try require(model.loopsSelected, "original loops route")
      model.showWorkspaceHome()
      await settle()
      F.scenario.save("slow")
      let opened = ContinuousClock.now
      try press(window, "sidebar.loops")
      try await waitFor(window, "routine.cached." + F.id(3), "cached Routines before fresh access")
      print("Cached routine visible after \(opened.duration(to: .now))")
      try require(find(window, "routine.testRun." + F.id(4)) == nil, "cache grants no launch authority")
      try await waitFor(window, "routine.item." + F.id(3), "Routines background refresh")
      F.scenario.save("ready")
      try press(window, "routines.devices")
      try await waitFor(window, "routine.device." + F.id(8), "revoked workspace device")
      try snapshot(window, model: model, name: "devices")
      for tab in ["all", "schedule", "functions", "overview"] {
        try press(window, "routines." + tab)
        await settle()
      }
      try await waitFor(window, "routine.item." + F.id(3), "overview after tab changes")
      try snapshot(window, model: model, name: "routines")
      F.scenario.save("active")
      try press(window, "routine.item." + F.id(3))
      try await waitFor(window, "routine.runs", "Runs navigation")
      try press(window, "routine.runs")
      try await waitFor(window, "routine.ledger." + F.id(8), "claimed history")
      try require(containsText(window, "Outcome unconfirmed"), "claim alone proves no prompt delivery")
      try require(find(window, "routine.select." + F.id(8)) == nil, "cannot hide uncertain work")
      F.scenario.save("ready")
      try await waitFor(window, "routine.run." + F.id(7), "individual history")
      try press(window, "routine.overview")
      try await waitFor(window, "routine.testRun." + F.id(4), "test launch")
      await settle()
      try require(containsText(window, "No inputs required"), "zero input test requires no JSON")
      try snapshot(window, model: model, name: "review")
      try press(window, "routine.testRun." + F.id(4))
      try await waitFor(window, "routine.confirmRun", "explicit test confirmation")
      try snapshot(window, model: model, name: "confirmation")
      try press(window, "routine.confirmRun")
      try await waitFor(window, "routine.test.status", "visible launch status")
      try press(window, "routine.runs")
      try await waitFor(window, "routine.ledger." + F.id(8), "completed test history")
      try press(window, "routine.ledger." + F.id(8))
      try await waitFor(window, "routine.step.choose", "step detail")
      try await waitFor(window, "routine.step.savedData.choose", "durable saved data section")
      try require(containsText(window, "Fixture output") && containsText(window, "Started ") &&
        containsText(window, "a · fixture"), "inputs, timing and output")
      try require(containsText(window, "Saved data") && containsText(window, "Last Train"), "durable step data loaded from NStack")
      let firstSource = F.execution.load()
      try press(window, "routine.overview")
      F.scenario.save("rejected")
      try press(window, "routine.testRun." + F.id(4))
      try await waitFor(window, "routine.confirmRun", "second confirmation")
      try press(window, "routine.confirmRun")
      await settle()
      try require(containsText(window, "HTTP 404") && F.execution.load() == firstSource,
        "rejected attempt keeps actionable error and does not replace successful history")
      try snapshot(window, model: model, name: "run-failure")
      F.scenario.save("ready")
      try press(window, "routines.recent")
      await settle()
      try await waitFor(window, "routine.ledger." + F.id(8), "reopened execution history")
      try press(window, "routine.ledger." + F.id(8))
      if find(window, "routine.step.choose") == nil {
        await settle()
        if find(window, "routine.step.choose") == nil { try press(window, "routine.ledger." + F.id(8)) }
      }
      try await waitFor(window, "routine.step.choose", "expanded history")
      await settle()
      try snapshot(window, model: model, name: "run-steps")
      F.scenario.save("offlineHistory")
      try press(window, "routine.refreshStatus")
      try await waitFor(window, "routine.historyError", "offline status")
      try require(find(window, "routine.ledger." + F.id(8)) != nil, "offline refresh preserves loaded history")
      F.scenario.save("ready")
      for id in [7, 8] { try press(window, "routine.select." + F.id(id)); await settle() }
      try press(window, "routine.dismiss")
      try await waitFor(window, "routine.undo", "bulk dismissal")
      await settle()
      try require(find(window, "routine.ledger." + F.id(8)) == nil &&
        find(window, "routine.run." + F.id(7)) == nil, "both dismissed rows hidden")
      F.scenario.save("lateFailure")
      try press(window, "routine.refreshStatus")
      try await waitFor(window, "routine.ledger." + F.id(8), "changed outcome resurfaces")
      try require(find(window, "routine.run." + F.id(7)) == nil, "unrelated dismissal preserved")
      F.scenario.save("ready")
      try press(window, "routine.undo")
      try press(window, "routine.refreshStatus")
      await settle()
      try await waitFor(window, "routine.select." + F.id(8), "restored batch")
      try press(window, "routine.select." + F.id(8))
      await settle()
      try press(window, "routine.dismiss")
      await settle()
      try press(window, "routine.showDismissed")
      try await waitFor(window, "routine.restore." + F.id(8), "show dismissed")
      try press(window, "routine.restore." + F.id(8))
      await settle()
      try press(window, "routine.showDismissed")
      try await waitFor(window, "routine.ledger." + F.id(8), "restored occurrence")
      try press(window, "routine.run." + F.id(7))
      try await waitFor(window, "routine.result", "step result")
      await settle()
      try snapshot(window, model: model, name: "result")
      // Native visual builder: opens from New Routine, Add step offers Agent and a disabled Function.
      try press(window, "routines.overview")
      await settle()
      try press(window, "routines.new")
      try await waitFor(window, "routine.builder", "visual builder")
      try await waitFor(window, "routine.builder.preview", "live flow preview")
      try press(window, "routine.builder.addAgent")
      await settle()
      try await waitFor(window, "routine.builder.step.step_2", "added agent step")
      func ids(_ object: Any, depth: Int = 0, into out: inout [String]) {
        guard depth < 60 else { return }
        if let id = value(object, "AXIdentifier") as? String, id.hasPrefix("routine.builder") { out.append(id) }
        for child in children(object) { ids(child, depth: depth + 1, into: &out) }
      }
      var seen = [String]()
      ids(window, into: &seen)
      print("BUILDER_AX " + seen.joined(separator: " "))
      let builderWindow = window.attachedSheet ?? window
      try snapshot(builderWindow, model: model, name: "builder")
      try require(seen.contains("routine.builder.addFunction"), "disabled Function choice shown")
      try require(seen.contains("routine.builder.step.prompt.step_1") && seen.contains("routine.builder.step.prompt.step_2"),
        "opening prompt and follow-up instructions")
      try require(seen.contains("routine.builder.step.expectedToggle.step_1"), "expected data toggle exposed")
      try require(seen.contains("routine.builder.step.input.step_2.step_1"), "Final reply picker")
      try require(seen.contains("routine.builder.savePropose") && seen.contains("routine.builder.saveDraft"),
        "save actions exposed")
      try press(window, "routine.builder.cancel")
      await settle()

      // Save a fan-out + join edition through the same canonical writer the builder uses.
      var definition = RoutineDefinition.defaultNew(
        channelId: FixtureTower.generalChannel, deviceId: F.id(5), agentNpub: FixtureTower.rick,
        timezone: "Australia/Perth")
      definition.name = "Repo review"
      definition.steps[0].stepKey = "review"
      definition.steps[0].prompt = "Review repositories changed since yesterday."
      let left = definition.addAgentStep(agentNpub: FixtureTower.rick, after: ["review"])
      let right = definition.addAgentStep(agentNpub: FixtureTower.rick, after: ["review"])
      let join = definition.addAgentStep(agentNpub: FixtureTower.rick, after: [left.stepKey, right.stepKey])
      for i in definition.steps.indices where definition.steps[i].prompt.isEmpty { definition.steps[i].prompt = "Continue." }
      try require(definition.topologicalWaves().waves.map(\.steps.count) == [1, 2, 1], "fan-out and join waves")
      F.scenario.save("ready")
      let receipt = try await runtime.saveRoutine(definition, propose: true) {
        try RoutineEditionReview.validate($0, routine: $1, version: $2, channel: $3, agent: $4, digest: $5)
      }
      let ops = F.savedBatch.load()?["ops"]?.values ?? []
      try require(ops.compactMap { $0["table"]?.text } == [
        "routines", "routine_versions", "routine_steps", "routine_steps", "routine_steps", "routine_steps",
        "routine_triggers", "routine_triggers", "routine_editions",
      ], "atomic canonical save")
      let edition = ops.last?["data"]?["payload"]
      try require(edition?["steps"]?.values?.last?["depends_on"]?.values?.compactMap(\.text)
        == [left.stepKey, right.stepKey], "join depends on both upstreams")
      try require(receipt.state == "proposed" && receipt.reference == "@[Repo review](mention:routine:\(receipt.routineId))",
        "native routine reference")
      try require(ops.first(where: { $0["table"]?.text == "routine_versions" })?["data"]?["created_by_actor_id"] == nil,
        "no client-side approval or creator spoofing")
      _ = join

      // Disable / enable flips only the workspace pause switch (Agent Host schedules honour it).
      try press(window, "routine.item." + F.id(3))
      try await waitFor(window, "routine.toggleState." + F.id(3), "pause control")
      try press(window, "routine.toggleState." + F.id(3))
      for _ in 0..<50 where F.routineState.load() != "paused" { try await Task.sleep(for: .milliseconds(100)) }
      try require(F.routineState.load() == "paused", "routine paused")
      await settle()
      try await waitFor(window, "routine.toggleState." + F.id(3), "resume control")
      try snapshot(window, model: model, name: "paused")
      try press(window, "routine.toggleState." + F.id(3))
      for _ in 0..<50 where F.routineState.load() != "active" { try await Task.sleep(for: .milliseconds(100)) }
      try require(F.routineState.load() == "active", "routine resumed")

      guard let connection = model.connection else {
        throw Failure(description: "missing connection")
      }
      let target = ChatTarget(
        connectionId: connection.id, workspaceId: FixtureTower.studio,
        channelId: FixtureTower.generalChannel)
      let draft = MacRegressionMemory<String>()
      F.scenario.save("namedInputs")
      defer { F.scenario.save("ready") }
      let sheet = NSWindow(
        contentViewController: NSHostingController(
          rootView:
            MacRoutines(chat: target) { draft.save($0) }.environment(model).frame(
              width: 720, height: 760)))
      sheet.makeKeyAndOrderFront(nil)
      defer { sheet.orderOut(nil) }
      try await waitFor(sheet, "routine.item." + F.id(3), "chat review")
      try press(sheet, "routine.item." + F.id(3))
      try await waitFor(sheet, "routine.assign." + F.id(4), "chat assignment")
      try await waitFor(sheet, "routine.testRun." + F.id(4), "named input test")
      try require(containsText(sheet, "Project Name") && containsText(sheet, "Review Notes"), "named input controls")
      try press(sheet, "routine.testRun." + F.id(4))
      await settle()
      try require(containsText(sheet, "Enter a value for project_name"), "empty input blocked")
      try snapshot(sheet, model: model, name: "chat")
      F.scenario.save("ready")
      try press(sheet, "routine.change." + F.id(4))
      await settle()
      try require(draft.load()?.contains(F.id(4)) == true, "exact change request draft")
      F.scenario.save("otherMac")
      try press(sheet, "routines.overview")
      try await waitFor(sheet, "routine.item." + F.id(3), "different device overview")
      try press(sheet, "routine.item." + F.id(3))
      try await waitFor(sheet, "routine.createHere", "different device action")
      try require(find(sheet, "routine.testRun." + F.id(4)) == nil, "another device cannot launch here")
      try snapshot(sheet, model: model, name: "other-mac")
      F.scenario.save("ready")
      sheet.orderOut(nil)
      sheet.contentViewController = nil
      try await checkRunMessage(window, model: model)
      try await waitFor(window, "routine.delete." + F.id(3), "detail deletion control")
      let before = try await load("ready")
      guard let displayed = before.rows["routines"]?.first else { throw Failure(description: "Missing Routine") }
      try await runtime.deleteRoutine(displayed)
      let after = try await load("ready")
      try require(after.proposals[F.id(4)]?.isCurrent == false && after.runs == before.runs,
        "archived edition cannot launch and history survives")
      print("PASS Routines scoped reads, permission checks, history, results, visual builder, canonical save and pause/resume")
    }

    static func checkRunMessage(_ window: NSWindow, model: AppModel) async throws {
      typealias F = MacRoutineFixture
      guard let workspace = model.selectedWorkspace else { throw Failure(description: "No fixture workspace") }
      let reference = ["workspace_id": workspace.id, "channel_id": FixtureTower.generalChannel,
        "scope_id": FixtureTower.scopeAmbulando, "routine_id": F.id(3), "version_id": F.id(4), "run_id": F.id(8)]
      let message = try MessageRecord(raw: JSONSerialization.data(withJSONObject: [
        "id": F.id(9), "workspace_id": workspace.id, "channel_id": FixtureTower.generalChannel,
        "metadata": ["routine_run": reference], "body": "Fixture output", "sender_npub": FixtureTower.rick,
        "created_at": "2026-12-01T08:00:00Z", "row_version": 1
      ]))
      let chat = NSWindow(contentViewController: NSHostingController(rootView:
        MessageCell(message: message, people: PeopleDirectory(), workspace: workspace, extras: MessageExtras())
          .environment(model).frame(width: 720, height: 420)))
      chat.makeKeyAndOrderFront(nil)
      defer { chat.orderOut(nil) }
      try await waitFor(chat, "routine.pill", "Routine pill")
      try press(chat, "routine.runPill")
      try await waitFor(chat, "routine.exact." + F.id(8), "Run pill exact execution")
      try press(chat, "routine.closeRun")
      await settle()
      try await menuAction(chat, title: "See Run")
      try await waitFor(chat, "routine.exact." + F.id(8), "menu exact execution")
      try press(chat, "routine.closeRun")
      await settle()
      try press(chat, "routine.pill")
      try await waitFor(window, "routine.assign." + F.id(4), "linked Routine")
      await settle()
      try await menuAction(chat, title: "Edit Routine")
      try await waitFor(window, "routine.builder.scope", "linked editor scope")
      try await waitFor(window, "routine.builder.channel", "linked editor channel")
      try press(window, "routine.builder.cancel")
      print("PASS Test Run confirmation, step detail, reopened history, both pills and both native menu actions")
    }
  }
#endif
