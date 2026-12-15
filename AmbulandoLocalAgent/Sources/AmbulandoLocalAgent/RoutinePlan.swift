import FxProtocol
import Foundation

typealias RoutineObject = [String: Any]

enum RoutineError: String, LocalizedError {
    case invalidDefinition, invalidDependency, invalidMapping, staleVersion, unsupportedAuthority
    case profileUnavailable, writeUnconfirmed, invalidResult
    var errorDescription: String? { "Routine: \(rawValue)" }
}

// Only closed, ASCII-keyed edition objects with strings and integer counts
// participate in the App Data digest. Preserve array order and embedded JSON text.
func routineJSON(_ value: Any) throws -> String {
    if let object = value as? RoutineObject {
        return "{"
            + (try object.keys.sorted().map {
                try routineJSON($0) + ":" + routineJSON(object[$0]!)
            }).joined(separator: ",") + "}"
    }
    if let array = value as? [Any] {
        return "[" + (try array.map(routineJSON)).joined(separator: ",") + "]"
    }
    return String(
        decoding: try JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
}

struct RoutineDraft: Codable, Sendable {
    struct Base: Codable, Sendable {
        let routine, version: String
        let number: Int
    }
    struct Step: Codable, Sendable {
        let key, title, prompt: String
        let dependencies, permissions: [String]
        let inputs: [String: String]
        var provider: String? = nil
        var action: RoutineAction? = nil
        var functionSource: String? = nil
    }
    let base: Base?
    let name, summary, device: String
    let inputs: [String]
    let outputs: [String: String]
    let steps: [Step]
    var triggers: [RoutineTrigger]? = nil
    var schedule: RoutineSchedule? = nil

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65536,
            let value = try? JSONDecoder().decode(Self.self, from: data),
            try routineJSON(JSONSerialization.jsonObject(with: data))
                == routineJSON(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)))
        else { throw RoutineError.invalidDefinition }
        return value
    }
}

struct RoutinePlan: Sendable {
    let draft: RoutineDraft
    let order: [RoutineDraft.Step]
    let routine, version, channel, agent: String
    let number: Int
    let proposed: Bool
    var permissions: [String] { Set(order.flatMap(\.permissions)).sorted() }

    init(_ draft: RoutineDraft, channel: String, agent: String, proposed: Bool) throws {
        try self.init(draft, channel: channel, agent: agent, proposed: proposed, edition: nil)
    }

    // Reconstruct exclusively from the immutable edition, never from mutable
    // authoring tables. Require a byte-exact canonical round trip so unknown
    // triggers, step kinds, configuration or permission changes fail closed.
    init(edition bytes: Data, scope: RoutineAuthority) throws {
        try self.init(bytes, routineID: scope.routine, versionID: scope.edition, channelID: scope.channel,
                      executor: scope.executor, snapshot: scope.snapshot)
    }

    fileprivate init(_ bytes: Data, routineID: String, versionID: String, channelID: String,
                     executor: String, snapshot: String) throws {
        guard bytes.count <= 262144,
            let payload = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
            let number = payload["version_no"] as? Int, (1...Int(Int32.max)).contains(number),
            isLowercaseUUID(routineID), isLowercaseUUID(versionID),
            let name = payload["name"] as? String, let summary = payload["summary"] as? String,
            let device = payload["assigned_device_id"] as? String,
            let inputs = payload["inputs_json"] as? String, let outputs = payload["outputs_json"] as? String,
            let steps = payload["steps"] as? [RoutineObject],
            SHA256Hex.of(Data(try routineJSON(payload).utf8)) == snapshot
        else { throw RoutineError.unsupportedAuthority }
        let decoder = JSONDecoder()
        var draft = try RoutineDraft(
            base: nil, name: name, summary: summary, device: device,
            inputs: decoder.decode([String].self, from: Data(inputs.utf8)),
            outputs: decoder.decode([String: String].self, from: Data(outputs.utf8)),
            steps: steps.map { step in
                guard let key = step["step_key"] as? String, let title = step["title"] as? String,
                    let deps = step["depends_on"] as? [String], let permissions = step["permissions"] as? [String],
                    let raw = step["config_json"] as? String,
                    let config = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? RoutineObject,
                    let prompt = config["prompt"] as? String, let inputs = config["inputs"] as? [String: String]
                else { throw RoutineError.invalidDefinition }
                return .init(
                    key: key, title: title, prompt: prompt, dependencies: deps, permissions: permissions,
                    inputs: inputs,
                    provider: config["provider"] as? String, action: try config["action"].map {
                        try decoder.decode(RoutineAction.self, from: JSONSerialization.data(withJSONObject: $0))
                    }, functionSource: step["kind"] as? String == "function" ? step["function_source"] as? String : nil)
            })
        for trigger in (payload["triggers"] as? [[String: String]] ?? []).dropFirst() {
            guard let config = trigger["config_json"] else { throw RoutineError.invalidDefinition }
            if trigger["kind"] == "schedule" {
                draft.schedule = try decoder.decode(RoutineSchedule.self, from: Data(config.utf8))
            } else {
                if draft.triggers == nil { draft.triggers = [] }
                let fields = try decoder.decode([String: String].self, from: Data(config.utf8))
                guard let kind = RoutineTrigger.Kind(rawValue: trigger["kind"] ?? ""),
                      let source = fields[kind == .api ? "actor_id" : "subject_id"]
                else { throw RoutineError.invalidDefinition }
                draft.triggers?.append(.init(kind: kind, source: source, version: fields["version_id"]))
            }
        }
        try self.init(
            draft, channel: channelID, agent: executor, proposed: true,
            edition: (routineID, versionID, number))
        guard try digest() == snapshot else { throw RoutineError.unsupportedAuthority }
    }

