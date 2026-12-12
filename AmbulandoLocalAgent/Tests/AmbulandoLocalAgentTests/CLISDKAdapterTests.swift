import Foundation
import Testing
@testable import AmbulandoLocalAgent

struct CLISDKAdapterTests {
    private func run(script: String? = nil, executable: String? = nil, prompt: String = "-test",
                     timeout: Duration = .seconds(2)) async throws -> (CLISDKRunOutput, [String]) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("agent home")
        let privateRoot = root.appendingPathComponent("private")
        defer { try? fm.removeItem(at: root) }
        for folder in [work, privateRoot] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let db = try LocalAgentDatabase(path: privateRoot.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: privateRoot, startupTimeout: timeout)
        let cli = root.appendingPathComponent("fake")
        if let script {
            try ("#!/bin/sh\n" + script).write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }
        let pair = AsyncStream.makeStream(of: LocalAgentProgress.self)
        let result = try await adapter.run(jobId: UUID().uuidString, kind: .codex,
            executableOverride: executable ?? cli.path, prompt: prompt, workDir: work.path,
            readOnlyFolders: [], progress: pair.continuation)
        pair.continuation.finish()
        var updates = [String]()
        for await update in pair.stream { updates.append(update.text) }
        return (result, updates)
    }

    @Test func stdinEOFAndActiveTurn() async throws {
        let (result, updates) = try await run(script: """
        [ "$*" = "exec --json --skip-git-repo-check -- -test" ] || exit 42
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
}
