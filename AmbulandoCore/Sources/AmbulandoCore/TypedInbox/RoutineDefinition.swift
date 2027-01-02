import RoutineStorage
import Foundation

public struct RoutineScheduleConfig: Equatable, Sendable {
  public var timezone: String
  public var weekdays: [Int]
  public var hour: Int
  public var minute: Int
  public var missed: String
  public var runs: Int
  public var extraConfig: [String: CoreJSON]

  public init(
    timezone: String = TimeZone.current.identifier,
    weekdays: [Int] = [1, 2, 3, 4, 5, 6, 7],
    hour: Int = 6,
    minute: Int = 0,
    missed: String = "catch_up_once",
    runs: Int = 1,
    extraConfig: [String: CoreJSON] = [:]
  ) {
    self.timezone = timezone
    self.weekdays = weekdays
    self.hour = hour
    self.minute = minute
    self.missed = missed
    self.runs = runs
    self.extraConfig = extraConfig
  }

  public static func defaultDaily(timezone: String = TimeZone.current.identifier) -> RoutineScheduleConfig {
    let validZone = TimeZone.knownTimeZoneIdentifiers.contains(timezone) ? timezone : "UTC"
    return RoutineScheduleConfig(timezone: validZone, weekdays: [1, 2, 3, 4, 5, 6, 7], hour: 6, minute: 0)
  }

  public static func parse(configJSON: String) throws -> RoutineScheduleConfig {
    guard let obj = try CoreJSON.parse(Data(configJSON.utf8)).fields,
      let tz = obj["timezone"]?.text,
      let rawDays = obj["weekdays"]?.values,
      let h = obj["hour"]?.number,
      let m = obj["minute"]?.number
    else { throw FreshCoreError("invalid_schedule_config") }
    let days = rawDays.compactMap { $0.number.map(Int.init) }
    guard days.count == rawDays.count else { throw FreshCoreError("invalid_schedule_config") }
    let missed = obj["missed"]?.text ?? "catch_up_once"
    let runs = obj["runs"]?.number.map(Int.init) ?? 1
    let known: Set<String> = ["timezone", "weekdays", "hour", "minute", "missed", "runs"]
    let extra = obj.filter { !known.contains($0.key) }
    return RoutineScheduleConfig(
      timezone: tz, weekdays: days, hour: Int(h), minute: Int(m),
      missed: missed, runs: runs, extraConfig: extra
    )
  }

  public func canonicalConfigJSON() throws -> String {
    var fields = extraConfig
    fields["timezone"] = .string(timezone)
    fields["weekdays"] = .array(weekdays.sorted().map { .integer(Int64($0)) })
    fields["hour"] = .integer(Int64(hour))
    fields["minute"] = .integer(Int64(minute))
    fields["missed"] = .string(missed)
    fields["runs"] = .integer(Int64(runs))
    return String(decoding: try CoreJSON.object(fields).canonicalData(), as: UTF8.self)
  }

  public var formattedTime: String {
    let h12 = hour % 12 == 0 ? 12 : hour % 12
    let meridiem = hour < 12 ? "am" : "pm"
    return String(format: "%d:%02d %@", h12, minute, meridiem)
  }

  public var formattedWeekdays: String {
    let sorted = Set(weekdays).sorted()
    if sorted == [1, 2, 3, 4, 5, 6, 7] { return "Every day" }
    if sorted == [1, 2, 3, 4, 5] { return "Weekdays" }
    if sorted == [6, 7] { return "Weekends" }
    let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    return sorted.compactMap { (1...7).contains($0) ? names[$0 - 1] : nil }.joined(separator: ", ")
  }

  private func minutes(_ key: String) -> Int? {
    guard let raw = extraConfig[key] else { return nil }
    guard case .integer(let n) = raw else { return -1 }
    return Int(n)
  }

  public var intervalMinutes: Int? {
    get { minutes("interval_minutes") }
    set { extraConfig["interval_minutes"] = newValue.map { .integer(Int64($0)) } }
  }

  public var endMinute: Int? {
    get { minutes("end_minute") }
    set { extraConfig["end_minute"] = newValue.map { .integer(Int64($0)) } }
  }

  public var slots: RoutineSlots? {
    RoutineSlots(timezone: timezone, weekdays: weekdays, hour: hour, minute: minute,
                 interval: intervalMinutes, end: endMinute)
  }

  public func upcoming(after date: Date) -> [Date] {
    guard let slots else { return [] }
    var result: [Date] = []
    while result.count < 3, let next = slots.occurrence(after: result.last ?? date) {
      result.append(next)
    }
    return result
  }

  public var displaySummary: String {
    if let intervalMinutes {
      let end = endMinute.map { String(format: " through %02d:%02d", $0 / 60, $0 % 60) } ?? " until midnight"
      return "Every \(intervalMinutes) minutes · \(formattedWeekdays) from \(formattedTime)\(end) · \(timezone)"
    }
    return "\(formattedWeekdays) at \(formattedTime) · \(timezone)"
  }
}

public struct RoutineRawTrigger: Equatable, Sendable, Identifiable {
  public let id: UUID
  public var triggerKey: String
  public var kind: String
  public var configJSON: String

  public init(id: UUID = UUID(), triggerKey: String, kind: String, configJSON: String) {
    self.id = id
    self.triggerKey = triggerKey
    self.kind = kind
    self.configJSON = configJSON
  }
}

public struct RoutineStepDraft: Equatable, Sendable, Identifiable {
  public let id: UUID
  public var stepKey: String
  public var title: String
  public var kind: String
  public var agentNpub: String
  public var prompt: String
  public var dependsOn: [String]
  public var inputs: [String: String]
  public var permissions: [String]
  public var functionSource: String
  public var expectedData: RoutineExpectedData?
  public var extraConfig: [String: CoreJSON]

  public init(
    id: UUID = UUID(),
    stepKey: String,
    title: String,
    kind: String = "agent",
    agentNpub: String = "",
    prompt: String = "",
    dependsOn: [String] = [],
    inputs: [String: String] = [:],
    permissions: [String] = [],
    functionSource: String = "",
    expectedData: RoutineExpectedData? = nil,
    extraConfig: [String: CoreJSON] = [:]
  ) {
    self.id = id
    self.stepKey = stepKey
    self.title = title
    self.kind = kind
    self.agentNpub = agentNpub
    self.prompt = prompt
    self.dependsOn = dependsOn
    self.inputs = inputs
    self.permissions = permissions
    self.functionSource = functionSource
    self.expectedData = expectedData
    self.extraConfig = extraConfig
  }

  public var finalReplySources: [String] {
    var ordered: [String] = []
    for dep in dependsOn where inputs.values.contains("\(dep).result") {
      if !ordered.contains(dep) { ordered.append(dep) }
    }
    for value in inputs.values.sorted() where value.hasSuffix(".result") {
      let source = String(value.dropLast(".result".count))
      if !source.isEmpty && source != "input" && !ordered.contains(source) {
        ordered.append(source)
      }
    }
    return ordered
  }

  public func isReceivingFinalReply(from upstreamKey: String) -> Bool {
    inputs.values.contains("\(upstreamKey).result")
  }

  public func inputKeyForFinalReply(from upstreamKey: String) -> String? {
    inputs.first(where: { $0.value == "\(upstreamKey).result" })?.key
  }

