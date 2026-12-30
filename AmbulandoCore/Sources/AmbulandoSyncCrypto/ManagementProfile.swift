import Foundation

/// Private mailbox events only. Callers must verify the NIP-01 signature with the pinned key.
public struct ManagementProfile: Sendable, Equatable {
    public static let namespace = "ambulando-agents-v3"
    public static let kind = 4279619
    public static let tags = [["protocol", "org.ambulando.management.v1"]]
    // IPC only. Mailbox readers reject these proofs even when signed by the owner.
    public static let homeTags = tags + [["delivery", "home-mac"]]
    public var homeEditable: Bool {
        supportsDurability && (!controls || !["addAuthor", "provider"].contains(name))
    }
    public enum Failure: Error { case invalid }
    public struct Target: Sendable, Equatable {
        public let origin, owner, host, agent, workspace, app: String
        public init(origin: String, owner: String, host: String, agent: String, workspace: String, app: String) {
            self.origin = origin
            self.owner = owner
            self.host = host
            self.agent = agent
            self.workspace = workspace
            self.app = app
        }
        var fields: [String] { [origin, ManagementProfile.namespace, owner, host, agent, workspace, app] }
    }

    public var controls = false
    // Explicit wire discriminator prevents old expired edits from becoming actionable.
    public var durable = false
    public var supportsDurability: Bool {
        guard status == "pending" else { return false }
        if !controls { return true }
        switch Action(rawValue: name) {
        case .provider, .routerModel, .callLimit, .cliPath, .approveAll, .internet, .cli, .model, .ask, .folder, .defaultDirectory, .removeAuthor, .addAuthor: return true
        default: return false
        }
    }
    public let target: Target
    public let revision: UInt64
    public let base, request, status: String
    public var name, displayName, about, instructions, picture: String

    public init(target: Target, revision: UInt64, base: String, request: String, status: String,
                name: String, displayName: String, about: String, instructions: String, picture: String) {
        self.target = target
        self.revision = revision
        self.base = base
        self.request = request
        self.status = status
        self.name = name
        self.displayName = displayName
        self.about = about
        self.instructions = instructions
        self.picture = picture
    }

    public func content() throws -> String {
        let operation = controls ? (status == "pending" ? "control" : "runtime") : (status == "pending" ? "profile" : "snapshot")
        let fields = [durable ? operation + "-config" : operation] + target.fields + [String(revision), base, request, status, name, displayName, about, instructions, picture]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(fields), as: UTF8.self)
    }

    public static func parse(_ content: String, target: Target, revision: UInt64, snapshot: Bool, controls: Bool = false) throws -> Self {
        let operation = controls ? (snapshot ? "runtime" : "control") : (snapshot ? "snapshot" : "profile")
        guard content.utf8.count <= 48000, revision > 0,
              let f = try? JSONDecoder().decode([String].self, from: Data(content.utf8)),
              f.count == 17, (f[0] == operation || f[0] == operation + "-config"),
              zip(f[1...7], target.fields).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) && !$0.1.isEmpty }),
              f[8] == String(revision), f[9].utf8.count == 64,
              f[9].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (snapshot ? ["online","applied","conflict","rejected"] : ["pending"]).contains(f[11]),
              (f[11] == "online" ? f[10].isEmpty : UUID(uuidString: f[10])?.uuidString.lowercased() == f[10]),
              snapshot || !f[12].isEmpty,
              zip(f[12...16], [2048,2048,4096,16384,2048]).allSatisfy({ $0.0.utf8.count <= $0.1 && !$0.0.utf8.contains(0) }),
              [12,13,14,16].allSatisfy({ f[$0] == f[$0].trimmingCharacters(in: .whitespacesAndNewlines) })
        else { throw Failure.invalid }
        let credential = #"(?i)(?:nsec1[a-z0-9]{58}|sk-(?:or-v1-|proj-)?[a-z0-9_-]{24,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|authorization:\s*bearer\s+\S+)"#
        guard !f[12...16].contains(where: { $0.range(of: credential, options: .regularExpression) != nil }) else { throw Failure.invalid }
        if !f[16].isEmpty {
            guard let url = URLComponents(string: f[16]), url.scheme == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw Failure.invalid }
        }
        var result = Self(target: target, revision: revision, base: f[9], request: f[10], status: f[11],
                    name: f[12], displayName: f[13], about: f[14], instructions: f[15], picture: f[16])
        result.controls = controls
        result.durable = f[0] != operation
        guard !result.durable || result.supportsDurability else { throw Failure.invalid }
        if controls {
            guard result.picture.isEmpty else { throw Failure.invalid }
            if snapshot {
                guard result.name.isEmpty, result.displayName.isEmpty, result.about.isEmpty,
                      result.runtime != nil else { throw Failure.invalid }
            } else {
                guard result.instructions.isEmpty, let action = Action(rawValue: result.name) else { throw Failure.invalid }
                switch action {
                case .routerModel:
                    guard result.durable, !result.displayName.isEmpty, Int(result.about) != nil else { throw Failure.invalid }
                case .cliPath:
                    guard result.durable, !result.displayName.isEmpty, !result.about.isEmpty else { throw Failure.invalid }
                case .provider, .callLimit, .approveAll:
                    guard result.durable, !result.displayName.isEmpty, result.about.isEmpty else { throw Failure.invalid }
                case .start, .stop, .ask:
                    guard result.displayName.isEmpty && result.about.isEmpty else { throw Failure.invalid }
                case .defaultDirectory:
                    guard result.displayName.isEmpty, result.about.hasPrefix("/") else { throw Failure.invalid }
                case .folder:
                    guard !result.about.isEmpty, ["read_only","read_write","remove"].contains(result.displayName) else { throw Failure.invalid }
                default:
                    guard !result.displayName.isEmpty && result.about.isEmpty else { throw Failure.invalid }
                }
            }
        }
        return result
    }
}

/// Only this projection may leave the helper. Never encode LocalAgentStateSnapshot on the mailbox.
public struct ManagementRuntime: Codable, Equatable, Sendable {
    public var desired = "", connection = "", version = "", build = ""
    public var provider = "", model = "", cli = "", internet = ""
    public var workspaces: [String]?
    public var workspaceAuthorization: String?
    public var expires = 0, enrolled = 0
    public var automatic = false, routerAvailable = false, claudeAvailable = false, piAvailable = false
    public var executablePath: String?
    public var callLimit: Int?
    public var models = [String]()
    public var installed = [String](), trusted = [String](), activity = [String]()
    public var defaultDirectory: String?
    public var folders = [String: String]()
    public init() {}
}

extension ManagementProfile {
    public enum Action: String, Sendable, CaseIterable {
        case enrolWorkspace, revokeWorkspace, provider, routerModel, callLimit, cliPath, approveAll
        case start, stop, internet, cli, model, ask, folder, defaultDirectory, removeAuthor, addAuthor
    }

    public var runtime: ManagementRuntime? {
        guard controls && status != "pending" else { return nil }
        return try? JSONDecoder().decode(ManagementRuntime.self, from: Data(instructions.utf8))
    }

    public func command(_ action: Action, argument: String, subject: String, sequence: UInt64) -> Self {
        var value = Self(target: target, revision: sequence, base: base, request: UUID().uuidString.lowercased(),
                         status: "pending", name: action.rawValue, displayName: argument, about: subject,
                         instructions: "", picture: "")
        value.controls = true
        return value
    }
}
