import Foundation

public enum RoutineExpectedDataMode: String, Equatable, Sendable, CaseIterable {
  case fields
  case advanced
}

public enum RoutineExpectedFieldType: String, Equatable, Sendable, CaseIterable {
  case text
  case number
  case percentage
  case list

  public var displayName: String {
    switch self {
    case .text: return "Text"
    case .number: return "Number"
    case .percentage: return "Percentage"
    case .list: return "List"
    }
  }

  public var descriptionHint: String {
    switch self {
    case .text: return "Text"
    case .number: return "Number"
    case .percentage: return "Percentage (0–100)"
    case .list: return "List of text values"
    }
  }

  public var jsonSchema: CoreJSON {
    switch self {
    case .text:
      return .object(["type": .string("string")])
    case .number:
      return .object(["type": .string("number")])
    case .percentage:
      return .object([
        "type": .string("number"),
        "minimum": .integer(0),
        "maximum": .integer(100),
      ])
    case .list:
      return .object([
        "type": .string("array"),
        "items": .object(["type": .string("string")]),
      ])
    }
  }
}

public struct RoutineExpectedField: Equatable, Sendable, Identifiable {
  public let id: UUID
  public var key: String
  public var label: String
  public var type: RoutineExpectedFieldType
  public var required: Bool
  public var extra: [String: CoreJSON]

  public init(
    id: UUID = UUID(),
    key: String,
    label: String = "",
    type: RoutineExpectedFieldType = .text,
    required: Bool = true,
    extra: [String: CoreJSON] = [:]
  ) {
    self.id = id
    self.key = key
    self.label = label
    self.type = type
    self.required = required
    self.extra = extra
  }

  public var displayLabel: String {
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    let spaced = key.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = spaced.first else { return key }
    return first.uppercased() + spaced.dropFirst()
  }

  public static func deriveKey(from label: String) -> String {
    let lowered = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().map { ch -> Character in
      (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") ? ch : "_"
    }
    var cleaned = String(lowered).replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
    cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    if cleaned.isEmpty { return "" }
    if !(cleaned.first!.isLetter && cleaned.first!.isASCII) {
      cleaned = "field_" + cleaned
    }
    return String(cleaned.prefix(64))
  }

  public static func parse(_ json: CoreJSON) throws -> RoutineExpectedField {
    guard let obj = json.fields,
      let key = obj["key"]?.text,
      let typeRaw = obj["type"]?.text,
      let type = RoutineExpectedFieldType(rawValue: typeRaw)
    else { throw FreshCoreError("invalid_expected_data_field") }
    let label = obj["label"]?.text ?? ""
    let required = obj["required"]?.flag ?? true
    let known: Set<String> = ["key", "label", "type", "required"]
    let extra = obj.filter { !known.contains($0.key) }
    return RoutineExpectedField(
      key: key,
      label: label,
      type: type,
      required: required,
      extra: extra
    )
  }

  public func toCoreJSON() -> CoreJSON {
    var obj = extra
    obj["key"] = .string(key)
    let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedLabel.isEmpty {
      obj["label"] = .string(trimmedLabel)
    } else {
      obj.removeValue(forKey: "label")
    }
    obj["type"] = .string(type.rawValue)
    obj["required"] = .bool(required)
    return .object(obj)
  }
}

public struct RoutineExpectedData: Equatable, Sendable {
  public static let maxSchemaDepth = 32
  public static let supportedSchemaTypes: Set<String> = [
    "object", "array", "string", "number", "integer", "boolean", "null",
  ]
  public static let supportedSchemaKeywords: Set<String> = [
    "type", "required", "properties", "additionalProperties", "items",
    "minimum", "maximum", "minItems", "maxItems", "minLength", "maxLength", "enum",
  ]

  public var mode: RoutineExpectedDataMode
  public var fields: [RoutineExpectedField]
  public var schema: CoreJSON?
  public var validate: Bool
  public var repairAttempts: Int
  public var extra: [String: CoreJSON]

  public init(
    mode: RoutineExpectedDataMode = .fields,
    fields: [RoutineExpectedField] = [],
    schema: CoreJSON? = nil,
    validate: Bool = false,
    repairAttempts: Int? = nil,
    extra: [String: CoreJSON] = [:]
  ) {
    self.mode = mode
    self.fields = fields
    self.schema = schema
    self.validate = validate
    self.repairAttempts = repairAttempts ?? (validate ? 1 : 0)
    self.extra = extra
  }

