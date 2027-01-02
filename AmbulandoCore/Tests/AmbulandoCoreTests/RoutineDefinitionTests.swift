import Foundation
import XCTest

@testable import AmbulandoCore

#if os(macOS)
/// The Mac visual builder must write the same canonical v6 editions as the agent CLI and the
/// Android client (shared synthetic fixture from ambulando-skills), preserving unknown config keys.
final class RoutineDefinitionTests: XCTestCase {
  private func fixture() throws -> CoreJSON {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Fixtures/routine-v6-canonical.json")
    return try CoreJSON.parse(Data(contentsOf: url))
  }

  private func replacing(_ json: CoreJSON, _ values: [String: CoreJSON]) -> CoreJSON {
    guard case .object(var fields) = json else { return json }
    for (key, value) in values { fields[key] = value }
    return .object(fields)
  }

  func testPendingEditionsWithoutReviewAndDirectPins() throws {
    let all = try fixture()
    let channel = try XCTUnwrap(all["channel_id"]?.text)
    let workspace = UUID().uuidString.lowercased()
    for name in ["simple_daily_v1", "branch_join_edited_v2"] {
      let sample = try XCTUnwrap(all[name])
      let payload = try XCTUnwrap(sample["payload"])
      let version = try XCTUnwrap(payload["version_id"]?.text)
      let routine = try XCTUnwrap(payload["routine_id"]?.text)
      let metadata: [String: CoreJSON] = [
        "workspace_id": .string(workspace), "container_id": .string(channel), "deleted_at": .null,
        "created_by_actor_id": .string(UUID().uuidString.lowercased()), "id": .string(version)
      ]
      let header = replacing(replacing(payload, metadata), [
        "state": .string("proposed"), "definition_sha256": try XCTUnwrap(sample["definition_sha256"])
      ])
      let edition = replacing(.object(metadata), ["payload": payload])
      let parent = replacing(.object(metadata), ["id": .string(routine), "state": .string("active")])
      func load(_ row: CoreJSON) throws -> RoutineLibrary {
        try RoutineLibrary(scope: workspace, workspace: workspace, tables: [
          "routines": [parent], "routine_versions": [header], "routine_editions": [row]
        ]) { _, _, _, _, _, _ in }
      }
      XCTAssertEqual(try load(edition).proposals[version]?.isCurrent, true)
      XCTAssertNil(try load(replacing(edition, ["payload": replacing(payload, ["name": .string("changed")])])).proposals[version])
      XCTAssertThrowsError(try load(replacing(edition, ["workspace_id": .string(channel)])))
      let first = try RoutineAssignment.identity(assigning: true, head: .null, version: version)
      XCTAssertEqual(first.grant, version)
      let id = UUID().uuidString.lowercased()
      func head(_ action: String) -> CoreJSON {
        .object(["id": .string(id), "intent": .object(["action": .string(action), "version_id": .string(version),
          "decision_id": .string(first.decision), "grant_id": .string(version)])])
      }
      XCTAssertEqual(try RoutineAssignment.identity(assigning: false, head: head("complete"), version: version).decision, first.decision)
      XCTAssertThrowsError(try RoutineAssignment.identity(assigning: false, head: head("cancel"), version: version))
      XCTAssertThrowsError(try RoutineAssignment.identity(assigning: false, head: .null, version: version))
      XCTAssertNotEqual(try RoutineAssignment.identity(assigning: true, head: head("cancel"), version: version).decision, first.decision)
      XCTAssertNil(try RoutineAssignment.cancellation(head("cancel"), channel: channel, routine: routine))
      XCTAssertEqual(try RoutineAssignment.cancellation(head("claim"), channel: channel, routine: routine),
        .object(["intent": .object(["action": .string("cancel"), "previous_id": .string(id),
          "channel_id": .string(channel), "subject_id": .string(routine)])]))
    }
  }

