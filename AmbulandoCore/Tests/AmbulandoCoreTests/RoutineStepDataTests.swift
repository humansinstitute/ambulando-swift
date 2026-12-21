import RoutineStorage
import Foundation
import XCTest
@testable import AmbulandoCore

final class RoutineStepDataTests: XCTestCase, @unchecked Sendable {
  func testExpectedDataVersionAndRepairCompatibility() throws {
    var config: [String: CoreJSON] = ["mode": .string("advanced"), "validate": .bool(true)]
    func read() throws -> RoutineExpectedData { try RoutineExpectedData.parse(.object(config)) }
    XCTAssertEqual(try read().repairAttempts, 1)
    config["repair_attempts"] = .integer(0)
    XCTAssertEqual(try read().toCoreJSON()["max_repair_attempts"], .integer(0))
    config["max_repair_attempts"] = .integer(1)
    XCTAssertThrowsError(try read())
    config["repair_attempts"] = nil
    config["max_repair_attempts"] = .integer(2)
    XCTAssertThrowsError(try read())
    config["max_repair_attempts"] = .integer(0)
    XCTAssertEqual(try read().repairAttempts, 0)
    config["version"] = .integer(2)
    XCTAssertThrowsError(try read())
  }

  func testTypedFieldsExpectedDataRoundTripsAndDerivesSchema() throws {
    let channel = UUID().uuidString.lowercased()
    let device = UUID().uuidString.lowercased()
    let agent = TestKeys.npub

    var def = RoutineDefinition.defaultNew(channelId: channel, deviceId: device, agentNpub: agent, timezone: "Australia/Perth")
    def.name = "Podcast ideas"
    def.scheduleEnabled = false
    def.steps[0].stepKey = "find_ideas"
    def.steps[0].title = "Find ideas"
    def.steps[0].prompt = "Pitch two podcast episodes about Perth after dark."
    def.steps[0].expectedData = RoutineExpectedData(
      mode: .fields,
      fields: [
        RoutineExpectedField(key: "ideas", label: "Ideas", type: .list, required: true),
        RoutineExpectedField(key: "recommendation", label: "Recommendation", type: .text, required: true),
        RoutineExpectedField(key: "confidence", label: "Confidence", type: .percentage, required: true),
        RoutineExpectedField(key: "episode_count", label: "Episode count", type: .number, required: false),
      ],
      validate: true,
      repairAttempts: 1
    )

    var step2 = def.addAgentStep(agentNpub: agent, after: ["find_ideas"])
    step2.stepKey = "rank_ideas"
    step2.title = "Rank ideas"
    step2.prompt = "Retrieve the saved ideas and rank them."
    def.steps[1] = step2

    XCTAssertTrue(def.validate().filter { $0.severity == .error }.isEmpty)

    let compiled = try def.compile(propose: true)
    let roundTripped = try RoutineDefinition.fromEditionPayload(compiled.payload, channelId: channel)
    let decodedExpected = try XCTUnwrap(roundTripped.steps[0].expectedData)

    XCTAssertEqual(decodedExpected.mode, .fields)
    XCTAssertEqual(decodedExpected.fields.map(\.key), ["ideas", "recommendation", "confidence", "episode_count"])
    XCTAssertEqual(decodedExpected.fields.map(\.type), [.list, .text, .percentage, .number])
    XCTAssertEqual(decodedExpected.fields.map(\.required), [true, true, true, false])
    XCTAssertTrue(decodedExpected.validate)
    XCTAssertEqual(decodedExpected.repairAttempts, 1)
    XCTAssertEqual(decodedExpected.toCoreJSON()["version"], .integer(1))
    XCTAssertEqual(decodedExpected.toCoreJSON()["max_repair_attempts"], .integer(1))
    XCTAssertNil(decodedExpected.toCoreJSON()["repair_attempts"])

    let schema = try XCTUnwrap(decodedExpected.effectiveSchema)
    XCTAssertEqual(schema["type"]?.text, "object")
    XCTAssertEqual(schema["properties"]?["ideas"]?["type"]?.text, "array")
    XCTAssertEqual(schema["properties"]?["ideas"]?["items"]?["type"]?.text, "string")
    XCTAssertEqual(schema["properties"]?["confidence"]?["minimum"]?.number, 0)
    XCTAssertEqual(schema["properties"]?["confidence"]?["maximum"]?.number, 100)
    XCTAssertEqual(schema["required"]?.values?.compactMap(\.text), ["ideas", "recommendation", "confidence"])

    // Preview uses Ambulando CLI wording everywhere (never NStack CLI).
    let previews = roundTripped.preview(agentNames: [agent: "Rick"])
    let p1 = try XCTUnwrap(previews.first { $0.stepKey == "find_ideas" })
    let p2 = try XCTUnwrap(previews.first { $0.stepKey == "rank_ideas" })
    let instr1 = try XCTUnwrap(p1.cliInstructionPreview)
    let instr2 = try XCTUnwrap(p2.cliInstructionPreview)
    XCTAssertTrue(instr1.contains("Ambulando CLI"))
    XCTAssertTrue(instr1.contains("ambulando routines step-data set --json-file"))
    XCTAssertFalse(instr1.localizedCaseInsensitiveContains("NStack CLI"))
    XCTAssertTrue(instr2.contains("Ambulando CLI"))
    XCTAssertTrue(instr2.contains("ambulando routines step-data get --step find_ideas"))
    XCTAssertFalse(instr2.localizedCaseInsensitiveContains("NStack CLI"))
    XCTAssertNotNil(p1.generatedSchemaJSON)
  }

