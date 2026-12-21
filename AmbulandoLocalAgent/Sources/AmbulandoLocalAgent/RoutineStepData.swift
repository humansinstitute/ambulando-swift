import Foundation

/// Optional structured data contract configured on an agent Routine step (`step.config_json.expected_data`).
/// Shared across NStack editions (v6/v7), Ambulando CLI, Mac executor, and Ambulando clients.
struct RoutineExpectedData: Codable, Sendable, Equatable {
    enum Mode: String, Codable, Sendable {
        case fields
        case advanced
    }

    enum FieldType: String, Codable, Sendable, CaseIterable {
        case text
        case number
        case percentage
        case list
    }

    struct Field: Codable, Sendable, Equatable {
        let key: String
        let label: String?
        let type: FieldType
        let required: Bool?

        init(key: String, label: String? = nil, type: FieldType, required: Bool? = nil) {
            self.key = key
            self.label = label
            self.type = type
            self.required = required
        }

        var isRequired: Bool { required ?? true }

        var displayLabel: String {
            if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return label
            }
            return key
                .split(separator: "_")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
        }

        func toRoutineObject() -> RoutineObject {
            var out: RoutineObject = ["key": key, "type": type.rawValue]
            if let label { out["label"] = label }
            if let required { out["required"] = required }
            return out
        }
    }

    let version: Int?
    let mode: Mode
    let fields: [Field]?
    let schema: RoutineJSONValue?
    let validate: Bool?
    let max_repair_attempts: Int?
    let repair_attempts: Int?

    init(version: Int? = 1, mode: Mode, fields: [Field]? = nil, schema: RoutineJSONValue? = nil,
         validate: Bool? = nil, maxRepairAttempts: Int? = nil, repairAttempts: Int? = nil) {
        self.version = version
        self.mode = mode
        self.fields = fields
        self.schema = schema
        self.validate = validate
        self.max_repair_attempts = maxRepairAttempts
        self.repair_attempts = repairAttempts
    }

    var effectiveValidate: Bool { validate ?? false }
    var effectiveRepairAttempts: Int { max_repair_attempts ?? repair_attempts ?? (effectiveValidate ? 1 : 0) }

    static func deriveSchema(from fields: [Field]) -> RoutineJSONValue {
        var props: [String: RoutineJSONValue] = [:]
        var req: [RoutineJSONValue] = []
        for field in fields {
            switch field.type {
            case .text:
                props[field.key] = .object(["type": .string("string")])
            case .number:
                props[field.key] = .object(["type": .string("number")])
            case .percentage:
                props[field.key] = .object([
                    "type": .string("number"),
                    "minimum": .int(0),
                    "maximum": .int(100),
                ])
            case .list:
                props[field.key] = .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                ])
            }
            if field.isRequired {
                req.append(.string(field.key))
            }
        }
        var obj: [String: RoutineJSONValue] = [
            "type": .string("object"),
            "properties": .object(props),
        ]
        if !req.isEmpty {
            obj["required"] = .array(req)
        }
        return .object(obj)
    }

    func effectiveSchema() throws -> RoutineJSONValue {
        if let schema { return schema }
        guard let fields, !fields.isEmpty else { throw RoutineError.invalidDefinition }
        return Self.deriveSchema(from: fields)
    }

    func toRoutineObject() -> RoutineObject {
        var out: RoutineObject = ["mode": mode.rawValue]
        if let version { out["version"] = version }
        if let fields { out["fields"] = fields.map { $0.toRoutineObject() } }
        if let schema { out["schema"] = schema.anyValue }
        if let validate { out["validate"] = validate }
        if let max_repair_attempts { out["max_repair_attempts"] = max_repair_attempts }
        if let repair_attempts, max_repair_attempts == nil { out["repair_attempts"] = repair_attempts }
        return out
    }

    private static let allowedKeys: Set<String> = [
        "version", "mode", "fields", "schema", "validate", "max_repair_attempts", "repair_attempts",
    ]
    private static let allowedSchemaKeys: Set<String> = [
        "type", "properties", "required", "additionalProperties",
        "items", "minItems", "maxItems", "minLength", "maxLength", "enum", "minimum", "maximum",
    ]
    private static let validSchemaTypes: Set<String> = [
        "object", "array", "string", "number", "integer", "boolean", "null",
    ]

    static func validateSchemaNode(_ node: RoutineJSONValue, depth: Int = 0) throws {
        guard depth <= 16, case .object(let obj) = node else { throw RoutineError.invalidDefinition }
        guard Set(obj.keys).isSubset(of: allowedSchemaKeys) else { throw RoutineError.invalidDefinition }
        guard case .string(let typeName) = obj["type"], validSchemaTypes.contains(typeName) else {
            throw RoutineError.invalidDefinition
        }
        switch typeName {
        case "object":
            if let rawProps = obj["properties"] {
                guard case .object(let props) = rawProps else { throw RoutineError.invalidDefinition }
                for (k, v) in props {
                    guard !k.isEmpty, k.count <= 128, !k.utf8.contains(0) else { throw RoutineError.invalidDefinition }
                    try validateSchemaNode(v, depth: depth + 1)
                }
            }
            if let rawReq = obj["required"] {
                guard case .array(let arr) = rawReq else { throw RoutineError.invalidDefinition }
                var seen = Set<String>()
                for item in arr {
                    guard case .string(let name) = item, !name.isEmpty, seen.insert(name).inserted else {
                        throw RoutineError.invalidDefinition
                    }
                }
            }
            if let rawAdd = obj["additionalProperties"] {
                guard case .bool = rawAdd else { throw RoutineError.invalidDefinition }
            }
        case "array":
            if let items = obj["items"] { try validateSchemaNode(items, depth: depth + 1) }
            if case .int(let low) = obj["minItems"], case .int(let high) = obj["maxItems"], low > high {
                throw RoutineError.invalidDefinition
            }
            if let minItems = obj["minItems"] {
                guard case .int(let n) = minItems, n >= 0 else { throw RoutineError.invalidDefinition }
            }
            if let maxItems = obj["maxItems"] {
                guard case .int(let n) = maxItems, n >= 0 else { throw RoutineError.invalidDefinition }
            }
        case "string":
            if case .int(let low) = obj["minLength"], case .int(let high) = obj["maxLength"], low > high {
                throw RoutineError.invalidDefinition
            }
            if let minLen = obj["minLength"] {
                guard case .int(let n) = minLen, n >= 0 else { throw RoutineError.invalidDefinition }
            }
            if let maxLen = obj["maxLength"] {
                guard case .int(let n) = maxLen, n >= 0 else { throw RoutineError.invalidDefinition }
            }
            if let rawEnum = obj["enum"] {
                guard case .array(let vals) = rawEnum, !vals.isEmpty,
                      vals.allSatisfy({ if case .string = $0 { return true }; return false })
                else { throw RoutineError.invalidDefinition }
            }
        case "number", "integer":
            let minVal: Double? = switch obj["minimum"] {
            case .int(let i): Double(i)
            case .double(let d): d
            case nil: nil
            default: throw RoutineError.invalidDefinition
            }
            let maxVal: Double? = switch obj["maximum"] {
            case .int(let i): Double(i)
            case .double(let d): d
            case nil: nil
            default: throw RoutineError.invalidDefinition
            }
            if let minVal, let maxVal, minVal > maxVal { throw RoutineError.invalidDefinition }
        default:
            break
        }
    }

    func validateDefinition() throws {
        if let version {
            guard version == 1 else { throw RoutineError.invalidDefinition }
        }
        if let fields {
            guard fields.count <= 64 else { throw RoutineError.invalidDefinition }
            var seen = Set<String>()
            for f in fields {
                guard f.key.wholeMatch(of: /[a-z][a-z0-9_]{0,63}/) != nil, seen.insert(f.key).inserted else {
                    throw RoutineError.invalidDefinition
                }
                if let label = f.label {
                    guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          label.count <= 80, !label.utf8.contains(0) else {
                        throw RoutineError.invalidDefinition
                    }
                }
            }
        }
        if mode == .fields {
            guard let fields, !fields.isEmpty else { throw RoutineError.invalidDefinition }
        }
        if let schema {
            try Self.validateSchemaNode(schema)
        } else if mode == .advanced {
            throw RoutineError.invalidDefinition
        }
        if let maxRepair = max_repair_attempts, let legacyRepair = repair_attempts, maxRepair != legacyRepair {
            throw RoutineError.invalidDefinition
        }
        if let repair = max_repair_attempts ?? repair_attempts {
            guard repair == 0 || repair == 1 else { throw RoutineError.invalidDefinition }
        }
    }

    static func parse(from raw: Any) throws -> RoutineExpectedData {
        guard let obj = raw as? RoutineObject, Set(obj.keys).isSubset(of: allowedKeys) else {
            throw RoutineError.invalidDefinition
        }
        let version: Int?
        if let rawVersion = obj["version"] {
            guard let n = rawVersion as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let exact = Int(exactly: n.doubleValue) else {
                throw RoutineError.invalidDefinition
            }
            version = exact
        } else {
            version = nil
        }
        let mode: Mode
        if let modeRaw = obj["mode"] {
            guard let modeStr = modeRaw as? String, let parsed = Mode(rawValue: modeStr) else {
                throw RoutineError.invalidDefinition
            }
            mode = parsed
        } else {
            mode = obj["fields"] != nil ? .fields : .advanced
        }
        var parsedFields: [Field]?
        if let rawFields = obj["fields"] {
            guard let list = rawFields as? [RoutineObject] else { throw RoutineError.invalidDefinition }
            parsedFields = try list.map { item in
                guard Set(item.keys).isSubset(of: ["key", "label", "type", "required"]),
                      let key = item["key"] as? String,
                      let typeStr = item["type"] as? String,
                      let type = FieldType(rawValue: typeStr)
                else { throw RoutineError.invalidDefinition }
                let label: String?
                if let rawLabel = item["label"] {
                    guard let s = rawLabel as? String else { throw RoutineError.invalidDefinition }
                    label = s
                } else {
                    label = nil
                }
                let req: Bool?
                if let rawReq = item["required"] {
                    guard let n = rawReq as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                        throw RoutineError.invalidDefinition
                    }
                    req = n.boolValue
                } else {
                    req = nil
                }
                return Field(key: key, label: label, type: type, required: req)
            }
        }
        let parsedSchema: RoutineJSONValue?
        if let rawSchema = obj["schema"] {
            parsedSchema = try RoutineJSONValue(any: rawSchema)
        } else {
            parsedSchema = nil
        }
        let validate: Bool?
        if let rawVal = obj["validate"] {
            guard let n = rawVal as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                throw RoutineError.invalidDefinition
            }
            validate = n.boolValue
        } else {
            validate = nil
        }
        func parseIntField(_ rawVal: Any?) throws -> Int? {
            guard let rawVal else { return nil }
            guard let n = rawVal as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let exact = Int(exactly: n.doubleValue) else {
                throw RoutineError.invalidDefinition
            }
            return exact
        }
        let maxRepair = try parseIntField(obj["max_repair_attempts"])
        let legacyRepair = try parseIntField(obj["repair_attempts"])
        let value = RoutineExpectedData(version: version, mode: mode, fields: parsedFields, schema: parsedSchema,
                                        validate: validate, maxRepairAttempts: maxRepair, repairAttempts: legacyRepair)
        try value.validateDefinition()
        return value
    }
}

