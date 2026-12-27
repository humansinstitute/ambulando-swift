import Foundation

public enum NStackSchemaKind: String, Sendable, Equatable {
    case inbox, chiefOfStaff
    case routines, agents, stepData, remoteAgents, localRoutines, quickData, quickHistory
}

/// One schema version in this build's reviewed chain for Ambulando App Data: the installed base this build starts from, then each
/// reviewed profile. Applied means the workspace's installed (approved) manifest is this version or a later one in the chain.
public struct NStackSchemaEntry: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case applied
        /// Its base is exactly what is installed: the owner or manager may review and approve it.
        case pending
        /// Reviewed in this build, but an earlier update has to be approved first.
        case waiting(onVersion: Int64)
        /// The installed state could not be placed in this build's chain (not installed, unsupported, unavailable).
        case unknown
    }

    public var id: String { "\(kind.rawValue)-v\(version)" }
    public let kind: NStackSchemaKind
    public let title: String
    public let version: Int64
    public let sha256: String
    public let baseVersion: Int64?
    public let baseSha256: String?
    public let status: Status
    /// What the update adds, keeps and permits. Nil for the installed base, which this build does not carry a manifest for.
    public let summary: TypedInboxReviewSummary?
    let profile: TypedInboxPackage.Profile?
}

/// What a workspace's `capabilities` say is installed, before it is placed in the reviewed chain.
public enum NStackSchemaInstalled: Sendable, Equatable {
    case notInstalled
    case installed(TypedInboxInstallBase)
    case unavailable(String)
}

public struct NStackSchemaSnapshot: Equatable, Sendable {
    public enum Problem: Equatable, Sendable {
        case notInstalled
        /// Never guessed or downgraded: shown as "not supported by this build".
        case unsupported(version: Int64, sha256: String)
        case unavailable(code: String)

        public var reasonCode: String {
            switch self {
            case .notInstalled: return "not_installed"
            case .unsupported(let version, _): return "unsupported_v\(version)"
            case .unavailable(let code): return code
            }
        }
        public var message: String {
            switch self {
            case .notInstalled: return "This workspace has no Ambulando app data installed, so there is no schema to apply."
            case .unsupported(let version, let sha): return "Not supported by this build: installed app data v\(version) (\(sha.prefix(8))…). Update Ambulando to review it."
            case .unavailable: return "The installed schema could not be read right now."
            }
        }
    }

    public let installed: TypedInboxInstallBase?
    public let entries: [NStackSchemaEntry]
    public let problem: Problem?
    /// Whether this account is offered the Approve action; Tower still decides authority (`workspace.manage`).
    public let canApprove: Bool

    public var applied: [NStackSchemaEntry] { entries.filter { $0.status == .applied } }
    public var awaiting: [NStackSchemaEntry] { entries.filter { if case .pending = $0.status { return true }; if case .waiting = $0.status { return true }; return false } }
    public var pending: [NStackSchemaEntry] { entries.filter { $0.status == .pending } }
}

