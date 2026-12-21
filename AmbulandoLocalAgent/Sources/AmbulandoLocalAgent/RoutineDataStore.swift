import Foundation
import JavaScriptCore
import RoutineStorage

/// One store per executor. Attempts are capabilities limited to the life of a job.
/// Only explicitly saved data is durable.
actor RoutineDataStore: RoutineStepDataClient {
    let client: NStackAgentClient
    let binding: WorkspaceEnrollmentBinding
    let scope: RoutineAuthority
    let current: @Sendable () throws -> Bool
    let verifyRun: @Sendable (String) async throws -> Void
    private var active = [String: (String, RoutineStepDataAttempt)]()
    // A channel writer can insert arbitrary rows. Only bytes acknowledged for
    // this run and step may be consumed by the executor or another agent.
    private struct Pin: Equatable {
        let attempt: String
        let revision: Int
        let digest: String
        init(_ row: StepChunks.Record) {
            attempt = row.attempt
            revision = row.revision
            digest = SHA256Hex.of(row.bytes)
        }
        var line: String { "\(attempt):\(revision):\(digest)" }
    }
    private var pins = [String: [Pin]]()
    private var busy = Set<String>()

    init(client: NStackAgentClient, binding: WorkspaceEnrollmentBinding, scope: RoutineAuthority,
         current: @escaping @Sendable () throws -> Bool,
         verifyRun: @escaping @Sendable (String) async throws -> Void) {
        self.verifyRun = verifyRun
        self.client = client
        self.binding = binding
        self.scope = scope
        self.current = current
    }

    private func rows(_ occurrence: String, _ key: String, write: StepChunks.Record? = nil) async throws -> [StepChunks.Record] {
        try await verifyRun(occurrence)
        let records = try await client.stepRows(binding: binding, scope: scope, occurrence: occurrence,
                                                step: key, write: write, current: current)
        let index = occurrence + ":" + key
        var expected = pins[index] ?? []
        if let write { expected.append(Pin(write)) }
        guard records.map(Pin.init) == expected else {
            if let write, let competing = records.last, competing.revision >= write.revision {
                throw StepConflict(revision: competing.revision)
            }
            throw RoutineError.unsupportedAuthority
        }
        if write != nil { pins[index] = expected }
        return records
    }

    func openAttempt(occurrence: String, stepKey: String, agentNpub: String,
                     upstreamSteps: [String], repairOnly: Bool) async throws -> RoutineStepDataAttempt {
        let revision = try await rows(occurrence, stepKey).last?.revision ?? 0
        let attempt = RoutineStepDataAttempt(attemptID: UUID().uuidString.lowercased(), attemptNo: repairOnly ? 2 : 1,
            stepKey: stepKey, agentNpub: agentNpub, upstreamSteps: repairOnly ? [] : upstreamSteps,
            state: "active", repairOnly: repairOnly, currentRevision: revision)
        active[attempt.attemptID] = (occurrence, attempt)
        return attempt
    }

    func closeAttempt(occurrence: String, stepKey: String, attemptID: String, state: String) async throws {
        guard let (run, attempt) = active[attemptID], run == occurrence, attempt.stepKey == stepKey
        else { throw RoutineError.unsupportedAuthority }
        active[attemptID] = nil
    }

    func readStepData(occurrence: String, stepKey: String) async throws -> RoutineStepDataRecord {
        let records = try await rows(occurrence, stepKey)
        let row = records.last
        let attempt = row.flatMap { active[$0.attempt]?.1 }
        var saved = RoutineStepDataRecord(found: row != nil, revision: row?.revision ?? 0, attemptID: row?.attempt,
            attemptNo: attempt?.attemptNo, attemptState: attempt?.state, writerNpub: attempt?.agentNpub,
            data: row?.bytes ?? Data("null".utf8), dataSHA256: row.map { SHA256Hex.of($0.bytes) },
            sizeBytes: row?.bytes.count ?? 0, recordedAt: nil)
        if records.count > 1 {
            saved.historySHA256 = SHA256Hex.of(records.map { Pin($0).line }.joined(separator: "\n"))
        }
        return saved
    }

    // Use the CLI's ECMAScript number and string encoding. Only the fixed function
    // below is evaluated. The untrusted request is passed as a JSON string argument.
    static func canonicalPayload(_ request: Data) throws -> Data {
        guard let context = JSContext(), let source = String(data: request, encoding: .utf8),
              let encode = context.evaluateScript("""
              (function(source) {
                function encode(value) {
                  if (Array.isArray(value)) return "[" + value.map(encode).join(",") + "]"
                  if (value && typeof value === "object") {
                    return "{" + Object.keys(value).sort().map(k => JSON.stringify(k) + ":" + encode(value[k])).join(",") + "}"
                  }
                  if (typeof value === "number" && !Number.isFinite(value)) throw Error()
                  return JSON.stringify(value)
                }
                return encode(JSON.parse(source).data)
              })
              """),
              let output = encode.call(withArguments: [source]), output.isString,
              let text = output.toString(), context.exception == nil, text.utf8.count <= 524288
        else { throw RoutineError.invalidResult }
        return Data(text.utf8)
    }

    func exchangeStepData(_ request: Data, writer: String) async throws -> Data {
        guard let body = try JSONSerialization.jsonObject(with: request) as? RoutineObject,
              let id = body["attempt_id"] as? String, let (run, attempt) = active[id],
              attempt.agentNpub == writer, body["occurrence_id"] as? String == run,
              body["subject_id"] as? String == scope.routine, body["channel_id"] as? String == scope.channel,
              let action = body["action"] as? String, busy.insert(id).inserted else { throw RoutineError.unsupportedAuthority }
        defer { busy.remove(id) }
        let allowed = [attempt.stepKey] + attempt.upstreamSteps
        let keys = action == "list" ? allowed : [body["step_key"] as? String ?? ""]
        var results = [RoutineObject]()
        for key in keys {
            guard allowed.contains(key), !attempt.repairOnly || action != "list" else { throw RoutineError.unsupportedAuthority }
            let history = try await rows(run, key)
            var row = history.last
            guard active[id] != nil else { throw RoutineError.unsupportedAuthority }
            if action == "write" {
                guard key == attempt.stepKey, body["data"] is RoutineObject,
                      let expected = body["expected_revision"] as? Int else { throw RoutineError.invalidResult }
                let revision = row?.revision ?? 0
                guard revision == expected else { throw StepConflict(revision: revision) }
                let bytes = try Self.canonicalPayload(request)
                let next = StepChunks.Record(step: key, attempt: id, revision: revision + 1, bytes: bytes)
                do {
                    row = try await rows(run, key, write: next).last
                } catch RoutineError.writeUnconfirmed {
                    // A competing insert or a lost acknowledgement requires a verified readback.
                    try await verifyRun(run)
                    let records = try await client.stepRows(binding: binding, scope: scope, occurrence: run, step: key, current: current)
                    let index = run + ":" + key
                    let expected = (pins[index] ?? []) + [Pin(next)]
                    guard records.map(Pin.init) == expected else {
                        if let actual = records.last, actual.revision > revision { throw StepConflict(revision: actual.revision) }
                        throw RoutineError.writeUnconfirmed
                    }
                    pins[index] = expected
                    row = records.last
                }
                guard row?.attempt == id, row?.revision == next.revision, row?.bytes == bytes else { throw RoutineError.writeUnconfirmed }
            } else if action != "read" && action != "list" { throw RoutineError.unsupportedAuthority }
            var item: RoutineObject = ["ok": true, "found": row != nil, "step_key": key, "revision": row?.revision ?? 0]
            if let row {
                item["attempt_id"] = row.attempt
                item["data_sha256"] = SHA256Hex.of(row.bytes)
                item["size_bytes"] = row.bytes.count
                if action == "read" || (action == "list" && body["include_data"] as? Bool == true) { item["data"] = try JSONSerialization.jsonObject(with: row.bytes) }
            }
            if action == "read", body["include_history"] as? Bool == true {
                item["history"] = try history.map { record -> RoutineObject in
                    ["step_key": key, "attempt_id": record.attempt, "revision": record.revision,
                     "data_sha256": SHA256Hex.of(record.bytes), "data": try JSONSerialization.jsonObject(with: record.bytes)]
                }
            }
            results.append(item)
        }
        let reply: RoutineObject = action == "list" ? ["ok": true, "steps": results] : results[0]
        return try JSONSerialization.data(withJSONObject: reply)
    }
}
