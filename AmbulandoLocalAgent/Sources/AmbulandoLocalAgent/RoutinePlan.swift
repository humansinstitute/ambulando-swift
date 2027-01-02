import FxProtocol
import Foundation

typealias RoutineObject = [String: Any]

enum RoutineError: String, LocalizedError {
    case invalidDefinition, invalidDependency, invalidMapping, staleVersion, unsupportedAuthority
    case storageUnavailable, bindingUnavailable, hostDisabled, workerUnavailable, modelUnavailable
    case profileUnavailable, writeUnconfirmed, invalidResult
    case emptyReply, malformedReply, incompleteReply
    var errorDescription: String? {
        switch self {
        case .unsupportedAuthority, .staleVersion: "Check the assigned device, enabled agent, channel access and latest Routine version."
        case .invalidDefinition, .invalidDependency: "Edit the Routine and check its steps and dependencies."
        case .invalidMapping: "Check the required inputs and output step in Edit Routine."
        case .emptyReply: "The agent returned no final text. Ask for an explicit final answer."
        case .incompleteReply: "The provider stopped before a complete final answer. Check partial work before retrying."
        case .malformedReply: "Expected a JSON object with only a result string and a data value."
        case .invalidResult: "Check the step output format."
        case .profileUnavailable: "NStack Routine capabilities require a verified v6 read profile, atomic batches and channel approvals."
        case .storageUnavailable: "NStack storage version or digest is unsupported. Structured Routine data requires verified v8 or v9 storage."
        case .bindingUnavailable: "NStack Routine table binding is missing, duplicated, inactive or unverified."
        case .hostDisabled: "The local agent host is disabled or shutting down."
        case .workerUnavailable: "The configured Pi worker is unavailable on this Mac."
        case .modelUnavailable: "Apple on-device execution requires macOS 26 or later and an available system language model."
        case .writeUnconfirmed: "Run unconfirmed. Check Recent Runs and connectivity before retrying."
        }
    }
}

/// Bounded recursive JSON value for preserving unknown `config_json` keys without losing
/// Sendable / Codable safety or canonical digest determinism.
enum RoutineJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([RoutineJSONValue])
    case object([String: RoutineJSONValue])

    init(any value: Any, depth: Int = 0) throws {
        guard depth <= 32 else { throw RoutineError.invalidDefinition }
        if value is NSNull {
            self = .null
        } else if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                let d = number.doubleValue
                guard d.isFinite else { throw RoutineError.invalidDefinition }
                if floor(d) == d, d >= Double(Int64.min), d <= 9_007_199_254_740_991,
                   d >= -9_007_199_254_740_991,
                   String(number.int64Value) == number.stringValue {
                    self = .int(number.int64Value)
                } else {
                    self = .double(d)
                }
            }
        } else if let s = value as? String {
            guard !s.utf8.contains(0) else { throw RoutineError.invalidDefinition }
            self = .string(s)
        } else if let arr = value as? [Any] {
            self = .array(try arr.map { try RoutineJSONValue(any: $0, depth: depth + 1) })
        } else if let obj = value as? [String: Any] {
            var out = [String: RoutineJSONValue]()
            out.reserveCapacity(obj.count)
            for (k, v) in obj {
                guard !k.utf8.contains(0) else { throw RoutineError.invalidDefinition }
                out[k] = try RoutineJSONValue(any: v, depth: depth + 1)
            }
            self = .object(out)
        } else {
            throw RoutineError.invalidDefinition
        }
    }

    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let arr): return arr.map(\.anyValue)
        case .object(let obj): return obj.mapValues(\.anyValue)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            guard d.isFinite else { throw RoutineError.invalidDefinition }
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([RoutineJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: RoutineJSONValue].self) {
            self = .object(obj)
        } else {
            throw RoutineError.invalidDefinition
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let arr): try container.encode(arr)
        case .object(let obj): try container.encode(obj)
        }
    }
}