    private init(
        _ draft: RoutineDraft, channel: String, agent: String, proposed: Bool,
        edition: (routine: String, version: String, number: Int)?
    ) throws {
        func key(_ text: String) -> Bool {
            text.wholeMatch(of: /[a-z][a-z0-9_]{0,63}/) != nil
        }
        func valid(_ text: String, _ limit: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf16.count <= limit
                && !text.utf8.contains(0)
        }
        func distinct(_ keys: [String]) -> Bool { Set(keys).count == keys.count }
        if let base = draft.base {
            guard isLowercaseUUID(base.routine), isLowercaseUUID(base.version),
                (1..<Int(Int32.max)).contains(base.number)
            else { throw RoutineError.staleVersion }
        }
        try draft.schedule?.validate()
        if let triggers = draft.triggers {
            guard !triggers.isEmpty, distinct(triggers.map { $0.kind.rawValue }),
                triggers.allSatisfy({ isLowercaseUUID($0.source) &&
                    ($0.kind == .nstack_event ? isLowercaseUUID($0.version ?? "") && draft.inputs.isEmpty : $0.version == nil) })
            else { throw RoutineError.invalidDefinition }
        }
        guard NostrKeys.isValidNpub(agent), isLowercaseUUID(channel), isLowercaseUUID(draft.device),
            valid(draft.name, 200), valid(draft.summary, 4000),
            (1...96).contains(draft.steps.count), distinct(draft.steps.map(\.key)),
            distinct(draft.inputs), draft.inputs.allSatisfy(key),
            try routineJSON(draft.inputs).utf16.count <= 16384,
            try routineJSON(draft.outputs).utf16.count <= 16384
        else { throw RoutineError.invalidDefinition }

        func validate(_ mapping: [String: String], sources: Set<String>) throws {
            for (name, path) in mapping {
                let parts = path.components(separatedBy: ".")
                guard key(name), parts.count == 2,
                    (parts[0] == "input" && draft.inputs.contains(parts[1]))
                        || (sources.contains(parts[0]) && ["result", "data", "files", "dir"].contains(parts[1]))
                else { throw RoutineError.invalidMapping }
            }
        }
        var done = Set<String>()
        var sorted = [RoutineDraft.Step]()
        while sorted.count < draft.steps.count {
            guard
                let step = draft.steps.first(where: {
                    !done.contains($0.key) && Set($0.dependencies).isSubset(of: done)
                }), distinct(step.dependencies)
            else { throw RoutineError.invalidDependency }
            guard key(step.key), step.key != "input", valid(step.title, 200), valid(step.prompt, 32768),
                distinct(step.permissions),
                step.permissions.allSatisfy({
                    $0.wholeMatch(of: /[a-z][a-z0-9_.]{0,127}/) != nil
                })
            else { throw RoutineError.invalidDefinition }
            if let provider = step.provider {
                guard provider == "apple_on_device", step.permissions.isEmpty,
                      step.action == nil, step.functionSource == nil else { throw RoutineError.invalidDefinition }
            }
            try step.action?.validate(step)
            if let source = step.functionSource {
                let program = try FxProgram.parse(source, digest: FxProgram.digest(source))
                try program.validate(keys: Array(step.inputs.keys), permissions: step.permissions)
            }
            try validate(step.inputs, sources: Set(step.dependencies))
            done.insert(step.key)
            sorted.append(step)
        }
        try validate(draft.outputs, sources: done)
        self.draft = draft
        self.channel = channel
        self.agent = agent
        self.order = sorted
        self.proposed = proposed
        routine = edition?.routine ?? draft.base?.routine ?? UUID().uuidString.lowercased()
        version = edition?.version ?? UUID().uuidString.lowercased()
        number = edition?.number ?? ((draft.base?.number ?? 0) + 1)
        guard permissions.count <= 100, try routineJSON(payload()).utf8.count <= 65536 else {
            throw RoutineError.invalidDefinition
        }
    }