  public mutating func setFinalReply(from upstreamKey: String, enabled: Bool) {
    let token = "\(upstreamKey).result"
    if enabled {
      if !dependsOn.contains(upstreamKey) { dependsOn.append(upstreamKey) }
      if !inputs.values.contains(token) {
        let baseKey: String
        if inputs["final_reply"] == nil && !inputs.values.contains(where: { $0.hasSuffix(".result") }) {
          baseKey = "final_reply"
        } else {
          let sanitized = RoutineDefinition.sanitizeIdentifier("\(upstreamKey)_reply", fallback: "reply")
          baseKey = sanitized
        }
        var candidate = baseKey
        var suffix = 2
        while inputs[candidate] != nil {
          candidate = RoutineDefinition.sanitizeIdentifier("\(baseKey)_\(suffix)", fallback: "reply_\(suffix)")
          suffix += 1
        }
        inputs[candidate] = token
      }
    } else {
      for (key, value) in inputs where value == token {
        inputs.removeValue(forKey: key)
      }
      let stillReferenced = inputs.values.contains { $0.hasPrefix("\(upstreamKey).") }
      if !stillReferenced && !iterationSource.hasPrefix(upstreamKey + ".") && iterationSource != upstreamKey {
        dependsOn.removeAll { $0 == upstreamKey }
      }
    }
  }

  public func isReceivingRoutineInput(_ key: String) -> Bool {
    inputs.values.contains("input.\(key)")
  }

  public mutating func setRoutineInput(_ key: String, enabled: Bool) {
    let token = "input.\(key)"
    if enabled {
      if !inputs.values.contains(token) {
        let baseKey = RoutineDefinition.isValidIdentifier(key)
          ? key
          : RoutineDefinition.sanitizeIdentifier("input_\(key)", fallback: "input_val")
        var candidate = baseKey
        var suffix = 2
        while inputs[candidate] != nil {
          candidate = RoutineDefinition.sanitizeIdentifier("\(baseKey)_\(suffix)", fallback: "input_\(suffix)")
          suffix += 1
        }
        inputs[candidate] = token
      }
    } else {
      for (inputKey, value) in inputs where value == token {
        inputs.removeValue(forKey: inputKey)
      }
    }
  }

  public var listSources: [String] {
    let schema = expectedData?.effectiveSchema?.fields
    if schema?["type"]?.text == "array" { return [stepKey] }
    return (schema?["properties"]?.fields ?? [:]).compactMap { name, value in
      value.fields?["type"]?.text == "array" ? stepKey + "." + name : nil
    }.sorted()
  }

  public var iterationSource: String {
    get { extraConfig["for_each"]?.text ?? "" }
    set {
      let previous = iterationSource.split(separator: ".").first.map(String.init)
      extraConfig["for_each"] = newValue.isEmpty ? nil : .string(newValue)
      if let previous, !inputs.values.contains(where: { $0.hasPrefix(previous + ".") }) {
        dependsOn.removeAll { $0 == previous }
      }
      if let source = newValue.split(separator: ".").first.map(String.init), !dependsOn.contains(source) {
        dependsOn.append(source)
      }
    }
  }

  public func canonicalConfigJSON() throws -> String {
    var fields = extraConfig
    if !agentNpub.isEmpty || kind == "agent" {
      fields["agent"] = .string(agentNpub)
    }
    fields["prompt"] = .string(prompt)
    fields["inputs"] = .object(inputs.mapValues(CoreJSON.string))
    if let expectedData {
      fields["expected_data"] = expectedData.toCoreJSON()
    }
    return String(decoding: try CoreJSON.object(fields).canonicalData(), as: UTF8.self)
  }
}

public struct RoutineValidationIssue: Equatable, Sendable, Identifiable {
  public enum Severity: String, Sendable { case error, warning }
  public let id: String
  public let severity: Severity
  public let stepKey: String?
  public let message: String

  public init(id: String, severity: Severity, stepKey: String? = nil, message: String) {
    self.id = id
    self.severity = severity
    self.stepKey = stepKey
    self.message = message
  }
}

public struct RoutineFlowWave: Equatable, Sendable, Identifiable {
  public let id: Int
  public let steps: [RoutineStepDraft]

  public func badge(for index: Int) -> String {
    if steps.count <= 1 { return "\(id + 1)" }
    let scalar = UnicodeScalar(65 + (index % 26))!
    return "\(id + 1)\(Character(scalar))"
  }
}

public struct RoutineResolvedInput: Equatable, Sendable, Identifiable {
  public let id: String
  public let inputKey: String
  public let sourceToken: String
  public let friendlySource: String
  public let sampleText: String
}

public struct RoutineStepPreview: Equatable, Sendable, Identifiable {
  public var id: String { stepKey }
  public let waveIndex: Int
  public let badge: String
  public let stepKey: String
  public let title: String
  public let kind: String
  public let agentLabel: String
  public let isParallel: Bool
  public let isJoin: Bool
  public let dependsOn: [String]
  public let resolvedInputs: [RoutineResolvedInput]
  public let prompt: String
  public let renderedPrompt: String
  public let expectedData: RoutineExpectedData?
  public let upstreamDataSteps: [String]
  public let cliInstructionPreview: String?
  public let generatedSchemaJSON: String?
}

public struct CompiledRoutine: Sendable, Equatable {
  public let routineId: String
  public let versionId: String
  public let versionNo: Int
  public let proposed: Bool
  public let payload: CoreJSON
  public let definitionSHA256: String
  public let permissionsSHA256: String
  public let primaryAgent: String
  public let stepAgents: [String]
  public let ops: [TypedRowOp]
}

public struct RoutineSaveReceipt: Sendable, Equatable {
  public let routineId: String
  public let versionId: String
  public let versionNo: Int
  public let state: String
  public let digest: String
  public let reference: String
}

public struct RoutineDefinition: Equatable, Sendable {
  public static let supportedStepKinds: Set<String> = [
    "agent", "function", "document", "html_artefact", "napplet", "file_data", "trigger_routine",
  ]
  public static let supportedTriggerKinds: Set<String> = [
    "manual", "schedule", "nstack_event", "api", "routine",
  ]
  public static let supportedMissedPolicies: Set<String> = [
    "catch_up_once", "skip", "catch_up_all",
  ]
  public static let supportedInputFields: Set<String> = ["result", "data", "files", "dir"]

  public var routineId: String?
  public let originalChannelId: String
  public var movesChannel: Bool { baseVersionId != nil && originalChannelId != channelId }
  public var baseVersionId: String?
  public var baseVersionNo: Int
  public var channelId: String
  public var name: String
  public var summary: String
  public var assignedDeviceId: String
  public var inputs: [String]
  public var outputs: [String: String]
  public var hasExplicitOutputs: Bool
  public var scheduleEnabled: Bool
  public var schedule: RoutineScheduleConfig
  public var manualTriggerConfig: [String: CoreJSON]
  public var extraTriggers: [RoutineRawTrigger]
  public var maxConcurrentRuns: Int
  public var missedSchedule: String
  public var steps: [RoutineStepDraft]

  public init(
    routineId: String? = nil,
    baseVersionId: String? = nil,
    baseVersionNo: Int = 0,
    channelId: String,
    name: String,
    summary: String = "",
    assignedDeviceId: String,
    inputs: [String] = [],
    outputs: [String: String] = [:],
    hasExplicitOutputs: Bool = false,
    scheduleEnabled: Bool = true,
    schedule: RoutineScheduleConfig = .defaultDaily(),
    manualTriggerConfig: [String: CoreJSON] = [:],
    extraTriggers: [RoutineRawTrigger] = [],
    maxConcurrentRuns: Int = 1,
    missedSchedule: String = "catch_up_once",
    steps: [RoutineStepDraft]
  ) {
    self.routineId = routineId
    self.baseVersionId = baseVersionId
    self.baseVersionNo = baseVersionNo
    self.originalChannelId = channelId
    self.channelId = channelId
    self.name = name
    self.summary = summary
    self.assignedDeviceId = assignedDeviceId
    self.inputs = inputs
    self.outputs = outputs
    self.hasExplicitOutputs = hasExplicitOutputs
    self.scheduleEnabled = scheduleEnabled
    self.schedule = schedule
    self.manualTriggerConfig = manualTriggerConfig
    self.extraTriggers = extraTriggers
    self.maxConcurrentRuns = maxConcurrentRuns
    self.missedSchedule = missedSchedule
    self.steps = steps
  }