func decodeExtraConfig(_ object: RoutineObject, excluding reserved: Set<String>) throws -> [String: RoutineJSONValue]? {
    var extra = [String: RoutineJSONValue]()
    for (k, v) in object where !reserved.contains(k) {
        extra[k] = try RoutineJSONValue(any: v)
    }
    return extra.isEmpty ? nil : extra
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
        let key, title: String
        var prompt: String
        let dependencies, permissions: [String]
        let inputs: [String: String]
        var agent: String? = nil
        var provider: String? = nil
        var action: RoutineAction? = nil
        var functionSource: String? = nil
        var expectedData: RoutineExpectedData? = nil
        var extraConfig: [String: RoutineJSONValue]? = nil
    }
    let base: Base?
    let name, summary, device: String
    let inputs: [String]
    let outputs: [String: String]
    let steps: [Step]
    var triggers: [RoutineTrigger]? = nil
    var schedule: RoutineSchedule? = nil
    var manualTriggerExtra: [String: RoutineJSONValue]? = nil
    var triggerOrder: [String]? = nil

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
    static let supportedStepKinds: Set<String> = [
        "agent", "function", "document", "html_artefact", "napplet", "file_data", "trigger_routine",
    ]
    static let supportedTriggerKinds: Set<String> = [
        "manual", "schedule", "nstack_event", "api", "routine",
    ]
    private static let reservedStepConfigKeys: Set<String> = [
        "agent", "prompt", "inputs", "provider", "action", "runtime", "sha256",
        "child_subject_id", "child_version_id", "expected_data",
    ]

    let draft: RoutineDraft
    let order: [RoutineDraft.Step]
    let routine, version, channel, agent: String
    let number: Int
    let proposed: Bool
    var permissions: [String] { Set(order.flatMap(\.permissions)).sorted() }
    func effectiveAgent(for step: RoutineDraft.Step) -> String { step.agent ?? agent }
    var allAgents: [String] { Set(order.map(effectiveAgent(for:))).sorted() }

    /// Explicit per-routine starter allowlist pinned on the owner-approved edition.
    /// Defaults to `[owner]` when `allowed_starters` is omitted; never grants blanket group access.
    func allowedStarters(owner: String) -> Set<String> {
        var result: Set<String> = NostrKeys.isValidNpub(owner) ? [owner] : []
        if case .array(let list)? = draft.manualTriggerExtra?["allowed_starters"] {
            for item in list {
                if case .string(let npub) = item, NostrKeys.isValidNpub(npub) {
                    result.insert(npub)
                }
            }
        }
        return result
    }

    /// Returns all transitive upstream step keys for `stepKey` in deterministic topological order.
    func transitiveDependencies(of stepKey: String) -> [String] {
        let byKey = Dictionary(uniqueKeysWithValues: order.map { ($0.key, $0) })
        guard let target = byKey[stepKey] else { return [] }
        var seen = Set<String>()
        var stack = target.dependencies
        while let dep = stack.popLast() {
            if dep == stepKey || !seen.insert(dep).inserted { continue }
            if let node = byKey[dep] {
                stack.append(contentsOf: node.dependencies)
            }
        }
        return order.map(\.key).filter { seen.contains($0) }
    }

    init(_ draft: RoutineDraft, channel: String, agent: String, proposed: Bool) throws {
        try self.init(draft, channel: channel, agent: agent, proposed: proposed, edition: nil)
    }

    // Reconstruct exclusively from the immutable edition, never from mutable
    // authoring tables. Require a byte-exact canonical round trip so unknown
    // triggers, step kinds, configuration or permission changes fail closed,
    // while preserving unknown keys inside step/trigger config_json.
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
            let steps = payload["steps"] as? [RoutineObject], !steps.isEmpty,
            let rawTriggers = payload["triggers"] as? [[String: String]], !rawTriggers.isEmpty,
            SHA256Hex.of(Data(try routineJSON(payload).utf8)) == snapshot
        else { throw RoutineError.unsupportedAuthority }
        let decoder = JSONDecoder()
        let parsedSteps: [RoutineDraft.Step] = try steps.map { step in
            guard let key = step["step_key"] as? String, let title = step["title"] as? String,
                let kind = step["kind"] as? String, Self.supportedStepKinds.contains(kind),
                let deps = step["depends_on"] as? [String], let permissions = step["permissions"] as? [String],
                let raw = step["config_json"] as? String,
                let config = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? RoutineObject,
                let stepAgent = config["agent"] as? String, NostrKeys.isValidNpub(stepAgent),
                let prompt = config["prompt"] as? String, let inputs = config["inputs"] as? [String: String]
            else { throw RoutineError.invalidDefinition }
            let provider: String?
            if let rawProvider = config["provider"] {
                guard let value = rawProvider as? String else { throw RoutineError.invalidDefinition }
                provider = value
            } else {
                provider = nil
            }
            let action: RoutineAction?
            if let rawAction = config["action"] {
                action = try decoder.decode(RoutineAction.self, from: JSONSerialization.data(withJSONObject: rawAction))
            } else {
                action = nil
            }
            let rawSource = step["function_source"] as? String ?? ""
            let functionSource: String?
            switch kind {
            case "agent":
                guard action == nil, rawSource.isEmpty,
                      config["runtime"] == nil, config["sha256"] == nil
                else { throw RoutineError.invalidDefinition }
                functionSource = nil
            case "function":
                guard action == nil, !rawSource.isEmpty,
                      config["runtime"] as? String == "fx-v1",
                      config["sha256"] as? String == FxProgram.digest(rawSource)
                else { throw RoutineError.invalidDefinition }
                functionSource = rawSource
            default:
                guard let action, action.kind.rawValue == kind, rawSource.isEmpty,
                      config["runtime"] == nil, config["sha256"] == nil
                else { throw RoutineError.invalidDefinition }
                functionSource = nil
            }
            let expectedData: RoutineExpectedData?
            if let rawExpected = config["expected_data"] {
                expectedData = try RoutineExpectedData.parse(from: rawExpected)
            } else {
                expectedData = nil
            }
            let extra = try decodeExtraConfig(config, excluding: Self.reservedStepConfigKeys)
            return .init(
                key: key, title: title, prompt: prompt, dependencies: deps, permissions: permissions,
                inputs: inputs, agent: stepAgent, provider: provider, action: action,
                functionSource: functionSource, expectedData: expectedData, extraConfig: extra)
        }
        let primaryStepAgent = parsedSteps.first(where: { $0.action == nil && $0.functionSource == nil })?.agent
            ?? parsedSteps.first?.agent
        guard parsedSteps.first?.agent == executor || primaryStepAgent == executor else {
            throw RoutineError.unsupportedAuthority
        }
        var draft = try RoutineDraft(
            base: nil, name: name, summary: summary, device: device,
            inputs: decoder.decode([String].self, from: Data(inputs.utf8)),
            outputs: decoder.decode([String: String].self, from: Data(outputs.utf8)),
            steps: parsedSteps)
        var seenKinds = Set<String>()
        var seenKeys = Set<String>()
        var orderKeys = [String]()
        for trigger in rawTriggers {
            guard Set(trigger.keys) == ["trigger_key", "kind", "config_json"],
                  let triggerKey = trigger["trigger_key"],
                  let kind = trigger["kind"], Self.supportedTriggerKinds.contains(kind),
                  let configRaw = trigger["config_json"], configRaw.utf16.count <= 8192,
                  seenKinds.insert(kind).inserted, seenKeys.insert(triggerKey).inserted,
                  let configObj = try JSONSerialization.jsonObject(with: Data(configRaw.utf8)) as? RoutineObject
            else { throw RoutineError.invalidDefinition }
            orderKeys.append(kind)
            switch kind {
            case "manual":
                guard triggerKey == "manual" else { throw RoutineError.invalidDefinition }
                draft.manualTriggerExtra = try decodeExtraConfig(configObj, excluding: [])
            case "schedule":
                guard triggerKey == "schedule" else { throw RoutineError.invalidDefinition }
                draft.schedule = try decoder.decode(RoutineSchedule.self, from: Data(configRaw.utf8))
            default:
                guard triggerKey == kind, let triggerKind = RoutineTrigger.Kind(rawValue: kind),
                      let source = configObj[triggerKind == .api ? "actor_id" : "subject_id"] as? String
                else { throw RoutineError.invalidDefinition }
                let version: String?
                if let rawVersion = configObj["version_id"] {
                    guard let value = rawVersion as? String else { throw RoutineError.invalidDefinition }
                    version = value
                } else {
                    version = nil
                }
                let reserved: Set<String> = [triggerKind == .api ? "actor_id" : "subject_id", "version_id"]
                let extra = try decodeExtraConfig(configObj, excluding: reserved)
                if draft.triggers == nil { draft.triggers = [] }
                draft.triggers?.append(.init(kind: triggerKind, source: source, version: version, extraConfig: extra))
            }
        }
        guard seenKinds.contains("manual") else { throw RoutineError.invalidDefinition }
        var defaultOrder = ["manual"]
        if draft.schedule != nil { defaultOrder.append("schedule") }
        defaultOrder.append(contentsOf: (draft.triggers ?? []).map(\.kind.rawValue))
        if orderKeys != defaultOrder {
            draft.triggerOrder = orderKeys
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
        if let rawStarters = draft.manualTriggerExtra?["allowed_starters"] {
            guard case .array(let items) = rawStarters, items.count <= 32 else {
                throw RoutineError.invalidDefinition
            }
            var seen = Set<String>()
            for item in items {
                guard case .string(let npub) = item, NostrKeys.isValidNpub(npub), seen.insert(npub).inserted else {
                    throw RoutineError.invalidDefinition
                }
            }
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
                }),
                step.agent.map(NostrKeys.isValidNpub) ?? true
            else { throw RoutineError.invalidDefinition }
            if let extra = step.extraConfig {
                guard Set(extra.keys).isDisjoint(with: Self.reservedStepConfigKeys) else {
                    throw RoutineError.invalidDefinition
                }
            }
            if let source = step.extraConfig?["for_each"] {
                guard case .string(let path) = source,
                      step.dependencies.contains(String(path.prefix { $0 != "." })),
                      step.provider == nil, step.action == nil, step.functionSource == nil,
                      step.expectedData == nil else { throw RoutineError.invalidDefinition }
            }
            if let provider = step.provider {
                guard provider == "apple_on_device", step.permissions.isEmpty,
                      step.action == nil, step.functionSource == nil, step.expectedData == nil else {
                    throw RoutineError.invalidDefinition
                }
            }
            if let expectedData = step.expectedData {
                guard step.action == nil, step.functionSource == nil else {
                    throw RoutineError.invalidDefinition
                }
                try expectedData.validateDefinition()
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
            var fields: RoutineObject = [:]
            if let extra = step.extraConfig {
                for (k, v) in extra where !Self.reservedStepConfigKeys.contains(k) {
                    fields[k] = v.anyValue
                }
            }
            fields["agent"] = step.agent ?? agent
            fields["prompt"] = step.prompt
            fields["inputs"] = step.inputs
            if let source = step.functionSource {
                fields["runtime"] = "fx-v1"
                fields["sha256"] = FxProgram.digest(source)
            }
            if let provider = step.provider {
                fields["provider"] = provider
            }
            if let expectedData = step.expectedData {
                fields["expected_data"] = expectedData.toRoutineObject()
            }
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
                "step_key": step.key, "title": step.title,
                "kind": step.action?.kind.rawValue ?? (step.functionSource == nil ? "agent" : "function"),
                "depends_on": step.dependencies, "permissions": step.permissions,
                "config_json": config, "function_source": step.functionSource ?? "",
            ]
        }
        var triggerMap = [String: [String: String]]()
        let manualConfig: String
        if let extra = draft.manualTriggerExtra, !extra.isEmpty {
            manualConfig = try routineJSON(extra.mapValues(\.anyValue))
        } else {
            manualConfig = "{}"
        }
        guard manualConfig.utf16.count <= 8192 else { throw RoutineError.invalidDefinition }
        triggerMap["manual"] = ["trigger_key": "manual", "kind": "manual", "config_json": manualConfig]
        if let schedule = draft.schedule {
            let config = try routineJSON(schedule.configObject())
            guard config.utf16.count <= 8192 else { throw RoutineError.invalidDefinition }
            triggerMap["schedule"] = ["trigger_key": "schedule", "kind": "schedule", "config_json": config]
        }
        for trigger in draft.triggers ?? [] {
            let config = try routineJSON(trigger.configObject())
            guard config.utf16.count <= 8192 else { throw RoutineError.invalidDefinition }
            triggerMap[trigger.kind.rawValue] = [
                "trigger_key": trigger.kind.rawValue, "kind": trigger.kind.rawValue, "config_json": config,
            ]
        }
        var defaultOrder = ["manual"]
        if draft.schedule != nil { defaultOrder.append("schedule") }
        defaultOrder.append(contentsOf: (draft.triggers ?? []).map(\.kind.rawValue))
        let orderToEmit = draft.triggerOrder.flatMap { custom -> [String]? in
            Set(custom) == Set(defaultOrder) && custom.count == defaultOrder.count ? custom : nil
        } ?? defaultOrder
        let triggers = orderToEmit.compactMap { triggerMap[$0] }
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
                fields["state"] = "paused"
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