public struct RoutineStepValidationError: Codable, Sendable, Equatable {
    public let path: String
    public let code: String
    public let message: String

    public init(path: String, code: String, message: String) {
        self.path = path
        self.code = code
        self.message = message
    }

    func toRoutineObject() -> RoutineObject {
        ["path": path, "code": code, "message": message]
    }
}

enum RoutineSchemaValidator {
    static func validate(data: Any?, against expected: RoutineExpectedData) throws -> [RoutineStepValidationError] {
        let schema = try expected.effectiveSchema()
        guard let data else {
            return [RoutineStepValidationError(
                path: "$",
                code: "missing_step_data",
                message: "No structured step data was saved via the Ambulando CLI."
            )]
        }
        var errors: [RoutineStepValidationError] = []
        validateValue(data, schema: schema, path: "$", errors: &errors)
        return errors
    }

    private static func doubleValue(_ node: RoutineJSONValue?) -> Double? {
        switch node {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }

    private static func isBool(_ value: Any) -> Bool {
        if let n = value as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID()
        }
        return value is Bool
    }

    private static func asNumber(_ value: Any) -> Double? {
        guard !isBool(value), let n = value as? NSNumber else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    private static func validateValue(_ value: Any, schema: RoutineJSONValue, path: String,
                                      errors: inout [RoutineStepValidationError]) {
        guard case .object(let spec) = schema, case .string(let typeName) = spec["type"] else { return }
        switch typeName {
        case "null":
            if !(value is NSNull) {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected null."))
            }
        case "boolean":
            if !isBool(value) {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected a boolean."))
            }
        case "string":
            guard let text = value as? String else {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected a text string."))
                return
            }
            if case .int(let minLen) = spec["minLength"], text.count < Int(minLen) {
                errors.append(.init(path: path, code: "min_length", message: "Expected at least \(minLen) characters."))
            }
            if case .int(let maxLen) = spec["maxLength"], text.count > Int(maxLen) {
                errors.append(.init(path: path, code: "max_length", message: "Expected at most \(maxLen) characters."))
            }
            if case .array(let allowed) = spec["enum"] {
                let strings = allowed.compactMap { item -> String? in
                    if case .string(let s) = item { return s }
                    return nil
                }
                if !strings.contains(text) {
                    errors.append(.init(path: path, code: "enum", message: "Expected one of: \(strings.joined(separator: ", "))."))
                }
            }
        case "number", "integer":
            guard let num = asNumber(value) else {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected a \(typeName)."))
                return
            }
            if typeName == "integer" && floor(num) != num {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected an integer."))
                return
            }
            if let min = doubleValue(spec["minimum"]), num < min {
                errors.append(.init(path: path, code: "minimum", message: "Expected value >= \(formatNum(min)), got \(formatNum(num))."))
            }
            if let max = doubleValue(spec["maximum"]), num > max {
                errors.append(.init(path: path, code: "maximum", message: "Expected value <= \(formatNum(max)), got \(formatNum(num))."))
            }
        case "array":
            guard let arr = value as? [Any] else {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected a list (JSON array)."))
                return
            }
            if case .int(let minItems) = spec["minItems"], arr.count < Int(minItems) {
                errors.append(.init(path: path, code: "min_items", message: "Expected at least \(minItems) items."))
            }
            if case .int(let maxItems) = spec["maxItems"], arr.count > Int(maxItems) {
                errors.append(.init(path: path, code: "max_items", message: "Expected at most \(maxItems) items."))
            }
            if let itemSchema = spec["items"] {
                for (idx, item) in arr.enumerated() {
                    validateValue(item, schema: itemSchema, path: "\(path)[\(idx)]", errors: &errors)
                }
            }
        case "object":
            guard let obj = value as? RoutineObject else {
                errors.append(.init(path: path, code: "type_mismatch", message: "Expected a JSON object."))
                return
            }
            let propSchemas: [String: RoutineJSONValue]
            if case .object(let props) = spec["properties"] {
                propSchemas = props
            } else {
                propSchemas = [:]
            }
            if case .array(let req) = spec["required"] {
                for item in req {
                    guard case .string(let key) = item else { continue }
                    if obj[key] == nil {
                        errors.append(.init(path: "\(path).\(key)", code: "required", message: "Missing required field '\(key)'."))
                    }
                }
            }
            for key in obj.keys.sorted() {
                if let subSchema = propSchemas[key] {
                    validateValue(obj[key]!, schema: subSchema, path: "\(path).\(key)", errors: &errors)
                } else if case .bool(false) = spec["additionalProperties"] {
                    errors.append(.init(path: "\(path).\(key)", code: "additional_property", message: "Unexpected property '\(key)'."))
                }
            }
        default:
            break
        }
    }

    private static func formatNum(_ v: Double) -> String {
        floor(v) == v && abs(v) < 1e15 ? String(Int64(v)) : String(v)
    }
}

public struct RoutineStepDataAttempt: Sendable, Equatable {
    public let attemptID: String
    public let attemptNo: Int
    public let stepKey: String
    public let agentNpub: String
    public let upstreamSteps: [String]
    public let state: String
    public let repairOnly: Bool
    public let currentRevision: Int
}

public struct RoutineStepDataRecord: Sendable, Equatable {
    public let found: Bool
    public let revision: Int
    public let attemptID: String?
    public let attemptNo: Int?
    public let attemptState: String?
    public let writerNpub: String?
    public let data: Data
    public let dataSHA256: String?
    public let sizeBytes: Int
    public let recordedAt: String?

