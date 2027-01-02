import Foundation

public struct CLISDKRunOutput: Sendable, Equatable {
    public let status: String
    public let text: String
    public let exitCode: Int32
    var partial: String? = nil
}

/// Account-free BYO adapter for installed local agent CLIs using their own structured streams.
/// Requires no Ambulando billing account; only signed Claude can receive subscription credentials.
public actor CLISDKAdapter {
    private let db: LocalAgentDatabase
    private let hostPrivateRoot: URL
    private let startupTimeout: Duration
    private let login: ClaudeLogin?
    private let savedToken: @Sendable () throws -> String?
    private var cancelled = false

    init(db: LocalAgentDatabase, hostPrivateRoot: URL, login: ClaudeLogin) {
        self.db = db
        self.hostPrivateRoot = hostPrivateRoot
        self.startupTimeout = .seconds(90)
        self.savedToken = { nil }
        self.login = login
    }

    func signedClaudeLauncher(_ path: String?) -> Bool {
        guard let login, let executable = Self.discoverExecutable(for: .claudeCode, overridePath: path, home: login.home),
              let target = login.trustedTarget(executable) else { return false }
        return ClaudeSubscription.official(URL(fileURLWithPath: target))
    }

    private var acp: AntigravityTurn?
    private var activeProcess: ManagedProcess?

    public init(db: LocalAgentDatabase, hostPrivateRoot: URL, startupTimeout: Duration = .seconds(90),
                savedToken: @escaping @Sendable () throws -> String? = { nil }) {
        self.savedToken = savedToken
        self.login = .current
        self.startupTimeout = startupTimeout
        self.db = db
        self.hostPrivateRoot = hostPrivateRoot
    }

    public static func discoverExecutable(for kind: BYOCLIKind, overridePath: String? = nil) -> String? {
        discoverExecutable(for: kind, overridePath: overridePath, home: ClaudeLogin.current?.home ?? FileManager.default.homeDirectoryForCurrentUser.path)
    }

    static func discoverExecutable(for kind: BYOCLIKind, overridePath: String? = nil, home: String,
                                   systemBins: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]) -> String? {
        let fm = FileManager.default
        func isExecutable(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return path.hasPrefix("/") && fm.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue && fm.isExecutableFile(atPath: path)
        }
        if let overridePath, !overridePath.isEmpty {
            return isExecutable(overridePath) ? overridePath : nil
        }
        let binary = kind.binary
        let bins = [home + "/.local/bin"] + systemBins + [home + "/.bun/bin"]
        var candidates = bins.map { $0 + "/" + binary }
        if kind == .openCode { candidates.append(home + "/.opencode/bin/opencode") }
        if let match = candidates.first(where: isExecutable) { return match }
        let root = home + "/.nvm/versions/node"
        guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return nil }
        // NVM installs stable versions as vMAJOR.MINOR.PATCH. Ignore aliases and stray directories.
        let versions = entries.filter { $0.wholeMatch(of: /v[0-9]+\.[0-9]+\.[0-9]+/) != nil }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        return versions.lazy.map { "\(root)/\($0)/bin/\(binary)" }.first(where: isExecutable)
    }

    // An npm launcher needs its own package metadata and bundled binary.
    // Never grant its bin directory, an entire Node installation or unrelated packages.
    static func runtimePaths(kind: BYOCLIKind, executable: String, home: String) -> [String] {
        let target = canonicalFilesystemPath(executable)
        guard target.hasPrefix(canonicalFilesystemPath(home) + "/"),
              let segment = target.range(of: "/node_modules/", options: .backwards) else { return [target] }
        let name: String
        let platform: String
        switch kind {
        case .codex: (name, platform) = ("@openai/codex", "codex")
        case .claudeCode: (name, platform) = ("@anthropic-ai/claude-code", "claude-code")
        case .openCode: (name, platform) = ("opencode-ai", "opencode")
        case .antigravity: return [target]
        }
        let package = String(target[..<segment.upperBound]) + name
        guard target.hasPrefix(package + "/") else { return [target] }
        let parent = URL(fileURLWithPath: package).deletingLastPathComponent().path
        var paths = [package]
        for arch in ["arm64", "x64"] {
            let sibling = parent + "/" + platform + "-darwin-" + arch
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: sibling, isDirectory: &directory),
               directory.boolValue, canonicalFilesystemPath(sibling) == sibling {
                paths.append(sibling)
            }
        }
        return paths
    }

    // Only allow fixed categories into durable replies. Errors may contain tokens or private paths.
    private static func failureCategory(_ diagnostic: String) -> String? {
        let text = diagnostic.lowercased()
        let auth = ["auth required", "auth_required", "auth expired", "invalid api key", "not signed in",
                    "not logged in", "authentication failed", "authentication_error", "invalid bearer", "auth_error", "invalid api token"]
        if text.contains("oauth") && text.contains("expired") { return "reported an expired OAuth session" }
        if auth.contains(where: text.contains) || text.contains(#""statuscode":401"#) {
            return "requires authentication"
        }
        if ["upgrade required", "upgrade_required", #""statuscode":426"#, "please upgrade"].contains(where: text.contains) {
            return "reported that an upgrade is required"
        }
        if ["quota", "billing", "credit balance", "rate limit", #""statuscode":429"#].contains(where: text.contains) {
            return "reported a usage or account limit"
        }
        if ["certificate", "tls", "ssl"].contains(where: text.contains) { return "reported a TLS error" }
        if ["permission denied", "operation not permitted"].contains(where: text.contains) {
            return "reported a permission error"
        }
        if ["network", "connection failed", "unable to connect", "fetch failed", "failed to fetch"].contains(where: text.contains) {
            return "reported a connection error"
        }
        return nil
    }

    private static func claudeIssue(tag: String?, message: String) -> RuntimeEvent.Reason? {
        switch tag {
        case "authentication_failed", "authentication_error", "auth_error", "oauth_token_expired": return .authentication
        case "permission_error": return .permission
        case "rate_limit_error", "rate_limit", "billing_error": return .rate_limited
        default: break
        }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("sandbox-exec:") { return .sandbox }
        if text.hasPrefix("env: node:") || text.hasPrefix("node:internal/") || text.hasPrefix("node: bad option") {
            return .node_runtime
        }
        if text == "auth_error" || ["auth_error ", "not logged in", "please run /login", "invalid api key", "api error: 401",
            "failed to authenticate: oauth session expired", "oauth token has expired", "authentication failed"].contains(where: text.hasPrefix) { return .authentication }
        if text.contains("operation not permitted") || text.contains("permission denied") { return .permission }
        if text.hasPrefix("api error: 429") { return .rate_limited }
        if text.hasPrefix("unable to connect") { return .network }
        return nil
    }

    public func cancelActive() async {
        guard let proc = activeProcess else { return }
        cancelled = true
        acp?.cancel()
        _ = await proc.terminate(grace: 2)
    }

    public func run(
        jobId: String,
        kind: BYOCLIKind,
        remote: Bool = false,
        unrestricted: Bool = false,
        internetAllowed: Bool = true,
        approveAll: Bool = false,
        autoApproveOnce: Bool = false,
        executableOverride: String?,
        prompt: String,
        workDir: String,
        readOnlyFolders: [String],
        readWriteFolders: [String] = [],
        bridge: HostLaunchBridge.Lease? = nil,
        routineActivity: (@Sendable (RoutineActivity, UUID?) -> Void)? = nil,
        progress: AsyncStream<LocalAgentProgress>.Continuation? = nil
    ) async throws -> CLISDKRunOutput {
        guard activeProcess == nil else { throw LocalAgentError.message("A CLI is already running.") }
        guard internetAllowed else {
            db.recordRuntime(.init(stage: .setup, reason: .permission, cli: kind))
            return .init(status: "failed",
                         text: "Internet access is off for this agent. Enable Internet access in agent settings to run \(kind.title).",
                         exitCode: 1)
        }
        cancelled = false
        let prompt = bridge == nil ? prompt : """
        Mac host bridge job. For Ambulando use `ambulando context --json` and unprefixed commands
        such as `ambulando thread read`. Omit the flightdeck prefix and --bot-crypto even when
        examples include them. Use only the job bridge identity. Never supply a Tower URL or credentials.

        \(prompt)
        """
        let home = login?.home ?? FileManager.default.homeDirectoryForCurrentUser.path
        guard var executable = Self.discoverExecutable(for: kind, overridePath: executableOverride, home: home) else {
            db.recordRuntime(.init(stage: .setup, reason: .unavailable, cli: kind))
            throw LocalAgentError.message("Installed CLI for \(kind.title) was not found.")
        }
        // Every child must be launched through the host sandbox below. Disable only
        // the CLI's extra Seatbelt profile. Approval never changes the host policy.
        var protected: [String] = []
        var isolated: URL?
        defer { if let isolated { try? FileManager.default.removeItem(at: isolated) } }
        var subscription: String?
        if kind == .claudeCode, let token = try savedToken() {
            guard let path = login?.trustedTarget(executable),
                  ClaudeSubscription.official(URL(fileURLWithPath: path)) else {
                throw LocalAgentError.message("A signed native Claude Code installation is required for subscription tokens.")
            }
            // Verify a private snapshot again so an installer swapping the original cannot redirect the launch.
            let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            isolated = root
            let binary = root.appendingPathComponent("claude")
            try FileManager.default.copyItem(atPath: path, toPath: binary.path)
            guard (try binary.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true,
                  ClaudeSubscription.official(binary) else { throw LocalAgentError.message("Claude signature check failed.") }
            executable = binary.path
            protected.append(binary.path)
            subscription = token
        }
        let skipPermissions = approveAll ? ["--dangerously-skip-permissions"] : []
        let args: [String]
        switch kind {
        case .claudeCode:
            let isolation = subscription == nil ? [] : ClaudeSubscription.isolationArguments
            let settings = subscription == nil ? #"{"sandbox":{"enabled":false}}"#
                : #"{"sandbox":{"enabled":false},"disableAllHooks":true,"env":{"ANTHROPIC_BASE_URL":"https://api.anthropic.com"}}"#
            // Claude checks Read against its working directories even under dontAsk.
            // Terminate the variadic option with -p. Seatbelt still enforces read-only roots.
            var seen = Set([canonicalFilesystemPath(workDir)])
            let directories = (readOnlyFolders + readWriteFolders).filter { path in
                var directory: ObjCBool = false
                return path.hasPrefix("/") && canonicalFilesystemPath(path) == path
                    && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                    && directory.boolValue && seen.insert(path).inserted
            }
            let grants = directories.isEmpty ? [] : ["--add-dir"] + directories
            args = isolation + grants + ["-p", "--output-format", "stream-json", "--verbose", "--permission-mode", approveAll ? "bypassPermissions" : "dontAsk",
                    "--strict-mcp-config", "--settings", settings, "--", prompt]
        case .openCode:
            args = ["run", "--format", "json"] + skipPermissions + ["--", prompt]
        case .antigravity:
            args = ["acp"]
        case .codex:
            args = (approveAll ? ["--ask-for-approval", "never"] : []) + ["exec", "--json", "--skip-git-repo-check", "--sandbox", "danger-full-access", "--", prompt]
            let workspaces = [canonicalFilesystemPath(workDir)] + readWriteFolders
            for root in workspaces {
                protected += [".git", ".agents", ".codex", ".aws"].map { root + "/" + $0 }
            }
        }

        var arguments = args
        if remote {
            guard kind == .codex || kind == .claudeCode, arguments.suffix(2) == ["--", prompt] else {
                throw LocalAgentError.message("This CLI does not support private input.")
            }
            arguments.removeLast(2)
            if kind == .codex { arguments.append("-") }
        }

        let cliHome = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ambulando-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: cliHome, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: cliHome) }

        var env: [String: String] = [
            "HOME": home,
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
        ]
        var installedClaude = false
        if let isolated, let subscription {
            env = ClaudeSubscription.environment(home: isolated.path, token: subscription)
        } else if kind == .claudeCode, let login, login.installed(executable) {
            env["USER"] = login.user
            env["LOGNAME"] = login.user
            env["SHELL"] = login.shell
            installedClaude = true
        }
        // Keep the launcher symlink's directory so npm shebangs use the same Node installation.
        let bin = (executable as NSString).deletingLastPathComponent
        // Avoid running shell startup files or inheriting custom config paths.
        let target = kind == .claudeCode ? login?.trustedTarget(executable) : nil
        env["TMPDIR"] = cliHome.path
        var runtime = Self.runtimePaths(kind: kind, executable: target ?? executable, home: home)
        let pairedNode = !bin.contains(":") && FileManager.default.isExecutableFile(atPath: bin + "/node")
        if pairedNode {
            runtime.append(canonicalFilesystemPath(bin + "/node"))
        }
        var profile = try MinimalKernelPolicy.runnerProfile(
            internetAllowed: internetAllowed, unrestricted: unrestricted,
            remote: remote, readOnly: readOnlyFolders, readWrite: readWriteFolders,
            runtime: runtime, cli: kind, isolatedHome: isolated?.path,
            protected: protected, hostPrivateRoot: hostPrivateRoot.path, cliHome: cliHome.path, realHome: home)
        if isolated != nil {
            profile += ClaudeSubscription.processPolicy(executable: executable)
        }
        if kind == .claudeCode {
            let source: RuntimeEvent.Reason = installedClaude ? .login_fallback : .limited_environment
            db.recordRuntime(.init(stage: .setup, reason: source, cli: kind,
                                   pairedNode: pairedNode))
        }
        if pairedNode {
            env["PATH"] = bin + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        }
        // Use public roots for TLS independently of Keychain service access.
        let roots = "/etc/ssl/cert.pem"
        if FileManager.default.isReadableFile(atPath: roots) {
            if kind == .codex {
                env["CODEX_CA_CERTIFICATE"] = roots
            } else {
                env["NODE_EXTRA_CA_CERTS"] = roots
                env["SSL_CERT_FILE"] = roots
            }
        }
        // The standalone ambulando-cli reaches the helper signer only through this job's bridge session.
        env["AMBULANDO_HOME"] = cliHome.path
        if let bridge { env.merge(bridge.environment) { _, new in new } }
        try Task.checkCancellation()
        let proc = try ManagedProcess.launch(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, target ?? executable] + arguments,
            environment: env,
            directory: canonicalFilesystemPath(workDir)
        )
        activeProcess = proc
        bridge?.attach(pid: proc.pid)
        if kind == .antigravity {
            acp = AntigravityTurn(process: proc, directory: canonicalFilesystemPath(workDir), prompt: prompt, approveAll: approveAll, autoApproveOnce: autoApproveOnce)
        } else {
            if remote && !proc.send(prompt, bounded: true) {
                proc.closeInput()
                _ = await proc.terminate()
                activeProcess = nil
                throw LocalAgentError.message("Could not deliver private input.")
            }
            // Codex reads supplemental stdin even with an argv prompt.
            proc.closeInput()
            routineActivity?(.promptSent, nil)
        }
        progress?.yield(.starting(kind))
        func watchdog(finishing: Bool = false) -> Task<Bool, Never> {
            Task { [startupTimeout] in
                do { try await Task.sleep(for: finishing ? min(startupTimeout, .seconds(5)) : startupTimeout) }
                catch { return false }
                guard !Task.isCancelled, !proc.hasExited else { return false }
                await proc.terminate()
                return true
            }
        }
        // Codex only bounds startup. For the other protocols, bound idle time
        // throughout the turn, including login, incomplete output and shutdown.
        var timer = watchdog()
        defer {
            timer.cancel()
            if activeProcess === proc { activeProcess = nil }
            acp = nil
        }
        var providerSession: UUID?
        var finalText = ""
        var claudeText = ""
        var failed = acp?.failed == true
        var failure: String?
        var finishing = false
        var frame: RuntimeEvent.ClaudeFrame?
        var claudeReason: RuntimeEvent.Reason?
        var openCodeFinished = false
        var sandboxFailure = false
        var previousACPUpdate: LocalAgentProgress?
        if failed { await proc.terminate() }
        for await line in proc.lines {
            if kind == .codex { try? db.appendTranscript(jobId: jobId, chunk: line + "\n") }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let type = obj["type"] as? String ?? ""
            if !sandboxFailure,
               let item = obj["item"] as? [String: Any], item["type"] as? String == "command_execution",
               let output = item["aggregated_output"] as? String,
               output.contains("sandbox_apply: Operation not permitted") {
                sandboxFailure = true
                db.recordRuntime(.init(stage: .shell, reason: .sandbox, cli: kind))
            }
            let updates = LocalAgentProgress.cli(obj, kind: kind)
            for update in updates { progress?.yield(update) }
            var activity = !updates.isEmpty
            switch kind {
            case .codex:
                if type == "thread.started", let id = obj["thread_id"] as? String,
                   let session = UUID(uuidString: id) {
                    providerSession = session
                    routineActivity?(.promptSent, session)
                }
                if type == "turn.started" { routineActivity?(.turnStarted, providerSession) }
                if type == "item.completed", let item = obj["item"] as? [String: Any],
                   ["command_execution", "file_change", "mcp_tool_call", "web_search"].contains(item["type"] as? String ?? "") {
                    routineActivity?(.toolEvent, providerSession)
                }
                if ["turn.started", "item.started", "item.completed", "event_msg"].contains(type) {
                    timer.cancel()
                }
                if routineActivity != nil, type == "event_msg", let payload = obj["payload"] as? [String: Any],
                   payload["type"] as? String == "agent_message", payload["phase"] as? String == "final_answer",
                   let text = payload["message"] as? String, !text.isEmpty {
                    finalText = text
                } else if type == "result", let result = obj["result"] as? String, !result.isEmpty {
                    finalText = result
                } else if type == "item.completed",
                          let item = obj["item"] as? [String: Any], item["type"] as? String == "agent_message",
                          item["phase"] == nil || item["phase"] as? String == "final_answer",
                          let text = item["text"] as? String, !text.isEmpty {
                    finalText = text
                }
            case .claudeCode:
                if type == "system", obj["subtype"] as? String == "init", let id = obj["session_id"] as? String,
                   let session = UUID(uuidString: id) {
                    routineActivity?(.promptSent, session)
                }
                let error = obj["error"] as? [String: Any]
                let tag = error?["type"] as? String ?? obj["error"] as? String
                if type == "error" || obj["is_error"] as? Bool == true || (type == "assistant" && tag != nil) {
                    failed = true
                }
                if type == "assistant", !failed, let message = obj["message"] as? [String: Any],
                   let blocks = message["content"] as? [[String: Any]] {
                    claudeText = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                }
                if type == "result" {
                    failed = failed || (obj["subtype"] as? String ?? "success") != "success"
                    finalText = obj["result"] as? String ?? ""
                }
                if failed || type == "result" {
                    frame = frame ?? RuntimeEvent.ClaudeFrame(rawValue: type)
                }
                if failed && ["assistant", "error", "result"].contains(type), claudeReason == nil {
                    let message = error?["message"] as? String ?? obj["result"] as? String
                        ?? (obj["errors"] as? [String])?.first ?? obj["message"] as? String ?? ""
                    if let reason = Self.claudeIssue(tag: tag, message: message) { claudeReason = reason }
                }
                if !finishing && (failed || type == "result") {
                    finishing = true
                    timer.cancel()
                    timer = watchdog(finishing: true)
                }
                if finishing { continue }
            case .openCode:
                let part = obj["part"] as? [String: Any]
                switch type {
                case "error": failed = true
                case "step_start", "tool_use":
                    finalText = ""
                    openCodeFinished = false
                case "text":
                    if part?["ignored"] as? Bool != true, let text = part?["text"] as? String {
                        finalText += text
                        activity = true
                    }
                case "step_finish": openCodeFinished = part?["reason"] as? String == "stop"
                default: break
                }
            case .antigravity:
                if let update = acp?.receive(obj) {
                    if update != .thinking || previousACPUpdate != update { progress?.yield(update) }
                    previousACPUpdate = update
                    activity = true
                }
                if let permission = acp?.permission {
                    let choice = await permission.ask(process: proc)
                    guard !cancelled, !Task.isCancelled, !proc.hasExited else { break }
                    acp?.resolve(choice)
                    activity = true
                }
                failed = acp?.failed == true
                if acp?.finished == true {
                    finalText = acp?.answer ?? ""
                    proc.closeInput()
                    break
                }
            }
            if failed {
                failure = Self.failureCategory(obj["result"] as? String ?? line)
                await proc.terminate()
                break
            }
            if acp?.finished == true { break }
            if kind != .codex && activity {
                timer.cancel()
                timer = watchdog()
            }
        }
        if Task.isCancelled { await proc.terminate() }
        let code = await proc.wait()
        timer.cancel()
        let timedOut = await timer.value
        if kind == .claudeCode {
            await proc.finishDiagnostics()
            claudeReason = claudeReason ?? Self.claudeIssue(tag: nil, message: proc.stderrDiagnostic)
            switch claudeReason {
            case .node_runtime: failure = "could not start its Node runtime"
            case .sandbox: failure = "could not start in the helper sandbox"
            case .authentication: failure = "requires authentication"
            case .permission: failure = "reported a permission error"
            case .rate_limited: failure = "reported a usage or account limit"
            case .network: failure = "reported a connection error"
            default: failure = "failed without a complete reply"
            }
        }
        if timedOut || code != 0 || failed || kind == .claudeCode {
            let reason: RuntimeEvent.Reason
            if timedOut { reason = .timeout }
            else if kind == .claudeCode && !failed && code == 0 && !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reason = .completed }
            else if proc.stderrDiagnostic.contains("sandbox-exec:") { reason = .sandbox }
            else if proc.stderrDiagnostic.contains("Operation not permitted") { reason = .permission }
            else { reason = claudeReason ?? .failed }
            db.recordRuntime(.init(stage: .shell, reason: reason, exit: code, cli: kind, frame: frame))
        }
        if kind == .codex {
            if timedOut {
                return CLISDKRunOutput(
                    status: "failed",
                    text: "Codex timed out before starting a turn. Check the configured CLI, run codex login status on the Mac and check connectivity before retrying.",
                    exitCode: 124
                )
            }
            let status = code == 0 ? "completed" : "failed"
            let issue = Self.failureCategory(proc.stderrDiagnostic) ?? "failed"
            let text = code == 0 ? (finalText.isEmpty && routineActivity == nil ? "Completed." : finalText) : "Codex \(issue) (exit \(code))."
            return CLISDKRunOutput(status: status, text: text, exitCode: code,
                                   partial: code != 0 && !finalText.isEmpty ? finalText : nil)
        }
        let complete = switch kind {
        case .openCode: openCodeFinished
        case .antigravity: acp?.finished == true
        default: true
        }
        guard !timedOut, !failed, complete, code == 0, !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if acp?.missingModel == true {
                return .init(status: "failed",
                             text: "Antigravity couldn’t load a model. Check your sign-in with agy, model access and Internet connection on this Mac.",
                             exitCode: code == 0 ? 1 : code)
            }
            let issue = timedOut ? "timed out" : failure ?? Self.failureCategory(proc.stderrDiagnostic) ?? "failed without a complete reply"
            if kind == .claudeCode {
                let advice = subscription == nil ? " Check claude auth status with this installation."
                    : " Check the saved Claude subscription token in Model access on this Mac."
                let hint = claudeReason == .authentication ? advice : ""
                return .init(status: "failed", text: "Claude Code \(issue).\(hint)", exitCode: timedOut ? 124 : code,
                             partial: claudeText.isEmpty ? nil : ClaudeSubscription.redact(claudeText, token: subscription))
            }
            let partial = acp?.answer ?? finalText
            if acp?.permissionDeclined == true {
                return .init(status: "failed", text: "Antigravity stopped after a tool permission was denied or cancelled on this Mac.",
                             exitCode: code == 0 ? 1 : code)
            }
            let login = kind == .openCode ? "opencode auth login" : kind.binary
            return CLISDKRunOutput(status: "failed",
                text: "\(kind.title) \(issue). Check sign-in with \(login) on this Mac, model access and connectivity.",
                exitCode: timedOut ? 124 : code == 0 ? 1 : code, partial: partial.isEmpty ? nil : partial)
        }
        return CLISDKRunOutput(status: "completed", text: ClaudeSubscription.redact(finalText, token: subscription), exitCode: 0)
    }
}