public enum NStackSchemaCatalog {
    /// Places the installed manifest in the chain this build ships (never a server-supplied manifest). Entries are ordered oldest first.
    public static func snapshot(installed: NStackSchemaInstalled, inbox: TypedInboxPackage, chiefOfStaff: TypedChiefOfStaffPackage?, canApprove: Bool) -> NStackSchemaSnapshot {
        struct Node { let kind: NStackSchemaKind; let profile: TypedInboxPackage.Profile }
        var remaining = inbox.profiles.map { Node(kind: .inbox, profile: $0) } + (chiefOfStaff?.profiles ?? []).map { Node(kind: .chiefOfStaff, profile: $0) }
        let prior = chiefOfStaff?.profiles.first { $0.version == 5 && $0.sha256 == RoutinesSchema.base.sha256 }
        if prior != nil, let candidate = RoutinesSchema.profile {
            remaining.append(Node(kind: .routines, profile: candidate))
            if let agents = AgentsSchema.profile { remaining.append(Node(kind: .agents, profile: agents)) }
            if let step = StepSchema.profile { remaining.append(Node(kind: .stepData, profile: step)) }
            if let history = QuickDataSchema.history { remaining.append(Node(kind: .quickHistory, profile: history)) }
            if let quick = QuickDataSchema.profile { remaining.append(Node(kind: .quickData, profile: quick)) }
            if let local = LocalRoutinesSchema.profile { remaining.append(Node(kind: .localRoutines, profile: local)) }
            if let remote = RemoteAgentsSchema.profile { remaining.append(Node(kind: .remoteAgents, profile: remote)) }
        }
        let produced = Set(remaining.map { TypedInboxInstallBase(version: $0.profile.version, sha256: $0.profile.sha256) })
        // The chain starts at the one base that no reviewed profile produces, then follows each profile whose base is the previous one.
        guard let first = remaining.first(where: { !produced.contains($0.profile.base) }) else {
            return NStackSchemaSnapshot(installed: nil, entries: [], problem: .unavailable(code: "no_reviewed_chain"), canApprove: false)
        }
        var chain: [Node] = []
        var tip = first.profile.base
        while let next = remaining.firstIndex(where: { $0.profile.base == tip }) {
            let node = remaining.remove(at: next)
            chain.append(node)
            tip = TypedInboxInstallBase(version: node.profile.version, sha256: node.profile.sha256)
        }
        let baseline = first.profile.base
        let bases = [baseline] + chain.map { TypedInboxInstallBase(version: $0.profile.version, sha256: $0.profile.sha256) }

        var problem: NStackSchemaSnapshot.Problem?
        var position: Int?
        var installedBase: TypedInboxInstallBase?
        switch installed {
        case .notInstalled: problem = .notInstalled
        case .unavailable(let code): problem = .unavailable(code: code)
        case .installed(let base):
            installedBase = base
            position = bases.firstIndex(of: base)
            if position == nil { problem = .unsupported(version: base.version, sha256: base.sha256 ?? "") }
        }

        func status(_ index: Int) -> NStackSchemaEntry.Status {
            guard let position else { return .unknown }
            if index <= position { return .applied }
            if index == position + 1 { return .pending }
            return .waiting(onVersion: bases[position + 1].version)
        }
        var entries = [NStackSchemaEntry(kind: .inbox, title: "Ambulando App Data (installed base)", version: baseline.version, sha256: baseline.sha256 ?? "",
                                         baseVersion: nil, baseSha256: nil, status: status(0), summary: nil, profile: nil)]
        for (offset, node) in chain.enumerated() {
            var summary = node.kind == .inbox ? inbox.summary(for: node.profile) : chiefOfStaff?.summary(for: node.profile)
            if node.kind == .routines, let prior { summary = RoutinesSchema.summary(node.profile, over: prior) }
            if node.kind == .agents, let routines = RoutinesSchema.profile { summary = RoutinesSchema.summary(node.profile, over: routines) }
            if node.kind == .stepData, let agents = AgentsSchema.profile { summary = RoutinesSchema.summary(node.profile, over: agents) }
            if node.kind == .remoteAgents, let step = StepSchema.profile { summary = RoutinesSchema.summary(node.profile, over: step) }
            if node.kind == .localRoutines, let remote = RemoteAgentsSchema.profile { summary = RoutinesSchema.summary(node.profile, over: remote) }
            if node.kind == .quickHistory, let quick = QuickDataSchema.profile { summary = RoutinesSchema.summary(node.profile, over: quick) }
            if node.kind == .quickData, let local = LocalRoutinesSchema.profile { summary = RoutinesSchema.summary(node.profile, over: local) }
            entries.append(NStackSchemaEntry(kind: node.kind, title: title(node.kind, node.profile.version), version: node.profile.version, sha256: node.profile.sha256,
                                             baseVersion: node.profile.base.version, baseSha256: node.profile.base.sha256, status: status(offset + 1),
                                             summary: summary, profile: node.profile))
        }
        return NStackSchemaSnapshot(installed: installedBase, entries: entries, problem: problem, canApprove: canApprove)
    }

