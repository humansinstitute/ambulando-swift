import Foundation

/// A read-only projection of the helper's grants and the current workspace directory.
public struct TrustedAuthorPicker {
    public let selected: [String]
    public let matches: [String]

    public init(directory: [String: String], trusted: [String], owner: String, agent: String, search: String) {
        let excluded: Set<String> = [owner, agent]
        let grants = Set(trusted).subtracting(excluded)
        selected = grants.sorted()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        matches = query.isEmpty ? [] : directory.keys.filter { key in
            !excluded.contains(key) && !grants.contains(key) &&
                (key.localizedCaseInsensitiveContains(query) ||
                 directory[key]?.localizedCaseInsensitiveContains(query) == true)
        }.sorted { (directory[$0] ?? "", $0) < (directory[$1] ?? "", $1) }
    }
}