    func payload() throws -> RoutineObject {
        let steps: [RoutineObject] = try draft.steps.map { step in
            var fields: RoutineObject = ["agent": agent, "prompt": step.prompt, "inputs": step.inputs]
            if let source = step.functionSource {
                fields["runtime"] = "fx-v1"
                fields["sha256"] = FxProgram.digest(source)
            }
            fields["provider"] = step.provider
            if let action = step.action {
                fields["action"] = try routineFields(action)
                if action.kind == .trigger_routine {
                    fields["child_subject_id"] = action.target
                    fields["child_version_id"] = action.edition
                }
            }
            let config = try routineJSON(fields)
            guard config.utf16.count <= 32768 else { throw RoutineError.invalidDefinition }
            return [
                "step_key": step.key, "title": step.title, "kind": step.action?.kind.rawValue ?? (step.functionSource == nil ? "agent" : "function"), "depends_on": step.dependencies,
                "permissions": step.permissions, "config_json": config, "function_source": step.functionSource ?? "",
            ]
        }
        var triggers = [["trigger_key": "manual", "kind": "manual", "config_json": "{}"]]
        if let schedule = draft.schedule {
            let config = try routineJSON(JSONSerialization.jsonObject(with: JSONEncoder().encode(schedule)))
            triggers.append(["trigger_key": "schedule", "kind": "schedule", "config_json": config])
        }
        for trigger in draft.triggers ?? [] {
            triggers.append(["trigger_key": trigger.kind.rawValue, "kind": trigger.kind.rawValue,
                             "config_json": try routineJSON(trigger.config)])
        }
        return [
            "routine_id": routine, "version_id": version, "version_no": number,
            "assigned_device_id": draft.device, "name": draft.name, "summary": draft.summary,
            "inputs_json": try routineJSON(draft.inputs), "outputs_json": try routineJSON(draft.outputs),
            "permissions": permissions, "max_concurrent_runs": draft.schedule?.runs ?? 1,
            "missed_schedule": draft.schedule?.missed ?? "catch_up_once",
            "steps": steps, "triggers": triggers,
        ]
    }

    func digest() throws -> String { SHA256Hex.of(Data(try routineJSON(payload()).utf8)) }

    func operations() throws -> [RoutineObject] {
        var ops = [RoutineObject]()
        func insert(_ table: String, _ id: String, _ fields: RoutineObject) {
            ops.append([
                "kind": "insert", "table": table, "key": id, "container_id": channel,
                "expected_row_version": "0", "data": fields,
            ])
        }
        let edition = try payload()
        if draft.base == nil {
            var fields: RoutineObject = ["name": draft.name, "description": draft.summary]
            if draft.schedule != nil {
                fields["max_concurrent_runs"] = edition["max_concurrent_runs"]
                fields["missed_schedule"] = edition["missed_schedule"]
            }
            insert("routines", routine, fields)
        }
        var header = edition.filter {
            ["routine_id", "version_no", "summary", "assigned_device_id", "inputs_json", "outputs_json"].contains(
                $0.key)
        }
        header["supersedes_version_id"] = draft.base?.version
        header["state"] = proposed ? "proposed" : "draft"
        header["definition_sha256"] = try digest()
        let grants = draft.steps.sorted { $0.key < $1.key }.map {
            ["step_key": $0.key, "permissions": $0.permissions.sorted()] as RoutineObject
        }
        header["permissions_sha256"] = SHA256Hex.of(Data(try routineJSON(grants).utf8))
        header["step_count"] = order.count
        guard let triggers = edition["triggers"] as? [[String: String]] else { throw RoutineError.invalidDefinition }
        header["trigger_count"] = triggers.count
        insert("routine_versions", version, header)
        guard let steps = edition["steps"] as? [RoutineObject] else { throw RoutineError.invalidDefinition }
        for var step in steps {
            step["version_id"] = version
            if step["kind"] as? String != "function" { step["function_source"] = NSNull() }
            insert("routine_steps", UUID().uuidString.lowercased(), step)
        }
        for var trigger in triggers {
            trigger["version_id"] = version
            insert("routine_triggers", UUID().uuidString.lowercased(), trigger)
        }
        if proposed { insert("routine_editions", version, ["payload": edition]) }
        guard ops.count <= 100 else { throw RoutineError.invalidDefinition }
        return ops
    }
}

/// Desktop and the helper must accept exactly the same closed edition format.
/// Validating content grants no authority to execute it.
public enum RoutineEditionReview {
    public static func validate(_ bytes: Data, routine: String, version: String, channel: String,
                                agent: String, digest: String) throws {
        _ = try RoutinePlan(bytes, routineID: routine, versionID: version, channelID: channel,
                            executor: agent, snapshot: digest)
    }
}