  func testAdvancedNestedSchemaRoundTripsLosslessly() throws {
    let channel = UUID().uuidString.lowercased()
    let device = UUID().uuidString.lowercased()
    let agent = TestKeys.npub

    let nestedSchema = try CoreJSON.parse(Data(#"""
      {
        "type": "object",
        "additionalProperties": false,
        "required": ["ideas", "recommendation"],
        "properties": {
          "ideas": {
            "type": "array",
            "minItems": 1,
            "maxItems": 10,
            "items": {
              "type": "object",
              "required": ["title", "description", "score"],
              "properties": {
                "title": { "type": "string", "minLength": 1, "maxLength": 120 },
                "description": { "type": "string" },
                "score": { "type": "integer", "minimum": 0, "maximum": 100 },
                "category": { "type": "string", "enum": ["story", "debate", "interview"] }
              }
            }
          },
          "recommendation": { "type": "string" }
        }
      }
      """#.utf8))

    var def = RoutineDefinition.defaultNew(channelId: channel, deviceId: device, agentNpub: agent)
    def.name = "Podcast advanced"
    def.scheduleEnabled = false
    def.steps[0].prompt = "Pitch structured podcast episodes."
    def.steps[0].expectedData = RoutineExpectedData(
      mode: .advanced,
      schema: nestedSchema,
      validate: false
    )

    XCTAssertTrue(def.validate().filter { $0.severity == .error }.isEmpty)
    let compiled = try def.compile(propose: true)
    let reloaded = try RoutineDefinition.fromEditionPayload(compiled.payload, channelId: channel)
    let expected = try XCTUnwrap(reloaded.steps[0].expectedData)

    XCTAssertEqual(expected.mode, .advanced)
    XCTAssertEqual(expected.schema, nestedSchema)
    XCTAssertFalse(expected.validate)
    XCTAssertEqual(expected.repairAttempts, 0)
    XCTAssertTrue(expected.hasNestedOrCustomSchema)

    // Re-serializing preserves exact nested schema bytes.
    let recompiled = try reloaded.compile(propose: true)
    let stepConfig = try CoreJSON.parse(Data(try XCTUnwrap(recompiled.payload["steps"]?.values?.first?["config_json"]?.text).utf8))
    XCTAssertEqual(stepConfig["expected_data"]?["schema"], nestedSchema)
    XCTAssertEqual(stepConfig["expected_data"]?["mode"]?.text, "advanced")
    XCTAssertEqual(stepConfig["expected_data"]?["validate"], .bool(false))
    XCTAssertNil(stepConfig["expected_data"]?["repair_attempts"])
    XCTAssertNil(stepConfig["expected_data"]?["fields"])
  }

  func testExpectedDataValidationRules() throws {
    let channel = UUID().uuidString.lowercased()
    let device = UUID().uuidString.lowercased()
    let agent = TestKeys.npub

    var base = RoutineDefinition.defaultNew(channelId: channel, deviceId: device, agentNpub: agent)
    base.name = "Validation checks"
    base.scheduleEnabled = false
    base.steps[0].prompt = "Run."

    // Incompatible with apple_on_device
    var onDevice = base
    onDevice.steps[0].extraConfig["provider"] = .string("apple_on_device")
    onDevice.steps[0].expectedData = RoutineExpectedData(
      mode: .fields,
      fields: [RoutineExpectedField(key: "ideas", type: .list)]
    )
    let onDeviceIssues = onDevice.validate().filter { $0.severity == .error }
    XCTAssertTrue(onDeviceIssues.contains { $0.id.contains("expected_data.provider") })

    // Duplicate field keys rejected
    var duplicate = base
    duplicate.steps[0].expectedData = RoutineExpectedData(
      mode: .fields,
      fields: [
        RoutineExpectedField(key: "ideas", type: .list),
        RoutineExpectedField(key: "ideas", type: .text),
      ]
    )
    XCTAssertTrue(duplicate.validate().contains { $0.id.contains("field_dup") })

    // Unsupported JSON Schema keyword rejected
    var unsupportedKeyword = base
    unsupportedKeyword.steps[0].expectedData = RoutineExpectedData(
      mode: .advanced,
      schema: .object([
        "type": .string("object"),
        "$ref": .string("#/definitions/bad"),
      ])
    )
    XCTAssertTrue(unsupportedKeyword.validate().contains { $0.message.contains("$ref") })

    // Invalid bounds rejected
    var badBounds = base
    badBounds.steps[0].expectedData = RoutineExpectedData(
      mode: .advanced,
      schema: .object([
        "type": .string("object"),
        "properties": .object([
          "confidence": .object(["type": .string("number"), "minimum": .integer(100), "maximum": .integer(10)]),
        ]),
      ])
    )
    XCTAssertTrue(badBounds.validate().contains { $0.message.contains("minimum") })

    // Invalid repair_attempts rejected
    var badRepair = base
    badRepair.steps[0].expectedData = RoutineExpectedData(
      mode: .fields,
      fields: [RoutineExpectedField(key: "ideas", type: .list)],
      validate: true,
      repairAttempts: 2
    )
    XCTAssertTrue(badRepair.validate().contains { $0.id.contains("repair") })
  }

  func testLedgerRunParsesStepDataMetadataOmittedAndValidationErrors() throws {
    let item = try CoreJSON.parse(Data(#"""
      {
        "admission": {
          "occurrence_id": "11111111-1111-4111-8111-111111111111",
          "subject_id": "22222222-2222-4222-8222-222222222222",
          "version_id": "33333333-3333-4333-8333-333333333333",
          "kind": "manual",
          "recorded_at": "2026-12-21T06:00:00Z"
        },
        "completion": "44444444-4444-4444-8444-444444444444",
        "result": {
          "state": "failed",
          "failed_step": "find_ideas",
          "error": "Validation failed after retry",
          "error_code": "step_data_validation_failed",
          "steps": {
            "find_ideas": {
              "state": "failed",
              "result": "I pitched two ideas.",
              "data_omitted": true,
              "repair_attempted": true,
              "step_data": {
                "revision": 2,
                "attempt_id": "55555555-5555-4555-8555-555555555555",
                "attempt_no": 2,
                "data_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "size_bytes": 73728,
                "stored_in_nstack": true
              },
              "validation_errors": [
                {
                  "path": "$.confidence",
                  "code": "required",
                  "message": "Missing required property confidence"
                }
              ]
            }
          }
        }
      }
      """#.utf8))

    let run = try XCTUnwrap(RoutineLedgerRun.parse(item, stepOrder: ["find_ideas"]))
    let step = try XCTUnwrap(run.steps.first)
    XCTAssertEqual(step.stepKey, "find_ideas")
    XCTAssertNil(step.dataJSON)
    XCTAssertTrue(step.dataOmitted)
    XCTAssertTrue(step.repairAttempted)
    XCTAssertEqual(step.stepData?.revision, 2)
    XCTAssertEqual(step.stepData?.attemptId, "55555555-5555-4555-8555-555555555555")
    XCTAssertEqual(step.stepData?.attemptNo, 2)
    XCTAssertEqual(step.stepData?.sizeBytes, 73728)
    XCTAssertEqual(step.stepData?.storedInNStack, true)
    XCTAssertEqual(step.validationErrors.count, 1)
    XCTAssertEqual(step.validationErrors[0].path, "$.confidence")
    XCTAssertEqual(step.validationErrors[0].code, "required")
  }

  private final class StepDataServer: @unchecked Sendable {
    let workspace = Fixtures.workspaceId
    let storageVersion: Int
    var requests: [CoreJSON] = []
    var statusOverride: Int?
    var subject = ""

    init(storageVersion: Int) {
      self.storageVersion = storageVersion
    }

    func respond(_ request: URLRequest) throws -> (Int, Any) {
      let signature = try decodeAuthorization(request)
      let url = try XCTUnwrap(request.url)
      if url.path.hasSuffix("/encryption/state") {
        return (200, ["workspace_id": workspace, "mode": "standard"])
      }
      XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), url.lastPathComponent == "capabilities" ? "6" : "8")
      if url.lastPathComponent == "capabilities" {
        let profile = try XCTUnwrap(RoutinesSchema.profile)
        let storageDigest = storageVersion == 8 ? StepChunks.digest : storageVersion == 7 ? AgentsSchema.digest : profile.sha256
        let tables: [[String: Any]] = RoutineLibrary.names.map {
          ["name": $0, "binding": ["state": "active", "verified": true] as [String: Any]]
        }
        return (200, [
          "contract": "app-data-v5",
          "app_slug": "ambulando",
          "ready": true,
          "manifest_version": 6,
          "manifest_sha256": profile.sha256,
          "storage_manifest_version": storageVersion,
          "storage_manifest_sha256": storageDigest,
          "tables": tables,
          "features": ["channel_approval_v1", "atomic_batch"],
          "read_profile": [
            "version": 6,
            "verified": true,
            "selection": AppDataTransport.profileHeader.lowercased(),
          ] as [String: Any],
        ] as [String: Any])
      }
      XCTAssertTrue(url.path.hasSuffix("/tables/routine_step_data/query"))
      let bytes = try XCTUnwrap(request.httpBody)
      XCTAssertTrue(signature.tags.contains(["payload", SHA256Hex.of(bytes)]))
      XCTAssertEqual(request.httpMethod, "POST")
      let body = try CoreJSON.parse(bytes)
      requests.append(body)
      if let statusOverride {
        return (statusOverride, ["code": statusOverride == 404 ? "not_found" : "denied"])
      }
      let bigText = String(repeating: "podcast-idea-", count: 6000) // > 72 KiB durable payload
      let filters = try XCTUnwrap(body["where"]?.values)
      let channel = try XCTUnwrap(filters[0]["value"]?.text)
      let occurrence = try XCTUnwrap(filters[1]["value"]?.text)
      var rows = [StepChunks.Row]()
      for revision in 1...2 {
        let data = try JSONSerialization.data(withJSONObject: ["confidence": 85, "notes": bigText] as StepChunks.Row, options: .sortedKeys)
        let batch = try StepChunks.batch(channel: channel, subject: subject, occurrence: occurrence, step: "find_ideas",
          attempt: "55555555-5555-4555-8555-55555555555\(revision + 3)", revision: revision, bytes: data)
        rows += try XCTUnwrap(batch["ops"] as? [StepChunks.Row])
      }
      return (200, ["rows": Array(rows.reversed()), "has_more": false])
    }
  }

  func testDurableStepDataReadAndListRequireStorage8() async throws {
    let channel = UUID().uuidString.lowercased()
    let subject = UUID().uuidString.lowercased()
    let occurrence = UUID().uuidString.lowercased()
    let attemptId = "55555555-5555-4555-8555-555555555555"

    let payload = try JSONSerialization.data(withJSONObject: ["confidence": 85, "notes": String(repeating: "podcast-idea-", count: 6000)] as StepChunks.Row, options: .sortedKeys)
    let hash = SHA256Hex.of(payload)
    let history = "55555555-5555-4555-8555-555555555554:1:\(hash)\n\(attemptId):2:\(hash)"
    let ref = RoutineStepDataRef(revision: 2, attemptId: attemptId, attemptNo: 2, dataSHA256: hash,
      sizeBytes: Int64(payload.count), storedInNStack: true, historySHA256: SHA256Hex.of(Data(history.utf8)))
    for storageVersion in [6, 7, 8] {
      let server = StepDataServer(storageVersion: storageVersion)
      let directory = temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      let transport = StubTransport { try server.respond($0) }
      let connection = ConnectionRecord(origin: try TowerOrigin("https://fixture.example"), signerNpub: TestKeys.npub, towerNpub: nil)
      let workspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(server.workspace, label: "Fixture")))
      let runtime = try await TypedInboxRuntime.make(
        boundary: WorkspaceBoundary(connection: connection, workspace: workspace),
        store: LocalStore(directory: directory),
        signer: makeIdentity(),
        transport: transport,
        engine: SyncEngine(),
        writeActivity: WorkspaceActivity(),
        assignment: { nil }
      )

      server.subject = subject
      if storageVersion < 8 {
        do {
          _ = try await runtime.routineStepDataList(channel: channel, subjectId: subject, occurrenceId: occurrence, references: [:])
          XCTFail("Expected deferred schema")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "routine_profile_unavailable") }
        XCTAssertTrue(server.requests.isEmpty)
        continue
      }
      let readResult = try await runtime.routineStepDataRead(
        channel: channel,
        subjectId: subject,
        occurrenceId: occurrence,
        stepKey: "find_ideas",
        reference: ref,
        includeHistory: true
      )
      XCTAssertEqual(readResult.current?.revision, 2)
      XCTAssertEqual(readResult.current?.data?["confidence"]?.number, 85)
      XCTAssertGreaterThan(readResult.current?.data?["notes"]?.text?.utf8.count ?? 0, 65536)
      XCTAssertEqual(readResult.history.count, 2)
      let forged = RoutineStepDataRecord(stepKey: "find_ideas", attemptId: UUID().uuidString, revision: 2, dataSHA256: hash)
      XCTAssertThrowsError(try TypedInboxRuntime.verifySavedSteps([forged], reference: ref, history: false))
      XCTAssertThrowsError(try TypedInboxRuntime.verifySavedSteps([forged, readResult.history[1]], reference: ref, history: true))

      let listResult = try await runtime.routineStepDataList(
        channel: channel,
        subjectId: subject,
        occurrenceId: occurrence,
        references: ["find_ideas": ref], includeData: true
      )
      XCTAssertEqual(listResult.count, 1)
      XCTAssertEqual(listResult[0].stepKey, "find_ideas")

      XCTAssertEqual(server.requests.count, 2)
      XCTAssertEqual(server.requests[0]["where"]?.values?.count, 3)
      XCTAssertEqual(server.requests[1]["where"]?.values?.count, 2)
      server.statusOverride = 404
      do {
        _ = try await runtime.routineStepDataRead(
          channel: channel,
          subjectId: subject,
          occurrenceId: occurrence,
          stepKey: "missing", reference: ref
        )
        XCTFail("Expected 404 to throw step_data_not_found")
      } catch let err as FreshCoreError {
        XCTAssertEqual(err.code, "step_data_not_found")
        XCTAssertEqual(err.status, 404)
      }
    }
  }
}
