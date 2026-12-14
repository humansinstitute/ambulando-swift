import Foundation

/// Use the login account, even if launchd supplied a sparse or container environment.
struct ClaudeLogin: Sendable {
    let home: String
    let user: String
    let shell: String

    static var current: Self? {
        var account = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16384)
        let size = buffer.count
        return buffer.withUnsafeMutableBufferPointer {
            guard getpwuid_r(getuid(), &account, $0.baseAddress!, size, &result) == 0, result != nil,
                  let dir = account.pw_dir, let name = account.pw_name, let shell = account.pw_shell else { return nil }
            return Self(home: String(cString: dir), user: String(cString: name), shell: String(cString: shell))
        }
    }

    func installed(_ path: String) -> Bool { trustedTarget(path) != nil }

    func trustedTarget(_ path: String) -> String? {
        let root = home + "/.nvm/versions/node/"
        let bins = [home + "/.local/bin", home + "/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let isNVM = path.hasPrefix(root) && path.dropFirst(root.count)
            .wholeMatch(of: /v[0-9]+\.[0-9]+\.[0-9]+\/bin\/claude/) != nil
        guard !path.contains(":"), isNVM || bins.contains(where: { path == $0 + "/claude" }) else { return nil }
        let prefix = String(path.dropLast("/bin/claude".count))
        let rootPath = prefix.hasPrefix(home + "/") ? canonicalFilesystemPath(home) + prefix.dropFirst(home.count) : prefix
        let resolved = canonicalFilesystemPath(path)
        let npm = rootPath + "/lib/node_modules/@anthropic-ai/claude-code/"
        let native = rootPath + "/share/claude/versions/"
        let cask = rootPath + "/Caskroom/claude-code/"
        let standard = resolved == rootPath + "/bin/claude" ||
            resolved == npm + "cli.js" || resolved == npm + "bin/claude.exe" ||
            (prefix == home + "/.local" && resolved.hasPrefix(native) &&
                resolved.dropFirst(native.count).wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil) ||
            (resolved.hasPrefix(cask) && resolved.dropFirst(cask.count).wholeMatch(of: /[0-9.]+\/claude/) != nil)
        guard standard, FileManager.default.isExecutableFile(atPath: resolved),
              let attrs = try? FileManager.default.attributesOfItem(atPath: resolved),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let owner = attrs[.ownerAccountID] as? NSNumber,
              owner.uint32Value == getuid() || owner.uint32Value == 0,
              let mode = attrs[.posixPermissions] as? NSNumber else { return nil }
        return mode.intValue & 0o022 == 0 ? resolved : nil
    }

    // Prefer the active NVM installation over the highest version on disk.
    // Never redirect a saved path or select arbitrary commands from PATH.
    func activeNVM(on path: String) -> String? {
        let root = home + "/.nvm/versions/node/"
        for bin in path.split(separator: ":") where bin.hasPrefix(root) {
            let cli = String(bin) + "/claude"
            if installed(cli), FileManager.default.isExecutableFile(atPath: cli) { return cli }
        }
        return nil
    }

    // Run the user's startup files at home under the same folder and vault policy.
    // Keep startup chatter off the protocol pipe. Neither prompts nor paths enter shell source.
    func probe(profile: String, base: [String: String]) throws -> ManagedProcess? {
        guard ["/bin/zsh", "/bin/bash", "/bin/sh"].contains(shell) else { return nil }
        let query = #"builtin printf '%s\n' "$PATH" "${CLAUDE_CONFIG_DIR-}" "${XDG_CONFIG_HOME-}" >&3"#
        return try ManagedProcess.launch(executable: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, "/bin/sh", "-c", #"exec "$1" -ilc "$2" 3>&1 >/dev/null 2>&1"#, "login", shell, query],
            environment: base, directory: home)
    }

    func read(_ proc: ManagedProcess) async -> [String: String]? {
        proc.closeInput()
        let timer = Task {
            try await Task.sleep(for: .seconds(5))
            if !proc.hasExited { await proc.terminate(grace: 0.2) }
        }
        defer { timer.cancel() }
        var fields = [String]()
        for await line in proc.lines {
            fields.append(line)
            if fields.count > 3 { break }
        }
        guard await proc.wait() == 0, fields.count == 3 else { return nil }
        var values = [String: String]()
        let bins = fields[0].split(separator: ":").filter { $0.hasPrefix("/") }
        if !bins.isEmpty { values["PATH"] = bins.joined(separator: ":") }
        if fields[1].hasPrefix("/") { values["CLAUDE_CONFIG_DIR"] = fields[1] }
        if fields[2].hasPrefix("/") { values["XDG_CONFIG_HOME"] = fields[2] }
        return values
    }
}