  public static func defaultNew(
    channelId: String = "",
    deviceId: String = "",
    agentNpub: String = "",
    timezone: String = TimeZone.current.identifier
  ) -> RoutineDefinition {
    RoutineDefinition(
      channelId: channelId,
      name: "",
      summary: "",
      assignedDeviceId: deviceId,
      scheduleEnabled: true,
      schedule: .defaultDaily(timezone: timezone),
      steps: [
        RoutineStepDraft(
          stepKey: "step_1",
          title: "Step 1",
          kind: "agent",
          agentNpub: agentNpub,
          prompt: ""
        )
      ]
    )
  }

  public static func isValidIdentifier(_ text: String) -> Bool {
    text.wholeMatch(of: /[a-z][a-z0-9_]{0,63}/) != nil
  }

  public static func sanitizeIdentifier(_ raw: String, fallback: String = "step") -> String {
    let lowered = raw.lowercased().map { ch -> Character in
      (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") ? ch : "_"
    }
    var cleaned = String(lowered).replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
    cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    if cleaned.isEmpty || !(cleaned.first!.isLetter && cleaned.first!.isASCII) {
      cleaned = fallback + (cleaned.isEmpty ? "" : "_" + cleaned)
    }
    return String(cleaned.prefix(64))
  }

  public func nextStepKey(prefix: String = "step") -> String {
    let existing = Set(steps.map(\.stepKey))
    var n = steps.count + 1
    while existing.contains("\(prefix)_\(n)") { n += 1 }
    return "\(prefix)_\(n)"
  }

  @discardableResult
  public mutating func addAgentStep(agentNpub: String, after upstreamKeys: [String] = []) -> RoutineStepDraft {
    let key = nextStepKey()
    let number = steps.count + 1
    var step = RoutineStepDraft(
      stepKey: key,
      title: "Step \(number)",
      kind: "agent",
      agentNpub: agentNpub,
      prompt: ""
    )
    for upstream in upstreamKeys where steps.contains(where: { $0.stepKey == upstream }) {
      step.setFinalReply(from: upstream, enabled: true)
    }
    steps.append(step)
    return step
  }

  public mutating func removeStep(id: UUID) {
    steps.removeAll { $0.id == id }
  }

  public mutating func moveStep(id: UUID, direction: Int) {
    guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
    let target = index + direction
    guard steps.indices.contains(target) else { return }
    steps.swapAt(index, target)
  }

  @discardableResult
  public mutating func addRoutineInput(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isValidIdentifier(trimmed), !inputs.contains(trimmed) else { return nil }
    inputs.append(trimmed)
    for i in steps.indices where steps[i].kind == "agent" && steps[i].dependsOn.isEmpty {
      steps[i].setRoutineInput(trimmed, enabled: true)
    }
    return trimmed
  }

  public mutating func removeRoutineInput(_ key: String) {
    inputs.removeAll { $0 == key }
    for i in steps.indices {
      steps[i].setRoutineInput(key, enabled: false)
    }
    if hasExplicitOutputs {
      outputs = outputs.filter { $0.value != "input.\(key)" }
    }
  }

  public mutating func cleanBrokenReferences() {
    let validKeys = Set(steps.map(\.stepKey))
    for i in steps.indices {
      let ownKey = steps[i].stepKey
      steps[i].dependsOn = steps[i].dependsOn.filter { $0 != ownKey && validKeys.contains($0) }
      let allowed = Set(steps[i].dependsOn)
      steps[i].inputs = steps[i].inputs.filter { _, value in
        let parts = value.components(separatedBy: ".")
        guard parts.count == 2 else { return false }
        if parts[0] == "input" { return inputs.contains(parts[1]) }
        return allowed.contains(parts[0]) && Self.supportedInputFields.contains(parts[1])
      }
    }
    if hasExplicitOutputs {
      outputs = outputs.filter { _, value in
        let parts = value.components(separatedBy: ".")
        guard parts.count == 2 else { return false }
        if parts[0] == "input" { return inputs.contains(parts[1]) }
        return validKeys.contains(parts[0]) && Self.supportedInputFields.contains(parts[1])
      }
    }
  }

  public mutating func sortByExecutionOrder() {
    let (waves, cyclic) = topologicalWaves()
    let ordered = waves.flatMap(\.steps)
    let remaining = steps.filter { cyclic.contains($0.stepKey) }
    steps = ordered + remaining
  }

  // MARK: - Decode existing v6 definitions (edition payload or draft rows)

  /// Saved outputs are kept byte-for-byte (including an explicit empty map). They stay "derived"
  /// only when they equal what the builder would derive, so later step edits keep following the flow.
  static func loaded(_ definition: RoutineDefinition) -> RoutineDefinition {
    var copy = definition
    copy.hasExplicitOutputs = false
    copy.hasExplicitOutputs = copy.effectiveOutputs() != definition.outputs
    return copy
  }

  public static func fromEditionPayload(_ payload: CoreJSON, channelId: String) throws -> RoutineDefinition {
    guard let routineId = payload["routine_id"]?.text,
      let versionId = payload["version_id"]?.text,
      let versionNo = payload["version_no"]?.number,
      let deviceId = payload["assigned_device_id"]?.text,
      let name = payload["name"]?.text,
      let summary = payload["summary"]?.text,
      let inputsRaw = payload["inputs_json"]?.text,
      let outputsRaw = payload["outputs_json"]?.text,
      let rawSteps = payload["steps"]?.values,
      let rawTriggers = payload["triggers"]?.values
    else { throw FreshCoreError("invalid_routine_payload") }

    let inputs = (try? CoreJSON.parse(Data(inputsRaw.utf8)).values?.compactMap(\.text)) ?? []
    let outputs: [String: String] = (try? CoreJSON.parse(Data(outputsRaw.utf8)).fields?.compactMapValues(\.text)) ?? [:]
    let steps = try rawSteps.map(Self.decodeStep)
    let (manualExtra, scheduleEnabled, schedule, extraTriggers) = try Self.decodeTriggers(rawTriggers)
    let maxConcurrent = payload["max_concurrent_runs"]?.number.map(Int.init) ?? schedule.runs
    let missed = payload["missed_schedule"]?.text ?? schedule.missed

    return Self.loaded(RoutineDefinition(
      routineId: routineId,
      baseVersionId: versionId,
      baseVersionNo: Int(versionNo),
      channelId: channelId,
      name: name,
      summary: summary,
      assignedDeviceId: deviceId,
      inputs: inputs,
      outputs: outputs,
      hasExplicitOutputs: !outputs.isEmpty,
      scheduleEnabled: scheduleEnabled,
      schedule: schedule,
      manualTriggerConfig: manualExtra,
      extraTriggers: extraTriggers,
      maxConcurrentRuns: maxConcurrent,
      missedSchedule: missed,
      steps: steps
    ))
  }

  public static func fromDraftRows(
    routine: CoreJSON,
    version: CoreJSON,
    steps rawSteps: [CoreJSON],
    triggers rawTriggers: [CoreJSON]
  ) throws -> RoutineDefinition {
    guard let routineId = routine["id"]?.text,
      let channelId = routine["container_id"]?.text,
      let versionId = version["id"]?.text,
      let versionNo = version["version_no"]?.number,
      let deviceId = version["assigned_device_id"]?.text
    else { throw FreshCoreError("invalid_routine_draft") }

    let name = routine["name"]?.text ?? ""
    let summary = version["summary"]?.text ?? routine["description"]?.text ?? ""
    let inputsRaw = version["inputs_json"]?.text ?? "[]"
    let outputsRaw = version["outputs_json"]?.text ?? "{}"
    let inputs = (try? CoreJSON.parse(Data(inputsRaw.utf8)).values?.compactMap(\.text)) ?? []
    let outputs: [String: String] = (try? CoreJSON.parse(Data(outputsRaw.utf8)).fields?.compactMapValues(\.text)) ?? [:]
    let sortedSteps = rawSteps.sorted {
      ($0["created_at"]?.text ?? "") == ($1["created_at"]?.text ?? "")
        ? ($0["step_key"]?.text ?? "") < ($1["step_key"]?.text ?? "")
        : ($0["created_at"]?.text ?? "") < ($1["created_at"]?.text ?? "")
    }
    let steps = try sortedSteps.map(Self.decodeStep)
    let (manualExtra, scheduleEnabled, schedule, extraTriggers) = try Self.decodeTriggers(rawTriggers)
    let maxConcurrent = routine["max_concurrent_runs"]?.number.map(Int.init) ?? schedule.runs
    let missed = routine["missed_schedule"]?.text ?? schedule.missed

    return Self.loaded(RoutineDefinition(
      routineId: routineId,
      baseVersionId: versionId,
      baseVersionNo: Int(versionNo),
      channelId: channelId,
      name: name,
      summary: summary,
      assignedDeviceId: deviceId,
      inputs: inputs,
      outputs: outputs,
      hasExplicitOutputs: !outputs.isEmpty,
      scheduleEnabled: scheduleEnabled,
      schedule: schedule,
      manualTriggerConfig: manualExtra,
      extraTriggers: extraTriggers,
      maxConcurrentRuns: maxConcurrent,
      missedSchedule: missed,
      steps: steps
    ))
  }

  private static func decodeStep(_ row: CoreJSON) throws -> RoutineStepDraft {
    guard let stepKey = row["step_key"]?.text,
      let title = row["title"]?.text,
      let kind = row["kind"]?.text,
      let configRaw = row["config_json"]?.text
    else { throw FreshCoreError("invalid_routine_step") }
    let dependsOn = row["depends_on"]?.values?.compactMap(\.text) ?? []
    let permissions = row["permissions"]?.values?.compactMap(\.text) ?? []
    let functionSource = row["function_source"]?.text ?? ""
    let configFields = try CoreJSON.parse(Data(configRaw.utf8)).fields ?? [:]
    let agentNpub = configFields["agent"]?.text ?? ""
    let prompt = configFields["prompt"]?.text ?? ""
    let inputs: [String: String] = configFields["inputs"]?.fields?.compactMapValues(\.text) ?? [:]
    var known: Set<String> = ["agent", "prompt", "inputs"]
    var expectedData: RoutineExpectedData?
    if let rawExpected = configFields["expected_data"], rawExpected != .null {
      if let parsed = try? RoutineExpectedData.parse(rawExpected) {
        expectedData = parsed
        known.insert("expected_data")
      }
    }
    let extra = configFields.filter { !known.contains($0.key) }
    return RoutineStepDraft(
      stepKey: stepKey,
      title: title,
      kind: kind,
      agentNpub: agentNpub,
      prompt: prompt,
      dependsOn: dependsOn,
      inputs: inputs,
      permissions: permissions,
      functionSource: functionSource,
      expectedData: expectedData,
      extraConfig: extra
    )
  }

  private static func decodeTriggers(
    _ rawTriggers: [CoreJSON]
  ) throws -> (
    manualExtra: [String: CoreJSON],
    scheduleEnabled: Bool,
    schedule: RoutineScheduleConfig,
    extra: [RoutineRawTrigger]
  ) {
    var manualExtra: [String: CoreJSON] = [:]
    var scheduleEnabled = false
    var schedule = RoutineScheduleConfig.defaultDaily()
    var extra: [RoutineRawTrigger] = []
    for trigger in rawTriggers {
      let kind = trigger["kind"]?.text ?? ""
      let key = trigger["trigger_key"]?.text ?? kind
      let configJSON = trigger["config_json"]?.text ?? "{}"
      if kind == "manual" && key == "manual" {
        manualExtra = (try? CoreJSON.parse(Data(configJSON.utf8)).fields) ?? [:]
      } else if kind == "schedule" && !scheduleEnabled {
        schedule = try RoutineScheduleConfig.parse(configJSON: configJSON)
        scheduleEnabled = true
      } else {
        extra.append(RoutineRawTrigger(triggerKey: key, kind: kind, configJSON: configJSON))
      }
    }
    return (manualExtra, scheduleEnabled, schedule, extra)
  }

  // MARK: - Topological waves & validation

  public func topologicalWaves() -> (waves: [RoutineFlowWave], cyclicKeys: [String]) {
    let byKey = Dictionary(steps.map { ($0.stepKey, $0) }, uniquingKeysWith: { first, _ in first })
    var waveForKey: [String: Int] = [:]
    var remaining = steps
    var waves: [RoutineFlowWave] = []

    while !remaining.isEmpty {
      let ready = remaining.filter { step in
        step.dependsOn.allSatisfy { dep in
          waveForKey[dep] != nil || byKey[dep] == nil
        } && !step.dependsOn.contains(step.stepKey)
      }
      if ready.isEmpty {
        return (waves, remaining.map(\.stepKey))
      }
      let currentWaveIndex = waves.count
      var waveSteps: [RoutineStepDraft] = []
      for step in ready {
        let maxUpstream = step.dependsOn.compactMap { waveForKey[$0] }.max() ?? -1
        if maxUpstream < currentWaveIndex {
          waveSteps.append(step)
        }
      }
      if waveSteps.isEmpty { waveSteps = ready }
      for step in waveSteps { waveForKey[step.stepKey] = currentWaveIndex }
      waves.append(RoutineFlowWave(id: currentWaveIndex, steps: waveSteps))
      let placed = Set(waveSteps.map(\.stepKey))
      remaining.removeAll { placed.contains($0.stepKey) }
    }
    return (waves, [])
  }

  public func validate(
    enrolledDevices: Set<String>? = nil,
    allowedAgents: Set<String>? = nil
  ) -> [RoutineValidationIssue] {
    var issues: [RoutineValidationIssue] = []
    func err(_ id: String, step: String? = nil, _ message: String) {
      issues.append(RoutineValidationIssue(id: id, severity: .error, stepKey: step, message: message))
    }
    func warn(_ id: String, step: String? = nil, _ message: String) {
      issues.append(RoutineValidationIssue(id: id, severity: .warning, stepKey: step, message: message))
    }

    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedName.isEmpty {
      err("name.empty", "Give this Routine a name.")
    } else if trimmedName.utf16.count > 200 || trimmedName.utf8.contains(0) {
      err("name.limit", "Routine name must be 200 characters or fewer.")
    }

    if UUID(uuidString: channelId)?.uuidString.lowercased() != channelId {
      err("channel.missing", "Choose a destination channel.")
    }

    if UUID(uuidString: assignedDeviceId)?.uuidString.lowercased() != assignedDeviceId {
      err("device.missing", "Choose an enrolled Routine Device.")
    } else if let enrolledDevices, !enrolledDevices.contains(assignedDeviceId) {
      err("device.unavailable", "Selected Routine Device is unavailable or revoked.")
    }

    if steps.isEmpty {
      err("steps.empty", "Add at least one step.")
    } else if steps.count > 96 {
      err("steps.limit", "A Routine can have at most 96 steps.")
    }

    if Set(inputs).count != inputs.count || !inputs.allSatisfy(Self.isValidIdentifier) {
      err("inputs.invalid", "Routine inputs must be unique lowercase identifiers.")
    }

    if let rawStarters = manualTriggerConfig["allowed_starters"] {
      if case .array(let items) = rawStarters, items.count <= 32 {
        var seenStarters = Set<String>()
        for item in items {
          guard let npub = item.text, NostrKeys.isValidNpub(npub), seenStarters.insert(npub).inserted else {
            err("starters.invalid", "Allowed starters must be unique valid agent npubs.")
            break
          }
        }
      } else {
        err("starters.limit", "Allowed starters can list at most 32 valid agent npubs.")
      }
    }

    var seenKeys = Set<String>()
    if postScheduledResults && !steps.contains(where: {
      $0.stepKey == finalAnswerStep && $0.kind == "agent" && $0.extraConfig["provider"] == nil
    }) {
      err("output.agent", "Choose a local agent as the final output step to post to chat.")
    }
    let allKeys = Set(steps.map(\.stepKey))
    let indexByKey = Dictionary(steps.enumerated().map { ($0.element.stepKey, $0.offset) }, uniquingKeysWith: { a, _ in a })

    for step in steps {
      let key = step.stepKey
      if !Self.isValidIdentifier(key) || key == "input" {
        err("step.key.\(step.id)", step: key, "Step key '\(key)' must be a valid lowercase identifier.")
      }
      if !seenKeys.insert(key).inserted {
        err("step.dup.\(key)", step: key, "Duplicate step key '\(key)'.")
      }
      if !Self.supportedStepKinds.contains(step.kind) {
        err("step.kind.\(key)", step: key, "Unsupported step type '\(step.kind)'. Cannot save safely.")
      }
      let trimmedTitle = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedTitle.isEmpty || trimmedTitle.utf16.count > 200 || trimmedTitle.utf8.contains(0) {
        err("step.title.\(key)", step: key, "Step '\(key)' needs a title (up to 200 characters).")
      }
      if step.kind == "agent" {
        if !NostrKeys.isValidNpub(step.agentNpub) {
          err("step.agent.\(key)", step: key, "Choose an agent for '\(step.title.isEmpty ? key : step.title)'.")
        }
        let trimmedPrompt = step.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty {
          err("step.prompt.\(key)", step: key, "Enter a prompt or instructions for '\(step.title.isEmpty ? key : step.title)'.")
        } else if step.prompt.utf16.count > 32768 || step.prompt.utf8.contains(0) {
          err("step.prompt.limit.\(key)", step: key, "Prompt for '\(key)' exceeds 32,768 characters.")
        }
      } else if !step.agentNpub.isEmpty && !NostrKeys.isValidNpub(step.agentNpub) {
        err("step.agent.\(key)", step: key, "Step '\(key)' has an invalid agent npub.")
      }

      if !step.agentNpub.isEmpty, let allowedAgents, !allowedAgents.contains(step.agentNpub) {
        err("step.agent.unknown.\(key)", step: key, "Agent for '\(step.title.isEmpty ? key : step.title)' is unavailable on the selected device.")
      }
      if Set(step.dependsOn).count != step.dependsOn.count {
        err("step.deps.dup.\(key)", step: key, "Step '\(key)' lists duplicate dependencies.")
      }
      for dep in step.dependsOn {
        if dep == key {
          err("step.deps.self.\(key)", step: key, "Step '\(key)' cannot depend on itself.")
        } else if !allKeys.contains(dep) {
          err("step.deps.missing.\(key).\(dep)", step: key, "Step '\(step.title.isEmpty ? key : step.title)' references missing step '\(dep)'.")
        } else if let myIdx = indexByKey[key], let depIdx = indexByKey[dep], depIdx > myIdx {
          warn("step.order.\(key).\(dep)", step: key, "Step '\(step.title.isEmpty ? key : step.title)' appears before its upstream step '\(dep)'.")
        }
      }

      let depSet = Set(step.dependsOn)
      if step.extraConfig["for_each"] != nil {
        if step.kind != "agent" || step.expectedData != nil || step.extraConfig["provider"] != nil ||
            !steps.contains(where: { depSet.contains($0.stepKey) && $0.listSources.contains(step.iterationSource) }) {
          err("step.iteration.\(key)", step: key, "Choose an earlier Expected Data list and use a regular agent with final replies only.")
        }
      }
      for (inputKey, path) in step.inputs {
        let parts = path.components(separatedBy: ".")
        if !Self.isValidIdentifier(inputKey) || parts.count != 2 {
          err("step.input.\(key).\(inputKey)", step: key, "Invalid input binding '\(inputKey) = \(path)' on '\(key)'.")
          continue
        }
        if parts[0] == "input" {
          if !inputs.contains(parts[1]) {
            err("step.input.missing.\(key).\(inputKey)", step: key, "Input '\(path)' references undefined Routine input '\(parts[1])'.")
          }
        } else if !depSet.contains(parts[0]) {
          err("step.input.unbound.\(key).\(inputKey)", step: key, "Input '\(path)' requires '\(parts[0])' in dependencies.")
        } else if !Self.supportedInputFields.contains(parts[1]) {
          err("step.input.field.\(key).\(inputKey)", step: key, "Unsupported input field '\(parts[1])' in '\(path)'.")
        }
      }

      if Set(step.permissions).count != step.permissions.count
        || !step.permissions.allSatisfy({ $0.wholeMatch(of: /[a-z][a-z0-9_.]{0,127}/) != nil })
      {
        err("step.perms.\(key)", step: key, "Step '\(key)' contains invalid permission declarations.")
      }
      if step.kind == "agent", let provider = step.extraConfig["provider"],
         provider.text != "apple_on_device" || !step.permissions.isEmpty {
        err("step.provider.\(key)", step: key, "Select the configured agent, or use Apple on-device without tool permissions.")
      }
      if let expectedData = step.expectedData {
        issues.append(contentsOf: expectedData.validationIssues(
          stepKey: key,
          stepTitle: step.title,
          isAgentStep: step.kind == "agent",
          provider: step.extraConfig["provider"]?.text
        ))
      } else if let rawExpected = step.extraConfig["expected_data"], rawExpected != .null {
        err("step.expected_data.invalid.\(key)", step: key, "Step '\(step.title.isEmpty ? key : step.title)' has an invalid expected_data configuration.")
      }
      if let cfg = try? step.canonicalConfigJSON(), cfg.utf16.count > 32768 {
        err("step.config.limit.\(key)", step: key, "Step '\(key)' configuration exceeds 32 KiB.")
      }
    }

    let (_, cyclic) = topologicalWaves()
    if !cyclic.isEmpty {
      err("dag.cycle", "Dependency cycle detected involving: \(cyclic.joined(separator: ", ")).")
    }

    if hasExplicitOutputs {
      for (outKey, path) in outputs {
        let parts = path.components(separatedBy: ".")
        let validRef = parts.count == 2 && (
          (parts[0] == "input" && inputs.contains(parts[1]))
          || (allKeys.contains(parts[0]) && Self.supportedInputFields.contains(parts[1]))
        )
        if !Self.isValidIdentifier(outKey) || !validRef {
          err("outputs.\(outKey)", "Output '\(outKey) = \(path)' references a missing step or input.")
        }
      }
    }

    if scheduleEnabled {
      if !inputs.isEmpty {
        warn("schedule.inputs", "Scheduled runs cannot supply manual inputs. Remove the inputs before enabling this schedule on a Mac.")
      }
      if !TimeZone.knownTimeZoneIdentifiers.contains(schedule.timezone) && schedule.timezone != "UTC" {
        err("schedule.tz", "Unknown schedule timezone '\(schedule.timezone)'.")
      }
      let sortedDays = Set(schedule.weekdays).sorted()
      if sortedDays.isEmpty || !sortedDays.allSatisfy({ (1...7).contains($0) }) {
        err("schedule.days", "Choose at least one day of the week.")
      }
      if !(0...23).contains(schedule.hour) || !(0...59).contains(schedule.minute) {
        err("schedule.time", "Choose a valid start time.")
      }
      if schedule.slots == nil {
        err("schedule.window", "Choose valid days, a repeat of at least 15 minutes and an end later than the start.")
      }
      if !Self.supportedMissedPolicies.contains(schedule.missed) {
        err("schedule.missed", "Unsupported missed-schedule policy '\(schedule.missed)'.")
      }
      if !(1...Int(Int32.max)).contains(schedule.runs) {
        err("schedule.runs", "Max concurrent runs must be at least 1.")
      }
    }

    var triggerKeys: Set<String> = ["manual"]
    if scheduleEnabled { triggerKeys.insert("schedule") }
    for trigger in extraTriggers {
      if !Self.supportedTriggerKinds.contains(trigger.kind) {
        err("trigger.kind.\(trigger.triggerKey)", "Unsupported trigger type '\(trigger.kind)'. Cannot save safely.")
      }
      if !triggerKeys.insert(trigger.triggerKey).inserted {
        err("trigger.dup.\(trigger.triggerKey)", "Duplicate trigger key '\(trigger.triggerKey)'.")
      }
      if trigger.configJSON.utf16.count > 8192 {
        err("trigger.limit.\(trigger.triggerKey)", "Trigger '\(trigger.triggerKey)' config exceeds 8 KiB.")
      }
    }

    let totalPerms = Set(steps.flatMap(\.permissions)).count
    if totalPerms > 100 {
      err("perms.limit", "Too many declared permissions (max 100).")
    }

    return issues
  }

  public var terminalKeys: [String] {
    let dependencies = Set(steps.flatMap(\.dependsOn))
    return steps.map(\.stepKey).filter { !dependencies.contains($0) }
  }

  public var postScheduledResults: Bool {
    get { manualTriggerConfig["post_to_chat"] == .bool(true) }
    set { manualTriggerConfig["post_to_chat"] = .bool(newValue) }
  }

  public var allowedStarters: [String] {
    get {
      manualTriggerConfig["allowed_starters"]?.values?.compactMap(\.text) ?? []
    }
    set {
      var seen = Set<String>()
      let cleaned = newValue.filter { NostrKeys.isValidNpub($0) && seen.insert($0).inserted }.sorted()
      manualTriggerConfig["allowed_starters"] = cleaned.isEmpty ? nil : .array(cleaned.map(CoreJSON.string))
    }
  }

  public var outputStepID: String {
    get { manualTriggerConfig["output_step_id"]?.text ?? "" }
    set { manualTriggerConfig["output_step_id"] = newValue.isEmpty ? nil : .string(newValue) }
  }

  public var finalAnswerStep: String? {
    let keys = terminalKeys
    if keys.count == 1 { return keys.first }
    return keys.contains(outputStepID) ? outputStepID : nil
  }

  public func effectiveOutputs() -> [String: String] {
    if hasExplicitOutputs { return outputs }
    let referencedAsDep = Set(steps.flatMap(\.dependsOn))
    let leaves = steps.filter { !referencedAsDep.contains($0.stepKey) }
    let targets = leaves.isEmpty ? steps : leaves
    if let finalAnswerStep { return ["result": finalAnswerStep + ".result"] }
    var map: [String: String] = [:]
    for step in targets {
      let key = Self.sanitizeIdentifier("\(step.stepKey)_result", fallback: "result")
      map[key] = "\(step.stepKey).result"
    }
    return map
  }

  public func effectiveSummary() -> String {
    let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return String(trimmed.prefix(4000)) }
    if let firstPrompt = steps.first?.prompt.trimmingCharacters(in: .whitespacesAndNewlines), !firstPrompt.isEmpty {
      return String(firstPrompt.prefix(300))
    }
    return String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
  }

