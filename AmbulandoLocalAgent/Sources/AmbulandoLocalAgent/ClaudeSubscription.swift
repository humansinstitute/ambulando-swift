import Foundation
import Security

enum ClaudeSubscription {
    static let key = "CLAUDE_CODE_OAUTH_TOKEN"

    static let isolationArguments = [
        "--setting-sources", "", "--tools", "Read,Edit,Write,Glob",
        "--no-session-persistence", "--disable-slash-commands"
    ]

    // Glob runs embedded ripgrep by spawning the same verified, write-protected
    // binary. Only that process may fork and only that binary may execute.
    static func processPolicy(executable: String) -> String {
        "(deny process-fork (require-not (process-path \"\(executable)\")))\n" +
        "(deny process-exec (require-not (literal \"\(executable)\")))\n"
    }

    static func account(_ agentKey: String) -> String { "claude-subscription-" + agentKey }

    static func validated(_ token: String) throws -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096, trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw LocalAgentError.message("Invalid Claude subscription token.")
        }
        return trimmed
    }

    static func official(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and identifier "com.anthropic.claude-code" and certificate leaf[subject.OU] = "Q6L2SF6YDW" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }

    static func environment(home: String, token: String) -> [String: String] {
        ["HOME": home, "TMPDIR": home, "CLAUDE_CONFIG_DIR": home + "/.claude",
         "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "TERM": "dumb",
         "ANTHROPIC_BASE_URL": "https://api.anthropic.com", "DISABLE_AUTOUPDATER": "1",
         "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", key: token]
    }

    static func redact(_ text: String, token: String?) -> String {
        guard let token else { return text }
        return text.replacingOccurrences(of: token, with: "[redacted]")
    }
}

extension ClaudeSubscription {
    static func checkAccess(_ token: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
        request.timeoutInterval = 10
        request.setValue("Bearer " + (try validated(token)), forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request, delegate: RelayNoRedirect())
        struct Catalogue: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try JSONDecoder().decode(Catalogue.self, from: data).data.first?.id.isEmpty == false
        else { throw CancellationError() }
    }
}
