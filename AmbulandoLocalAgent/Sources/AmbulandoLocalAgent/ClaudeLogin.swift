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
}
