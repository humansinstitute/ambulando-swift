import Foundation

/// App-owned declarations inside the existing v6 config_json fields.
struct RoutineAction: Codable, Sendable {
    enum Kind: String, Codable {
        case document, html_artefact, napplet, file_data, trigger_routine
    }
    let kind: Kind
    let target: String
    let revision: Int
    var edition: String?
    var digest: String?
    var whenTrue: String?

    var permission: String { kind == .trigger_routine ? "routine.invoke" : kind.rawValue + ".read" }

    func validate(_ step: RoutineDraft.Step) throws {
        guard step.functionSource == nil, step.permissions == [permission],
              isLowercaseUUID(target), revision > 0,
              whenTrue.map({ step.inputs[$0] != nil }) ?? true
        else { throw RoutineError.invalidDefinition }
        if kind == .trigger_routine {
            guard let edition, isLowercaseUUID(edition), let digest,
                  digest.wholeMatch(of: /[a-f0-9]{64}/) != nil
            else { throw RoutineError.invalidDefinition }
        } else if edition != nil || digest != nil {
            throw RoutineError.invalidDefinition
        }
    }

    func checkCondition(_ arguments: Data) throws {
        guard let whenTrue else { return }
        guard let fields = try JSONSerialization.jsonObject(with: arguments) as? RoutineObject,
              let flag = fields[whenTrue] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              flag.boolValue else { throw RoutineError.invalidMapping }
    }
}

struct RoutineTrigger: Codable, Sendable {
    enum Kind: String, Codable { case nstack_event, api, routine }
    let kind: Kind
    let source: String
    let version: String?
    var extraConfig: [String: RoutineJSONValue]? = nil

    var config: [String: String] {
        var fields = [kind == .api ? "actor_id" : "subject_id": source]
        fields["version_id"] = version
        return fields
    }

    func configObject() -> RoutineObject {
        let sourceKey = kind == .api ? "actor_id" : "subject_id"
        var fields: RoutineObject = [:]
        if let extraConfig {
            for (k, v) in extraConfig where k != sourceKey && k != "version_id" {
                fields[k] = v.anyValue
            }
        }
        fields[sourceKey] = source
        if let version { fields["version_id"] = version }
        return fields
    }
}

func routineFields<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
}

/// Implemented by trusted host adapters, never by the chat tool.
protocol RoutineActionDriver: Sendable {
    func read(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
              inputs: Data) async throws -> (target: String, revision: Int, result: RoutineResult)
    func child(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
               step: String) async throws -> (engine: ManualRoutine, edition: Data)
}

struct RoutineInvocation: Sendable {
    let kind: RoutineTrigger.Kind
    let source, event: String
    let version: String?
    let scope: RoutineAuthority
    let device: String
    let inputs: Data
    let ancestors: [String]

    // Never take this object from JSON. The event reader must establish
    // provenance and freshness independently of the edition and request body.
    func occurrence(plan: RoutinePlan, expected: RoutineAuthority, machine: String) throws -> String {
        guard expected == scope, device == machine, plan.draft.device == machine,
              isLowercaseUUID(event), ancestors.count < 8, Set(ancestors).count == ancestors.count,
              !ancestors.contains(scope.routine),
              kind == .routine ? ancestors.last == source : ancestors.isEmpty,
              plan.draft.triggers?.contains(where: {
                  $0.kind == kind && $0.source == source && $0.version == version
              }) == true else { throw RoutineError.unsupportedAuthority }
        return try routineOccurrence([scope.origin, scope.service, scope.workspace, scope.app, scope.channel,
            scope.routine, scope.edition, kind.rawValue, source, event])
    }
}

extension ManualRoutine {
    func invoke(_ invocation: RoutineInvocation, edition: Data) async throws -> Data {
        let plan = try RoutinePlan(edition: edition, scope: scope)
        let occurrence = try invocation.occurrence(plan: plan, expected: scope, machine: localDevice)
        return try await run(edition: edition, occurrence: occurrence, inputs: invocation.inputs,
                             invocation: invocation)
    }