  public static func derivedSchema(from fields: [RoutineExpectedField]) -> CoreJSON {
    var properties: [String: CoreJSON] = [:]
    var requiredKeys: [String] = []
    for field in fields {
      let k = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !k.isEmpty else { continue }
      properties[k] = field.type.jsonSchema
      if field.required && !requiredKeys.contains(k) {
        requiredKeys.append(k)
      }
    }
    var root: [String: CoreJSON] = [
      "type": .string("object"),
      "properties": .object(properties),
    ]
    if !requiredKeys.isEmpty {
      root["required"] = .array(requiredKeys.map(CoreJSON.string))
    }
    return .object(root)
  }

  public var effectiveSchema: CoreJSON? {
    switch mode {
    case .fields:
      guard !fields.isEmpty else { return nil }
      return Self.derivedSchema(from: fields)
    case .advanced:
      return schema
    }
  }

  public var effectiveRepairAttempts: Int {
    validate ? repairAttempts : 0
  }

  /// Infers flat fields from a simple JSON Schema object for non-destructive inspection.
  public static func inferredFields(from schema: CoreJSON?) -> [RoutineExpectedField] {
    guard let props = schema?["properties"]?.fields, !props.isEmpty else { return [] }
    let requiredSet = Set(schema?["required"]?.values?.compactMap(\.text) ?? [])
    return props.keys.sorted().map { key in
      let prop = props[key]
      let type: RoutineExpectedFieldType
      if prop?["type"]?.text == "array" {
        type = .list
      } else if prop?["type"]?.text == "number" || prop?["type"]?.text == "integer" {
        let minVal = prop?["minimum"]?.doubleValue
        let maxVal = prop?["maximum"]?.doubleValue
        type = (minVal == 0 && maxVal == 100) ? .percentage : .number
      } else {
        type = .text
      }
      let spaced = key.replacingOccurrences(of: "_", with: " ")
      let label = spaced.first.map { $0.uppercased() + spaced.dropFirst() } ?? key
      return RoutineExpectedField(
        key: key,
        label: label,
        type: type,
        required: requiredSet.contains(key)
      )
    }
  }

  /// True when an advanced schema contains nested structure or constraints that flat fields cannot losslessly represent.
  public var hasNestedOrCustomSchema: Bool {
    guard let schema else { return false }
    guard !fields.isEmpty else { return true }
    return schema != Self.derivedSchema(from: fields)
  }

  public static func parse(_ json: CoreJSON) throws -> RoutineExpectedData {
    guard let obj = json.fields else { throw FreshCoreError("invalid_expected_data") }
    guard obj["version"] == nil || obj["version"] == .integer(1) else { throw FreshCoreError("invalid_expected_data_version") }
    let modeRaw = obj["mode"]?.text ?? (obj["fields"] != nil ? "fields" : "advanced")
    guard let mode = RoutineExpectedDataMode(rawValue: modeRaw) else {
      throw FreshCoreError("invalid_expected_data_mode")
    }
    var fields: [RoutineExpectedField] = []
    if let rawFields = obj["fields"] {
      guard let arr = rawFields.values else { throw FreshCoreError("invalid_expected_data_fields") }
      fields = try arr.map(RoutineExpectedField.parse)
    }
    let schema: CoreJSON? = obj["schema"].flatMap { $0 == .null ? nil : $0 }
    let validate = obj["validate"]?.flag ?? false
    let repairAttempts: Int
    if let repair = obj["max_repair_attempts"] ?? obj["repair_attempts"] {
      guard let rawRepair = repair.number, (0...1).contains(rawRepair),
            obj["repair_attempts"] == nil || obj["repair_attempts"] == repair else {
        throw FreshCoreError("invalid_expected_data_repair_attempts")
      }
      repairAttempts = Int(rawRepair)
    } else {
      repairAttempts = validate ? 1 : 0
    }
    let known: Set<String> = ["mode", "fields", "schema", "validate", "version", "max_repair_attempts", "repair_attempts"]
    let extra = obj.filter { !known.contains($0.key) }
    return RoutineExpectedData(
      mode: mode,
      fields: fields,
      schema: schema,
      validate: validate,
      repairAttempts: repairAttempts,
      extra: extra
    )
  }