  func testBuilderReproducesSharedFixtureBytesAndPreservesUnknownKeys() throws {
    let all = try fixture()
    let channel = try XCTUnwrap(all["channel_id"]?.text)
    for name in ["simple_daily_v1", "branch_join_v1"] {
      let sample = try XCTUnwrap(all[name])
      let payload = try XCTUnwrap(sample["payload"])
      let definition = try RoutineDefinition.fromEditionPayload(payload, channelId: channel)
      XCTAssertTrue(definition.validate().filter { $0.severity == .error }.isEmpty, name)
      // Re-saving yields the next version; with identity fields pinned back, bytes are identical.
      let compiled = try definition.compile(propose: true)
      XCTAssertEqual(compiled.versionNo, Int(payload["version_no"]?.number ?? 0) + 1)
      let pinned = replacing(compiled.payload, [
        "version_id": payload["version_id"]!, "version_no": payload["version_no"]!,
      ])
      XCTAssertEqual(
        String(decoding: try pinned.canonicalData(), as: UTF8.self),
        String(decoding: try payload.canonicalData(), as: UTF8.self), name)
      XCTAssertEqual(SHA256Hex.of(try pinned.canonicalData()), sample["definition_sha256"]?.text, name)
      XCTAssertEqual(compiled.permissionsSHA256, sample["permissions_sha256"]?.text, name)
    }
  }

  func testEditRoundTripMatchesSharedEditedFixture() throws {
    let all = try fixture()
    let channel = try XCTUnwrap(all["channel_id"]?.text)
    let v1 = try XCTUnwrap(all["branch_join_v1"]?["payload"])
    let v2 = try XCTUnwrap(all["branch_join_edited_v2"])
    let v2Payload = try XCTUnwrap(v2["payload"])
    var definition = try RoutineDefinition.fromEditionPayload(v1, channelId: channel)
    let editedPrompt = try XCTUnwrap(
      CoreJSON.parse(Data(try XCTUnwrap(v2Payload["steps"]?.values?.first?["config_json"]?.text).utf8))["prompt"]?.text)
    let index = try XCTUnwrap(definition.steps.firstIndex { $0.stepKey == "socrates" })
    definition.steps[index].prompt = editedPrompt
    definition.summary = try XCTUnwrap(v2Payload["summary"]?.text)
    let compiled = try definition.compile(propose: true)
    XCTAssertEqual(compiled.versionNo, 2)
    XCTAssertEqual(compiled.routineId, v1["routine_id"]?.text)
    let pinned = replacing(compiled.payload, ["version_id": v2Payload["version_id"]!])
    XCTAssertEqual(String(decoding: try pinned.canonicalData(), as: UTF8.self),
                   String(decoding: try v2Payload.canonicalData(), as: UTF8.self))
    XCTAssertEqual(SHA256Hex.of(try pinned.canonicalData()), v2["definition_sha256"]?.text)
    let versionOp = try XCTUnwrap(compiled.ops.first { $0.table == "routine_versions" })
    XCTAssertEqual(versionOp.data["supersedes_version_id"]?.text, v1["version_id"]?.text)
    XCTAssertTrue(String(decoding: try pinned.canonicalData(), as: UTF8.self).contains("x_preserved_hint"))
    XCTAssertTrue(String(decoding: try pinned.canonicalData(), as: UTF8.self).contains("x_preserved_schedule_tag"))
  }