    static func title(_ kind: NStackSchemaKind, _ version: Int64) -> String {
        switch kind {
        case .routines: return "Routines tables (version 6)"
        case .agents: return "Agents tables (version 7)"
        case .quickHistory: return "Keep revision history for Quick Data values and responses (version 12)"
        case .quickData: return "Quick Data for HTML files (version 11)"
        case .localRoutines: return "Local Routine declarations (version 10)"
        case .remoteAgents: return "Remote agent approvals (version 9)"
        case .stepData: return "Optional Routine step data (version 8)"
        case .inbox: return "Personal Inbox tables (version \(version))"
        case .chiefOfStaff: return "Chief of Staff topic index tables (version \(version))"
        }
    }
}

/// When the on-load notice about waiting schemas is shown. A "later" answer, or opening the screen, is remembered per workspace boundary
/// for a day, and a different set of waiting schemas asks again. The notice never blocks the app; this only keeps it from nagging.
public enum NStackSchemaReminder {
    public static let snooze: TimeInterval = 24 * 60 * 60

    public static func evidenceKey(_ boundary: WorkspaceBoundary) -> String { "ambulando.nstack-schema-reminder:" + boundary.id }

    static func signature(_ pending: [NStackSchemaEntry]) -> String { pending.map { "\($0.version):\($0.sha256)" }.sorted().joined(separator: ",") }

    public static func shouldPrompt(pending: [NStackSchemaEntry], remembered: String?, now: Date) -> Bool {
        guard !pending.isEmpty else { return false }
        guard let remembered, let split = remembered.lastIndex(of: "|"), let at = TimeInterval(remembered[remembered.index(after: split)...]),
              remembered[..<split] == signature(pending) else { return true }
        return now.timeIntervalSince1970 - at >= snooze || at > now.timeIntervalSince1970 + snooze
    }

    public static func remember(pending: [NStackSchemaEntry], now: Date) -> String { signature(pending) + "|" + String(Int(now.timeIntervalSince1970)) }
}

extension TypedInboxRuntime {
    /// Reads what is installed (read-only `capabilities`) and places it in this build's reviewed chain. Changes nothing.
    public func schemaSnapshot(canApprove: Bool) async throws -> NStackSchemaSnapshot {
        let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer)
        let base = "/api/v5/workspaces/\(boundary.workspaceId.lowercased())/apps/\(boundary.appNpub)"
        let r = try await client.exchange(method: "GET", path: "\(base)/capabilities", appNpub: nil, jsonBody: nil, appDataManifestVersion: nil)
        let o = (try? CoreJSON.parse(r.body)).flatMap { $0.fields == nil ? nil : $0 }
        let installed: NStackSchemaInstalled
        if r.status == 404, o?["code"]?.text == "not_installed" { installed = .notInstalled }
        else if (200...299).contains(r.status), let o, o["contract"]?.text == "app-data-v5" {
            if let version = o["storage_manifest_version"]?.text.flatMap(Int64.init) ?? o["storage_manifest_version"]?.number, let sha = o["storage_manifest_sha256"]?.text {
                installed = .installed(TypedInboxInstallBase(version: version, sha256: sha))
            } else { installed = .unavailable("malformed_capabilities") }
        } else { installed = .unavailable(o?["code"]?.text ?? "http_\(r.status)") }
        return NStackSchemaCatalog.snapshot(installed: installed, inbox: package, chiefOfStaff: chiefOfStaffPackage, canApprove: canApprove)
    }

    /// Applies one pending entry through the same reviewed paths as before: stage over exactly its base, compare Tower's checksum with the
    /// bundled one, approve that version and read the installation back. Throws the existing typed approval errors; nothing is written
    /// for an entry that is not pending.
    public func approveSchema(_ entry: NStackSchemaEntry) async throws {
        guard entry.status == .pending, let profile = entry.profile else { throw TypedInboxApprovalError("not_pending") }
        switch entry.kind {
        case .routines:
            guard profile == RoutinesSchema.profile, let prior = chiefOfStaffPackage?.profiles.first(where: { $0.version == 5 }) else {
                throw RoutinesSchema.Failure(code: "unreviewed_profile")
            }
            let path = "/api/v5/workspaces/\(boundary.workspaceId.lowercased())/apps/\(boundary.appNpub)"
            let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer, typedManifestBase: path)
            try await RoutinesSchema.approve(client: client, path: path, prior: prior)
        case .stepData, .remoteAgents, .localRoutines, .quickData, .quickHistory:
            let pair: (TypedInboxPackage.Profile?, TypedInboxPackage.Profile?)
            switch entry.kind {
            case .quickHistory: pair = (QuickDataSchema.profile, QuickDataSchema.history)
            case .quickData: pair = (LocalRoutinesSchema.profile, QuickDataSchema.profile)
            case .localRoutines: pair = (RemoteAgentsSchema.profile, LocalRoutinesSchema.profile)
            case .remoteAgents: pair = (StepSchema.profile, RemoteAgentsSchema.profile)
            default: pair = (AgentsSchema.profile, StepSchema.profile)
            }
            guard let prior = pair.0, profile == pair.1 else { throw RoutinesSchema.Failure(code: "unreviewed_profile") }
            let path = "/api/v5/workspaces/\(boundary.workspaceId.lowercased())/apps/\(boundary.appNpub)"
            let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer, typedManifestBase: path)
            try await RoutinesSchema.approve(client: client, path: path, prior: prior, candidate: profile)
        case .agents:
            guard profile == AgentsSchema.profile, let prior = RoutinesSchema.profile else { throw RoutinesSchema.Failure(code: "unreviewed_profile") }
            // No machine, model or host-readiness prerequisite: owner authority, the reviewed profile and base, and Tower's checksum are the
            // only approval gates. Whether a machine can serve an agent is checked at that targeted operation, not here.
            let path = "/api/v5/workspaces/\(boundary.workspaceId.lowercased())/apps/\(boundary.appNpub)"
            let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer, typedManifestBase: path)
            try await RoutinesSchema.approve(client: client, path: path, prior: prior, candidate: profile)
        case .inbox: try await approve(profile)
        case .chiefOfStaff: try await approveChiefOfStaff(profile)
        }
    }
}