  public func toCoreJSON() -> CoreJSON {
    var obj = extra
    obj["version"] = .integer(1)
    obj["mode"] = .string(mode.rawValue)
    switch mode {
    case .fields:
      obj["fields"] = .array(fields.map { $0.toCoreJSON() })
      if !fields.isEmpty {
        obj["schema"] = Self.derivedSchema(from: fields)
      } else {
        obj.removeValue(forKey: "schema")
      }
    case .advanced:
      obj.removeValue(forKey: "fields")
      if let schema {
        obj["schema"] = schema
      } else {
        obj.removeValue(forKey: "schema")
      }
    }
    obj["validate"] = .bool(validate)
    if validate {
      obj["max_repair_attempts"] = .integer(Int64(repairAttempts))
    } else {
      obj.removeValue(forKey: "max_repair_attempts")
    }
    return .object(obj)
  }

  public static func validateSchemaSubset(_ schema: CoreJSON, depth: Int = 0, path: String = "$") -> [String] {
    var errors: [String] = []
    guard depth <= maxSchemaDepth else {
      return ["\(path): schema exceeds maximum nesting depth of \(maxSchemaDepth)."]
    }
    guard let obj = schema.fields else {
      return ["\(path): schema must be a JSON object."]
    }
    if depth == 0 {
      if obj.isEmpty {
        errors.append("Advanced schema must be a non-empty JSON Schema object.")
      }
      if let rootType = obj["type"]?.text, rootType != "object" {
        errors.append("Root schema type must be \"object\".")
      }
    }
    for key in obj.keys.sorted() where !supportedSchemaKeywords.contains(key) {
      errors.append("\(path): unsupported JSON Schema keyword '\(key)'.")
    }
    if let typeVal = obj["type"] {
      if let typeText = typeVal.text {
        if !supportedSchemaTypes.contains(typeText) {
          errors.append("\(path): unsupported schema type '\(typeText)'.")
        }
      } else if let arr = typeVal.values, !arr.isEmpty {
        for item in arr {
          if let t = item.text, supportedSchemaTypes.contains(t) { continue }
          errors.append("\(path): invalid entry in 'type' array.")
        }
      } else {
        errors.append("\(path): 'type' must be a supported JSON Schema type string.")
      }
    }
    if let req = obj["required"] {
      guard let arr = req.values, arr.allSatisfy({ $0.text != nil }) else {
        errors.append("\(path): 'required' must be an array of field names.")
        return errors
      }
      let names = arr.compactMap(\.text)
      if Set(names).count != names.count {
        errors.append("\(path): 'required' contains duplicate property names.")
      }
    }
    if let props = obj["properties"] {
      guard let map = props.fields else {
        errors.append("\(path): 'properties' must be an object mapping field names to schemas.")
        return errors
      }
      for key in map.keys.sorted() {
        if let sub = map[key] {
          errors.append(contentsOf: validateSchemaSubset(sub, depth: depth + 1, path: "\(path).properties.\(key)"))
        }
      }
    }
    if let addl = obj["additionalProperties"] {
      if addl.flag == nil {
        if addl.fields != nil {
          errors.append(contentsOf: validateSchemaSubset(addl, depth: depth + 1, path: "\(path).additionalProperties"))
        } else {
          errors.append("\(path): 'additionalProperties' must be a boolean or a schema object.")
        }
      }
    }
    if let items = obj["items"] {
      errors.append(contentsOf: validateSchemaSubset(items, depth: depth + 1, path: "\(path).items"))
    }
    if let minVal = obj["minimum"] {
      if minVal.doubleValue == nil { errors.append("\(path): 'minimum' must be a number.") }
    }
    if let maxVal = obj["maximum"] {
      if maxVal.doubleValue == nil { errors.append("\(path): 'maximum' must be a number.") }
    }
    if let lo = obj["minimum"]?.doubleValue, let hi = obj["maximum"]?.doubleValue, lo > hi {
      errors.append("\(path): 'minimum' (\(lo)) cannot exceed 'maximum' (\(hi)).")
    }
    for (minKey, maxKey) in [("minItems", "maxItems"), ("minLength", "maxLength")] {
      if let lo = obj[minKey] {
        guard let n = lo.number, n >= 0 else {
          errors.append("\(path): '\(minKey)' must be a non-negative integer.")
          continue
        }
        if let hi = obj[maxKey]?.number, n > hi {
          errors.append("\(path): '\(minKey)' (\(n)) cannot exceed '\(maxKey)' (\(hi)).")
        }
      }
      if let hi = obj[maxKey] {
        if hi.number == nil || (hi.number ?? -1) < 0 {
          errors.append("\(path): '\(maxKey)' must be a non-negative integer.")
        }
      }
    }
    if let enumVal = obj["enum"] {
      guard let arr = enumVal.values, !arr.isEmpty else {
        errors.append("\(path): 'enum' must be a non-empty array.")
        return errors
      }
    }
    return errors
  }

