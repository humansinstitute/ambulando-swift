import Foundation
import XCTest
@testable import AmbulandoLocalAgent

final class FolderConfinementTests: XCTestCase {
    func testLegacyDefaultIsNotConsent() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var config = ProviderConfiguration()
        XCTAssertFalse(config.unrestrictedLocalExecution)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(config)) as? [String: Any])
        legacy["unrestrictedLocalExecution"] = true
        config = try decoder.decode(ProviderConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(config.unrestrictedLocalExecution)
        config.unrestrictedLocalExecution = true
        XCTAssertTrue(try decoder.decode(ProviderConfiguration.self, from: encoder.encode(config)).unrestrictedLocalExecution)
    }

    func testLauncherRuntimePaths() throws {
        let fm = FileManager.default
        let home = canonicalFilesystemPath(fm.temporaryDirectory.path) + "/" + UUID().uuidString
        defer { try? fm.removeItem(atPath: home) }
        for base in ["/.nvm/versions/node/v22/lib", "/.bun/install/global"] {
            let modules = home + base + "/node_modules/"
            for (kind, name, binary) in [(BYOCLIKind.codex, "@openai/codex", "@openai/codex"),
                                         (.claudeCode, "@anthropic-ai/claude-code", "@anthropic-ai/claude-code"),
                                         (.openCode, "opencode-ai", "opencode")] {
                let package = modules + name
                let sibling = modules + binary + "-darwin-arm64"
                try fm.createDirectory(atPath: sibling, withIntermediateDirectories: true)
                for entry in ["/cli.js", "/bin/launcher.exe", "/bin/launcher"] {
                    let paths = CLISDKAdapter.runtimePaths(kind: kind, executable: package + entry, home: home)
                    XCTAssertEqual(paths, [package, sibling])
                }
            }
        }
        let system = "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex.js"
        XCTAssertEqual(CLISDKAdapter.runtimePaths(kind: .codex, executable: system, home: home),
                       [canonicalFilesystemPath(system)])
    }

    func testClaudeAtomicConfigThroughHomeAlias() throws {
        let fm = FileManager.default
        let root = canonicalFilesystemPath(fm.temporaryDirectory.path) + "/" + UUID().uuidString
        defer { try? fm.removeItem(atPath: root) }
        let home = root + "/home.test+1"
        try fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root + "/alias", withDestinationPath: home)
        let profile = try MinimalKernelPolicy.runnerProfile(internetAllowed: false,
            readOnly: [], readWrite: [], runtime: [], cli: .claudeCode,
            hostPrivateRoot: root + "/vault", cliHome: root + "/scratch", realHome: root + "/alias")
        XCTAssertTrue(profile.contains(home + "/.claude"))
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        proc.arguments = ["-p", profile, "/bin/sh", "-ec", """
            echo ok > .claude.json.tmp.123
            mv .claude.json.tmp.123 .claude.json
            cat .claude.json
            for file in evil.txt .bashrc .claude.json.other; do
                if echo bad > "$file"; then exit 1; fi
            done
            """]
        proc.currentDirectoryURL = URL(fileURLWithPath: home)
        proc.environment = ["LC_ALL": "C", "PATH": "/bin:/usr/bin"]
        let output = Pipe()
        proc.standardError = output
        try proc.run()
        proc.waitUntilExit()
        let errors = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(proc.terminationStatus, 0, errors)
        XCTAssertEqual(errors.components(separatedBy: "Operation not permitted").count, 4, errors)
    }

    func testRunnerProfiles() throws {
        let home = "/Users/fixture"
        let cases: [(BYOCLIKind?, [String])] = [
            (nil, []), (.codex, [".codex"]), (.claudeCode, [".claude", ".claude.json"]),
            (.openCode, [".config/opencode", ".local/share/opencode", ".local/state/opencode", ".cache/opencode"]),
            (.antigravity, [".gemini/antigravity-cli"])
        ]
        for (cli, paths) in cases {
            for (optIn, remote) in [(false, false), (true, false), (true, true)] {
                let profile = try MinimalKernelPolicy.runnerProfile(
                    internetAllowed: false, unrestricted: optIn, remote: remote,
                    readOnly: ["/ro"], readWrite: ["/rw"], runtime: ["/runtime"], cli: cli,
                    hostPrivateRoot: "/vault", cliHome: "/scratch", realHome: home)
                let writes = ["/rw"] + paths.map { home + "/" + $0 } + ["/scratch"]
                let confined = remote || !optIn
                XCTAssertEqual(profile, MinimalKernelPolicy.seatbeltProfile(
                    internetAllowed: false, readRoots: confined ? ["/ro"] + writes + ["/runtime"] : nil,
                    readOnlyFolders: ["/ro"], hostPrivateRoot: "/vault",
                    writeRoots: confined ? writes : nil, cliHome: "/scratch",
                    atomicClaudeConfig: cli == .claudeCode, realHome: home))
            }
        }
    }

    func testShellConfinement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let home = canonicalFilesystemPath(root.path)
        let rw = home + "/.ambulando/deepy"
        let ro = home + "/docs"
        let sibling = home + "/.ambulando/sibling"
        for path in [rw, ro, sibling, home + "/scratch"] {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let secret = sibling + "/secret.txt"
        try "private".write(toFile: secret, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: rw + "/escape", withDestinationPath: secret)
        let profile = try MinimalKernelPolicy.runnerProfile(
            internetAllowed: false, readOnly: [ro], readWrite: [rw], runtime: [],
            hostPrivateRoot: home + "/vault", cliHome: home + "/scratch", realHome: home)
        let allowed = "echo good > ok && cat ok"
        for command in [#"ls "$1""#, #"ls "$1/.ambulando""#, #"cat "$2""#, "cat escape",
                        "echo bad > ../bad", #"echo bad > "$3/bad""#, allowed] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            proc.arguments = ["-p", profile, "/bin/sh", "-c", command, "test", home, secret, ro]
            proc.environment = ["PATH": "/bin:/usr/bin", "LC_ALL": "C"]
            proc.currentDirectoryURL = URL(fileURLWithPath: rw)
            let output = Pipe()
            proc.standardError = output
            proc.standardOutput = output
            try proc.run()
            proc.waitUntilExit()
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if command == allowed {
                XCTAssertEqual(proc.terminationStatus, 0, result)
                XCTAssertEqual(result, "good\n")
            } else {
                XCTAssertNotEqual(proc.terminationStatus, 0, command)
                XCTAssertTrue(result.contains("Operation not permitted"), result)
            }
        }
    }
}
