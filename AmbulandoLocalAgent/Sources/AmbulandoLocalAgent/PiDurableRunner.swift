import Foundation

// The host observes the HTTP status. Only the worker can authenticate
// the entire encrypted response, including the final chunk.
struct ManagedResponseJournal {
    private var pending: [Int: (call: String, status: Int)] = [:]

    static func rejectionStatus(_ status: Int) -> String {
        [400, 402, 403, 429].contains(status) ? "rejected" : "uncertain"
    }

    // A 429 frame authorizes a retry. Never release it before the write commits.
    static func failureFrame(id: Int, call: String?, status: Int, code: String, message: String,
                             db: LocalAgentDatabase) throws -> [String: Any] {
        if let call {
            try db.updateSideEffect(id: call, status: rejectionStatus(status), result: "\(status) \(code)")
        }
        return ["t": "gw_error", "id": id, "status": status, "code": code, "message": message]
    }

    mutating func received(id: Int, call: String, status: Int, encrypted: Bool, db: LocalAgentDatabase) throws {
        try db.updateSideEffect(id: call, status: "uncertain", result: "HTTP \(status)")
        if encrypted && ((200...299).contains(status) || status == 429) {
            pending[id] = (call, status)
        }
    }

    mutating func confirm(id: Int, rejected: Bool, db: LocalAgentDatabase) throws -> Bool {
        guard let entry = pending[id], rejected == (entry.status == 429) else { return false }
        try db.updateSideEffect(id: entry.call, status: rejected ? "rejected" : "completed",
                                result: rejected ? "Authenticated HTTP 429" : "Authenticated EHBP response")
        pending.removeValue(forKey: id)
        return true
    }
}

public struct PiDurableProbeResult: Codable, Sendable, Equatable {
    public let pid: Int
    public let node: String
    public let platform: String
    public let piDurable: String?
    public let piAi: String?
    public let chord: String?
    public let piSchema: String?
    public let envKeys: [String]
}

public struct PiDurableRunOutput: Sendable, Equatable {
    public let status: String
    public let answerText: String
    public let piDurableVersion: String?
    public let nodeVersion: String?
    public let gatewayRequests: Int
    public let toolBlockedCount: Int
    public let errorCode: String?
    public let rawResultJSON: String
}

public struct PiDurablePaths: Sendable {
    public let nodeExecutable: URL
    public let workerScript: URL
    public let hostPrivateRoot: URL

    let runtimeDirectory: URL

    public init(nodeExecutable: URL, workerScript: URL, hostPrivateRoot: URL, runtimeDirectory: URL? = nil) {
        self.runtimeDirectory = runtimeDirectory ?? workerScript.deletingLastPathComponent()
        self.nodeExecutable = nodeExecutable
        self.workerScript = workerScript
        self.hostPrivateRoot = hostPrivateRoot
    }

    public static func locateDefault(hostPrivateRoot: URL, bundleResources: URL? = Bundle.main.resourceURL) -> PiDurablePaths? {
        // The real executable, not argv[0]: launchd / LaunchServices may pass argv[0] verbatim.
        let exeURL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        // When running as a bundled .app (e.g. AmbulandoAgentHost.app inside Ambulando.app), require the bundled runtime
        // strictly so missing runtime assets cannot silently mask themselves by falling back to a developer checkout.
        let allowDevFallbacks = bundleURL.pathExtension != "app"
        return locate(
            executableURL: exeURL,
            bundleResources: bundleResources,
            hostPrivateRoot: hostPrivateRoot,
            allowDevFallbacks: allowDevFallbacks
        )
    }