  func testWavesFinalReplyBindingsAndValidation() throws {
    let all = try fixture()
    let definition = try RoutineDefinition.fromEditionPayload(
      try XCTUnwrap(all["branch_join_v1"]?["payload"]), channelId: try XCTUnwrap(all["channel_id"]?.text))
    let (waves, cyclic) = definition.topologicalWaves()
    XCTAssertTrue(cyclic.isEmpty)
    XCTAssertEqual(waves.map { $0.steps.map(\.stepKey).sorted() }, [["socrates"], ["brick", "rick"], ["ada"]])
    let ada = try XCTUnwrap(definition.steps.first { $0.stepKey == "ada" })
    XCTAssertEqual(Set(ada.finalReplySources), ["rick", "brick"])

    // Adding a step after two upstreams creates a join with Final reply bindings.
    var joined = definition
    let added = joined.addAgentStep(agentNpub: try XCTUnwrap(all["agents"]?["ada"]?.text), after: ["rick", "brick"])
    XCTAssertEqual(Set(added.dependsOn), ["rick", "brick"])
    XCTAssertEqual(Set(added.inputs.values), ["rick.result", "brick.result"])

    // A cycle, a broken reference and an unsupported kind are rejected before save.
    var cycle = definition
    let socrates = try XCTUnwrap(cycle.steps.firstIndex { $0.stepKey == "socrates" })
    cycle.steps[socrates].setFinalReply(from: "ada", enabled: true)
    XCTAssertFalse(cycle.topologicalWaves().cyclicKeys.isEmpty)
    XCTAssertFalse(cycle.validate().filter { $0.severity == .error }.isEmpty)
    XCTAssertThrowsError(try cycle.compile(propose: true))

    var broken = definition
    let rick = try XCTUnwrap(broken.steps.firstIndex { $0.stepKey == "rick" })
    broken.steps[rick].inputs["ghost"] = "missing.result"
    XCTAssertFalse(broken.validate().filter { $0.severity == .error }.isEmpty)
    broken.cleanBrokenReferences()
    XCTAssertNil(broken.steps[rick].inputs["ghost"])

    var unsupported = definition
    unsupported.steps[0].kind = "webhook_magic"
    XCTAssertFalse(unsupported.validate().filter { $0.severity == .error }.isEmpty)

    // A device switch must invalidate every unavailable agent, including optional references.
    let local = Set(definition.steps.map(\.agentNpub))
    XCTAssertFalse(definition.validate(allowedAgents: local).contains { $0.id.hasPrefix("step.agent.unknown.") })
    let remote = local.subtracting([ada.agentNpub])
    XCTAssertTrue(definition.validate(allowedAgents: remote).contains { $0.id == "step.agent.unknown.ada" })
    var optional = definition
    optional.steps[0].kind = "function"
    XCTAssertTrue(optional.validate(allowedAgents: []).contains { $0.id == "step.agent.unknown.socrates" })
    XCTAssertFalse(definition.validate(allowedAgents: []).filter { $0.severity == .error }.isEmpty)
  }

  func testDefaultNewRoutineIsDailySixAmInDeviceTimezone() {
    let definition = RoutineDefinition.defaultNew(channelId: "c", deviceId: "d", agentNpub: "", timezone: "Australia/Perth")
    XCTAssertTrue(definition.scheduleEnabled)
    XCTAssertEqual(definition.schedule.hour, 6)
    XCTAssertEqual(definition.schedule.minute, 0)
    XCTAssertEqual(definition.schedule.timezone, "Australia/Perth")
    XCTAssertEqual(Set(definition.schedule.weekdays), [1, 2, 3, 4, 5, 6, 7])
    XCTAssertEqual(definition.steps.map(\.kind), ["agent"])
  }