  // MARK: - Live flow & resolved-input preview

  public func preview(
    agentNames: [String: String],
    sampleReplies: [String: String] = [:]
  ) -> [RoutineStepPreview] {
    let (waves, _) = topologicalWaves()
    let stepByKey = Dictionary(steps.map { ($0.stepKey, $0) }, uniquingKeysWith: { a, _ in a })
    var badgeByKey: [String: String] = [:]
    for wave in waves {
      for (idx, step) in wave.steps.enumerated() {
        badgeByKey[step.stepKey] = wave.badge(for: idx)
      }
    }

    var out: [RoutineStepPreview] = []
    for wave in waves {
      let parallel = wave.steps.count > 1
      for (idx, step) in wave.steps.enumerated() {
        let badge = wave.badge(for: idx)
        let agentName = agentNames[step.agentNpub]
          ?? (step.agentNpub.isEmpty ? "Unassigned agent" : String(step.agentNpub.prefix(12)) + "…")

        let resolved: [RoutineResolvedInput] = step.inputs.keys.sorted().map { inputKey in
          let token = step.inputs[inputKey] ?? ""
          let parts = token.components(separatedBy: ".")
          if parts.count == 2 && parts[0] == "input" {
            return RoutineResolvedInput(
              id: "\(step.stepKey).\(inputKey)",
              inputKey: inputKey,
              sourceToken: token,
              friendlySource: "Routine input · \(parts[1])",
              sampleText: "<input.\(parts[1])>"
            )
          }
          if parts.count == 2, let upstream = stepByKey[parts[0]] {
            let upAgent = agentNames[upstream.agentNpub] ?? upstream.title
            let upBadge = badgeByKey[upstream.stepKey] ?? upstream.stepKey
            let fieldLabel = parts[1] == "result" ? "Final reply" : parts[1]
            let sample = sampleReplies[upstream.stepKey]
              ?? "Sample final reply from step \(upBadge) (\(upAgent))."
            return RoutineResolvedInput(
              id: "\(step.stepKey).\(inputKey)",
              inputKey: inputKey,
              sourceToken: token,
              friendlySource: "\(upBadge) · \(upAgent) → \(fieldLabel)",
              sampleText: sample
            )
          }
          return RoutineResolvedInput(
            id: "\(step.stepKey).\(inputKey)",
            inputKey: inputKey,
            sourceToken: token,
            friendlySource: "Broken reference (\(token))",
            sampleText: "Unresolved reference"
          )
        }

        var promptParts: [String] = []
        let body = step.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        promptParts.append(body.isEmpty ? "(No instructions yet)" : body)
        for item in resolved {
          promptParts.append("[\(item.friendlySource) (\(item.sourceToken))]\n\(item.sampleText)")
        }

        let upstreamDataSteps = step.dependsOn.filter { depKey in
          stepByKey[depKey]?.expectedData != nil
        }
        let cliPreview = step.kind == "agent" && step.extraConfig["provider"]?.text != "apple_on_device"
          ? RoutineExpectedData.promptConventionText(
            routineName: name,
            stepKey: step.stepKey,
            expectedData: step.expectedData,
            upstreamDataSteps: upstreamDataSteps
          )
          : nil
        let generatedSchema = step.expectedData?.effectiveSchema?.prettyPrinted()

        out.append(RoutineStepPreview(
          waveIndex: wave.id,
          badge: badge,
          stepKey: step.stepKey,
          title: step.title,
          kind: step.kind,
          agentLabel: agentName,
          isParallel: parallel,
          isJoin: step.dependsOn.count >= 2,
          dependsOn: step.dependsOn,
          resolvedInputs: resolved,
          prompt: body,
          renderedPrompt: promptParts.joined(separator: "\n\n"),
          expectedData: step.expectedData,
          upstreamDataSteps: upstreamDataSteps,
          cliInstructionPreview: cliPreview,
          generatedSchemaJSON: generatedSchema
        ))
      }
    }
    return out
  }