    public static func locate(
        executableURL: URL,
        bundleResources: URL?,
        hostPrivateRoot: URL,
        allowDevFallbacks: Bool
    ) -> PiDurablePaths? {
        let fm = FileManager.default
        let exeURL = executableURL.resolvingSymlinksInPath()
        // The helper is a nested app (Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/...) or a bare
        // executable in Contents/Helpers; the runtime lives in the enclosing Ambulando.app's Resources either way.
        var ancestorResources: [URL] = []
        var cursor = exeURL.deletingLastPathComponent()
        for _ in 0..<7 {
            ancestorResources.append(cursor.deletingLastPathComponent().appendingPathComponent("Resources", isDirectory: true))
            cursor = cursor.deletingLastPathComponent()
        }

        var candidateNodes: [URL] = ancestorResources.map { $0.appendingPathComponent("LocalAgentRuntime/node/bin/node") }
        var candidateWorkers: [URL] = ancestorResources.map { $0.appendingPathComponent("LocalAgentRuntime/worker.mjs") }
        if let bundleResources {
            candidateNodes.append(bundleResources.appendingPathComponent("LocalAgentRuntime/node/bin/node"))
            candidateWorkers.append(bundleResources.appendingPathComponent("LocalAgentRuntime/worker.mjs"))
        }

        if allowDevFallbacks {
            let home = fm.homeDirectoryForCurrentUser
            candidateNodes.append(contentsOf: [
                home.appendingPathComponent(".local/bin/node"),
                URL(fileURLWithPath: "/opt/homebrew/bin/node"),
                URL(fileURLWithPath: "/usr/local/bin/node"),
            ])
            if let envPath = ProcessInfo.processInfo.environment["PATH"] {
                for dir in envPath.split(separator: ":") {
                    candidateNodes.append(URL(fileURLWithPath: String(dir), isDirectory: true).appendingPathComponent("node"))
                }
            }
            candidateWorkers.append(URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true).appendingPathComponent("LocalAgentRuntime/worker.mjs"))
            // Package-relative fallback for `swift test` runs invoked from AmbulandoLocalAgent/.
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // AmbulandoLocalAgent
                .deletingLastPathComponent() // Sources
                .deletingLastPathComponent() // AmbulandoLocalAgent pkg
                .deletingLastPathComponent() // repo root
            candidateWorkers.append(repoRoot.appendingPathComponent("LocalAgentRuntime/worker.mjs"))
        }

        guard let node = candidateNodes.first(where: { fm.isExecutableFile(atPath: $0.path) }),
              let worker = candidateWorkers.first(where: { fm.fileExists(atPath: $0.path) }) else {
            return nil
        }
        return PiDurablePaths(nodeExecutable: node, workerScript: worker, hostPrivateRoot: hostPrivateRoot)
    }
}

public struct PicoUSDAmount: Codable, Sendable, Equatable {
    public let pico_usd: String
    public let display: String
}

public struct ManagedCallReceipt: Codable, Sendable, Equatable {
    public let call_id: String?
    public let state: String?
    public let ciphertext_sha256: String?
    public let upstream_host: String?
    public let path: String?
}

public struct ManagedRelayErrorDetail: Codable, Sendable, Equatable {
    public let error: String
    public let message: String?
    public let available: PicoUSDAmount?
    public let topup_options_usd_cents: [Int]?
    public let receipt: ManagedCallReceipt?
}