    func perform(_ action: RoutineAction, step: String, inputs: Data, startEvent: RoutineAuthority.Head,
                 ancestors: [String], occurrence: String) async throws -> RoutineResult {
        guard let adapter = driver as? any RoutineActionDriver else { throw RoutineError.unsupportedAuthority }
        try action.checkCondition(inputs)
        if action.kind != .trigger_routine {
            let output = try await adapter.read(action, scope: scope, startEvent: startEvent, inputs: inputs)
            guard output.target == action.target, output.revision == action.revision
            else { throw RoutineError.staleVersion }
            return output.result
        }
        let path = ancestors + [scope.routine]
        guard !path.contains(action.target), path.count < 8 else { throw RoutineError.invalidDependency }
        let child = try await adapter.child(action, scope: scope, startEvent: startEvent, step: step)
        let target = child.engine.scope
        guard target.routine == action.target, target.edition == action.edition, target.snapshot == action.digest,
              target.origin == scope.origin, target.service == scope.service, target.owner == scope.owner,
              target.workspace == scope.workspace, target.app == scope.app, target.channel == scope.channel,
              target.installation == scope.installation, child.engine.localDevice == localDevice,
              child.engine.pool === pool,
              try RoutinePlan(edition: child.edition, scope: target).number == action.revision
        else { throw RoutineError.unsupportedAuthority }
        guard case let .started(claim, _) = startEvent else { throw RoutineError.unsupportedAuthority }
        let request = RoutineInvocation(kind: .routine, source: scope.routine,
            event: claim, version: nil, scope: target, device: localDevice,
            inputs: inputs, ancestors: path)
        let data = try await child.engine.invoke(request, edition: child.edition)
        try Task.checkCancellation()
        return RoutineResult(result: "Completed " + target.routine, data: data)
    }
}

protocol TriggerAdmission: ManualRoutineDriver {
    func verify(_ invocation: RoutineInvocation) async throws
    /// Atomically consume the authenticated event and create the linked run.
    func admit(_ invocation: RoutineInvocation, occurrence: String) async throws -> String
}

struct ScopedRoutineActions: RoutineActionDriver {
    let client: NStackAgentClient
    let binding: WorkspaceEnrollmentBinding
    let ledger: RoutineLedger
    let children: [String: (engine: ManualRoutine, edition: Data)]
    let current: @Sendable () throws -> Bool
    var device: RoutineMachine? = nil

    func read(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
              inputs: Data) async throws -> (target: String, revision: Int, result: RoutineResult) {
        guard scope == ledger.scope, try current(), case .started(_, let occurrence) = startEvent,
              try await ledger.startForRun(occurrence) == startEvent
        else { throw RoutineError.unsupportedAuthority }
        let bytes = try await client.routineAsset(action, scope: scope, binding: binding, device: device, current: current)
        return (action.target, action.revision, try action.decode(bytes, scope: scope, inputs: inputs))
    }

    func child(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
               step: String) async throws -> (engine: ManualRoutine, edition: Data) {
        guard scope == ledger.scope, try current(), case .started(_, let occurrence) = startEvent,
              try await ledger.startForRun(occurrence) == startEvent,
              let child = children[action.target] else { throw RoutineError.unsupportedAuthority }
        return child
    }
}

extension RoutineAction {
    func decode(_ bytes: Data, scope: RoutineAuthority, inputs: Data) throws -> RoutineResult {
        let doc = kind == .document
        guard kind != .trigger_routine, bytes.count <= 131072,
              let envelope = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
              let row = envelope[doc ? "doc" : "file"] as? RoutineObject,
              row["workspace_id"] as? String == scope.workspace, row["channel_id"] as? String == scope.channel,
              row["id"] as? String == target, row["record_state"] as? String != "archived",
              row["archived_at"] as? String == nil, row["deleted_at"] as? String == nil,
              let version = row["row_version"], String(describing: version) == String(revision),
              let body = envelope[doc ? "body" : "object"] as? RoutineObject,
              body["encoding"] as? String == "base64", let raw = body["base64_data"] as? String,
              let data = Data(base64Encoded: raw), data.count <= 32768,
              SHA256Hex.of(data) == body["sha256_hex"] as? String,
              let text = String(data: data, encoding: .utf8)
        else { throw RoutineError.staleVersion }
        if doc {
            guard let object = row["storage_object_id"] as? String, isLowercaseUUID(object),
                  body["object_id"] as? String == object else { throw RoutineError.invalidResult }
        }
        if kind == .html_artefact || kind == .napplet {
            guard let metadata = row["metadata"] as? RoutineObject, metadata["html_artifact"] as? Bool == true,
                  (body["content_type"] as? String)?.split(separator: ";").first == "text/html",
                  kind != .napplet || metadata["napplet"] is RoutineObject
            else { throw RoutineError.invalidResult }
        }
        let args = try JSONSerialization.jsonObject(with: inputs) as? RoutineObject
        let result: Data
        if let field = args?["field"] {
            guard kind == .file_data, let key = field as? String,
                  let object = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
                  let selected = object[key] else { throw RoutineError.invalidMapping }
            result = Data(try routineJSON(selected).utf8)
        } else {
            result = Data(try routineJSON(text).utf8)
        }
        return RoutineResult(result: "Read " + kind.rawValue + " revision " + String(revision), data: result)
    }
}
