import Foundation

public enum CLIExecutablePath {
    private static func expand(_ input: String, home: String) -> String? {
        guard !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if input.hasPrefix("~/") { return home + input.dropFirst() }
        return input.hasPrefix("/") ? input : nil
    }

    // Follow symlinks for validation but keep the chosen launcher path for upgrades and PATH lookup.
    public static func validated(_ input: String, home: String = NSHomeDirectory()) -> String? {
        guard let path = expand(input, home: home), !path.hasSuffix("/") else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    public static func completions(_ input: String, home: String = NSHomeDirectory()) -> [String] {
        guard let slash = input.lastIndex(of: "/"),
              let directory = expand(String(input[...slash]), home: home) else { return [] }
        let prefix = input[input.index(after: slash)...]
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        var matches = [String]()
        for name in names.sorted() where name.hasPrefix(prefix) {
            if Task.isCancelled { return [] }
            let path = directory + name
            var folder: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &folder),
                  folder.boolValue || validated(path) != nil else { continue }
            let match = String(input[...slash]) + name + (folder.boolValue ? "/" : "")
            if match != input { matches.append(match) }
            if matches.count == 6 { break }
        }
        return matches
    }
}