  // MARK: - Canonical v6 compilation

  public func compile(
    propose: Bool,
    existingRoutineRowVersion: String? = nil,
    initialState: String? = nil
  ) throws -> CompiledRoutine {
    let errors = validate().filter { $0.severity == .error }
    guard errors.isEmpty else {
      throw FreshCoreError("routine_validation_failed")
    }
    let initialState = initialState ?? (scheduleEnabled ? "paused" : "active")
    guard ["active", "paused"].contains(initialState) else {
      throw FreshCoreError("invalid_routine_state")
    }

    let routineID = routineId ?? UUID().uuidString.lowercased()
    let versionID = UUID().uuidString.lowercased()
    let nextVersionNo = baseVersionNo + 1
    guard UUID(uuidString: routineID)?.uuidString.lowercased() == routineID,
      (1...Int(Int32.max)).contains(nextVersionNo)
    else { throw FreshCoreError("invalid_routine_version") }

    let primaryAgent = steps.first(where: { !($0.agentNpub.isEmpty) && NostrKeys.isValidNpub($0.agentNpub) })?.agentNpub ?? ""
    guard NostrKeys.isValidNpub(primaryAgent) else {
      throw FreshCoreError("routine_agent_required")
    }
    let stepAgents = Array(Set(steps.map(\.agentNpub).filter(NostrKeys.isValidNpub))).sorted()

    let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalSummary = effectiveSummary()
    let finalOutputs = effectiveOutputs()
    let inputsJSON = String(decoding: try CoreJSON.array(inputs.map(CoreJSON.string)).canonicalData(), as: UTF8.self)
    let outputsJSON = String(decoding: try CoreJSON.object(finalOutputs.mapValues(CoreJSON.string)).canonicalData(), as: UTF8.self)
    guard inputsJSON.utf16.count <= 16384, outputsJSON.utf16.count <= 16384 else {
      throw FreshCoreError("routine_io_limit")
    }

    let effectiveRuns = scheduleEnabled ? schedule.runs : maxConcurrentRuns
    let effectiveMissed = scheduleEnabled ? schedule.missed : missedSchedule

    var payloadSteps: [CoreJSON] = []
    for step in steps {
      let configJSON = try step.canonicalConfigJSON()
      guard configJSON.utf16.count <= 32768 else { throw FreshCoreError("routine_config_limit") }
      let stepObj: CoreJSON = .object([
        "step_key": .string(step.stepKey),
        "title": .string(step.title.trimmingCharacters(in: .whitespacesAndNewlines)),
        "kind": .string(step.kind),
        "depends_on": .array(step.dependsOn.map(CoreJSON.string)),
        "permissions": .array(step.permissions.map(CoreJSON.string)),
        "config_json": .string(configJSON),
        "function_source": .string(step.kind == "function" ? step.functionSource : ""),
      ])
      payloadSteps.append(stepObj)
    }

    let manualConfigStr = String(decoding: try CoreJSON.object(manualTriggerConfig).canonicalData(), as: UTF8.self)
    var payloadTriggers: [CoreJSON] = [
      .object([
        "trigger_key": .string("manual"),
        "kind": .string("manual"),
        "config_json": .string(manualConfigStr),
      ])
    ]
    if scheduleEnabled {
      payloadTriggers.append(.object([
        "trigger_key": .string("schedule"),
        "kind": .string("schedule"),
        "config_json": .string(try schedule.canonicalConfigJSON()),
      ]))
    }
    for extra in extraTriggers {
      payloadTriggers.append(.object([
        "trigger_key": .string(extra.triggerKey),
        "kind": .string(extra.kind),
        "config_json": .string(extra.configJSON),
      ]))
    }

    let allPermissions = Set(steps.flatMap(\.permissions)).sorted()
    let payload: CoreJSON = .object([
      "routine_id": .string(routineID),
      "version_id": .string(versionID),
      "version_no": .integer(Int64(nextVersionNo)),
      "assigned_device_id": .string(assignedDeviceId),
      "name": .string(finalName),
      "summary": .string(finalSummary),
      "inputs_json": .string(inputsJSON),
      "outputs_json": .string(outputsJSON),
      "permissions": .array(allPermissions.map(CoreJSON.string)),
      "max_concurrent_runs": .integer(Int64(effectiveRuns)),
      "missed_schedule": .string(effectiveMissed),
      "steps": .array(payloadSteps),
      "triggers": .array(payloadTriggers),
    ])

    let payloadBytes = try payload.canonicalData()
    guard payloadBytes.count <= 65536 else { throw FreshCoreError("routine_payload_limit") }
    let definitionDigest = SHA256Hex.of(payloadBytes)

    let permSummary = CoreJSON.array(
      steps.sorted { $0.stepKey < $1.stepKey }.map { step in
        .object([
          "step_key": .string(step.stepKey),
          "permissions": .array(step.permissions.sorted().map(CoreJSON.string)),
        ])
      }
    )
    let permissionsDigest = SHA256Hex.of(try permSummary.canonicalData())

    var ops: [TypedRowOp] = []
    if baseVersionId == nil {
      let routineFields: [String: CoreJSON] = [
        "name": .string(finalName),
        "description": .string(finalSummary),
        "state": .string(initialState),
        "assigned_device_id": .string(assignedDeviceId),
        "max_concurrent_runs": .integer(Int64(effectiveRuns)),
        "missed_schedule": .string(effectiveMissed),
      ]
      ops.append(TypedRowOp("routines", routineID, "insert", "0", .object(routineFields), container: channelId))
    } else if let existingRoutineRowVersion {
      let routineFields: [String: CoreJSON] = [
        "name": .string(finalName),
        "description": .string(finalSummary),
        "assigned_device_id": .string(assignedDeviceId),
        "max_concurrent_runs": .integer(Int64(effectiveRuns)),
        "missed_schedule": .string(effectiveMissed),
      ]
      if movesChannel {
        guard manualTriggerConfig["channel_id"] == .string(channelId),
          UUID(uuidString: manualTriggerConfig["scope_id"]?.text ?? "") != nil
        else { throw FreshCoreError("routine_scope_mismatch") }
        ops.append(TypedRowOp("routines", routineID, "update", existingRoutineRowVersion,
          .object(["name": .string(finalName), "state": .string("paused")]), container: channelId))
      } else {
        ops.append(TypedRowOp("routines", routineID, "update", existingRoutineRowVersion, .object(routineFields)))
      }
    }

    var versionFields: [String: CoreJSON] = [
      "routine_id": .string(routineID),
      "version_no": .integer(Int64(nextVersionNo)),
      "summary": .string(finalSummary),
      "assigned_device_id": .string(assignedDeviceId),
      "inputs_json": .string(inputsJSON),
      "outputs_json": .string(outputsJSON),
      "state": .string(propose ? "proposed" : "draft"),
      "definition_sha256": .string(definitionDigest),
      "permissions_sha256": .string(permissionsDigest),
      "step_count": .integer(Int64(steps.count)),
      "trigger_count": .integer(Int64(payloadTriggers.count)),
    ]
    if let baseVersionId {
      versionFields["supersedes_version_id"] = .string(baseVersionId)
    }
    ops.append(TypedRowOp("routine_versions", versionID, "insert", "0", .object(versionFields), container: channelId))

    for stepObj in payloadSteps {
      var fields = stepObj.fields ?? [:]
      fields["version_id"] = .string(versionID)
      if fields["kind"]?.text != "function" {
        fields["function_source"] = .null
      }
      ops.append(TypedRowOp("routine_steps", UUID().uuidString.lowercased(), "insert", "0", .object(fields), container: channelId))
    }

    for triggerObj in payloadTriggers {
      var fields = triggerObj.fields ?? [:]
      fields["version_id"] = .string(versionID)
      ops.append(TypedRowOp("routine_triggers", UUID().uuidString.lowercased(), "insert", "0", .object(fields), container: channelId))
    }

    if propose {
      ops.append(TypedRowOp("routine_editions", versionID, "insert", "0", .object(["payload": payload]), container: channelId))
    }

    guard ops.count <= 100 else { throw FreshCoreError("routine_batch_limit") }

    return CompiledRoutine(
      routineId: routineID,
      versionId: versionID,
      versionNo: nextVersionNo,
      proposed: propose,
      payload: payload,
      definitionSHA256: definitionDigest,
      permissionsSHA256: permissionsDigest,
      primaryAgent: primaryAgent,
      stepAgents: stepAgents,
      ops: ops
    )
  }
}

