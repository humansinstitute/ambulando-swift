import Foundation

public struct CLISDKRunOutput: Sendable, Equatable {
    public let status: String
    public let text: String
    public let exitCode: Int32
}

/// Account-free BYO adapter for installed local agent CLIs using their own structured streams.
/// Requires no Ambulando billing account; passes zero Ambulando Keychain keys into child env.
public actor CLISDKAdapter {
    private let db: LocalAgentDatabase
    private let hostPrivateRoot: URL
    private let startupTimeout: Duration
    private var acp: AntigravityTurn?
    private var activeProcess: ManagedProcess?

    public init(db: LocalAgentDatabase, hostPrivateRoot: URL, startupTimeout: Duration = .seconds(90)) {
        self.startupTimeout = startupTimeout
        self.db = db
        self.hostPrivateRoot = hostPrivateRoot
    }

    public static func discoverExecutable(for kind: BYOCLIKind, overridePath: String? = nil) -> String? {
        discoverExecutable(for: kind, overridePath: overridePath, home: FileManager.default.homeDirectoryForCurrentUser.path)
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

    // Only allow fixed categories into durable replies. Errors may contain tokens or private paths.
    private static func failureCategory(_ diagnostic: String) -> String? {
        let text = diagnostic.lowercased()
        let auth = ["auth required", "auth_required", "auth expired", "api key", "not signed", "not logged",
                    "sign in", "log in", "login", "authentication", "unauthorized", "credential", "invalid bearer", "auth_error", "invalid api token"]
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

    public func cancelActive() async {
        guard let proc = activeProcess else { return }
        acp?.cancel()
        _ = await proc.terminate(grace: 2)
    }

    public func run(
        jobId: String,
        kind: BYOCLIKind,
        executableOverride: String?,
        prompt: String,
        workDir: String,
        readOnlyFolders: [String],
        readWriteFolders: [String] = [],
        progress: AsyncStream<LocalAgentProgress>.Continuation? = nil
    ) async throws -> CLISDKRunOutput {
        guard activeProcess == nil else { throw LocalAgentError.message("A CLI is already running.") }
        guard let executable = Self.discoverExecutable(for: kind, overridePath: executableOverride) else {
            db.recordRuntime(.init(stage: .setup, reason: .unavailable, cli: kind))
            throw LocalAgentError.message("Installed CLI for \(kind.title) was not found.")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Every child must be launched through the host sandbox below. Disable only
        // the CLI's extra Seatbelt profile. Do not bypass tool permission prompts.
        var writeRoots: [String]?
        var protected = readOnlyFolders
        let args: [String]
        switch kind {
        case .claudeCode:
            args = ["-p", "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk",
                    "--strict-mcp-config", "--settings", #"{"sandbox":{"enabled":false}}"#, "--", prompt]
        case .openCode:
            args = ["run", "--format", "json", "--", prompt]
        case .antigravity:
            args = ["acp", "--sandbox=false"]
        case .codex:
            args = ["exec", "--json", "--skip-git-repo-check", "--sandbox", "danger-full-access", "--", prompt]
            let workspaces = [canonicalFilesystemPath(workDir)] + readWriteFolders
            writeRoots = workspaces + [home + "/.codex", FileManager.default.temporaryDirectory.path, "/private/tmp"]
            for root in workspaces {
                protected += [".git", ".agents", ".codex", ".aws"].map { root + "/" + $0 }
            }
        }

        // Preserve broad CLI execution & CLI's own auth, while protecting Keychain/human vault and read-only folders.
        let profile = MinimalKernelPolicy.seatbeltProfile(
            internetAllowed: true,
            readOnlyFolders: protected,
            hostPrivateRoot: hostPrivateRoot.path,
            writeRoots: writeRoots,
            realHome: home
        )
        var env: [String: String] = [
            "HOME": home,
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
        ]
        // Keep the launcher symlink's directory so npm shebangs use the same Node installation.
        let bin = (executable as NSString).deletingLastPathComponent
        if !bin.contains(":"), FileManager.default.isExecutableFile(atPath: bin + "/node") {
            env["PATH"] = bin + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        }
        // Use public roots for TLS while macOS Keychain services remain blocked.
        let roots = "/etc/ssl/cert.pem"
        if FileManager.default.isReadableFile(atPath: roots) {
            if kind == .codex {
                env["CODEX_CA_CERTIFICATE"] = roots
            } else {
                env["NODE_EXTRA_CA_CERTS"] = roots
                env["SSL_CERT_FILE"] = roots
            }
        }
        let proc = try ManagedProcess.launch(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, executable] + args,
            environment: env,
            directory: canonicalFilesystemPath(workDir)
        )
        activeProcess = proc
        if kind == .antigravity {
            acp = AntigravityTurn(process: proc, directory: canonicalFilesystemPath(workDir), prompt: prompt)
        } else {
            // Codex reads supplemental stdin even with an argv prompt.
            proc.closeInput()
        }
        progress?.yield(.starting(kind))
        func watchdog() -> Task<Bool, Never> {
            Task { [startupTimeout] in
                do { try await Task.sleep(for: startupTimeout) }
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
        var finalText = ""
        var failed = acp?.failed == true
        var failure: String?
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
                if ["turn.started", "item.started", "item.completed", "event_msg"].contains(type) {
                    timer.cancel()
                }
                if type == "result", let result = obj["result"] as? String, !result.isEmpty {
                    finalText = result
                } else if type == "item.completed",
                          let item = obj["item"] as? [String: Any], item["type"] as? String == "agent_message",
                          item["phase"] == nil || item["phase"] as? String == "final_answer",
                          let text = item["text"] as? String, !text.isEmpty {
                    finalText = text
                }
            case .claudeCode:
                if type == "error" || obj["is_error"] as? Bool == true { failed = true }
                if type == "result" {
                    failed = failed || (obj["subtype"] as? String ?? "success") != "success"
                    finalText = obj["result"] as? String ?? ""
                }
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
        if timedOut || code != 0 || failed {
            let reason: RuntimeEvent.Reason
            if timedOut { reason = .timeout }
            else if proc.stderrDiagnostic.contains("sandbox-exec:") { reason = .sandbox }
            else if proc.stderrDiagnostic.contains("Operation not permitted") { reason = .permission }
            else { reason = .failed }
            db.recordRuntime(.init(stage: .shell, reason: reason, exit: code, cli: kind))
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
            let text = code == 0 ? (finalText.isEmpty ? "Completed." : finalText) : "Codex \(issue) (exit \(code))."
            return CLISDKRunOutput(status: status, text: text, exitCode: code)
        }
        let complete = switch kind {
        case .openCode: openCodeFinished
        case .antigravity: acp?.finished == true
        default: true
        }
        guard !timedOut, !failed, complete, code == 0, !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let issue = timedOut ? "timed out" : failure ?? Self.failureCategory(proc.stderrDiagnostic) ?? "failed without a complete reply"
            let login = kind == .claudeCode ? "claude auth status" : kind == .openCode ? "opencode auth login" : kind.binary
            return CLISDKRunOutput(status: "failed",
                text: "\(kind.title) \(issue). Check sign-in with \(login) on this Mac, model access and connectivity. Keychain access is blocked in the helper.",
                exitCode: timedOut ? 124 : code == 0 ? 1 : code)
        }
        return CLISDKRunOutput(status: "completed", text: finalText, exitCode: 0)
    }
}