  public func validationIssues(
    stepKey: String,
    stepTitle: String,
    isAgentStep: Bool,
    provider: String?
  ) -> [RoutineValidationIssue] {
    var issues: [RoutineValidationIssue] = []
    let label = stepTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stepKey : stepTitle
    func err(_ suffix: String, _ message: String) {
      issues.append(RoutineValidationIssue(
        id: "step.expected_data.\(suffix).\(stepKey)",
        severity: .error,
        stepKey: stepKey,
        message: message
      ))
    }

    if !isAgentStep {
      err("kind", "Step '\(label)' cannot configure expected data unless it is an agent step.")
    }
    if provider == "apple_on_device" {
      err("provider", "Expected data uses the Ambulando CLI and is incompatible with Apple on-device steps ('\(label)').")
    }
    if !(0...1).contains(repairAttempts) {
      err("repair", "Step '\(label)' repair attempts must be 0 or 1.")
    }

    switch mode {
    case .fields:
      if fields.isEmpty {
        err("empty", "Add at least one variable to Expected Data on '\(label)', or turn Expected Data off.")
      }
      var seenKeys = Set<String>()
      for field in fields {
        let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty || !RoutineDefinition.isValidIdentifier(key) {
          err("field_key.\(field.id.uuidString)", "Give each expected variable on '\(label)' a valid lowercase identifier name.")
        } else if !seenKeys.insert(key).inserted {
          err("field_dup.\(key)", "Duplicate expected variable '\(key)' on '\(label)'.")
        }
      }
    case .advanced:
      guard let schema else {
        err("schema_missing", "Enter a valid JSON Schema object in Advanced mode on '\(label)'.")
        break
      }
      for (idx, msg) in Self.validateSchemaSubset(schema).enumerated() {
        err("schema.\(idx)", "Expected Data schema on '\(label)': \(msg)")
      }
    }
    return issues
  }

  public func summaryLines() -> [String] {
    switch mode {
    case .fields:
      return fields.compactMap { field in
        let key = field.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let req = field.required ? "" : " (optional)"
        return "\(field.displayLabel) (`\(key)`) — \(field.type.descriptionHint)\(req)"
      }
    case .advanced:
      guard let props = schema?["properties"]?.fields, !props.isEmpty else {
        return ["Custom JSON Schema object"]
      }
      let requiredSet = Set(schema?["required"]?.values?.compactMap(\.text) ?? [])
      return props.keys.sorted().map { key in
        let prop = props[key]
        let desc = Self.describeSchemaProperty(prop)
        let req = requiredSet.contains(key) ? "" : " (optional)"
        return "`\(key)` — \(desc)\(req)"
      }
    }
  }

  private static func describeSchemaProperty(_ schema: CoreJSON?) -> String {
    guard let schema else { return "value" }
    let t = schema["type"]?.text ?? "value"
    switch t {
    case "string":
      return "Text"
    case "number", "integer":
      if schema["minimum"]?.doubleValue == 0 && schema["maximum"]?.doubleValue == 100 {
        return "Percentage (0–100)"
      }
      return t == "integer" ? "Integer" : "Number"
    case "boolean":
      return "Boolean"
    case "array":
      let itemType = schema["items"]?["type"]?.text
      if itemType == "object" {
        if let itemProps = schema["items"]?["properties"]?.fields, !itemProps.isEmpty {
          return "List of objects {\(itemProps.keys.sorted().joined(separator: ", "))}"
        }
        return "List of objects"
      }
      if itemType == "string" { return "List of text values" }
      return itemType.map { "List of \($0)" } ?? "List"
    case "object":
      if let nested = schema["properties"]?.fields, !nested.isEmpty {
        return "Nested object {\(nested.keys.sorted().joined(separator: ", "))}"
      }
      return "Nested object"
    default:
      return t
    }
  }