// MARK: - Structured Ledger Run History Parser (per-step results & errors)

public struct RoutineLedgerStepResult: Equatable, Sendable, Identifiable {
  public var id: String { stepKey }
  public let stepKey: String
  public let inputsJSON: String?
  public let startedAt: String?
  public let finishedAt: String?
  public let state: String
  public let result: String?
  public let error: String?
  public let errorCode: String?
  public let dataJSON: String?
  public let files: [String]
  public let dir: String?
  public let stepData: RoutineStepDataRef?
  public let dataOmitted: Bool
  public let validationErrors: [RoutineStepValidationError]
  public let repairAttempted: Bool

  public init(
    stepKey: String,
    inputsJSON: String?,
    startedAt: String?,
    finishedAt: String?,
    state: String,
    result: String?,
    error: String?,
    errorCode: String?,
    dataJSON: String?,
    files: [String],
    dir: String?,
    stepData: RoutineStepDataRef? = nil,
    dataOmitted: Bool = false,
    validationErrors: [RoutineStepValidationError] = [],
    repairAttempted: Bool = false
  ) {
    self.stepKey = stepKey
    self.inputsJSON = inputsJSON
    self.startedAt = startedAt
    self.finishedAt = finishedAt
    self.state = state
    self.result = result
    self.error = error
    self.errorCode = errorCode
    self.dataJSON = dataJSON
    self.files = files
    self.dir = dir
    self.stepData = stepData
    self.dataOmitted = dataOmitted
    self.validationErrors = validationErrors
    self.repairAttempted = repairAttempted
  }
}