/// What the NStack Schema screen says when Approve did not complete. Presentation only: every gate, write and authority decision stays in
/// `approveSchema` and Tower. Messages use reason codes and the typed errors' own safe descriptions, never raw response bodies.
public enum NStackSchemaApprovalFailure {
    /// Short reason code. A transport failure is `network`; a typed refusal keeps its own code instead of being reported as `network`.
    public static func code(_ error: Error) -> String {
        if case TowerError.http(let status, let code, _) = error { return code ?? "http_\(status)" }
        if let error = error as? FreshCoreError { return error.code }
        if let error = error as? RoutinesSchema.Failure { return error.code }
        return "network"
    }

    public static func message(_ error: Error, entry: NStackSchemaEntry) -> String {
        if entry.kind == .remoteAgents { return "Remote agent schema approval unconfirmed. Check the installed version before retrying." }
        if entry.version == 6 { return "Routines approval unconfirmed. Check again before retrying. " + error.localizedDescription }
        if error is CancellationError { return "Approval was interrupted. Nothing was approved; check again." }
        if let error = error as? TypedInboxApprovalError, let text = error.errorDescription { return text }
        if let error = error as? TypedChiefOfStaffApprovalError, let text = error.errorDescription { return text }
        if entry.kind == .agents { return agents(error) }
        return "The schema could not be approved (\(code(error))). Nothing was approved."
    }

    /// Storage 7. The review checks run before anything is staged, so those refusals can say nothing was approved. Any later failure
    /// may follow staging and is reported as unconfirmed.
    static func agents(_ error: Error) -> String {
        if let failure = error as? RoutinesSchema.Failure {
            switch failure.code {
            case "unreviewed_profile", "unreviewed_base":
                return "This build cannot approve Agents storage 7 over the installed schema (\(failure.code)). Nothing was approved."
            default: break
            }
        }
        let detail: String
        if let error = error as? TowerError { detail = (error.errorDescription ?? "") + " " }
        else if error is URLError { detail = "The network request failed. " }
        else { detail = "" }
        return "Agents storage 7 approval was not confirmed (\(code(error))). " + detail + "Check the installed version before retrying."
    }
}
