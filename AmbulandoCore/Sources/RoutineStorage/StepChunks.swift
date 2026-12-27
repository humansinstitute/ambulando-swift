import Foundation

/// Canonical storage 8 plus NStack's guarded agent_remote_events table.
public enum RemoteAgentStorage {
    public static let digest = "3e9873ce354fb553d1c301665ec2d81e663a3fddb7ed1b9e2ef3022932b970b3"
}

public enum LocalRoutineStorage {
    public static let digest = "71223ccae120e5396ac7a42fcb0f9c9d863a4805621a41bad23ea9c0d0dc775a"
}

public enum QuickDataStorage {
    public static let historyDigest = "5ff384cad77cb3b36f48e786c79576457493bc6c93c8e97f73e742b4abac41eb"

    public static func supports(version: String?, sha256: String?) -> Bool {
        (version == "11" && sha256 == digest) || (version == "12" && sha256 == historyDigest)
    }

    public static let digest = "ccc7be8e9782ec933a4e047f4276626a487ac36366bdb63eec60b44a1e974597"
}

public enum StepChunks {
    public static let digest = "7f490205ddfcfd5a486dda6809de9a965a705f5113cb68ea0e4beefcdaf8dc09"
    public static let compatibleDigests: Set<String> = [digest, RemoteAgentStorage.digest, LocalRoutineStorage.digest, QuickDataStorage.digest, QuickDataStorage.historyDigest]
    public static let table = "routine_step_data"
    public enum Failure: Error { case malformed }
    public typealias Row = [String: Any]
    public struct Record: Sendable {
        public let step, attempt: String
        public let revision: Int
        public let bytes: Data
        public init(step: String, attempt: String, revision: Int, bytes: Data) { self.step = step; self.attempt = attempt; self.revision = revision; self.bytes = bytes }
    }

    public static func batch(channel: String, subject: String, occurrence: String, step: String,
                             attempt: String, revision: Int, bytes: Data) throws -> Row {
        guard !bytes.isEmpty, bytes.count <= 524288 else { throw Failure.malformed }
        let encoded = bytes.base64EncodedData()
        let count = (encoded.count + 32767) / 32768
        let ops: [Row] = (0..<count).map { index in
            let chunk = encoded.dropFirst(index * 32768).prefix(32768)
            let fields: Row = ["subject_id": subject, "occurrence_id": occurrence, "step_key": step,
                "attempt_id": attempt, "revision": revision, "chunk_index": index, "chunk_count": count,
                "payload_base64": String(decoding: chunk, as: UTF8.self)]
            return ["kind": "insert", "table": table, "key": UUID().uuidString.lowercased(),
                    "container_id": channel, "expected_row_version": 0, "data": fields]
        }
        return ["client_mutation_id": UUID().uuidString.lowercased(), "ops": ops]
    }

    public static func decode(_ rows: [Row], channel: String, subject: String, occurrence: String,
                              step: String?) throws -> [Record] {
        func integer(_ value: Any?) -> Int? { (value as? Int) ?? (value as? String).flatMap(Int.init) }
        struct Key: Hashable { let step, attempt: String; let revision, count: Int }
        var groups = [Key: [Int: String]]()
        for row in rows {
            let fields = row["data"] as? Row ?? row
            guard row["container_id"] as? String == channel, fields["subject_id"] as? String == subject,
                  fields["occurrence_id"] as? String == occurrence,
                  let name = fields["step_key"] as? String, step == nil || step == name,
                  let attempt = fields["attempt_id"] as? String, UUID(uuidString: attempt) != nil,
                  let rev = integer(fields["revision"]), rev > 0, rev < Int.max,
                  let count = integer(fields["chunk_count"]), (1...22).contains(count),
                  let index = integer(fields["chunk_index"]), (0..<count).contains(index),
                  let payload = fields["payload_base64"] as? String, !payload.isEmpty,
                  payload.utf8.count <= 32768, index == count - 1 || payload.utf8.count == 32768
            else { throw Failure.malformed }
            let key = Key(step: name, attempt: attempt, revision: rev, count: count)
            guard groups[key, default: [:]].updateValue(payload, forKey: index) == nil else { throw Failure.malformed }
        }
        var seen = [String: Set<Int>]()
        return try groups.map { key, chunks -> Record in
            guard chunks.count == key.count, seen[key.step, default: []].insert(key.revision).inserted,
                  let bytes = Data(base64Encoded: (0..<key.count).compactMap { chunks[$0] }.joined()),
                  bytes.count <= 524288, (try? JSONSerialization.jsonObject(with: bytes)) is Row
            else { throw Failure.malformed }
            return Record(step: key.step, attempt: key.attempt, revision: key.revision, bytes: bytes)
        }.sorted { $0.revision < $1.revision }
    }
}