public struct RoutineLedgerRun: Equatable, Sendable, Identifiable {
  public var id: String { occurrenceId }
  public let occurrenceId: String
  public let subjectId: String
  public let versionId: String
  public let kind: String
  public let recordedAt: String
  public let parentOccurrenceId: String?
  public let state: String
  public let isFailed: Bool
  public let error: String?
  public let errorCode: String?
  public let failedStep: String?
  public let steps: [RoutineLedgerStepResult]
  public let rawResultJSON: String?

  public var displayState: String {
    if isFailed { return "Failed" }
    switch state {
    case "admitted": return "Starting"
    case "claimed": return "Running"
    case "succeeded": return "Completed"
    default: return state.capitalized
    }
  }

  public static func parse(_ item: CoreJSON, stepOrder: [String] = []) -> RoutineLedgerRun? {
    guard let admission = item["admission"],
      let occurrenceId = admission["occurrence_id"]?.text
    else { return nil }
    let subjectId = admission["subject_id"]?.text ?? ""
    let versionId = admission["version_id"]?.text ?? ""
    let kind = admission["kind"]?.text ?? ""
    let recordedAt = admission["recorded_at"]?.text ?? ""
    let parent = item["parent_occurrence_id"]?.text

    let resultObj = item["result"].flatMap { $0 == .null ? nil : $0 }
    let resultState = resultObj?["state"]?.text
    let topError = item["error"]?.text ?? resultObj?["error"]?.text
    let errorCode = resultObj?["error_code"]?.text
    let failedStep = resultObj?["failed_step"]?.text

    let resolvedState: String
    if let resultState, !resultState.isEmpty {
      resolvedState = resultState
    } else if topError != nil {
      resolvedState = "failed"
    } else if item["completion"]?.text != nil {
      resolvedState = "succeeded"
    } else if item["claim_id"]?.text != nil {
      resolvedState = "claimed"
    } else {
      resolvedState = "admitted"
    }

    var parsedSteps: [RoutineLedgerStepResult] = []
    if let stepsMap = resultObj?["steps"]?.fields {
      let orderIndex = Dictionary(stepOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
      let sortedKeys = stepsMap.keys.sorted { a, b in
        let ia = orderIndex[a] ?? Int.max
        let ib = orderIndex[b] ?? Int.max
        return ia == ib ? a < b : ia < ib
      }
      for key in sortedKeys {
        guard let entry = stepsMap[key] else { continue }
        let stepError = entry["error"]?.text
        let stepErrorCode = entry["error_code"]?.text
        let stepState = entry["state"]?.text
          ?? (stepError != nil ? "failed" : entry["result"]?.text != nil ? "succeeded" : "unknown")
        let dataJSON: String? = entry["data"].flatMap { val in
          val == .null ? nil : (try? String(decoding: val.canonicalData(), as: UTF8.self))
        }
        let files = entry["files"]?.values?.compactMap(\.text) ?? []
        let stepDataRef = RoutineStepDataRef.parse(entry["step_data"])
        let dataOmitted = entry["data_omitted"]?.flag ?? false
        let validationErrors = RoutineStepValidationError.parseList(entry["validation_errors"])
        let repairAttempted = entry["repair_attempted"]?.flag ?? false
        parsedSteps.append(RoutineLedgerStepResult(
          stepKey: key,
          inputsJSON: entry["inputs"].flatMap { try? String(decoding: $0.canonicalData(), as: UTF8.self) },
          startedAt: entry["started_at"]?.text,
          finishedAt: entry["finished_at"]?.text,
          state: stepState,
          result: entry["result"]?.text,
          error: stepError,
          errorCode: stepErrorCode,
          dataJSON: dataJSON,
          files: files,
          dir: entry["dir"]?.text,
          stepData: stepDataRef,
          dataOmitted: dataOmitted,
          validationErrors: validationErrors,
          repairAttempted: repairAttempted
        ))
      }
    }

    let rawResult = resultObj.flatMap { try? String(decoding: $0.canonicalData(), as: UTF8.self) }
    return RoutineLedgerRun(
      occurrenceId: occurrenceId,
      subjectId: subjectId,
      versionId: versionId,
      kind: kind,
      recordedAt: recordedAt,
      parentOccurrenceId: parent,
      state: resolvedState,
      isFailed: resolvedState == "failed" || topError != nil || parsedSteps.contains(where: { $0.state == "failed" || $0.error != nil }),
      error: topError,
      errorCode: errorCode,
      failedStep: failedStep,
      steps: parsedSteps,
      rawResultJSON: rawResult
    )
  }
}

/// Chat metadata is a locator only. Resolve it through the current viewer's history.
public struct RoutineRunLink: Equatable, Sendable, Identifiable {
  public let workspace, scope, channel, routine, version, occurrence: String
  public var id: String { occurrence }

  public init?(_ message: MessageRecord) {
    guard !message.deleted, message.raw.range(of: Data("\"routine_run\"".utf8)) != nil,
      let envelope = try? CoreJSON.parse(message.raw),
      let reference = envelope["metadata"]?["routine_run"] else { return nil }
    func uuid(_ key: String) -> String? {
      guard let value = reference[key]?.text, UUID(uuidString: value)?.uuidString.lowercased() == value else { return nil }
      return value
    }
    guard let w = uuid("workspace_id"), w == message.workspaceId,
      let c = uuid("channel_id"), c == message.channelId, let s = uuid("scope_id"),
      let r = uuid("routine_id"), let v = uuid("version_id"), let o = uuid("run_id") else { return nil }
    workspace = w
    channel = c
    scope = s
    routine = r
    version = v
    occurrence = o
  }

  public func matches(_ item: CoreJSON) -> Bool {
    guard let admission = item["admission"] else { return false }
    return admission["workspace_id"]?.text == workspace && admission["channel_id"]?.text == channel
      && admission["subject_id"]?.text == routine && admission["version_id"]?.text == version
      && admission["occurrence_id"]?.text == occurrence
      && (admission["scope_id"] == nil || admission["scope_id"]?.text == scope)
  }
}