/// Runs actual `@earendil-works/pi-durable` 1.5.0 via Node.js with:
/// - Swift host inference gateway (credentials NEVER enter child process)
/// - Kernel-enforced internet-off, read-only folder, and Keychain/vault isolation
/// - Live mid-run internet revocation & deterministic cancellation
public actor PiDurableRunner {
    private let paths: PiDurablePaths
    private let secretStore: LocalAgentSecretStore
    private let identity: LocalAgentIdentity
    private let db: LocalAgentDatabase
    private let providerAccount: String
    private let routerKey: (@Sendable (ProviderMode) async -> String?)?
    private var runningMode: ProviderMode?
    private let session: URLSession
    struct RepairProbe: Sendable {
        let prepared: @Sendable (URL) async throws -> Void
        let launched: @Sendable () -> Void
    }

    struct RepairAdmission: Sendable {
        let generation: UUID
        let binding: WorkspaceEnrollmentBinding
        let provider: ProviderConfiguration
        let folders: [FolderGrant]
        let internet: InternetPermissionGrant
        let current: (@Sendable () throws -> Bool)?
        let probe: RepairProbe?
    }

    private var repairAdmission: RepairAdmission?
    func prepareRepair(_ admission: RepairAdmission) { repairAdmission = admission }

    private var activeProcess: ManagedProcess?
    private var activeRunHadInternet = false

    public init(
        paths: PiDurablePaths,
        secretStore: LocalAgentSecretStore,
        identity: LocalAgentIdentity,
        db: LocalAgentDatabase,
        providerAccount: String = "openrouter",
        routerKey: (@Sendable (ProviderMode) async -> String?)? = nil,
        urlSession: URLSession? = nil
    ) {
        self.providerAccount = providerAccount
        self.routerKey = routerKey
        self.paths = paths
        self.secretStore = secretStore
        self.identity = identity
        self.db = db
        if let urlSession {
            self.session = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 120
            cfg.timeoutIntervalForResource = 300
            cfg.httpCookieStorage = nil
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg)
        }
    }

    private func cleanChildEnvironment(scratchDir: URL) -> [String: String] {
        let basePath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let nodeBinDir = paths.nodeExecutable.deletingLastPathComponent().path
        return [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": scratchDir.path, "AMBULANDO_HOME": scratchDir.path,
            "PATH": "\(nodeBinDir):\(basePath)",
            "NODE_NO_WARNINGS": "1",
            "LANG": "en_US.UTF-8",
        ]
    }

    private var runtimePaths: [String] {
        [paths.nodeExecutable, paths.runtimeDirectory].map { canonicalFilesystemPath($0.path) }
    }

    public func probe() async throws -> PiDurableProbeResult {
        let scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ambulando-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }

        let profile = try MinimalKernelPolicy.runnerProfile(
            internetAllowed: false,
            readOnly: [], readWrite: [], runtime: runtimePaths,
            hostPrivateRoot: paths.hostPrivateRoot.path, cliHome: scratch.path
        )
        try Task.checkCancellation()
        let proc = try ManagedProcess.launch(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, paths.nodeExecutable.path, paths.workerScript.path],
            environment: cleanChildEnvironment(scratchDir: scratch),
            directory: scratch.path
        )
        defer { Task { _ = await proc.terminate(grace: 1) } }

        for await line in proc.lines {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["t"] as? String else { continue }
            if type == "hello" {
                proc.send("{\"t\":\"probe\"}")
            } else if type == "probe_result", let probeObj = json["probe"] {
                let probeData = try JSONSerialization.data(withJSONObject: probeObj)
                return try JSONDecoder().decode(PiDurableProbeResult.self, from: probeData)
            }
        }
        throw LocalAgentError.message("Pi Durable probe exited without result: \(proc.stderrDiagnostic)")
    }

    func isRunningRouter(_ mode: ProviderMode) -> Bool { runningMode == mode && activeProcess != nil }

    func cancelRouter(_ mode: ProviderMode) async {
        if runningMode == mode { await cancelActive() }
    }

    public func cancelActive() async {
        guard let proc = activeProcess else { return }
        _ = proc.send("{\"t\":\"cancel\"}")
        _ = await proc.terminate(grace: 2)
        activeProcess = nil
        activeRunHadInternet = false
    }

    /// Immediately enforces internet revocation on a running worker.
    /// Signals worker AND terminates an active internet-permitted process so kernel network-deny applies immediately.
    public func enforceInternetRevocation() async {
        guard let proc = activeProcess else { return }
        _ = proc.send("{\"t\":\"internet_revoked\"}")
        if activeRunHadInternet {
            db.log("info", category: "permissions", "Internet revoked mid-run; terminating internet-permitted worker process.")
            _ = await proc.terminate(grace: 1)
            activeProcess = nil
            activeRunHadInternet = false
        }
    }

    public func run(
        jobId: String,
        bindingId: String,
        prompt: String,
        workDir: String,
        folders: [FolderGrant],
        internetGrant: InternetPermissionGrant,
        provider: ProviderConfiguration,
        routineOnly: Bool = false,
        routineSave: String? = nil,
        remote: Bool = false,
        confineWritesToGrants: Bool = false,
        instructions: String? = nil,
        history: [[String: String]] = [],
        onHostTool: (@Sendable (String, [String: Any]) async throws -> String)? = nil,
        routineActivity: (@Sendable (RoutineActivity) -> Void)? = nil,
        progress: AsyncStream<LocalAgentProgress>.Continuation? = nil,
        onEvent: (@Sendable (String) -> Void)? = nil
    ) async throws -> PiDurableRunOutput {
        if provider.mode == .byoNumes && provider.modelId.isEmpty { throw LocalAgentError.message("Select a Numes model before running this agent.") }
        guard activeProcess == nil else {
            throw LocalAgentError.message("Another Pi Durable job is already running.")
        }

        let scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ambulando-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }

        if let routineSave {
            guard routineOnly, confineWritesToGrants, provider.mode.usesRouter,
                  ["initial", "repair"].contains(routineSave) else { throw RoutineError.unsupportedAuthority }
        }
        if routineOnly {
            guard folders.isEmpty, !internetGrant.isCurrentlyAllowed(), !provider.unrestrictedLocalExecution,
                  onHostTool == nil, history.isEmpty,
                  provider.mode.usesRouter || provider.mode == .managedTinfoil
            else { throw RoutineError.unsupportedAuthority }
        }
        let internetAllowedNow = internetGrant.isCurrentlyAllowed()
        let readOnlyPaths = folders.filter { $0.mode == .readOnly }.map(\.canonicalPath)
        let unrestricted = provider.unrestrictedLocalExecution && !confineWritesToGrants && !remote
        let profile = try MinimalKernelPolicy.runnerProfile(
            internetAllowed: internetAllowedNow, unrestricted: unrestricted,
            readOnly: readOnlyPaths, readWrite: folders.filter { $0.mode == .readWrite }.map(\.canonicalPath),
            runtime: runtimePaths, hostPrivateRoot: paths.hostPrivateRoot.path, cliHome: scratch.path
        )

        let environment = cleanChildEnvironment(scratchDir: scratch)
        func spawn() throws -> ManagedProcess {
            try Task.checkCancellation()
            return try ManagedProcess.launch(
                executable: "/usr/bin/sandbox-exec",
                arguments: ["-p", profile, paths.nodeExecutable.path, paths.workerScript.path],
                environment: environment,
                directory: routineSave == nil ? workDir : scratch.path
            )
        }
        let proc: ManagedProcess
        if routineSave == "repair" {
            guard let admission = repairAdmission else { throw RoutineError.unsupportedAuthority }
            repairAdmission = nil
            try await admission.probe?.prepared(scratch)
            guard activeProcess == nil, try admission.current?() != false else { throw RoutineError.unsupportedAuthority }
            proc = try db.admitRepair(admission.generation, binding: admission.binding,
                provider: admission.provider, folders: admission.folders, internet: admission.internet, spawn: spawn)
            admission.probe?.launched()
        } else {
            proc = try spawn()
        }
        runningMode = provider.mode
        activeProcess = proc
        activeRunHadInternet = internetAllowedNow

        // Schedule automatic revocation timer if a timed 24h/7d internet grant expires mid-run.
        var expiryTask: Task<Void, Never>?
        if internetAllowedNow, let expiresAt = internetGrant.expiresAt {
            let delay = max(0.05, expiresAt.timeIntervalSinceNow)
            expiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.enforceInternetRevocation()
            }
        }
        defer {
            expiryTask?.cancel()
            activeProcess = nil
            activeRunHadInternet = false
        }

        let sessionDb = scratch.appendingPathComponent("pi-durable-session.sqlite").path
        let iso = ISO8601DateFormatter()
        let runSpec: [String: Any] = [
            "routineOnly": routineOnly,
            "routineSave": routineSave ?? "",
            "routineStep": routineActivity != nil || confineWritesToGrants,
            "managedTinfoil": provider.mode == .managedTinfoil,
            "managedCallLimit": provider.managedCallLimit,
            "model": [
                "id": provider.modelId,
                "contextWindow": provider.mode.usesRouter ? (provider.routerContext ?? 128_000) : 128_000,
            ],
            "workDir": routineSave == nil ? canonicalFilesystemPath(workDir) : scratch.path,
            "sessionDb": sessionDb,
            "folders": folders.map { ["path": $0.canonicalPath, "mode": $0.mode.rawValue] },
            "unrestrictedLocal": unrestricted,
            "internet": [
                "allowed": internetAllowedNow,
                "mode": internetGrant.mode.rawValue,
                "expiresAt": internetGrant.expiresAt.map { iso.string(from: $0) } as Any,
            ],
            "instructions": instructions ?? "You are Ambulando's local Mac agent running on Pi Durable 1.5.0. Use local tools honestly and report verified results.",
            "history": history,
            "hostTools": onHostTool == nil ? [] : RoutineTool.allCases.map(\.rawValue),
            "prompt": prompt,
        ]

        var terminalOutput: PiDurableRunOutput?
        var lastGatewayErrorCode: String?
        var managedFailure: RuntimeEvent?
        var partialReport: String?
        var metrics: ManagedTurnMetrics?
        var pendingVerification = ManagedResponseJournal()

        for await line in proc.lines {
            guard let data = line.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = frame["t"] as? String else { continue }

            if let progress, let update = LocalAgentProgress.pi(frame) { progress.yield(update) }
            if provider.mode == .managedTinfoil, ["result", "fatal", "cancelled"].contains(type),
               let row = (frame["result"] as? [String: Any] ?? frame)["metrics"] as? [String: Any],
               let payload = try? JSONSerialization.data(withJSONObject: row),
               let report = try? JSONDecoder().decode(ManagedTurnMetrics.self, from: payload) {
                metrics = report
                try? db.appendTranscript(jobId: jobId, chunk: report.summary + "\n")
                db.recordRuntime(.init(stage: .job, reason: .turn_summary, provider: provider.mode, metrics: report))
            }
            switch type {
            case "hello":
                let startFrame: [String: Any] = ["t": "start", "run": runSpec]
                let startData = try JSONSerialization.data(withJSONObject: startFrame)
                if proc.send(String(decoding: startData, as: UTF8.self)) { routineActivity?(.promptSent) }

            case "managed_rejected":
                do {
                    guard let id = frame["id"] as? Int,
                          try pendingVerification.confirm(id: id, rejected: true, db: db) else {
                        throw LocalAgentError.message("Unconfirmed managed relay rejection.")
                    }
                } catch {
                    // Stop before consuming any queued retry from this worker.
                    _ = await proc.terminate(grace: 1)
                    throw error
                }
            case "managed_verified":
                if let id = frame["id"] as? Int, try pendingVerification.confirm(id: id, rejected: false, db: db) {
                    lastGatewayErrorCode = nil
                    managedFailure = nil
                }
            case "managed_error":
                // A concrete host error (e.g. HTTP 402) outranks the SDK's wrapper.
                if provider.mode == .managedTinfoil, managedFailure == nil {
                    let stage = RuntimeEvent.Stage(rawValue: frame["stage"] as? String ?? "") ?? .inference
                    let reason = RuntimeEvent.Reason(rawValue: frame["reason"] as? String ?? "") ?? .managed_transport_failed
                    managedFailure = RuntimeEvent(stage: stage, reason: reason, http: frame["status"] as? Int)
                    lastGatewayErrorCode = stage == .attestation ? "managed_attestation_failed" : reason.rawValue
                }
            case "gw_req":
                routineActivity?(.modelRequest)
                let reqId = frame["id"] as? Int ?? 0
                let gatewayOutcome = await handleGatewayRequest(
                    reqId: reqId,
                    pendingVerification: &pendingVerification,
                    managedFailure: &managedFailure,
                    frame: frame.compactMapValues { $0 as? String },
                    jobId: jobId,
                    bindingId: bindingId,
                    provider: provider,
                    proc: proc
                )
                if let code = gatewayOutcome {
                    lastGatewayErrorCode = code
                }

            case "tool_req":
                let reqId = frame["id"] as? String ?? ""
                let name = frame["name"] as? String ?? ""
                let input = frame["input"] as? [String: Any] ?? [:]
                var reply: [String: Any] = ["t": "tool_res", "id": reqId]
                do {
                    guard let onHostTool else { throw LocalAgentError.message("Host tools unavailable for this job.") }
                    reply["ok"] = true
                    reply["text"] = try await onHostTool(name, input)
                } catch {
                    reply["ok"] = false
                    reply["error"] = error.localizedDescription
                }
                if let encoded = try? JSONSerialization.data(withJSONObject: reply) {
                    _ = proc.send(String(decoding: encoded, as: UTF8.self))
                }

            case "progress":
                if let text = frame["text"] as? String {
                    try? db.appendTranscript(jobId: jobId, chunk: text + "\n")
                    onEvent?(text)
                }

            case "tool_event":
                routineActivity?(.toolEvent)
                let tool = frame["tool"] as? String ?? "tool"
                let ok = frame["ok"] as? Bool ?? false
                let summary = frame["summary"] as? String ?? ""
                let entry = "[\(tool):\(ok ? "ok" : "denied/err")] \(summary)\n"
                try? db.appendTranscript(jobId: jobId, chunk: entry)
                onEvent?(entry)

            case "result":
                let res = frame["result"] as? [String: Any] ?? [:]
                let raw = (try? JSONSerialization.data(withJSONObject: res)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let idle = res["reason"] as? String == "worker_idle_timeout"
                let status = idle ? "failed" : (res["status"] as? String ?? "malformed")
                let answerObj = res["answer"] as? [String: Any]
                let answerText = answerObj?["text"] as? String ?? (res["detail"] as? String ?? "")
                if metrics?.stop == .call_limit, let text = answerObj?["text"] as? String, !text.isEmpty {
                    partialReport = SecretRedactor.redact(text)
                }
                let stats = res["toolStats"] as? [String: Any]
                terminalOutput = PiDurableRunOutput(
                    status: status,
                    answerText: idle ? "The agent stopped after 30 minutes without model or tool progress. Check partial work before retrying." : answerText,
                    piDurableVersion: res["piDurable"] as? String,
                    nodeVersion: res["node"] as? String,
                    gatewayRequests: res["gatewayRequests"] as? Int ?? 0,
                    toolBlockedCount: stats?["blocked"] as? Int ?? 0,
                    errorCode: idle ? "worker_idle_timeout" : lastGatewayErrorCode,
                    rawResultJSON: raw
                )

            case "cancelled":
                terminalOutput = PiDurableRunOutput(
                    status: "cancelled",
                    answerText: "Cancelled; review any partial local changes.",
                    piDurableVersion: "1.5.0",
                    nodeVersion: nil,
                    gatewayRequests: 0,
                    toolBlockedCount: 0,
                    errorCode: "cancelled",
                    rawResultJSON: "{}"
                )

            case "fatal":
                let msg = SecretRedactor.redact(frame["message"] as? String ?? "Worker fatal error")
                terminalOutput = PiDurableRunOutput(
                    status: "failed",
                    answerText: msg,
                    piDurableVersion: nil,
                    nodeVersion: nil,
                    gatewayRequests: 0,
                    toolBlockedCount: 0,
                    errorCode: lastGatewayErrorCode ?? "worker_fatal",
                    rawResultJSON: "{}"
                )

            default:
                break
            }
        }

        _ = await proc.wait()
        _ = await proc.terminate(grace: 1)

        // Aborting a stalled request can also generate a transport cancellation.
        if let terminalOutput, terminalOutput.errorCode == "worker_idle_timeout" { return terminalOutput }
        if let report = metrics, let stop = report.stop, terminalOutput?.status != "cancelled" {
            let partial = stop == .call_limit
                ? (partialReport ?? "Results remain unverified. Check local changes before resuming unfinished work.") + "\n\n"
                : ""
            return PiDurableRunOutput(
                status: "failed", answerText: partial + stop.message + " " + report.summary,
                piDurableVersion: terminalOutput?.piDurableVersion, nodeVersion: terminalOutput?.nodeVersion,
                gatewayRequests: report.calls, toolBlockedCount: terminalOutput?.toolBlockedCount ?? 0,
                errorCode: stop.rawValue, rawResultJSON: terminalOutput?.rawResultJSON ?? "{}")
        }
        if let managedFailure, terminalOutput?.status != "cancelled" {
            db.recordRuntime(managedFailure)
            return PiDurableRunOutput(
                status: "failed", answerText: managedFailure.managedMessage + (metrics.map { " " + $0.summary } ?? ""),
                piDurableVersion: terminalOutput?.piDurableVersion, nodeVersion: terminalOutput?.nodeVersion,
                gatewayRequests: terminalOutput?.gatewayRequests ?? 0,
                toolBlockedCount: terminalOutput?.toolBlockedCount ?? 0,
                errorCode: lastGatewayErrorCode ?? managedFailure.reason.rawValue, rawResultJSON: terminalOutput?.rawResultJSON ?? "{}")
        }
        if let terminalOutput {
            if provider.mode == .managedTinfoil, !["done", "cancelled"].contains(terminalOutput.status) {
                return PiDurableRunOutput(
                    status: "failed", answerText: "The managed agent stopped without a final answer. Check the latest job and partial work before retrying." + (metrics.map { " " + $0.summary } ?? ""),
                    piDurableVersion: terminalOutput.piDurableVersion, nodeVersion: terminalOutput.nodeVersion,
                    gatewayRequests: terminalOutput.gatewayRequests, toolBlockedCount: terminalOutput.toolBlockedCount,
                    errorCode: terminalOutput.errorCode ?? "managed_incomplete", rawResultJSON: terminalOutput.rawResultJSON)
            }
            return terminalOutput
        }
        return PiDurableRunOutput(
            status: "failed",
            answerText: "Pi Durable worker exited without a result: \(proc.stderrDiagnostic)",
            piDurableVersion: nil,
            nodeVersion: nil,
            gatewayRequests: 0,
            toolBlockedCount: 0,
            errorCode: lastGatewayErrorCode ?? "worker_exit",
            rawResultJSON: "{}"
        )
    }

    private func sendFrame(_ frame: [String: Any], to proc: ManagedProcess) {
        if let data = try? JSONSerialization.data(withJSONObject: frame) {
            _ = proc.send(String(decoding: data, as: UTF8.self))
        }
    }

    /// Host-side inference gateway. Attaches BYO OpenRouter key OR managed Tinfoil NIP-98 headers without exposing secrets to worker.
    private func handleGatewayRequest(
        reqId: Int,
        pendingVerification: inout ManagedResponseJournal,
        managedFailure: inout RuntimeEvent?,
        frame: [String: String],
        jobId: String,
        bindingId: String,
        provider: ProviderConfiguration,
        proc: ManagedProcess
    ) async -> String? {
        var journalId: String?
        let managed = provider.mode == .managedTinfoil
        let stage: RuntimeEvent.Stage = frame["method"] == "GET" ? .attestation : .inference
        var localReason: RuntimeEvent.Reason? = .invalid_request
        do {
            var request: URLRequest

            switch provider.mode {
            case .byoOpenRouter, .byoNumes:
                let live = try db.providerConfig()
                let numes = provider.mode == .byoNumes
                var endpoint = URL(string: numes ? "https://api.numes.ai/api/v1/chat/completions" : "https://openrouter.ai/api/v1/chat/completions")!
                var credential = await routerKey?(provider.mode)
                // Loopback fixtures may use only an explicitly seeded, in-memory test secret.
                if !numes, let fixture = secretStore as? InMemorySecretStore,
                   let url = URL(string: provider.openRouterBaseURL + "/chat/completions"),
                   url.scheme == "http", url.host == "127.0.0.1" {
                    endpoint = url
                    if credential == nil {
                        credential = try fixture.read(service: KeychainLocalAgentSecretStore.providerService, account: providerAccount)
                            .map { String(decoding: $0, as: UTF8.self) }
                    }
                }
                guard !Task.isCancelled, activeProcess === proc, live.mode == provider.mode, live.modelId == provider.modelId,
                      let apiKey = credential, !apiKey.isEmpty else {
                    sendFrame(["t": "gw_error", "id": reqId, "status": 401, "code": "missing_openrouter_key", "message": "Unlock Ambulando and check this agent’s provider access."], to: proc)
                    return "missing_openrouter_key"
                }
                request = URLRequest(url: endpoint)
                request.httpMethod = "POST"
                request.httpBody = Data((frame["body"] ?? "{}").utf8)
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Ambulando Mac Local Agent", forHTTPHeaderField: "X-Title")

            case .managedTinfoil:
                let live = try db.providerConfig()
                guard live.mode == .managedTinfoil, live.tinfoilGrantId == provider.tinfoilGrantId,
                      live.managedBoundary == provider.managedBoundary,
                      live.tinfoilPayerAccountId == provider.tinfoilPayerAccountId,
                      live.permitsSpending(at: Date()), provider.permitsSpending(at: Date()) else {
                    throw LocalAgentError.message("Spending permission expired or was revoked.")
                }
                guard let relayOrigin = provider.tinfoilRelayOrigin?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      let grantId = provider.tinfoilGrantId, isLowercaseUUID(grantId),
                      let origin = URL(string: relayOrigin),
                      let path = frame["path"],
                      let url = URL(string: relayOrigin + "/v1/relay" + path) else {
                    sendFrame(["t": "gw_error", "id": reqId, "status": 400, "code": "managed_tinfoil_unconfigured",
                               "message": "Managed relay origin and grant are required."], to: proc)
                    managedFailure = .init(stage: .setup, reason: .managed_tinfoil_unconfigured)
                    return "managed_tinfoil_unconfigured"
                }
                let policy = AgentSigningPolicy(allowedRelayOrigin: try AgentSigningPolicy.normalizedOrigin(origin))
                request = URLRequest(url: url)
                request.httpShouldHandleCookies = false
                if frame["method"] == "GET",
                   path.hasPrefix("/router-attestation?") || path.hasPrefix("/.well-known/tinfoil-attestation?") {
                    localReason = .signing
                    let auth = try identity.managedRelayAuthorization(url: url, method: "GET", ciphertextBody: nil, policy: policy)
                    request.setValue(auth, forHTTPHeaderField: "Authorization")
                    break
                }
                guard frame["method"] == "POST", path == "/v1/chat/completions",
                      let encoded = frame["ciphertext"],
                      let bodyData = Data(base64Encoded: encoded), !bodyData.isEmpty,
                      let key = frame["key"], [64, 2240].contains(key.utf8.count),
                      key.allSatisfy({ $0.isHexDigit }),
                      let enclave = frame["enclave"],
                      let host = URL(string: enclave)?.host, host.hasSuffix(".tinfoil.sh"),
                      enclave == "https://" + host else {
                    throw LocalAgentError.message("Invalid managed EHBP request.")
                }
                request.setValue(key, forHTTPHeaderField: "Ehbp-Encapsulated-Key")
                request.setValue(enclave, forHTTPHeaderField: "X-Tinfoil-Enclave-Url")
                let callId = UUID().uuidString.lowercased()
                let bodyDigest = SHA256Hex.of(bodyData)
                // Persist dispatch intent BEFORE sending upstream (ai-service-v1.md §5).
                localReason = .unavailable
                journalId = try db.recordSideEffectIntent(
                    id: callId,
                    jobId: jobId,
                    bindingId: bindingId,
                    operationKey: "managed_tinfoil:\(provider.modelId):\(grantId)",
                    digest: bodyDigest
                )
                localReason = .signing
                let auth = try identity.managedRelayAuthorization(url: url, method: "POST", ciphertextBody: bodyData, policy: policy)
                request.httpMethod = "POST"
                request.httpBody = bodyData
                request.setValue(auth, forHTTPHeaderField: "Authorization")
                request.setValue(callId, forHTTPHeaderField: "X-Ambulando-Call-Id")
                request.setValue(grantId, forHTTPHeaderField: "X-Ambulando-Grant-Id")
                request.setValue(provider.modelId, forHTTPHeaderField: "X-Tinfoil-Model")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            case .byoCLISDK:
                sendFrame(["t": "gw_error", "id": reqId, "status": 400, "code": "wrong_runner", "message": "BYO CLI SDK runs through CLISDKAdapter, not Pi Durable gateway."], to: proc)
                return "wrong_runner"
            }

            localReason = nil
            let (bytes, response) = try await session.bytes(for: request, delegate: RelayNoRedirect())
            guard let http = response as? HTTPURLResponse else {
                if let journalId { try? db.updateSideEffect(id: journalId, status: "uncertain", result: "non-http response") }
                sendFrame(["t": "gw_error", "id": reqId, "status": 502, "code": "bad_gateway", "message": "Invalid upstream response."], to: proc)
                if managed { managedFailure = .init(stage: stage, reason: .invalid_response) }
                return "bad_gateway"
            }

            let encrypted = http.value(forHTTPHeaderField: "Ehbp-Response-Nonce") != nil
            if !(200...299).contains(http.statusCode) && !(journalId != nil && encrypted) {
                var errorData = Data()
                for try await b in bytes {
                    errorData.append(b)
                    if errorData.count > 16_384 { break }
                }
                let parsed = try? JSONDecoder().decode(ManagedRelayErrorDetail.self, from: errorData)
                let code: String
                let message: String
                if managed {
                    let fallback = http.statusCode == 402 ? "insufficient_credit" : (http.statusCode == 429 ? "rate_limited" : nil)
                    let reason = RuntimeEvent.relay(parsed?.error ?? fallback)
                    let event = RuntimeEvent(stage: stage, reason: reason, http: http.statusCode)
                    managedFailure = event
                    code = reason == .http ? "upstream_http_\(http.statusCode)" : reason.rawValue
                    message = event.managedMessage
                } else {
                    code = "upstream_http_\(http.statusCode)"
                    message = OpenRouterAPI.failure(http.statusCode).replacingOccurrences(of: "OpenRouter", with: provider.mode == .byoNumes ? "Numes" : "OpenRouter")
                }
                var failure = try ManagedResponseJournal.failureFrame(
                    id: reqId, call: journalId, status: http.statusCode, code: code, message: message, db: db)
                if managed, http.statusCode == 429, let delay = http.value(forHTTPHeaderField: "Retry-After") {
                    failure["retryAfter"] = delay
                }
                sendFrame(failure, to: proc)
                return code
            }

            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "text/event-stream"
            var headers = ["content-type": contentType]
            for name in ["Ehbp-Response-Nonce", "Tinfoil-Router-Host", "Retry-After"] {
                headers[name] = http.value(forHTTPHeaderField: name)
            }
            sendFrame(["t": "gw_head", "id": reqId, "status": http.statusCode, "contentType": contentType, "headers": headers], to: proc)

            var buffer = Data()
            buffer.reserveCapacity(8192)
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 4096 || byte == 10 {
                    sendFrame(["t": "gw_chunk", "id": reqId, "b64": buffer.base64EncodedString()], to: proc)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                sendFrame(["t": "gw_chunk", "id": reqId, "b64": buffer.base64EncodedString()], to: proc)
            }
            if let journalId {
                try pendingVerification.received(id: reqId, call: journalId, status: http.statusCode,
                                                 encrypted: encrypted, db: db)
            }
            sendFrame(["t": "gw_end", "id": reqId], to: proc)
            return nil
        } catch {
            if let journalId { try? db.updateSideEffect(id: journalId, status: "uncertain", result: "transport error") }
            if managed { managedFailure = .init(stage: stage, reason: localReason ?? RuntimeEvent.transport(error)) }
            let safe = managedFailure?.managedMessage ?? "Provider connection failed. Check your network."
            let code = managedFailure?.reason.rawValue ?? "gateway_transport_error"
            sendFrame(["t": "gw_error", "id": reqId, "status": 502, "code": code, "message": safe], to: proc)
            return code
        }
    }
}

final class RelayNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