  public static func promptConventionText(
    routineName: String,
    stepKey: String,
    expectedData: RoutineExpectedData?,
    upstreamDataSteps: [String]
  ) -> String? {
    guard expectedData != nil || !upstreamDataSteps.isEmpty else { return nil }
    let slug = routineName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "current-routine"
      : RoutineDefinition.sanitizeIdentifier(routineName, fallback: "routine")
    var lines: [String] = [
      "Routine   \(slug)",
      "Step      \(stepKey)",
      "",
      "You are executing step `\(stepKey)` in the current Routine.",
    ]
    if !upstreamDataSteps.isEmpty {
      lines.append("")
      lines.append("Read structured data from earlier steps with the Ambulando CLI:")
      for upstream in upstreamDataSteps {
        lines.append("  ambulando routines step-data get --step \(upstream)")
      }
    }
    if let expectedData {
      lines.append("")
      lines.append("Save your structured output using the Ambulando CLI:")
      lines.append("  ambulando routines step-data set --json-file <path>")
      let summary = expectedData.summaryLines()
      if !summary.isEmpty {
        lines.append("")
        lines.append("Expected variables:")
        for item in summary {
          lines.append("- \(item)")
        }
      }
      if expectedData.validate {
        lines.append("")
        if expectedData.repairAttempts > 0 {
          lines.append("Saved data is validated against this schema before the next step starts (1 corrective retry allowed).")
        } else {
          lines.append("Saved data is validated against this schema before the next step starts.")
        }
      }
      lines.append("")
      lines.append("Confirm the write succeeded, then respond normally once your data has been saved.")
    }
    return lines.joined(separator: "\n")
  }
}

// MARK: - Durable Step Data & Completion Summary Metadata

public struct RoutineStepDataRef: Equatable, Sendable {
  public let revision: Int64
  public let attemptId: String
  public let attemptNo: Int64
  public let dataSHA256: String
  public let sizeBytes: Int64
  public let storedInNStack: Bool
  public let historySHA256: String?

  public init(
    revision: Int64,
    attemptId: String,
    attemptNo: Int64,
    dataSHA256: String,
    sizeBytes: Int64,
    storedInNStack: Bool, historySHA256: String? = nil
  ) {
    self.revision = revision
    self.attemptId = attemptId
    self.attemptNo = attemptNo
    self.dataSHA256 = dataSHA256
    self.sizeBytes = sizeBytes
    self.storedInNStack = storedInNStack
    self.historySHA256 = historySHA256
  }

  public static func parse(_ json: CoreJSON?) -> RoutineStepDataRef? {
    guard let obj = json?.fields,
      let revision = PersonalInboxProtocol.flexibleInt64(obj["revision"]),
      let attemptId = obj["attempt_id"]?.text, !attemptId.isEmpty
    else { return nil }
    let attemptNo = PersonalInboxProtocol.flexibleInt64(obj["attempt_no"]) ?? 1
    let sha = obj["data_sha256"]?.text ?? ""
    let sizeBytes = PersonalInboxProtocol.flexibleInt64(obj["size_bytes"]) ?? 0
    let stored = obj["stored_in_nstack"]?.flag ?? true
    return RoutineStepDataRef(
      revision: revision,
      attemptId: attemptId,
      attemptNo: attemptNo,
      dataSHA256: sha,
      sizeBytes: sizeBytes,
      storedInNStack: stored, historySHA256: obj["history_sha256"]?.text
    )
  }
}

public struct RoutineStepValidationError: Equatable, Sendable, Identifiable {
  public var id: String { "\(path)|\(code)|\(message)" }
  public let path: String
  public let code: String
  public let message: String

  public init(path: String, code: String, message: String) {
    self.path = path
    self.code = code
    self.message = message
  }

  public static func parseList(_ json: CoreJSON?) -> [RoutineStepValidationError] {
    guard let values = json?.values else { return [] }
    return values.compactMap { entry in
      guard let message = entry["message"]?.text, !message.isEmpty else { return nil }
      return RoutineStepValidationError(
        path: entry["path"]?.text ?? "$",
        code: entry["code"]?.text ?? "validation_error",
        message: message
      )
    }
  }
}

public struct RoutineStepDataRecord: Equatable, Sendable, Identifiable {
  public var id: String { "\(stepKey):\(attemptId):\(revision)" }
  public let stepKey: String
  public let attemptId: String
  public let attemptNo: Int64?
  public let revision: Int64
  public let data: CoreJSON?
  public let dataSHA256: String?
  public let sizeBytes: Int64?
  public let createdAt: String?