  func testLedgerRunHistoryShowsPerStepResultsAndErrors() throws {
    let item = try CoreJSON.parse(Data(#"""
      {"admission":{"occurrence_id":"o1","subject_id":"r1","version_id":"v1","kind":"schedule","recorded_at":"2026-12-16T06:00:00Z"},
       "completion":"e1",
       "result":{"state":"failed","error":"Repository unreadable","error_code":"cli_exit_2","failed_step":"brick","outputs":{},
         "steps":{"socrates":{"state":"succeeded","result":"Reviewed","inputs":{"repo":"one"},"started_at":"start","finished_at":"finish","data":null},
                  "brick":{"state":"failed","error":"Repository unreadable","error_code":"cli_exit_2"}}}}
      """#.utf8))
    let run = try XCTUnwrap(RoutineLedgerRun.parse(item, stepOrder: ["socrates", "rick", "brick", "ada"]))
    XCTAssertTrue(run.isFailed)
    XCTAssertEqual(run.displayState, "Failed")
    XCTAssertEqual(run.steps[0].inputsJSON, #"{"repo":"one"}"#)
    XCTAssertEqual(run.steps[0].startedAt, "start")
    XCTAssertEqual(run.steps[0].finishedAt, "finish")
    XCTAssertEqual(run.failedStep, "brick")
    XCTAssertEqual(run.steps.map(\.stepKey), ["socrates", "brick"])
    XCTAssertEqual(run.steps[0].result, "Reviewed")
    XCTAssertEqual(run.steps[1].error, "Repository unreadable")
    XCTAssertEqual(run.steps[1].errorCode, "cli_exit_2")
  }

  func testFinalAnswerFollowsTerminalStepUnlessLegacyMappingsAreExplicit() {
    var draft = RoutineDefinition.defaultNew()
    draft.steps[0].stepKey = "result"
    XCTAssertEqual(draft.effectiveOutputs(), ["result": "result.result"])
    let other = draft.addAgentStep(agentNpub: "", after: [])
    draft.outputStepID = other.stepKey
    XCTAssertEqual(draft.effectiveOutputs(), ["result": other.stepKey + ".result"])
    draft.hasExplicitOutputs = true
    draft.outputs = ["brief": "result.result", "details": other.stepKey + ".data"]
    XCTAssertEqual(draft.effectiveOutputs(), draft.outputs)
    draft.outputs = [:]
    XCTAssertTrue(draft.effectiveOutputs().isEmpty)
  }

  func testMoveRequiresPinnedDestinationAndPausesSameRoutine() throws {
    let all = try fixture()
    let channel = try XCTUnwrap(all["channel_id"]?.text)
    var draft = try RoutineDefinition.fromEditionPayload(
      XCTUnwrap(all["simple_daily_v1"]?["payload"]), channelId: channel)
    XCTAssertFalse(draft.postScheduledResults)
    draft.postScheduledResults = true
    draft.channelId = UUID().uuidString.lowercased()
    XCTAssertThrowsError(try draft.compile(propose: true, existingRoutineRowVersion: "5"))
    draft.manualTriggerConfig["scope_id"] = .string(UUID().uuidString.lowercased())
    draft.manualTriggerConfig["channel_id"] = .string(draft.channelId)
    draft.outputStepID = try XCTUnwrap(draft.terminalKeys.first)
    let write = try draft.compile(propose: true, existingRoutineRowVersion: "5")
    XCTAssertEqual(write.routineId, draft.routineId)
    XCTAssertEqual(write.ops.first?.data["state"], .string("paused"))
    XCTAssertEqual(write.ops.first?.expectedRowVersion, "5")
    XCTAssertTrue(write.ops.allSatisfy { $0.container == draft.channelId })
    let next = try RoutineDefinition.fromEditionPayload(write.payload, channelId: draft.channelId)
    XCTAssertTrue(next.postScheduledResults)
    XCTAssertEqual(next.outputStepID, draft.outputStepID)
    XCTAssertEqual(write.payload["steps"], all["simple_daily_v1"]?["payload"]?["steps"])
  }

  func testStructuredLinkRejectsWrongMessageAndWrongExecution() throws {
    let fields = ["workspace_id", "scope_id", "channel_id", "routine_id", "version_id", "run_id"]
    var ids = Dictionary(uniqueKeysWithValues: fields.map { ($0, UUID().uuidString.lowercased()) })
    func message(_ channel: String) throws -> MessageRecord {
      MessageRecord(workspaceId: ids["workspace_id"]!, id: UUID().uuidString, channelId: channel,
        body: "Untrusted text", createdAt: "", raw: try JSONSerialization.data(withJSONObject:
          ["metadata": ["routine_run": ids]]))
    }
    XCTAssertNil(try RoutineRunLink(message(UUID().uuidString)))
    let link = try XCTUnwrap(RoutineRunLink(message(ids["channel_id"]!)))
    ids["subject_id"] = ids["routine_id"]
    ids["occurrence_id"] = ids["run_id"]
    let admission = CoreJSON.object(ids.mapValues(CoreJSON.string))
    XCTAssertTrue(link.matches(.object(["admission": admission])))
    for key in ["workspace_id", "scope_id", "channel_id", "subject_id", "version_id", "occurrence_id"] {
      XCTAssertFalse(link.matches(.object(["admission": replacing(admission, [key: .string("other")])])))
    }
  }

  func testRoutineMentionRoundTrips() throws {
    let all = try fixture()
    let mention = try XCTUnwrap(all["branch_join_v1"]?["mention"]?.text)
    let token = Mention(type: .routine, npub: "33333333-3333-4333-8333-333333333333",
                        label: "Daily repo review and risk briefing").token
    XCTAssertEqual(token, mention)
    XCTAssertEqual(MentionType(rawValue: "routine"), .routine)
  }
}

extension RoutineDefinitionTests {
  func testVisualScheduleRoundTrip() throws {
    var schedule = RoutineScheduleConfig(timezone: "UTC", weekdays: [1], hour: 9)
    let monday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T09:00:00Z"))
    XCTAssertEqual(schedule.upcoming(after: monday).first, monday.addingTimeInterval(604800))
    schedule.intervalMinutes = 45
    schedule.endMinute = 630
    let saved = try RoutineScheduleConfig.parse(configJSON: schedule.canonicalConfigJSON())
    XCTAssertEqual(saved, schedule)
    XCTAssertEqual(saved.upcoming(after: monday), [2700, 5400, 604800].map { monday.addingTimeInterval($0) })
    schedule.endMinute = 540
    XCTAssertNil(schedule.slots)
    schedule.weekdays = []
    XCTAssertTrue(schedule.upcoming(after: monday).isEmpty)
  }

  func testAllowedStartersAndFlatRoutineInputsRoundTrip() throws {
    let all = try fixture()
    let channel = try XCTUnwrap(all["channel_id"]?.text)
    let rick = try XCTUnwrap(all["agents"]?["rick"]?.text)
    let brick = try XCTUnwrap(all["agents"]?["brick"]?.text)
    var draft = try RoutineDefinition.fromEditionPayload(
      XCTUnwrap(all["simple_daily_v1"]?["payload"]), channelId: channel)
    draft.scheduleEnabled = false

    // Empty allowedStarters omits the key cleanly.
    XCTAssertTrue(draft.allowedStarters.isEmpty)
    XCTAssertNil(draft.manualTriggerConfig["allowed_starters"])

    // Adding duplicate / unsorted npubs normalizes to unique sorted array.
    draft.allowedStarters = [rick, brick, rick]
    XCTAssertEqual(draft.allowedStarters, [brick, rick].sorted())
    XCTAssertTrue(draft.validate().filter { $0.severity == .error }.isEmpty)

    // Invalid or > 32 allowed_starters fail validation.
    draft.manualTriggerConfig["allowed_starters"] = .array([.string("not-an-npub")])
    XCTAssertTrue(draft.validate().contains { $0.id == "starters.invalid" })
    draft.manualTriggerConfig["allowed_starters"] = .array(Array(repeating: .string(rick), count: 33))
    XCTAssertTrue(draft.validate().contains { $0.id == "starters.limit" })

    // Restore valid starters and add flat Routine inputs.
    draft.allowedStarters = [rick]
    XCTAssertNil(draft.addRoutineInput("Invalid Key"))
    XCTAssertEqual(draft.addRoutineInput("brief"), "brief")
    XCTAssertNil(draft.addRoutineInput("brief"))
    XCTAssertEqual(draft.addRoutineInput("branch"), "branch")
    XCTAssertEqual(draft.inputs, ["brief", "branch"])
    // Entry step automatically receives new Routine inputs.
    XCTAssertTrue(draft.steps[0].isReceivingRoutineInput("brief"))
    XCTAssertTrue(draft.steps[0].isReceivingRoutineInput("branch"))

    // Follow-up step can toggle a Routine input independently.
    draft.addAgentStep(agentNpub: brick, after: [draft.steps[0].stepKey])
    draft.steps[1].prompt = "Review the branch."
    XCTAssertFalse(draft.steps[1].isReceivingRoutineInput("branch"))
    draft.steps[1].setRoutineInput("branch", enabled: true)
    XCTAssertTrue(draft.steps[1].isReceivingRoutineInput("branch"))

    let compiled = try draft.compile(propose: true)
    let reloaded = try RoutineDefinition.fromEditionPayload(compiled.payload, channelId: channel)
    XCTAssertEqual(reloaded.allowedStarters, [rick])
    XCTAssertEqual(reloaded.inputs, ["brief", "branch"])
    XCTAssertTrue(reloaded.steps[0].isReceivingRoutineInput("brief"))
    XCTAssertTrue(reloaded.steps[1].isReceivingRoutineInput("branch"))

    // Removing a Routine input cleans step references cleanly without leaving errors.
    var edited = reloaded
    edited.removeRoutineInput("branch")
    XCTAssertEqual(edited.inputs, ["brief"])
    XCTAssertFalse(edited.steps[0].isReceivingRoutineInput("branch"))
    XCTAssertFalse(edited.steps[1].isReceivingRoutineInput("branch"))
    XCTAssertTrue(edited.validate().filter { $0.severity == .error }.isEmpty)

    // Clearing allowedStarters removes the key from manualTriggerConfig.
    edited.allowedStarters = []
    XCTAssertNil(edited.manualTriggerConfig["allowed_starters"])
  }
}
#endif
