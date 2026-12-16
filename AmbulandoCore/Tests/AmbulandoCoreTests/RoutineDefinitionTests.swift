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

    // Agents must be workspace members when membership is known.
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
         "steps":{"socrates":{"state":"succeeded","result":"Reviewed","data":null},
                  "brick":{"state":"failed","error":"Repository unreadable","error_code":"cli_exit_2"}}}}
      """#.utf8))
    let run = try XCTUnwrap(RoutineLedgerRun.parse(item, stepOrder: ["socrates", "rick", "brick", "ada"]))
    XCTAssertTrue(run.isFailed)
    XCTAssertEqual(run.failedStep, "brick")
    XCTAssertEqual(run.steps.map(\.stepKey), ["socrates", "brick"])
    XCTAssertEqual(run.steps[0].result, "Reviewed")
    XCTAssertEqual(run.steps[1].error, "Repository unreadable")
    XCTAssertEqual(run.steps[1].errorCode, "cli_exit_2")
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
#endif
