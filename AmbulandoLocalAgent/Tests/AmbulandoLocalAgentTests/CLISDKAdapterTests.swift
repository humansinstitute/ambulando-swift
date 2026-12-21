import Foundation
import Testing
@testable import AmbulandoLocalAgent

@Suite(.serialized)
struct CLISDKAdapterTests {
    private func run(remoteInternet: Bool? = nil, routine: Bool = false, kind: BYOCLIKind = .codex, script: String? = nil, executable: String? = nil, prompt: String = "-test",
                     approveAll: Bool = false, readOnly: [String]? = nil, readWrite: [String] = [],
                     timeout: Duration = .seconds(3), saved: String? = nil, cancelWhenThinking: Bool = false) async throws -> (CLISDKRunOutput, [String]) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("agent home")
        let privateRoot = root.appendingPathComponent("private")
        defer { try? fm.removeItem(at: root) }
        for folder in [work, privateRoot] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: work.appendingPathComponent("readonly"), withIntermediateDirectories: true)
        if saved != nil {
            // A workspace must not redirect a subscription request to an alternate endpoint.
            let settings = work.appendingPathComponent(".claude")
            try fm.createDirectory(at: settings, withIntermediateDirectories: true)
            try #"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:1"}}"#
                .write(to: settings.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        }
        let db = try LocalAgentDatabase(path: privateRoot.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: privateRoot, startupTimeout: timeout) { saved }
        let cli = root.appendingPathComponent("fake")
        if let script {
            try ("#!/bin/sh\n" + script).write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }
        let pair = AsyncStream.makeStream(of: LocalAgentProgress.self)
        let consumer = Task {
            var updates = [String]()
            for await update in pair.stream {
                updates.append(update.text)
                if cancelWhenThinking && update == .thinking { await adapter.cancelActive() }
            }
            return updates
        }
        defer { pair.continuation.finish() }
        let observe: (@Sendable (RoutineActivity, UUID?) -> Void)? = routine ? { @Sendable _, _ in } : nil
        let result = try await adapter.run(jobId: UUID().uuidString, kind: kind,
            remoteInternet: remoteInternet, approveAll: approveAll, executableOverride: executable ?? cli.path, prompt: prompt, workDir: work.path,
            readOnlyFolders: readOnly ?? [canonicalFilesystemPath(work.appendingPathComponent("readonly").path)],
            readWriteFolders: readWrite, routineActivity: observe, progress: pair.continuation)
        pair.continuation.finish()
        return (result, await consumer.value)
    }

    @Test func remoteInstructionsStayOutOfArguments() async throws {
        let (result, _) = try await run(remoteInternet: false, script: """
        case "$*" in *private-example*) exit 1 ;; esac
        test "$(/bin/cat)" = private-example || exit 2
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}'
        """, prompt: "private-example")
        #expect(result.text == "ok")
    }

    @Test func onlyInstalledClaudeCanLookUpSecurityServer() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let files = ["Library/Keychains", "private", "readonly",
                     "Library/Containers/studio.otherstuff.ambulando.mac/Data/Library/Application Support/AmbulandoNative/Identity",
                     "Library/Containers/studio.otherstuff.ambulando.mac.debug/Data/Library/Application Support/AmbulandoNative/Identity"]
        for folder in files {
            let dir = home.appendingPathComponent(folder)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: dir.appendingPathComponent("probe"))
        }
        let fakeDB = home.appendingPathComponent("Library/Keychains/login.keychain-db")
        try Data("synthetic".utf8).write(to: fakeDB)
        func execute(_ path: String, _ args: [String]) throws -> Int32 {
            let process = Process()
            process.currentDirectoryURL = home
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        // Look up a Mach port only. Never send a request or touch any Keychain item.
        try """
        #include <servers/bootstrap.h>
        int main(void) {
            mach_port_t port;
            int result = bootstrap_look_up(bootstrap_port, "com.apple.SecurityServer", &port);
            return result == 0 ? 0 : result == BOOTSTRAP_NOT_PRIVILEGED ? 1 : 2;
        }
        """.write(to: home.appendingPathComponent("lookup.c"), atomically: true, encoding: .utf8)
        try #require(try execute("/usr/bin/clang", ["lookup.c", "-o", "lookup"]) == 0)
        let (result, _) = try await run(kind: .claudeCode, script: """
        "\(home.path)/lookup" && exit 42
        echo '{"type":"result","result":"override blocked"}'
        """)
        #expect(result.text == "override blocked")

        for kind in [nil] + BYOCLIKind.allCases.map(Optional.some) {
            let profile = MinimalKernelPolicy.seatbeltProfile(internetAllowed: true,
                readOnlyFolders: [home.appendingPathComponent("readonly").path],
                hostPrivateRoot: home.appendingPathComponent("private").path,
                trustedClaude: kind == .claudeCode, realHome: home.path)
            let script = """
            if cat Library/Keychains/login.keychain-db >/dev/null 2>&1; then exit 5; fi
            if (echo change > Library/Keychains/login.keychain-db) 2>/dev/null; then exit 6; fi
            for dir in "$@"; do
                if [ "$dir" != readonly ] && cat "$dir/probe" >/dev/null 2>&1; then exit 3; fi
                if (echo change > "$dir/probe") 2>/dev/null; then exit 4; fi
            done
            ./lookup
            status=$?
            exit "$status"
            """
            let status = try execute("/usr/bin/sandbox-exec", ["-p", profile, "/bin/sh", "-c", script, "probe"] + files)
            #expect(status == (kind == .claudeCode ? 0 : 1))
        }

        // A login startup file can retarget the launcher after initial discovery.
        let bin = home.appendingPathComponent(".local/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("claude")
        let replacement = home.appendingPathComponent(".local/unrelated")
        try """
        #!/bin/sh
        "\(home.path)/lookup" && exit 45
        echo '{"type":"result","result":"restricted"}'
        """.write(to: replacement, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: replacement.path)
        try fm.copyItem(at: replacement, to: cli)
        try """
        "\(home.path)/lookup" && exit 46
        /bin/ln -sf "$HOME/.local/unrelated" "$HOME/.local/bin/claude"
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let login = ClaudeLogin(home: home.path, user: "fixture", shell: "/bin/zsh")
        #expect(login.installed(cli.path))
        let vault = home.appendingPathComponent("private")
        let db = try LocalAgentDatabase(path: vault.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: vault, login: login)
        let output = try await adapter.run(jobId: "swap", kind: .claudeCode, executableOverride: cli.path,
                                           prompt: "fixture", workDir: home.path, readOnlyFolders: [])
        #expect(!login.installed(cli.path))
        #expect(output.text == "restricted")
    }

    @Test func nvmDiscoveryLaunchAndManualReset() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("NVM test " + UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        func install(_ name: String, _ body: String, mode: Int = 0o700) throws -> URL {
            let url = home.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url
        }
        func discover(_ override: String? = nil) -> String? {
            CLISDKAdapter.discoverExecutable(for: .claudeCode, overridePath: override, home: home.path, systemBins: [])
        }
        let root = ".nvm/versions/node/"
        _ = try install(root + "v99.0.0/bin/claude", "", mode: 0o600)
        _ = try install(root + "v100-latest/bin/claude", "")
        try fm.createDirectory(at: home.appendingPathComponent(root + "v30.0.0/bin/claude"), withIntermediateDirectories: true)
        #expect(discover() == nil)
        let older = try install(root + "v20.9.9/bin/claude", "#!/bin/sh\nexit 42")
        let bin = root + "v20.19.2/bin/"
        let script = try install("package/cli.js", "#!/usr/bin/env node\n")
        _ = try install(bin + "node", """
        #!/bin/sh
        [ "$HOME" = "\(fm.homeDirectoryForCurrentUser.path)" ] || exit 40
        [ "$2" = "--add-dir" ] && [ "$3" = "$PWD/readonly" ] && [ "$4" = "-p" ] || exit 41
        echo '{"type":"result","result":"matched node"}'
        """)
        let cli = home.appendingPathComponent(bin + "claude")
        try fm.createSymbolicLink(at: cli, withDestinationURL: script)
        let path = try #require(discover())
        #expect(path == cli.path)
        let (result, _) = try await run(kind: .claudeCode, executable: path)
        #expect(result.text == "matched node")
        if let node = ProcessInfo.processInfo.environment["AMBULANDO_FIXTURE_NODE"] {
            let runtime = home.appendingPathComponent(bin + "node")
            try fm.removeItem(at: runtime)
            try fm.createSymbolicLink(atPath: runtime.path, withDestinationPath: node)
            _ = try install("package/cli.js", """
            #!/usr/bin/env node
            if (!process.env.PATH.startsWith(require('node:path').dirname(process.argv[1]) + ':')) process.exit(42)
            console.log(JSON.stringify({type: 'result', result: 'real node'}))
            """)
            let (live, _) = try await run(kind: .claudeCode, executable: path)
            #expect(live.text == "real node")
        }
        #expect(discover("/missing/claude") == nil)
        let file = home.appendingPathComponent("provider.sqlite").path
        let db = try LocalAgentDatabase(path: file)
        var config = ProviderConfiguration(mode: .byoCLISDK, modelId: "cli", cliKind: .claudeCode, cliExecutablePath: older.path)
        try db.setProviderConfig(config)
        func savedPath() throws -> String? { try LocalAgentDatabase(path: file).providerConfig().cliExecutablePath }
        #expect(try discover(savedPath()) == older.path)
        config.cliExecutablePath = nil
        try db.setProviderConfig(config)
        #expect(try discover(savedPath()) == cli.path)
        let local = try install(".local/bin/claude", "")
        #expect(discover() == local.path)
    }

    @Test func claudeAuthenticationFailureDoesNotExposeDiagnostics() async throws {
        let (result, _) = try await run(kind: .claudeCode, script: """
        echo '{"type":"result","is_error":true,"result":"auth_error FAKE-SECRET"}'
        exit 1
        """)
        #expect(result.status == "failed")
        #expect(result.text.contains("requires authentication"))
        #expect(!result.text.contains("FAKE-SECRET"))
    }

    @Test func routineRequiresExplicitFinalText() async throws {
        let commentary = """
        echo '{"type":"event_msg","payload":{"type":"agent_message","phase":"commentary","message":"private"}}'
        """
        let (empty, _) = try await run(routine: true, script: commentary)
        #expect(empty.text.isEmpty)
        let (final, _) = try await run(routine: true, script: """
        \(commentary)
        echo '{"type":"event_msg","payload":{"type":"agent_message","phase":"final_answer","message":"ready"}}'
        """)
        #expect(final.text == "ready")
    }

    @Test func codexExitOmitsRawStderr() async throws {
        let (result, _) = try await run(script: """
        echo 'sandbox-exec: Operation not permitted FAKE-SECRET /Users/private' >&2
        exit 1
        """)
        #expect(result.status == "failed")
        #expect(!result.text.contains("FAKE-SECRET"))
        #expect(!result.text.contains("/Users/private"))
    }

    @Test func shellUnderHostSandbox() async throws {
        let (result, _) = try await run(script: """
        /bin/sh -c '/bin/pwd >/dev/null && echo ok > allowed && [ -s allowed ]' || exit 41
        for path in .git .agents .codex .aws readonly ../private; do
          /usr/bin/touch "$path/probe" 2>/dev/null && exit 42
          if [ ! -d "$path" ]; then /bin/mkdir "$path" 2>/dev/null && exit 43; fi
        done
        /bin/cat ../private/test.sqlite >/dev/null 2>&1 && exit 44
        echo '{"type":"result","result":"ok"}'
        """)
        #expect(result.exitCode == 0)
        #expect(result.text == "ok")
    }

    @Test func stdinEOFAndActiveTurn() async throws {
        let sibling = FileManager.default.temporaryDirectory.appendingPathComponent("ambulando-cli-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sibling) }
        try Data("private".utf8).write(to: sibling.appendingPathComponent("state"))
        let (result, updates) = try await run(script: """
        [ "$*" = "exec --json --skip-git-repo-check --sandbox danger-full-access -- -test" ] || exit 42
        [ -n "$AMBULANDO_HOME" ] && [ "$AMBULANDO_HOME" != "$HOME" ] || exit 44
        [ "$(/usr/bin/stat -f %Lp "$AMBULANDO_HOME")" = 700 ] || exit 45
        echo scoped > "$AMBULANDO_HOME/probe" || exit 46
        if cat "\(sibling.path)/state" >/dev/null 2>&1; then exit 47; fi
        if (echo overwrite > "\(sibling.path)/state") 2>/dev/null; then exit 48; fi
        if read line; then exit 43; fi
        echo '{"type":"turn.started"}'
        sleep 2
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
        """, timeout: .seconds(1))
        #expect(result.text == "done")
        #expect(result.exitCode == 0)
        #expect(updates == [LocalAgentProgress.startingCodex.text, "Thinking…"])
    }

    @Test(arguments: [false, true])
    func stalledStartup(threadOnly: Bool) async throws {
        let (result, updates) = try await run(script: """
        if [ "\(threadOnly)" = true ]; then
          echo 'Reading additional input from stdin' >&2
          echo '{"type":"thread.started"}'
        fi
        exec sleep 8
        """, timeout: .milliseconds(500))
        #expect(result.status == "failed")
        #expect(result.exitCode == 124)
        #expect(result.text.contains("codex login status"))
        #expect(updates == [LocalAgentProgress.startingCodex.text])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMBULANDO_TEST_CODEX"] != nil))
    func installedCodex() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AMBULANDO_TEST_CODEX"])
        #expect(FileManager.default.isExecutableFile(atPath: path))
        let (result, updates) = try await run(executable: path,
            prompt: "Do not use tools or access files. Reply with exactly the digits of 173 plus 269.",
            timeout: .seconds(90))
        #expect(result.exitCode == 0)
        #expect(result.text == "442")
        #expect(updates.first == LocalAgentProgress.startingCodex.text)
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMBULANDO_TEST_INSTALLED"] != nil))
    func installedProvider() async throws {
        let name = try #require(ProcessInfo.processInfo.environment["AMBULANDO_TEST_INSTALLED"])
        let kind = try #require(BYOCLIKind(rawValue: name))
        let path = try #require(CLISDKAdapter.discoverExecutable(for: kind))
        if kind == .claudeCode, ProcessInfo.processInfo.environment[ClaudeSubscription.key] != nil {
            let target = try #require(ClaudeLogin.current?.trustedTarget(path))
            try #require(ClaudeSubscription.official(URL(fileURLWithPath: target)))
        }
        let (result, updates) = try await run(kind: kind, executable: path,
            prompt: "Do not use tools or access files. Reply with exactly the digits of 173 plus 269.",
            timeout: .seconds(90))
        #expect(result.status == "completed", "\(result.status == "failed" ? result.text : "")")
        #expect(result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "442")
        #expect(updates.first == LocalAgentProgress.starting(kind).text)
        #expect(updates.dropFirst().allSatisfy { $0 == LocalAgentProgress.thinking.text })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMBULANDO_TEST_LOGIN_FIXTURE"] == "1"))
    func disposableLoginLookup() throws {
        let service = UUID().uuidString, account = UUID().uuidString, password = UUID().uuidString
        let item = ["-s", service, "-a", account]
        func security(_ args: [String], profile: String? = nil) throws -> (Int32, String) {
            let p = Process()
            let output = Pipe()
            p.standardOutput = output
            p.standardError = FileHandle.nullDevice
            p.executableURL = URL(fileURLWithPath: profile == nil ? "/usr/bin/security" : "/usr/bin/sandbox-exec")
            p.arguments = (profile.map { ["-p", $0, "/bin/sh", "-c", #"/usr/bin/security "$@"; exit $?"#, "fixture"] } ?? []) + args
            try p.run()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let lookup = ["find-generic-password"] + item + ["-w"]
        try #require(try security(["add-generic-password"] + item + ["-w", password]).0 == 0)
        defer {
            let deleted = try? security(["delete-generic-password"] + item)
            #expect(deleted?.0 == 0)
            let gone = try? security(lookup)
            #expect(gone?.0 == 44)
        }
        let home = try #require(ClaudeLogin.current?.home)
        func profile(_ trusted: Bool) -> String {
            MinimalKernelPolicy.seatbeltProfile(internetAllowed: true, readOnlyFolders: [],
                hostPrivateRoot: home + "/private-fixture", trustedClaude: trusted, realHome: home)
        }
        let current = profile(true)
        let old = current.split(separator: "\n").filter { !$0.contains("process-path") }.joined(separator: "\n")
        try #require(try security(lookup).1 == password + "\n")
        #expect(try security(lookup, profile: old).0 == 44)
        #expect(try security(lookup, profile: profile(false)).0 != 0)
        #expect(try security(lookup, profile: current).1 == password + "\n")
    }

    @Test func emptyLoginConfigWithStartupChatter() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try "echo noise; echo warning >&2; unset CLAUDE_CONFIG_DIR XDG_CONFIG_HOME".write(
            to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let login = ClaudeLogin(home: home.path, user: "fixture", shell: "/bin/zsh")
        let profile = MinimalKernelPolicy.seatbeltProfile(internetAllowed: true, readOnlyFolders: [],
            hostPrivateRoot: home.path + "/vault", realHome: home.path)
        let probe = try #require(try login.probe(profile: profile, base: ["HOME": home.path, "PATH": "/bin:/usr/bin"]))
        let values = await login.read(probe)
        #expect(values?.keys.sorted() == ["PATH"])
    }

    @Test func nodeFailureIsNotLoginFailure() async throws {
        let (result, _) = try await run(kind: .claudeCode, script: """
        echo 'env: node: No such file or directory' >&2
        exit 127
        """)
        #expect(result.text.contains("Node"))
        #expect(result.exitCode == 127)
    }

    @Test func interactiveClaudeLoginFromGUI() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("Synthetic user " + UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let bin = home.appendingPathComponent(".nvm/versions/node/v22.1.0/bin")
        let vault = home.appendingPathComponent("vault")
        for directory in [bin, vault] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let login = ClaudeLogin(home: home.path, user: "fixture", shell: "/bin/zsh")
        try """
        export FIXTURE_LOGIN=yes
        export PATH="$HOME/profile-bin:$PATH"
        """.write(to: home.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try """
        echo startup-noise
        [[ $FIXTURE_LOGIN = yes && -o interactive ]] || exit 42
        export CLAUDE_CONFIG_DIR="$HOME/custom config"
        export ANTHROPIC_API_KEY=synthetic CLAUDE_CODE_OAUTH_TOKEN=synthetic OTHER_SECRET=synthetic
        export PATH="$HOME/other-node:$PATH"
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let cli = bin.appendingPathComponent("claude")
        try """
        #!/bin/sh
        [ "$USER/$LOGNAME/$SHELL" = "fixture/fixture//bin/zsh" ] || exit 50
        [ "$CLAUDE_CONFIG_DIR" = "$HOME/custom config" ] || exit 51
        [ "$(command -v node)" = "$HOME/.nvm/versions/node/v22.1.0/bin/node" ] || exit 52
        [ -z "$ANTHROPIC_API_KEY$CLAUDE_CODE_OAUTH_TOKEN$OTHER_SECRET$FIXTURE_LOGIN" ] || exit 53
        case "$PATH" in *profile-bin*) ;; *) exit 54;; esac
        echo '{"type":"error","error":{"type":"authentication_error","message":"synthetic"}}'
        sleep 0.2
        echo '{"type":"result","is_error":true,"result":"synthetic"}'
        sleep 0.2
        exit 17
        """.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try fm.createSymbolicLink(atPath: bin.appendingPathComponent("node").path, withDestinationPath: "/usr/bin/true")
        let package = home.appendingPathComponent(".nvm/versions/node/v22.1.0/lib/node_modules/@anthropic-ai/claude-code/cli.js")
        try fm.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: cli, to: package)
        try fm.createSymbolicLink(at: cli, withDestinationURL: package)
        #expect(login.trustedTarget(cli.path) == canonicalFilesystemPath(package.path))
        let workspace = home.appendingPathComponent("work")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        let untrusted = workspace.appendingPathComponent("claude")
        try fm.copyItem(at: cli, to: untrusted)
        #expect(!login.installed(untrusted.path))
        #expect(login.activeNVM(on: workspace.path + ":" + bin.path) == cli.path)
        let escaped = home.appendingPathComponent(".local/bin/claude")
        try fm.createDirectory(at: escaped.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: escaped, withDestinationURL: untrusted)
        #expect(!login.installed(escaped.path))
        let db = try LocalAgentDatabase(path: vault.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: vault, login: login)
        let result = try await adapter.run(jobId: "fixture", kind: .claudeCode, executableOverride: cli.path,
                                           prompt: "fixture", workDir: home.path, readOnlyFolders: [])
        #expect(result.exitCode == 17)
        #expect(result.text.contains("requires authentication"))
        let entries = try db.runtimeEntries()
        #expect(entries.first?.event.exit == 17)
        #expect(entries.first?.event.frame == .error)
        #expect(entries.last?.event.pairedNode == true)
        #expect(entries.first?.event.reason == .authentication)
        #expect(entries.last?.event.reason == .login_shell)
        #expect(entries.last?.event.customConfig == true)
        let logs = String(describing: try db.recentLogs())
        #expect(!logs.contains("synthetic") && !logs.contains(home.path))
    }

    @Test func claudeIncidentalLoginAndBoundedFinish() async throws {
        let (failure, _) = try await run(kind: .claudeCode, script: """
        echo '{"type":"result","is_error":true,"result":"login documentation mentions authentication and credentials"}'
        sleep 0.2
        exit 0
        """)
        #expect(failure.status == "failed" && failure.exitCode == 0)
        #expect(!failure.text.contains("auth"))
        let (hung, _) = try await run(kind: .claudeCode, script: """
        echo '{"type":"result","result":"done"}'
        exec sleep 10
        """, timeout: .milliseconds(400))
        #expect(hung.exitCode == 124)
    }

    @Test func latestActivityReplacesStaleLocalFailure() {
        let old = LocalAgentJob(id: "1", bindingId: "", kind: "local", prompt: "", status: "failed",
            result: "CLI missing", transcript: "", errorCode: nil, createdAt: 1, updatedAt: 1)
        var new = old
        new.id = "2"
        new.kind = "chat"
        new.result = "Failed"
        new.createdAt = 2
        #expect(LocalAgentJob.latestActivity([new, old], submitting: false) == new)
        #expect(LocalAgentJob.latestActivity([old], submitting: true) == nil)
        #expect(AgentActivityState.failed.label == "Failed")
        #expect(AgentActivityState.cancelled.label == "Cancelled")
    }

    @Test func subscriptionIsolation() async throws {
        let saved = "synthetic-saved"
        let managed = "synthetic-managed"
        #expect(ClaudeSubscription.token(saved: "  " + saved, managed: managed) == saved)
        #expect(ClaudeSubscription.token(saved: nil, managed: managed) == managed)
        #expect(ClaudeSubscription.token(saved: nil, managed: " ") == nil)
        let env = ClaudeSubscription.environment(home: "/isolated", token: saved)
        #expect(env[ClaudeSubscription.key] == saved)
        #expect(env["ANTHROPIC_BASE_URL"] == "https://api.anthropic.com")
        #expect(env["CLAUDE_CONFIG_DIR"] == "/isolated/.claude")
        #expect(env["ANTHROPIC_API_KEY"] == nil && env["HTTPS_PROXY"] == nil)
        #expect(ClaudeSubscription.redact("a synthetic-saved synthetic-saved", token: saved) == "a [redacted] [redacted]")
        #expect(!ClaudeSubscription.official(URL(fileURLWithPath: "/bin/sh")))
        let (result, _) = try await run(kind: .claudeCode, script: """
        test -z "$CLAUDE_CODE_OAUTH_TOKEN" || exit 2
        echo '{"type":"result","result":"isolated"}'
        """, saved: saved)
        #expect(result.text == "isolated")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AMBULANDO_TEST_CLAUDE_INVALID"] == "1"))
    func rejectedSubscription() async throws {
        let path = try #require(CLISDKAdapter.discoverExecutable(for: .claudeCode))
        let target = try #require(ClaudeLogin.current?.trustedTarget(path))
        try #require(ClaudeSubscription.official(URL(fileURLWithPath: target)))
        let (result, _) = try await run(kind: .claudeCode, executable: path, prompt: "Reply with 442",
                                        timeout: .seconds(90), saved: "synthetic-invalid-test-only")
        #expect(result.status == "failed")
        #expect(result.text.contains("requires authentication"))
        #expect(result.text.contains("Model access"))
        #expect(!result.text.contains("synthetic-invalid"))
    }

    @Test func expiredSubscription() async throws {
        for frame in [
            #"{"type":"assistant","error":"authentication_failed"}"#,
            #"{"type":"result","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed synthetic-private"}"#
        ] {
            let (result, _) = try await run(kind: .claudeCode, script: "echo '\(frame)'")
            #expect(result.status == "failed")
            #expect(result.text.contains("requires authentication"))
            #expect(!result.text.contains("synthetic-private"))
        }
    }

    @Test func subscriptionGlobAllowsOnlySelfSpawn() throws {
        #expect(ClaudeSubscription.isolationArguments == [
            "--setting-sources", "", "--tools", "Read,Edit,Write,Glob",
            "--no-session-persistence", "--disable-slash-commands"
        ])
        // Stand in for the verified executable so we can attempt both child launches.
        let executable = "/bin/zsh"
        let profile = "(version 1)\n(allow default)\n" + ClaudeSubscription.processPolicy(executable: executable)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, executable, "-fc", """
            /bin/zsh -fc 'exit 0' || exit 1
            /usr/bin/true 2>/dev/null && exit 2
            exit 0
            """]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func claudeGrantedParents() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let writable = root.appendingPathComponent("Projects with spaces")
        let protected = writable.appendingPathComponent("Reference")
        for parent in [writable, protected] {
            let repo = parent.appendingPathComponent("repo")
            try fm.createDirectory(at: repo, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: repo.appendingPathComponent("Package.swift"))
        }
        let alias = root.appendingPathComponent("redirected")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let rw = canonicalFilesystemPath(writable.path)
        let ro = canonicalFilesystemPath(protected.path)
        let (result, _) = try await run(kind: .claudeCode, script: """
        [ "$1" = --add-dir ] && [ "$2" = "\(ro)" ] && [ "$3" = "\(rw)" ] && [ "$4" = -p ] || exit 41
        for dir in "$2" "$3"; do
            [ "$(cat "$dir/repo/Package.swift")" = fixture ] || exit 42
        done
        echo ok > "$3/repo/new" || exit 43
        if (echo bad > "$2/repo/Package.swift"); then exit 44; fi
        if (echo bad > "$2/repo/new"); then exit 45; fi
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """, readOnly: [ro], readWrite: [rw, rw, rw + "/missing", alias.path])
        #expect(result.text == "ok")
    }

    @Test func claudeResultOnly() async throws {
        let (result, updates) = try await run(kind: .claudeCode, script: """
        [ "$*" = "-p --output-format stream-json --verbose --permission-mode dontAsk --strict-mcp-config --settings {\\\"sandbox\\\":{\\\"enabled\\\":false}} -- -test" ] || exit 42
        if read line; then exit 43; fi
        echo '{"type":"system","subtype":"init"}'
        echo '{"type":"assistant","message":{"content":[{"type":"thinking","text":"private"}]}}'
        echo '{"type":"result","subtype":"success","is_error":false,"result":"442"}'
        """, readOnly: [])
        #expect(result.text == "442")
        #expect(updates == ["Starting Claude Code…", "Thinking…"])
    }

    @Test func openCodeLastStep() async throws {
        let (result, updates) = try await run(kind: .openCode, script: """
        [ "$*" = "run --format json -- -test" ] || exit 42
        if read line; then exit 43; fi
        echo '{"type":"step_start"}'
        echo '{"type":"text","part":{"text":"working"}}'
        echo '{"type":"tool_use","part":{"tool":"private","state":{"status":"completed"}}}'
        echo '{"type":"step_finish","part":{"reason":"tool-calls"}}'
        echo '{"type":"step_start"}'
        echo '{"type":"reasoning","part":{"text":"private"}}'
        echo '{"type":"text","part":{"text":"442"}}'
        echo '{"type":"step_finish","part":{"reason":"stop"}}'
        """)
        #expect(result.text == "442")
        #expect(updates.count == 4)
        #expect(!updates.joined().contains("private"))
    }

    private let handshake = """
        [ "$*" = "acp --sandbox=false" ] || exit 41
        read -r line; case "$line" in *initialize*) ;; *) exit 42;; esac
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        read -r line; case "$line" in *new*) ;; *) exit 43;; esac
        echo '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}'
        read -r line; case "$line" in *-test*) ;; *) exit 44;; esac

        """

    @Test func approvalPersistsOnlyForSelectedAgent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func open(_ name: String) throws -> LocalAgentDatabase {
            try LocalAgentDatabase(path: root.appendingPathComponent(name).path)
        }
        let legacy = ProviderConfiguration(mode: .byoCLISDK)
        #expect(!String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self).contains("approveAll"))
        try open("a").setProviderConfig(legacy)
        var config = try open("a").providerConfig()
        #expect(!config.defaultApproveAll)
        config.defaultApproveAll = true
        try open("a").setProviderConfig(config)
        config = try open("a").providerConfig()
        #expect(config.defaultApproveAll)
        #expect(!((try open("b").providerConfig()).defaultApproveAll))
        config.defaultApproveAll = false
        try open("a").setProviderConfig(config)
        #expect(try open("a").providerConfig() == legacy)
    }

    @Test(arguments: BYOCLIKind.allCases)
    func approvalLaunchKeepsReadOnly(kind: BYOCLIKind) async throws {
        let probe = """
        touch allowed || exit 50
        if touch readonly/blocked 2>/dev/null; then exit 51; fi

        """
        let script: String
        switch kind {
        case .claudeCode:
            script = """
            case "$*" in *"--permission-mode bypassPermissions --strict-mcp-config"*) ;; *) exit 52;; esac
            echo '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
            """
        case .codex:
            script = """
            [ "$*" = "--ask-for-approval never exec --json --skip-git-repo-check --sandbox danger-full-access -- -test" ] || exit 52
            echo '{"type":"item.completed","item":{"type":"agent_message","text":"ok"}}'
            """
        case .openCode:
            script = """
            [ "$*" = "run --format json --dangerously-skip-permissions -- -test" ] || exit 52
            echo '{"type":"text","part":{"text":"ok"}}'
            echo '{"type":"step_finish","part":{"reason":"stop"}}'
            """
        case .antigravity:
            script = handshake.replacingOccurrences(of: "--sandbox=false", with: "--sandbox=false --dangerously-skip-permissions") + """
            for session in other s; do
              echo '{"id":9,"method":"session/request_permission","params":{"sessionId":"'"$session"'","options":[{"kind":"allow_always","optionId":"always"},{"kind":"allow_once","optionId":"single"}]}}'
              read -r line; case "$session-$line" in other-*cancelled*|s-*single*) ;; *) exit 53;; esac
            done
            echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}'
            echo '{"id":3,"result":{"stopReason":"end_turn"}}'
            """
        }
        let (result, _) = try await run(kind: kind, script: probe + script, approveAll: true)
        #expect(result.text == "ok")
    }

    @Test func antigravityFinalMessageAndDeniedPermission() async throws {
        let (result, updates) = try await run(kind: .antigravity, script: handshake + """
        echo '{"id":9,"method":"session/request_permission","params":{"sessionId":"s"}}'
        read -r line; case "$line" in *cancelled*) ;; *) exit 45;; esac
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_thought_chunk","content":{"text":"private"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","messageId":"a","content":{"type":"text","text":"working"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","messageId":"b","content":{"type":"text","text":"44"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"private"}}}}'
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","messageId":"b","content":{"type":"text","text":"2"}}}}'
        echo '{"id":3,"result":{"stopReason":"end_turn"}}'
        if read line; then exit 46; fi
        """)
        #expect(result.text == "442")
        #expect(!updates.joined().contains("private"))
    }

    @Test(arguments: [BYOCLIKind.claudeCode, .openCode, .antigravity])
    func errorAndTimeout(kind: BYOCLIKind) async throws {
        let script = switch kind {
        case .claudeCode: "echo '{\"type\":\"result\",\"is_error\":true,\"result\":\"auth_error private\"}'"
        case .openCode: "echo '{\"type\":\"error\",\"error\":{\"message\":\"auth_error private\"}}'"
        default: "read -r line; echo '{\"id\":1,\"error\":{\"message\":\"auth_error private\"}}'"
        }
        let (failure, _) = try await run(kind: kind, script: script)
        #expect(failure.status == "failed")
        #expect(failure.text.contains("authentication"))
        #expect(!failure.text.contains("private"))
        let (timeout, _) = try await run(kind: kind, script: "exec sleep 8", timeout: .milliseconds(500))
        #expect(timeout.exitCode == 124)
        #expect(CLISDKAdapter.discoverExecutable(for: kind, overridePath: "/missing/cli") == nil)
    }

    @Test(arguments: BYOCLIKind.allCases)
    func savedSelection(kind: BYOCLIKind) throws {
        let config = ProviderConfiguration(mode: .byoCLISDK, cliKind: kind)
        let restored = try JSONDecoder().decode(ProviderConfiguration.self, from: JSONEncoder().encode(config))
        #expect(restored.switching(to: .managedTinfoil).switching(to: .byoCLISDK).cliKind == kind)
    }

    @Test func cancelAntigravityDuringPrompt() async throws {
        let (result, _) = try await run(kind: .antigravity, script: handshake + """
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_thought_chunk"}}}'
        exec sleep 15
        """, cancelWhenThinking: true)
        #expect(result.status == "failed")
        #expect(result.exitCode == 143 || result.exitCode == 137)
    }

    @Test func partialAnswersDoNotComplete() async throws {
        let (open, _) = try await run(kind: .openCode, script: """
        echo '{"type":"text","part":{"text":"partial"}}'
        echo '{"type":"step_finish","part":{"reason":"length"}}'
        """)
        let (agy, _) = try await run(kind: .antigravity, script: handshake + """
        echo '{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"partial"}}}}'
        echo '{"id":3,"result":{"stopReason":"cancelled"}}'
        """)
        for result in [open, agy] {
            #expect(result.status == "failed")
            #expect(!result.text.contains("partial"))
        }
    }
}
