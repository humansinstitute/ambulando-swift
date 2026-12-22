import Foundation

/// Desktop request to report this machine's usable model IDs on its workspace device record (`execution/device`, path
/// `models`). The desktop supplies only the managed relay's public tariff list; the host decides what is usable here and
/// signs with its installation key. No credential, endpoint or harness version is ever reported.
public struct WorkspaceModelReport: Codable, Sendable, Equatable {
    public let origin, service, workspace, app, binding, manifest: String
    public let catalogue: [String]

    public init(origin: String, service: String, workspace: String, app: String, binding: String, manifest: String, catalogue: [String]) {
        self.origin = origin
        self.service = service
        self.workspace = workspace
        self.app = app
        self.binding = binding
        self.manifest = manifest
        self.catalogue = catalogue
    }
}

enum MachineModels {
    /// NStack's machine record: up to 256 identifiers of at most 128 characters.
    static let limit = 256

    static func valid(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/@+\-]{0,127}/) != nil
    }

    /// Harness-qualified identifiers (storage 7 contract): a bare `<harness>` when that harness CLI only supports its own
    /// default (the CLI adapters pass no model), and `pi/<model>` for each managed relay model the bundled Pi runtime can
    /// use now. Nothing is installed or assumed and there is no built-in catalogue; an empty list means nothing is usable.
    static func usable(installed: [BYOCLIKind], piAvailable: Bool, catalogue: [String]) -> [String] {
        let defaults = Set(installed.map(\.rawValue)).sorted()
        let managed = piAvailable ? Set(catalogue.map { "pi/" + $0 }.filter(valid)).sorted() : []
        return Array((defaults + managed).prefix(limit))
    }
}

extension RoutineMachine {
    func modelRequest(_ report: WorkspaceModelReport, modelIds: [String], manifest: String? = nil) throws -> URLRequest {
        let manifest = manifest ?? report.manifest
        guard RoutineTool.acceptedDigests.contains(manifest), modelIds.count <= MachineModels.limit,
              Set(modelIds).count == modelIds.count, modelIds.allSatisfy(MachineModels.valid) else {
            throw RoutineError.unsupportedAuthority
        }
        return try workspaceRequest(origin: report.origin, service: report.service, workspace: report.workspace,
                                    app: report.app, binding: report.binding, path: "models",
                                    body: ["model_ids": modelIds], manifest: manifest)
    }
}

extension LocalAgentRegistry {
    func usableModelIds(catalogue: [String]) -> [String] {
        let installed = BYOCLIKind.allCases.filter { CLISDKAdapter.discoverExecutable(for: $0) != nil }
        return MachineModels.usable(installed: installed, piAvailable: engines["primary"]?.piRunner != nil, catalogue: catalogue)
    }

    /// Signs and sends the full current list. Succeeds only when NStack echoes this binding and exactly this list.
    func reportModels(_ report: WorkspaceModelReport) async throws -> Data {
        let machine = try RoutineMachine(store: secretStore)
        let ids = usableModelIds(catalogue: report.catalogue)
        _ = try machine.modelRequest(report, modelIds: ids)
        let client = try engine(id: nil).nstackClient
        let discovery = try await client.discover(origin: report.origin)
        guard discovery.originMatchesRequested, discovery.towerNpub == report.service else { throw RoutineError.unsupportedAuthority }
        let key = DeviceManifest.key(origin: report.origin, workspace: report.workspace, app: report.app)
        let data = try await client.deviceSend(key, preferring: report.manifest, current: { true }) {
            try machine.modelRequest(report, modelIds: ids, manifest: $0)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? RoutineObject,
              object["binding_id"] as? String == report.binding, object["model_ids"] as? [String] == ids
        else { throw RoutineError.writeUnconfirmed }
        for engine in engines.values { await engine.rememberModels(key: key, ids: ids) }
        return data
    }
}
