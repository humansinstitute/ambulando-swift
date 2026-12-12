import Foundation

public struct CLISDKRunOutput: Sendable, Equatable {
    public let status: String
    public let text: String
    public let exitCode: Int32
}

/// Account-free BYO adapter for installed local agent CLIs (Claude Code / Codex) using their own SDK JSON streams.
/// Requires no Ambulando billing account; passes zero Ambulando Keychain keys into child env.
public actor CLISDKAdapter {
    private let db: LocalAgentDatabase
    private let hostPrivateRoot: URL
    private var activeProcess: ManagedProcess?

    public init(db: LocalAgentDatabase, hostPrivateRoot: URL) {
        self.db = db
        self.hostPrivateRoot = hostPrivateRoot
    }

    public static func discoverExecutable(for kind: BYOCLIKind, overridePath: String? = nil) -> String? {
        let fm = FileManager.default
        if let overridePath, !overridePath.isEmpty, fm.isExecutableFile(atPath: overridePath) {
            return overridePath
        }
        let binary = kind == .claudeCode ? "claude" : "codex"
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/\(binary)",
            "/opt/homebrew/bin/\(binary)",
            "/usr/local/bin/\(binary)",
            "\(home)/.bun/bin/\(binary)",
        ]
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) })
    }

    public func cancelActive() async {
        guard let proc = activeProcess else { return }
        _ = await proc.terminate(grace: 2)
        activeProcess = nil
    }

    public func run(
        jobId: String,
        kind: BYOCLIKind,
        executableOverride: String?,
        prompt: String,
        workDir: String,
        readOnlyFolders: [String],
        progress: AsyncStream<LocalAgentProgress>.Continuation? = nil
    ) async throws -> CLISDKRunOutput {
        guard let executable = Self.discoverExecutable(for: kind, overridePath: executableOverride) else {
            throw LocalAgentError.message("Installed CLI for \(kind.rawValue) was not found.")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let args: [String]
        switch kind {
        case .claudeCode:
            args = ["-p", prompt, "--output-format", "stream-json", "--verbose"]
        case .codex:
            args = ["exec", "--json", prompt]
        }

        // Preserve broad CLI execution & CLI's own auth, while protecting Keychain/human vault and read-only folders.
        let profile = MinimalKernelPolicy.seatbeltProfile(
            internetAllowed: true,
            readOnlyFolders: readOnlyFolders,
            hostPrivateRoot: hostPrivateRoot.path,
            realHome: home
        )
        let env: [String: String] = [
            "HOME": home,
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "dumb",
            "LANG": "en_US.UTF-8",
        ]
        let proc = try ManagedProcess.launch(
            executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, executable] + args,
            environment: env,
            directory: canonicalFilesystemPath(workDir)
        )
        activeProcess = proc
        defer { activeProcess = nil }

        var finalText = ""
        for await line in proc.lines {
            try? db.appendTranscript(jobId: jobId, chunk: line + "\n")
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let progress {
                for update in LocalAgentProgress.cli(obj, kind: kind) { progress.yield(update) }
            }
            // Only final response shapes may feed the durable chat reply. In particular,
            // a reasoning item or progress line must never become a fallback answer.
            if obj["type"] as? String == "result", let result = obj["result"] as? String, !result.isEmpty {
                finalText = result
            } else if kind == .codex, obj["type"] as? String == "item.completed",
                      let item = obj["item"] as? [String: Any], item["type"] as? String == "agent_message",
                      item["phase"] == nil || item["phase"] as? String == "final_answer",
                      let text = item["text"] as? String, !text.isEmpty {
                finalText = text
            }
        }
        let code = await proc.wait()
        let status = code == 0 ? "completed" : "failed"
        let text = finalText.isEmpty ? (code == 0 ? "Completed." : "CLI exited with status \(code): \(proc.stderrDiagnostic)") : finalText
        return CLISDKRunOutput(status: status, text: text, exitCode: code)
    }
}