    var historySHA256: String? = nil

    var ref: RoutineStepDataRef? {
        guard found, revision > 0, let attemptID, let attemptNo, let dataSHA256 else { return nil }
        return RoutineStepDataRef(
            revision: revision,
            attemptID: attemptID,
            attemptNo: attemptNo,
            dataSHA256: dataSHA256,
            sizeBytes: sizeBytes,
            storedInNStack: true, historySHA256: historySHA256
        )
    }
}

public struct RoutineStepDataRef: Codable, Sendable, Equatable {
    public let revision: Int
    public let attemptID: String
    public let attemptNo: Int
    public let dataSHA256: String
    public let sizeBytes: Int
    public let storedInNStack: Bool

    var historySHA256: String? = nil

    func toRoutineObject() -> RoutineObject {
        var result: RoutineObject = [
            "revision": revision,
            "attempt_id": attemptID,
            "attempt_no": attemptNo,
            "data_sha256": dataSHA256,
            "size_bytes": sizeBytes,
            "stored_in_nstack": storedInNStack,
        ]
        result["history_sha256"] = historySHA256
        return result
    }
}

/// Abstracts occurrence-scoped step-data operations through the trusted host
/// so both the real Mac executor and unit/integration fixtures share one contract.
protocol RoutineStepDataClient: Sendable {
    func exchangeStepData(_ request: Data, writer: String) async throws -> Data
    func openAttempt(occurrence: String, stepKey: String, agentNpub: String,
                     upstreamSteps: [String], repairOnly: Bool) async throws -> RoutineStepDataAttempt
    func closeAttempt(occurrence: String, stepKey: String, attemptID: String, state: String) async throws
    func readStepData(occurrence: String, stepKey: String) async throws -> RoutineStepDataRecord
}

enum RoutinePromptConvention {
    static func renderExecutionContext(
        routineID: String,
        occurrenceID: String,
        stepKey: String,
        attemptNo: Int,
        upstreamSteps: [String],
        expectedData: RoutineExpectedData?
    ) -> String {
        var lines: [String] = [
            "# Routine execution context (read only)",
            "- Routine: `\(routineID)`",
            "- Run: `\(occurrenceID)`",
            "- Step: `\(stepKey)` (attempt \(attemptNo))",
        ]
        if !upstreamSteps.isEmpty {
            lines.append("")
            lines.append("Read saved structured data from preceding steps using the Ambulando CLI:")
            for up in upstreamSteps {
                lines.append("- `ambulando routines step-data get --step \(up) --json`")
            }
        }
        if let expectedData {
            lines.append("")
            lines.append("Save your structured output for this step using the Ambulando CLI (write a JSON file, then save it):")
            lines.append("`ambulando routines step-data set --json-file <path> --json`")
            if let fields = expectedData.fields, !fields.isEmpty, expectedData.mode == .fields {
                lines.append("")
                lines.append("Expected variables:")
                for f in fields {
                    let typeDesc: String = switch f.type {
                    case .text: "Text (string)"
                    case .number: "Number"
                    case .percentage: "Percentage (number from 0 to 100)"
                    case .list: "List of text values"
                    }
                    let reqNote = f.isRequired ? "" : " (optional)"
                    lines.append("- \(f.displayLabel) (`\(f.key)`) — \(typeDesc)\(reqNote)")
                }
            }
            if let schema = try? expectedData.effectiveSchema(),
               let encoded = try? routineJSON(schema.anyValue) {
                lines.append("")
                lines.append("Expected JSON schema:")
                lines.append("```json")
                lines.append(encoded)
                lines.append("```")
            }
            lines.append("")
            lines.append("Confirm the Ambulando CLI write succeeded, then respond normally in prose.")
        } else {
            lines.append("")
            lines.append("If this step produces structured JSON output, you may save it with:")
            lines.append("`ambulando routines step-data set --json-file <path> --json`")
            lines.append("Respond normally in prose once finished.")
        }
        return lines.joined(separator: "\n")
    }

