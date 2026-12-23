import Foundation
import Darwin

/// Keep creation and reads relative to verified directories. Never truncate an owner's file.
struct AgentHome: Sendable {
    let path: String
    private static let invalid = LocalAgentError.message("Unsafe or inaccessible agent home or instruction file.")

    init(_ raw: String) throws {
        guard raw.hasPrefix("/"), !raw.utf8.contains(0),
              !raw.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { throw Self.invalid }
        // macOS exposes its temporary directories via these system aliases.
        let prefix = raw.hasPrefix("/var/") || raw.hasPrefix("/tmp/") ? "/private" : ""
        path = prefix + "/" + raw.split(separator: "/").joined(separator: "/")
        guard path != "/" else { throw Self.invalid }
    }

    private static func child(_ parent: Int32, _ name: String, create: Bool) throws -> Int32 {
        if create && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw invalid }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        return fd
    }

    private func directory(create: Bool = false) throws -> Int32 {
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.invalid }
        for name in path.split(separator: "/") {
            let parent = fd
            defer { close(parent) }
            fd = try Self.child(parent, String(name), create: create)
        }
        return fd
    }

    static func canOpen(_ path: String) -> Bool {
        guard let fd = try? AgentHome(path).directory() else { return false }
        close(fd)
        return true
    }

    func allocate(slug: String, reserved: Set<String>, validate: (AgentHome) throws -> Void) throws -> AgentHome {
        guard !slug.isEmpty, !slug.contains("/"), !slug.hasPrefix("."), !slug.utf8.contains(0) else { throw Self.invalid }
        let fd = try directory(create: true)
        defer { close(fd) }
        for index in 1...10000 {
            let name = index == 1 ? slug : "\(slug)-\(index)"
            guard !reserved.contains(name) else { continue }
            let candidate = try AgentHome(path + "/" + name)
            try validate(candidate)
            if mkdirat(fd, name, 0o700) == 0 { return candidate }
            guard errno == EEXIST else { throw Self.invalid }
        }
        throw Self.invalid
    }

    // Never bootstrap a replacement database at a missing or redirected legacy location.
    func validateLegacyState() throws {
        let home = try directory()
        defer { close(home) }
        let state = try Self.child(home, ".ambulando-agent", create: false)
        defer { close(state) }
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var info = stat()
            if fstatat(state, "local-agent.sqlite" + suffix, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard !suffix.isEmpty, errno == ENOENT else { throw Self.invalid }
            } else {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Self.invalid }
            }
        }
    }

    func prepare(new: Bool = false) throws {
        let fd = try directory(create: new)
        defer { close(fd) }
        var info = stat()
        if fstatat(fd, ".ambulando-agent", &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard !new, info.st_mode & S_IFMT == S_IFDIR else { throw Self.invalid }
        } else if errno != ENOENT { throw Self.invalid }
        for name in ["skills", "memory", "notes", "workspace"] {
            close(try Self.child(fd, name, create: true))
        }
        for (name, template) in [
            ("AGENTS.md", "# Agent instructions\n\nConsult personality.md and goals.md. Keep project work in workspace/ and durable notes in memory/ or notes/. Never store credentials here.\n"),
            ("personality.md", "# Personality\n"), ("goals.md", "# Goals\n")
        ] {
            let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file < 0 {
                guard errno == EEXIST, fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Self.invalid }
                continue
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: Data(template.utf8))
            try handle.close()
        }
    }

    private static func read(_ fd: Int32, _ name: String, limit: Int) throws -> String {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw invalid }
        let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size <= limit else { throw invalid }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, !data.contains(0), let value = String(data: data, encoding: .utf8) else { throw invalid }
        return value
    }

    func projectInstructions() throws -> String {
        let fd = try directory()
        defer { close(fd) }
        var sections = ["Default agent directory: " + path]
        for name in ["AGENTS.md", "goals.md", "personality.md"] {
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { continue }
            sections.append(name + ":\n" + (try Self.read(fd, name, limit: 16384)))
        }
        return sections.joined(separator: "\n\n")
    }

    func instructions() throws -> String {
        let fd = try directory()
        defer { close(fd) }
        var result = "Agent home: \(path)\nAGENTS.md:\n" + (try Self.read(fd, "AGENTS.md", limit: 16384))
        let skills = try Self.child(fd, "skills", create: false)
        guard let stream = fdopendir(skills) else { close(skills); throw Self.invalid }
        defer { closedir(stream) }
        var names = [String]()
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            guard !name.hasPrefix("."), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
            names.append(name)
            if names.count >= 1024 { break }
        }
        for name in names.sorted() {
            guard let skill = try? Self.child(skills, name, create: false) else { continue }
            defer { close(skill) }
            guard let body = try? Self.read(skill, "SKILL.md", limit: 16384) else { continue }
            let section = "\n\nInstalled skill skills/\(name)/SKILL.md (use when relevant):\n\(body)"
            if result.utf8.count + section.utf8.count <= 49152 { result += section }
        }
        return result
    }
}