  public init(
    stepKey: String,
    attemptId: String,
    attemptNo: Int64? = nil,
    revision: Int64,
    data: CoreJSON? = nil,
    dataSHA256: String? = nil,
    sizeBytes: Int64? = nil,
    createdAt: String? = nil
  ) {
    self.stepKey = stepKey
    self.attemptId = attemptId
    self.attemptNo = attemptNo
    self.revision = revision
    self.data = data
    self.dataSHA256 = dataSHA256
    self.sizeBytes = sizeBytes
    self.createdAt = createdAt
  }

  public static func parse(_ json: CoreJSON, defaultStepKey: String = "") -> RoutineStepDataRecord? {
    guard let obj = json.fields else { return nil }
    let stepKey = obj["step_key"]?.text ?? defaultStepKey
    let attemptId = obj["attempt_id"]?.text ?? ""
    let revision = PersonalInboxProtocol.flexibleInt64(obj["revision"])
    let data = obj["data"].flatMap { $0 == .null ? nil : $0 }
    guard !stepKey.isEmpty, (revision != nil || data != nil) else { return nil }
    return RoutineStepDataRecord(
      stepKey: stepKey,
      attemptId: attemptId,
      attemptNo: PersonalInboxProtocol.flexibleInt64(obj["attempt_no"]),
      revision: revision ?? 1,
      data: data,
      dataSHA256: obj["data_sha256"]?.text,
      sizeBytes: PersonalInboxProtocol.flexibleInt64(obj["size_bytes"]),
      createdAt: obj["created_at"]?.text ?? obj["updated_at"]?.text ?? obj["recorded_at"]?.text
    )
  }
}

public struct RoutineStepDataReadResult: Equatable, Sendable {
  public let current: RoutineStepDataRecord?
  public let history: [RoutineStepDataRecord]
  public let rawJSON: String

  public init(current: RoutineStepDataRecord?, history: [RoutineStepDataRecord], rawJSON: String) {
    self.current = current
    self.history = history
    self.rawJSON = rawJSON
  }

  public static func parse(stepKey: String, response: CoreJSON) -> RoutineStepDataReadResult {
    let raw = response.prettyPrinted()
    let historyItems = (response["history"]?.values ?? response["revisions"]?.values ?? [])
      .compactMap { RoutineStepDataRecord.parse($0, defaultStepKey: stepKey) }
    let candidate = response["step_data"] ?? response["record"] ?? response["latest"] ?? response
    let current = RoutineStepDataRecord.parse(candidate, defaultStepKey: stepKey)
      ?? historyItems.max(by: { $0.revision < $1.revision })
    return RoutineStepDataReadResult(current: current, history: historyItems, rawJSON: raw)
  }
}

// MARK: - CoreJSON Helpers

extension CoreJSON {
  public var doubleValue: Double? {
    switch self {
    case .integer(let i): return Double(i)
    case .decimal(let s): return Double(s)
    default: return nil
    }
  }

  public func prettyPrinted(indent: Int = 2) -> String {
    formatPretty(level: 0, indent: indent)
  }

  private func formatPretty(level: Int, indent: Int) -> String {
    let pad = String(repeating: " ", count: level * indent)
    let childPad = String(repeating: " ", count: (level + 1) * indent)
    switch self {
    case .object(let map):
      if map.isEmpty { return "{}" }
      let keys = map.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
      let body = keys.map { key in
        "\(childPad)\(NostrSerialization.quote(key)): \(map[key]!.formatPretty(level: level + 1, indent: indent))"
      }.joined(separator: ",\n")
      return "{\n\(body)\n\(pad)}"
    case .array(let items):
      if items.isEmpty { return "[]" }
      let simple = items.allSatisfy {
        switch $0 {
        case .string, .integer, .decimal, .bool, .null: return true
        case .object, .array: return false
        }
      }
      if simple && items.count <= 6 {
        let inline = items.map { $0.formatPretty(level: 0, indent: indent) }.joined(separator: ", ")
        if inline.count <= 72 { return "[\(inline)]" }
      }
      let body = items.map { "\(childPad)\($0.formatPretty(level: level + 1, indent: indent))" }.joined(separator: ",\n")
      return "[\n\(body)\n\(pad)]"
    case .string(let s):
      return NostrSerialization.quote(s)
    case .integer(let i):
      return String(i)
    case .decimal(let s):
      return s
    case .bool(let b):
      return b ? "true" : "false"
    case .null:
      return "null"
    }
  }
}