    static func renderRepairPrompt(
        stepKey: String,
        previousProse: String?,
        previousSavedData: Data?,
        errors: [RoutineStepValidationError],
        expectedData: RoutineExpectedData
    ) -> String {
        var lines: [String] = [
            "# Routine step data repair (restricted)",
            "Validation failed for step `\(stepKey)`. Fix ONLY the saved structured data using the Ambulando CLI and do not perform any other write actions.",
            "",
            "Validation errors:",
        ]
        for err in errors {
            lines.append("- `\(err.path)` [\(err.code)]: \(err.message)")
        }
        if let previousSavedData, let raw = String(data: previousSavedData, encoding: .utf8),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, raw != "null" {
            lines.append("")
            lines.append("Previous saved data:")
            lines.append("```json")
            lines.append(String(raw.prefix(8000)))
            lines.append("```")
        }
        if let previousProse, !previousProse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append("Previous response:")
            lines.append(String(previousProse.prefix(4000)))
        }
        if let schema = try? expectedData.effectiveSchema(),
           let encoded = try? routineJSON(schema.anyValue) {
            lines.append("")
            lines.append("Required JSON schema:")
            lines.append("```json")
            lines.append(encoded)
            lines.append("```")
        }
        lines.append("")
        lines.append("Save the corrected complete JSON object with:")
        lines.append("`ambulando routines step-data set --json-file <path> --json`")
        lines.append("Confirm the write succeeded and reply briefly.")
        return lines.joined(separator: "\n")
    }
}
